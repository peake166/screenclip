import Foundation
import AppKit
import Carbon
import CoreGraphics
import IOKit
import IOKit.pwr_mgt
import Darwin
import OSLog
import Security

// MARK: - 主进程侧 Apple Silicon DDC/CI 纯亮度（VCP 0x10）单通道安全控制（零 ScreenCaptureKit 依赖）

/// 可注入 DDC/CI I2C 传输层（生产默认走真实 IOAVService，单测可注入模拟实现零硬件副作用验证）
public struct HostDDCTransport: @unchecked Sendable {
    public let resolveService: () -> AnyObject?
    public let readVCP: (_ service: AnyObject, _ vcp: UInt8) -> (current: Int, max: Int)?
    public let writeVCP: (_ service: AnyObject, _ vcp: UInt8, _ value: UInt16) -> Bool
    public let sleepMicroseconds: (_ us: UInt32) -> Void

    public init(
        resolveService: @escaping () -> AnyObject?,
        readVCP: @escaping (_ service: AnyObject, _ vcp: UInt8) -> (current: Int, max: Int)?,
        writeVCP: @escaping (_ service: AnyObject, _ vcp: UInt8, _ value: UInt16) -> Bool,
        sleepMicroseconds: @escaping (_ us: UInt32) -> Void = { usleep($0) }
    ) {
        self.resolveService = resolveService
        self.readVCP = readVCP
        self.writeVCP = writeVCP
        self.sleepMicroseconds = sleepMicroseconds
    }
}

public final class HostDDCController: @unchecked Sendable {
    /// 唯一允许读写的 DDC/CI 通道：纯背光亮度（严禁写入 0x12 对比度或 0x16/0x18/0x1A RGB 增益）
    public static let brightnessVCP: UInt8 = 0x10
    private static let verifyWaitMicroseconds: UInt32 = 120_000
    private static let maxVerifyAttempts: Int = 3

    private typealias IOAVServiceRef = CFTypeRef
    private typealias IOAVServiceCreateWithServiceFunc = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<IOAVServiceRef>?
    private typealias IOAVServiceWriteI2CFunc = @convention(c) (IOAVServiceRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias IOAVServiceReadI2CFunc = @convention(c) (IOAVServiceRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private let fnCreateWith: IOAVServiceCreateWithServiceFunc?
    private let fnWrite: IOAVServiceWriteI2CFunc?
    private let fnRead: IOAVServiceReadI2CFunc?
    private let customTransport: HostDDCTransport?
    private var cachedService: AnyObject?
    private let lock = NSLock()

    public init(transport: HostDDCTransport? = nil) {
        self.customTransport = transport
        if transport == nil, let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) {
            fnCreateWith = dlsym(handle, "IOAVServiceCreateWithService").map { unsafeBitCast($0, to: IOAVServiceCreateWithServiceFunc.self) }
            fnWrite = dlsym(handle, "IOAVServiceWriteI2C").map { unsafeBitCast($0, to: IOAVServiceWriteI2CFunc.self) }
            fnRead = dlsym(handle, "IOAVServiceReadI2C").map { unsafeBitCast($0, to: IOAVServiceReadI2CFunc.self) }
        } else {
            fnCreateWith = nil
            fnWrite = nil
            fnRead = nil
        }
    }

    /// 读取当前外接屏亮度（VCP 0x10，0...100）；旧句柄失效时自动清缓存重绑重试一次，不支持静默返回 nil
    public func readBrightness() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        if let av = resolveExternalAVServiceLocked(),
           let reading = readVCPLocked(av, vcp: Self.brightnessVCP) {
            return reading.current
        }
        cachedService = nil
        guard let freshAV = resolveExternalAVServiceLocked(),
              let reading = readVCPLocked(freshAV, vcp: Self.brightnessVCP) else {
            return nil
        }
        return reading.current
    }

    /// 写入外接屏纯硬件亮度（VCP 0x10，0...100）并强制执行写后 120ms 回读验证与最多 3 次退避重试
    @discardableResult
    public func setBrightness(_ value: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return writeBrightnessVerifiedLocked(value)
    }

    /// 仅压低外接屏背光亮度（VCP 0x10）至 0%（含 120ms 回读验证与退避重试，绝不触碰对比度与 RGB 增益）
    @discardableResult
    public func dimToZero() -> Bool {
        setBrightness(0)
    }

    /// 切换分辨率后若需保持隐私暗屏：先等 500ms 链路重握手并清缓存，再仅压暗 VCP 0x10 亮度
    @discardableResult
    public func dimToZero(afterModeSwitch didSwitchMode: Bool) -> Bool {
        if didSwitchMode {
            sleepRaw(500_000)
            invalidateCachedService()
        }
        return dimToZero()
    }

    /// 恢复外接屏原始硬件亮度（纯 VCP 0x10 单通道 + 写后 120ms 回读验证 + 最多 3 次退避重试）。
    /// 保留 contrast/redGain/greenGain/blueGain 可选参数以兼容历史调用，但绝不再向 0x12/0x16/0x18/0x1A 写入任何值！
    @discardableResult
    public func restoreDisplayDDC(
        brightness: Int?,
        contrast: Int? = nil,
        redGain: Int? = nil,
        greenGain: Int? = nil,
        blueGain: Int? = nil,
        didSwitchMode: Bool
    ) -> Bool {
        _ = (contrast, redGain, greenGain, blueGain)
        guard let targetBrightness = brightness else { return true }

        if didSwitchMode {
            sleepRaw(500_000)
            invalidateCachedService()
        }

        return setBrightness(targetBrightness)
    }

    /// 释放缓存的 IOAVService 句柄（在崩溃恢复/切换分辨率后强制重新绑定活跃外接显示器服务）
    public func invalidateCachedService() {
        lock.lock()
        cachedService = nil
        lock.unlock()
    }

    /// 向后兼容别名：等同于 invalidateCachedService()
    public func invalidateCache() {
        invalidateCachedService()
    }

    private func sleepRaw(_ us: UInt32) {
        if let customTransport {
            customTransport.sleepMicroseconds(us)
        } else {
            usleep(us)
        }
    }

    private func writeBrightnessVerifiedLocked(_ target: Int, maxAttempts: Int = HostDDCController.maxVerifyAttempts) -> Bool {
        let clamped = max(0, min(100, target))
        let attempts = max(1, maxAttempts)

        for attempt in 1...attempts {
            guard let av = resolveExternalAVServiceLocked() else {
                cachedService = nil
                if attempt < attempts {
                    sleepRaw(UInt32(attempt) * Self.verifyWaitMicroseconds)
                }
                continue
            }

            let wrote = writeVCPLocked(av, vcp: Self.brightnessVCP, value: UInt16(clamped))
            sleepRaw(Self.verifyWaitMicroseconds)

            if wrote,
               let verified = readVCPLocked(av, vcp: Self.brightnessVCP),
               abs(verified.current - clamped) <= 1 {
                return true
            }

            cachedService = nil
            if attempt < attempts {
                sleepRaw(UInt32(attempt) * Self.verifyWaitMicroseconds)
            }
        }
        return false
    }

    private func resolveExternalAVServiceLocked() -> AnyObject? {
        if let cached = cachedService { return cached }
        if let customTransport {
            if let svc = customTransport.resolveService() {
                cachedService = svc
                return svc
            }
            return nil
        }
        guard let fnCreateWith else { return nil }

        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iter) }

        var externalCandidates: [AnyObject] = []
        var fallbackCandidates: [AnyObject] = []
        while true {
            let svc = IOIteratorNext(iter)
            if svc == 0 { break }
            defer { IOObjectRelease(svc) }
            let location = IORegistryEntryCreateCFProperty(svc, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            if let av = fnCreateWith(kCFAllocatorDefault, svc)?.takeRetainedValue() {
                if location?.caseInsensitiveCompare("External") == .orderedSame {
                    externalCandidates.append(av)
                } else if location?.caseInsensitiveCompare("Embedded") != .orderedSame {
                    fallbackCandidates.append(av)
                }
            }
        }

        for av in externalCandidates + fallbackCandidates {
            if readVCPLocked(av, vcp: Self.brightnessVCP) != nil {
                cachedService = av
                return av
            }
        }
        return nil
    }

    private func readVCPLocked(_ av: AnyObject, vcp: UInt8) -> (current: Int, max: Int)? {
        if let customTransport {
            return customTransport.readVCP(av, vcp)
        }
        guard let fnWrite, let fnRead else { return nil }
        var send: [UInt8] = [0x82, 0x01, vcp, 0x00]
        send[3] = 0x6E ^ 0x51 ^ send[0] ^ send[1] ^ send[2]

        for _ in 1...4 {
            let w = fnWrite(av, 0x37, 0x51, &send, UInt32(send.count))
            usleep(40_000)
            var recv = [UInt8](repeating: 0, count: 12)
            let r = fnRead(av, 0x37, 0x00, &recv, UInt32(recv.count))
            if w == KERN_SUCCESS && r == KERN_SUCCESS && recv[2] == 0x02 && recv[3] == 0x00 && recv[4] == vcp {
                let maxVal = (Int(recv[6]) << 8) | Int(recv[7])
                let curVal = (Int(recv[8]) << 8) | Int(recv[9])
                return (curVal, maxVal)
            }
            usleep(40_000)
        }
        return nil
    }

    private func writeVCPLocked(_ av: AnyObject, vcp: UInt8, value: UInt16) -> Bool {
        // 硬保护：绝不写入除纯亮度 VCP 0x10 以外的任何通道
        guard vcp == Self.brightnessVCP else { return false }
        if let customTransport {
            return customTransport.writeVCP(av, vcp, value)
        }
        guard let fnWrite else { return false }
        let hi = UInt8((value >> 8) & 0xFF)
        let lo = UInt8(value & 0xFF)
        var send: [UInt8] = [0x84, 0x03, vcp, hi, lo, 0x00]
        send[5] = 0x6E ^ 0x51 ^ send[0] ^ send[1] ^ send[2] ^ send[3] ^ send[4]

        var ok = false
        for _ in 1...2 {
            let w = fnWrite(av, 0x37, 0x51, &send, UInt32(send.count))
            if w == KERN_SUCCESS { ok = true }
            usleep(40_000)
        }
        return ok
    }
}

// MARK: - 主进程显示快照与精确还原器（崩溃/强杀双保险核心）

public enum HostDisplaySnapshotter {
    /// 获取当前所有在线显示器 ID（合盖态不含已关闭内屏）
    public static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// 选取主显示器 ID（合盖优先外接主屏，绝不唤醒内屏）
    public static func primaryDisplayID() -> CGDirectDisplayID {
        let ids = onlineDisplayIDs()
        if let extMain = ids.first(where: { CGDisplayIsMain($0) != 0 && CGDisplayIsBuiltin($0) == 0 }) {
            return extMain
        }
        if let anyMain = ids.first(where: { CGDisplayIsMain($0) != 0 }) {
            return anyMain
        }
        if let ext = ids.first(where: { CGDisplayIsBuiltin($0) == 0 }) {
            return ext
        }
        return CGMainDisplayID()
    }

    /// 采集当前主显示器完整模式规格（逻辑/像素/刷新率/HiDPI）
    public static func captureCurrentMode(for displayID: CGDirectDisplayID? = nil) -> (displayID: UInt32, mode: RemoteDisplayModeSpec)? {
        let targetID = displayID ?? primaryDisplayID()
        guard let mode = CGDisplayCopyDisplayMode(targetID) else { return nil }
        let spec = RemoteDisplayModeSpec(
            width: mode.width,
            height: mode.height,
            pixelWidth: mode.pixelWidth,
            pixelHeight: mode.pixelHeight,
            refreshRate: mode.refreshRate,
            isHiDPI: mode.pixelWidth > mode.width
        )
        return (targetID, spec)
    }

    /// 检测 macOS 当前是否处于锁屏状态
    public static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let num = dict["CGSSessionScreenIsLocked"] as? NSNumber { return num.boolValue }
        if let flag = dict["CGSSessionScreenIsLocked"] as? Bool { return flag }
        return false
    }

    public enum RestoreModeResult: Equatable {
        case alreadyMatched
        case switched
        case failed
    }

    /// 无条件将指定显示器精确还原回基线模式（核对 displayID 在线且先检查是否已处于目标模式以防闪屏）
    @discardableResult
    public static func restoreMode(displayID: UInt32, spec: RemoteDisplayModeSpec) -> Bool {
        restoreModeDetailed(displayID: displayID, spec: spec) != .failed
    }

    /// 返回精确还原结果（区分「已是目标模式免闪屏」与「实际触发了物理模式切换」，供 DDC 500ms 链路重握手判定）
    @discardableResult
    public static func restoreModeDetailed(displayID: UInt32, spec: RemoteDisplayModeSpec) -> RestoreModeResult {
        let online = onlineDisplayIDs()
        guard online.contains(displayID) else {
            return .failed
        }

        // 先检查是否已与目标完全一致，避免不必要闪烁
        if let cur = CGDisplayCopyDisplayMode(displayID) {
            if matchesExact(cur, spec: spec) {
                return .alreadyMatched
            }
        }

        let opts: CFDictionary = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue!] as CFDictionary
        guard let allModes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode], !allModes.isEmpty else {
            return .failed
        }

        // 优先级 1：逻辑宽高 + 像素宽高 + 刷新率精确匹配
        // 优先级 2：逻辑宽高 + 像素宽高 + 最接近原刷新率
        // 优先级 3：逻辑宽高 + HiDPI 标志匹配
        let chosen: CGDisplayMode? =
            allModes.first(where: { matchesExact($0, spec: spec) })
            ?? allModes
                .filter { $0.width == spec.width && $0.height == spec.height && $0.pixelWidth == spec.pixelWidth && $0.pixelHeight == spec.pixelHeight }
                .min(by: { abs($0.refreshRate - spec.refreshRate) < abs($1.refreshRate - spec.refreshRate) })
            ?? allModes
                .filter { $0.width == spec.width && $0.height == spec.height && ($0.pixelWidth > $0.width) == spec.isHiDPI }
                .min(by: { abs($0.refreshRate - spec.refreshRate) < abs($1.refreshRate - spec.refreshRate) })

        guard let targetMode = chosen else { return .failed }

        var cfg: CGDisplayConfigRef?
        var err = CGBeginDisplayConfiguration(&cfg)
        guard err == .success, let cfg else { return .failed }
        err = CGConfigureDisplayWithDisplayMode(cfg, displayID, targetMode, nil)
        guard err == .success else {
            CGCancelDisplayConfiguration(cfg)
            return .failed
        }
        return CGCompleteDisplayConfiguration(cfg, .forSession) == .success ? .switched : .failed
    }

    private static func matchesExact(_ mode: CGDisplayMode, spec: RemoteDisplayModeSpec) -> Bool {
        mode.width == spec.width
            && mode.height == spec.height
            && mode.pixelWidth == spec.pixelWidth
            && mode.pixelHeight == spec.pixelHeight
            && abs(mode.refreshRate - spec.refreshRate) < 0.5
    }
}

// MARK: - 主进程电源断言管理（Layer 1 精确匹配待命态）

public final class HostPowerAssertionManager {
    private var systemSleepID: IOPMAssertionID = 0
    private var displaySleepID: IOPMAssertionID = 0
    private let lock = NSLock()

    public init() {}

    deinit {
        releaseAll()
    }

    /// 按 Layer 1 待命模式同步电源断言：
    /// - `.off`: 释放全部断言
    /// - `.screenOffGuard`: 仅持有 PreventUserIdleSystemSleep（允许显示器熄屏）
    /// - `.privacyKeepAwake`: 持有 PreventUserIdleDisplaySleep（防自动锁屏）
    public func apply(for mode: RemoteStandbyMode) {
        lock.lock()
        defer { lock.unlock() }

        switch mode {
        case .off:
            releaseLocked(&systemSleepID)
            releaseLocked(&displaySleepID)
        case .screenOffGuard:
            releaseLocked(&displaySleepID)
            if systemSleepID == 0 {
                acquireLocked(
                    type: kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                    reason: "ScreenClip Remote Standby (Screen Off Guard)" as CFString,
                    into: &systemSleepID
                )
            }
        case .privacyKeepAwake:
            releaseLocked(&systemSleepID)
            if displaySleepID == 0 {
                acquireLocked(
                    type: kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                    reason: "ScreenClip Remote Standby (Privacy Keep Awake)" as CFString,
                    into: &displaySleepID
                )
            }
        }
    }

    public func releaseAll() {
        lock.lock()
        defer { lock.unlock() }
        releaseLocked(&systemSleepID)
        releaseLocked(&displaySleepID)
    }

    private func acquireLocked(type: CFString, reason: CFString, into target: inout IOPMAssertionID) {
        var aid: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(type, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &aid)
        if status == kIOReturnSuccess {
            target = aid
        }
    }

    private func releaseLocked(_ target: inout IOPMAssertionID) {
        if target != 0 {
            IOPMAssertionRelease(target)
            target = 0
        }
    }
}

// MARK: - 主进程全屏隐私黑幕窗口（Layer 1 维护，窗口号经 IPC 传 Helper 排除）

// MARK: - 连按 3 次 Esc（2.0s 窗口）+ Carbon 全局紧急退出热键（⌃⌥⌘Esc）双通道监听

@MainActor
public final class HostTripleEscapeMonitor {
    /// 独立 Carbon HotKey 签名（"SCRE"），与 Sources/HotKeys.swift 的 "SCLP" 完全隔离不冲突
    private static let emergencyHotKeySignature: OSType = 0x53435245
    private static let emergencyHotKeyID: UInt32 = 1

    private let logger = Logger(subsystem: "com.local.screenclip", category: "RemoteEmergencyExit")
    private var detector = TripleEscapeDetector(windowSeconds: 2.0)
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var carbonEventHandler: EventHandlerRef?
    private var carbonHotKeyRef: EventHotKeyRef?

    public var onTripleEscape: (() -> Void)?
    public var onEmergencyHotkey: (() -> Void)?
    public var onEscapeProgress: ((_ count: Int) -> Void)?

    public init() {}

    deinit {
        if let hotKey = carbonHotKeyRef {
            UnregisterEventHotKey(hotKey)
        }
        if let handler = carbonEventHandler {
            RemoveEventHandler(handler)
        }
    }

    public func start() {
        guard globalMonitor == nil && localMonitor == nil && carbonHotKeyRef == nil else { return }
        detector.reset()

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let code = event.keyCode
            let now = ProcessInfo.processInfo.systemUptime
            Task { @MainActor in
                self?.handleKeyDown(keyCode: code, at: now)
            }
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let code = event.keyCode
            let now = ProcessInfo.processInfo.systemUptime
            self?.handleKeyDown(keyCode: code, at: now)
            return event
        }

        registerCarbonEmergencyHotKey()
    }

    public func stop() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        unregisterCarbonEmergencyHotKey()
        detector.reset()
    }

    private func handleKeyDown(keyCode: UInt16, at now: TimeInterval) {
        let result = detector.recordKeyDownWithProgress(keyCode: keyCode, at: now)
        if result.triggered {
            logger.notice("Triple Escape detected within 2.0s; triggering emergency stop")
            onTripleEscape?()
        } else if result.count > 0 {
            logger.info("Escape press \(result.count)/3 observed by HostTripleEscapeMonitor")
            onEscapeProgress?(result.count)
        }
    }

    /// 注册仅在远控/待命活跃期生效的 Carbon 全局保底热键：⌃⌥⌘Esc（不依赖焦点与辅助功能拦截）
    private func registerCarbonEmergencyHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var keyID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &keyID
                )
                guard err == noErr,
                      keyID.signature == HostTripleEscapeMonitor.emergencyHotKeySignature,
                      keyID.id == HostTripleEscapeMonitor.emergencyHotKeyID else {
                    return OSStatus(eventNotHandledErr)
                }
                let monitor = Unmanaged<HostTripleEscapeMonitor>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    monitor.handleCarbonEmergencyHotKeyTriggered()
                }
                return noErr
            },
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &carbonEventHandler
        )
        guard installStatus == noErr else {
            logger.error("Failed to install Carbon handler for emergency hotkey: \(installStatus)")
            return
        }

        let modifiers = UInt32(controlKey | optionKey | cmdKey)
        let hotKeyID = EventHotKeyID(
            signature: Self.emergencyHotKeySignature,
            id: Self.emergencyHotKeyID
        )
        let regStatus = RegisterEventHotKey(
            UInt32(kVK_Escape),
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &carbonHotKeyRef
        )
        if regStatus != noErr {
            logger.error("Failed to register Carbon emergency hotkey ⌃⌥⌘Esc: \(regStatus)")
            if let handler = carbonEventHandler {
                RemoveEventHandler(handler)
                carbonEventHandler = nil
            }
        }
    }

    private func unregisterCarbonEmergencyHotKey() {
        if let hotKey = carbonHotKeyRef {
            UnregisterEventHotKey(hotKey)
            carbonHotKeyRef = nil
        }
        if let handler = carbonEventHandler {
            RemoveEventHandler(handler)
            carbonEventHandler = nil
        }
    }

    private func handleCarbonEmergencyHotKeyTriggered() {
        logger.notice("Carbon emergency hotkey ⌃⌥⌘Esc triggered")
        detector.reset()
        if let onEmergencyHotkey {
            onEmergencyHotkey()
        } else {
            onTripleEscape?()
        }
    }
}

// MARK: - 局域网与 Tailscale 5G 地址探测 + 8 位配对码生成

public enum HostNetworkAddressHelper {
    /// 探测本机主要局域网 IPv4 地址（优先 en0 / en1，过滤链路本地与 Tailscale 虚拟网段）
    public static func detectLocalLANIPv4() -> String {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else {
            return "127.0.0.1"
        }
        defer { freeifaddrs(ifaddr) }

        var preferred: String?
        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback, let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    let name = String(cString: current.pointee.ifa_name)
                    if name == "en0" || name == "en1" {
                        preferred = ip
                        break
                    } else if fallback == nil && !ip.hasPrefix("169.254.") && !isTailscaleCGNAT(ip) {
                        fallback = ip
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return preferred ?? fallback ?? "127.0.0.1"
    }

    /// 探测本机 Tailscale 虚拟内网 IPv4 地址（utun 接口上 100.64.0.0/10 网段）
    public static func detectTailscaleIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else {
            return nil
        }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback,
               let sa = current.pointee.ifa_addr,
               sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                if name.hasPrefix("utun") {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: host)
                        if isTailscaleCGNAT(ip) {
                            return ip
                        }
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return nil
    }

    /// 判断 IPv4 是否位于 Tailscale CGNAT 网段（100.64.0.0 - 100.127.255.255）
    public static func isTailscaleCGNAT(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }

    /// 自动探测 en0/en1 非临时全局单播 IPv6（2xxx:/3xxx:，仅内存展示，绝不写入任何日志）
    public static func detectPublicGlobalIPv6() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else {
            return nil
        }
        defer { freeifaddrs(ifaddr) }

        var preferredByIface: [(iface: String, ip: String)] = []
        var fallbackByIface: [(iface: String, ip: String)] = []

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let isPointToPoint = (flags & IFF_POINTOPOINT) != 0
            if isUp && !isLoopback && !isPointToPoint,
               let sa = current.pointee.ifa_addr,
               sa.pointee.sa_family == UInt8(AF_INET6) {
                let name = String(cString: current.pointee.ifa_name)
                if !name.hasPrefix("utun") && !name.hasPrefix("awdl") && !name.hasPrefix("llw") && !name.hasPrefix("lo") {
                    let sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                    let firstByte = withUnsafeBytes(of: sin6.sin6_addr) { $0[0] }
                    if (firstByte & 0xE0) == 0x20 {
                        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                            let rawIP = String(cString: host)
                            let cleanIP = rawIP.split(separator: "%", maxSplits: 1).first.map(String.init) ?? rawIP
                            if name == "en0" || name == "en1" {
                                preferredByIface.append((name, cleanIP))
                            } else {
                                fallbackByIface.append((name, cleanIP))
                            }
                        }
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }

        let candidates = !preferredByIface.isEmpty ? preferredByIface : fallbackByIface
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 {
            return candidates[0].ip
        }

        let targetIface = candidates[0].iface
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        proc.arguments = [targetIface]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        if (try? proc.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if let text = String(data: data, encoding: .utf8) {
                let candidateSet = Set(candidates.filter { $0.iface == targetIface }.map { $0.ip.lowercased() })
                for line in text.components(separatedBy: .newlines) {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    guard trimmed.hasPrefix("inet6 ") else { continue }
                    let lower = trimmed.lowercased()
                    if lower.contains("temporary") || lower.contains("deprecated") || lower.contains("tentative") || lower.contains("duplicated") {
                        continue
                    }
                    let tokens = trimmed.split(separator: " ", omittingEmptySubsequences: true)
                    guard tokens.count >= 2 else { continue }
                    let addr = String(tokens[1]).split(separator: "%", maxSplits: 1).first.map(String.init) ?? String(tokens[1])
                    if candidateSet.contains(addr.lowercased()) {
                        return addr
                    }
                }
            }
        }
        return candidates[0].ip
    }

    /// 生成 8 位随机易读配对码（剔除易混淆字符 0/O/1/I）
    public static func generateCompanionToken(length: Int = 8) -> String {
        let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
        var bytes = [UInt8](repeating: 0, count: max(6, length))
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }

    public static func generateLanTestCode(length: Int = 8) -> String {
        generateCompanionToken(length: length)
    }
}

// MARK: - 托管 Sunshine 孤儿进程兜底清理器（仅精准清理 ScreenClip 隔离配置启动的 Sunshine，绝不误杀其他进程）

public enum HostSunshineOrphanCleaner {
    public static let customPathEnvironmentKey = "SCREENCLIP_SUNSHINE_PATH"
    public static let applicationsCustomSunshinePath = "/Applications/ScreenClipSunshine.app/Contents/MacOS/Sunshine"
    public static let managedSunshinePath = "/Applications/Sunshine.app/Contents/MacOS/Sunshine"
    public static let managedConfigMarker = "ScreenClip/sunshine/sunshine.conf"

    /// 按优先级返回自定义无光标版 Sunshine 候选路径（零用户名硬编码）
    public static func customCandidatePaths(
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var candidates: [String] = []
        if let envRaw = environment[customPathEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envRaw.isEmpty {
            candidates.append(envRaw)
        }
        candidates.append(applicationsCustomSunshinePath)
        candidates.append(
            homeDirectoryURL
                .appendingPathComponent("Library/Application Support/ScreenClip/ScreenClipSunshine.app/Contents/MacOS/Sunshine", isDirectory: false)
                .path
        )
        candidates.append(
            homeDirectoryURL
                .appendingPathComponent("project/tools/screenclip-sunshine/dist/ScreenClipSunshine.app/Contents/MacOS/Sunshine", isDirectory: false)
                .path
        )
        return candidates
    }

    public static func resolvePreferredSunshinePath(
        candidatePaths: [String]? = nil,
        fallbackPath: String = managedSunshinePath,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let fm = FileManager.default
        let list = candidatePaths ?? customCandidatePaths(homeDirectoryURL: homeDirectoryURL, environment: environment)
        for path in list {
            if fm.isExecutableFile(atPath: path) {
                return path
            }
        }
        return fallbackPath
    }

    public static var isCustomSunshineInstalled: Bool {
        let resolved = resolvePreferredSunshinePath()
        return resolved.contains("ScreenClipSunshine.app") && FileManager.default.isExecutableFile(atPath: resolved)
    }

    public static var isSunshineInstalled: Bool {
        let resolved = resolvePreferredSunshinePath()
        return FileManager.default.isExecutableFile(atPath: resolved)
    }

    /// 若 Helper 被 kill -9 意外强杀导致托管 Sunshine 残留，精准向其发 SIGTERM -> SIGKILL 清理（确保待命态 0 紫点）
    public static func terminateManagedSunshineIfOrphaned(knownPID: Int32? = nil) {
        var pidsToStop: Set<pid_t> = []
        if let knownPID, knownPID > 0 {
            pidsToStop.insert(pid_t(knownPID))
        }

        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-ax", "-o", "pid=,args="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        ps.standardError = FileHandle.nullDevice
        if (try? ps.run()) != nil {
            // 必须先读尽 stdout 管道再 waitUntilExit，避免 ps 输出超过 64KB 管道缓冲造成父子进程互锁
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
            if let text = String(data: data, encoding: .utf8) {
                for line in text.components(separatedBy: .newlines) {
                    guard line.contains(managedConfigMarker) && line.contains("Sunshine") else { continue }
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if let first = trimmed.split(separator: " ", maxSplits: 1).first,
                       let pid = Int32(first), pid > 0 {
                        pidsToStop.insert(pid_t(pid))
                    }
                }
            }
        }

        guard !pidsToStop.isEmpty else { return }
        for pid in pidsToStop {
            _ = Darwin.kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline {
            let anyAlive = pidsToStop.contains { Darwin.kill($0, 0) == 0 }
            if !anyAlive { return }
            usleep(20_000)
        }
        for pid in pidsToStop where Darwin.kill(pid, 0) == 0 {
            _ = Darwin.kill(pid, SIGKILL)
        }
    }
}
