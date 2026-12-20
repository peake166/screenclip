import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import IOKit
import OSLog

// MARK: - 跨模块解耦通知（远控护屏或外部动作改变亮度时刷新菜单栏滑块缓存）

extension Notification.Name {
    static let screenClipExternalDisplayBrightnessDidChange = Notification.Name("ScreenClipExternalDisplayBrightnessDidChange")
}

// MARK: - 1. 安全 VCP 硬白名单（严守 GREEN_LOCK-1：绝不触碰对比度 0x12 与 RGB 增益 0x16/0x18/0x1A）

enum SafeDisplayVCP: UInt8, CaseIterable, Equatable, Sendable {
    case brightness = 0x10
    case audioVolume = 0x62
    case audioMute = 0x8D

    static let allowedRawValues: Set<UInt8> = [0x10, 0x62, 0x8D]

    static func isAllowed(_ rawVCP: UInt8) -> Bool {
        allowedRawValues.contains(rawVCP)
    }
}

/// 可注入的底层 DDC/CI I2C 传输层（生产默认走真实 Apple Silicon IOAVService，测试可注入 Mock 实现零硬件副作用）
struct ExternalDDCTransport: @unchecked Sendable {
    let resolveService: () -> AnyObject?
    let readVCP: (_ service: AnyObject, _ vcp: UInt8) -> (current: Int, max: Int)?
    let writeVCP: (_ service: AnyObject, _ vcp: UInt8, _ value: UInt16) -> Bool

    init(
        resolveService: @escaping () -> AnyObject?,
        readVCP: @escaping (_ service: AnyObject, _ vcp: UInt8) -> (current: Int, max: Int)?,
        writeVCP: @escaping (_ service: AnyObject, _ vcp: UInt8, _ value: UInt16) -> Bool
    ) {
        self.resolveService = resolveService
        self.readVCP = readVCP
        self.writeVCP = writeVCP
    }
}

struct ExternalDisplayDDCSnapshot: Equatable, Sendable {
    let supported: Bool
    let brightness: Int
    let volumeSupported: Bool
    let volume: Int
    let muteSupported: Bool
    let muted: Bool

    static let unsupported = ExternalDisplayDDCSnapshot(
        supported: false,
        brightness: 50,
        volumeSupported: false,
        volume: 50,
        muteSupported: false,
        muted: false
    )
}

/// Apple Silicon 外接屏 DDC/CI 服务（硬锁定安全 VCP 白名单：仅 0x10 亮度、0x62 音量、0x8D 静音）
final class ExternalDDCService: @unchecked Sendable {
    private typealias IOAVServiceRef = CFTypeRef
    private typealias IOAVServiceCreateWithServiceFunc = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<IOAVServiceRef>?
    private typealias IOAVServiceWriteI2CFunc = @convention(c) (IOAVServiceRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias IOAVServiceReadI2CFunc = @convention(c) (IOAVServiceRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private let fnCreateWith: IOAVServiceCreateWithServiceFunc?
    private let fnWrite: IOAVServiceWriteI2CFunc?
    private let fnRead: IOAVServiceReadI2CFunc?
    private let customTransport: ExternalDDCTransport?

    private var cachedService: AnyObject?
    private let lock = NSLock()

    init(transport: ExternalDDCTransport? = nil) {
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

    func invalidateCachedService() {
        lock.lock()
        cachedService = nil
        lock.unlock()
    }

    /// 底层只读入口：同样强制白名单过滤，杜绝读写任何无关 VCP
    func readRawVCP(_ rawVCP: UInt8) -> (current: Int, max: Int)? {
        guard SafeDisplayVCP.isAllowed(rawVCP) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let av = resolveExternalAVServiceLocked(),
           let reading = readVCPLocked(av, vcp: rawVCP) {
            return reading
        }
        cachedService = nil
        guard let fresh = resolveExternalAVServiceLocked() else { return nil }
        return readVCPLocked(fresh, vcp: rawVCP)
    }

    /// 底层写入入口：强制 VCP 白名单硬拦截（仅允许 0x10 / 0x62 / 0x8D，其余如 0x12/0x16/0x18/0x1A 直接拒绝返回 false）
    @discardableResult
    func writeRawVCP(_ rawVCP: UInt8, value: Int) -> Bool {
        guard SafeDisplayVCP.isAllowed(rawVCP) else { return false }
        let encodedValue: UInt16
        switch rawVCP {
        case SafeDisplayVCP.brightness.rawValue, SafeDisplayVCP.audioVolume.rawValue:
            encodedValue = UInt16(max(0, min(100, value)))
        case SafeDisplayVCP.audioMute.rawValue:
            // DDC/CI 0x8D 规范：1 = 静音，2 = 取消静音
            guard value == 1 || value == 2 else { return false }
            encodedValue = UInt16(value)
        default:
            return false
        }

        lock.lock()
        defer { lock.unlock() }
        if let av = resolveExternalAVServiceLocked(),
           writeVCPLocked(av, vcp: rawVCP, value: encodedValue) {
            return true
        }
        cachedService = nil
        guard let fresh = resolveExternalAVServiceLocked() else { return false }
        return writeVCPLocked(fresh, vcp: rawVCP, value: encodedValue)
    }

    func readBrightness() -> Int? {
        guard let reading = readRawVCP(SafeDisplayVCP.brightness.rawValue) else { return nil }
        return Self.normalizedPercent(current: reading.current, max: reading.max)
    }

    @discardableResult
    func setBrightness(_ percent: Int) -> Bool {
        writeRawVCP(SafeDisplayVCP.brightness.rawValue, value: max(0, min(100, percent)))
    }

    func readVolume() -> Int? {
        guard let reading = readRawVCP(SafeDisplayVCP.audioVolume.rawValue) else { return nil }
        return Self.normalizedPercent(current: reading.current, max: reading.max)
    }

    @discardableResult
    func setVolume(_ percent: Int) -> Bool {
        writeRawVCP(SafeDisplayVCP.audioVolume.rawValue, value: max(0, min(100, percent)))
    }

    /// 读取 0x8D 静音状态（1 = 静音，2 = 取消静音）；不支持时返回 nil
    func readMuted() -> Bool? {
        guard let reading = readRawVCP(SafeDisplayVCP.audioMute.rawValue) else { return nil }
        if reading.current == 1 { return true }
        if reading.current == 2 { return false }
        return nil
    }

    /// 写入 0x8D 静音状态（1 = 静音，2 = 取消静音）并兼容读回核对
    @discardableResult
    func setMuted(_ muted: Bool) -> Bool {
        let target = muted ? 1 : 2
        guard writeRawVCP(SafeDisplayVCP.audioMute.rawValue, value: target) else { return false }
        if let readback = readRawVCP(SafeDisplayVCP.audioMute.rawValue),
           readback.current == 1 || readback.current == 2 {
            return (readback.current == target)
        }
        return true
    }

    /// 只读探测当前外接屏的亮度、音量与静音支持能力与真实数值
    func probeSnapshot() -> ExternalDisplayDDCSnapshot {
        guard let b = readBrightness() else {
            return .unsupported
        }
        let vol = readVolume()
        let muteState = readMuted()
        return ExternalDisplayDDCSnapshot(
            supported: true,
            brightness: b,
            volumeSupported: vol != nil,
            volume: vol ?? 50,
            muteSupported: muteState != nil,
            muted: muteState ?? false
        )
    }

    private static func normalizedPercent(current: Int, max maxVal: Int) -> Int {
        guard maxVal > 0 && maxVal != 100 else {
            return Swift.max(0, Swift.min(100, current))
        }
        let scaled = Int((Double(current) * 100.0 / Double(maxVal)).rounded())
        return Swift.max(0, Swift.min(100, scaled))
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
            if readVCPLocked(av, vcp: SafeDisplayVCP.brightness.rawValue) != nil {
                cachedService = av
                return av
            }
        }
        return nil
    }

    private func readVCPLocked(_ av: AnyObject, vcp: UInt8) -> (current: Int, max: Int)? {
        guard SafeDisplayVCP.isAllowed(vcp) else { return nil }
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
        // 二次兜底白名单硬防御
        guard SafeDisplayVCP.isAllowed(vcp) else { return false }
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

// MARK: - 2. CoreAudio 智能音频路由（仅 DisplayPort/HDMI 无原生音量外接屏走 DDC，蓝牙/内置/USB 原生放行）

enum AudioVolumeRoutingMode: Equatable, Sendable {
    case nativeMacOS
    case externalDisplayDDC
}

struct AudioOutputDeviceDescriptor: Equatable, Sendable {
    let name: String
    let transportType: UInt32
    let hasNativeVolumeControl: Bool
    let hasNativeMuteControl: Bool

    init(
        name: String,
        transportType: UInt32,
        hasNativeVolumeControl: Bool,
        hasNativeMuteControl: Bool = false
    ) {
        self.name = name
        self.transportType = transportType
        self.hasNativeVolumeControl = hasNativeVolumeControl
        self.hasNativeMuteControl = hasNativeMuteControl
    }
}

enum CoreAudioOutputRouter {
    /// 纯函数路由决策：
    /// - 只要支持 macOS 原生软件音量，或非 DisplayPort/HDMI 传输类型（AirPods/蓝牙/内置/USB/AirPlay），一律放行原生 macOS；
    /// - 仅当默认输出是 DisplayPort 或 HDMI 外接显示器且不支持原生软件音量时，交由 DDC 0x62/0x8D 接管。
    static func classify(_ descriptor: AudioOutputDeviceDescriptor?) -> AudioVolumeRoutingMode {
        guard let descriptor else { return .nativeMacOS }
        if descriptor.hasNativeVolumeControl {
            return .nativeMacOS
        }
        switch descriptor.transportType {
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI:
            return .externalDisplayDDC
        default:
            return .nativeMacOS
        }
    }

    /// 实时查询 macOS 当前默认音频输出设备特征
    static func currentDefaultOutputDescriptor() -> AudioOutputDeviceDescriptor? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }

        // 读取传输类型（DisplayPort / HDMI / Bluetooth / BuiltIn / USB 等）
        var transportType: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &transportSize, &transportType)

        // 读取设备名
        var cfName: CFString?
        var nameSize = UInt32(MemoryLayout<CFString?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let nameStatus = withUnsafeMutablePointer(to: &cfName) { ptr in
            AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, ptr)
        }
        let deviceName = (nameStatus == noErr ? (cfName as String?) : nil) ?? ""

        let hasNativeVolume = supportsSettableAudioProperty(
            deviceID: deviceID,
            selector: kAudioDevicePropertyVolumeScalar
        )
        let hasNativeMute = supportsSettableAudioProperty(
            deviceID: deviceID,
            selector: kAudioDevicePropertyMute
        )

        return AudioOutputDeviceDescriptor(
            name: deviceName,
            transportType: transportType,
            hasNativeVolumeControl: hasNativeVolume,
            hasNativeMuteControl: hasNativeMute
        )
    }

    static func currentRoutingMode() -> AudioVolumeRoutingMode {
        classify(currentDefaultOutputDescriptor())
    }

    private static func supportsSettableAudioProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> Bool {
        for element: UInt32 in [kAudioObjectPropertyElementMain, 1, 2] {
            var addr = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            if AudioObjectHasProperty(deviceID, &addr) {
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr, settable.boolValue {
                    return true
                }
            }
        }
        return false
    }
}

// MARK: - 3. MonitorControl 共存检测（运行中自动让键，退出后 <1s 自动无感接管）

enum MonitorControlDetector {
    private static let knownBundleIDs: Set<String> = [
        "me.guillaumeb.monitorcontrol",
        "app.monitorcontrol.monitorcontrol"
    ]

    static func isMonitorControlApplication(bundleIdentifier: String?, localizedName: String?) -> Bool {
        if let bid = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           knownBundleIDs.contains(bid) {
            return true
        }
        if let name = localizedName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           name == "monitorcontrol" {
            return true
        }
        return false
    }

    static func isCurrentlyRunning(in apps: [NSRunningApplication] = NSWorkspace.shared.runningApplications) -> Bool {
        apps.contains { isMonitorControlApplication(bundleIdentifier: $0.bundleIdentifier, localizedName: $0.localizedName) }
    }
}

// MARK: - 4. 独立串行 DDC 合并防抖队列（40ms 合并快速拖动/连按，绝不阻塞主线程、绝不漏发最后目标值）

final class DisplayDDCWriteCoalescer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.local.screenclip.displaycontrol.ddc", qos: .userInitiated)
    private let lock = NSLock()
    private let debounceSeconds: TimeInterval
    private let onFlushBrightness: (Int) -> Void
    private let onFlushVolume: (Int) -> Void
    private let onFlushMute: (Bool) -> Void

    private var pendingBrightness: Int?
    private var pendingVolume: Int?
    private var pendingMute: Bool?
    private var scheduledWork: DispatchWorkItem?

    init(
        debounceSeconds: TimeInterval = 0.04,
        onFlushBrightness: @escaping (Int) -> Void,
        onFlushVolume: @escaping (Int) -> Void,
        onFlushMute: @escaping (Bool) -> Void
    ) {
        self.debounceSeconds = max(0.0, debounceSeconds)
        self.onFlushBrightness = onFlushBrightness
        self.onFlushVolume = onFlushVolume
        self.onFlushMute = onFlushMute
    }

    func enqueueBrightness(_ value: Int) {
        lock.lock()
        pendingBrightness = max(0, min(100, value))
        rescheduleLocked()
        lock.unlock()
    }

    func enqueueVolume(_ value: Int) {
        lock.lock()
        pendingVolume = max(0, min(100, value))
        rescheduleLocked()
        lock.unlock()
    }

    func enqueueMute(_ muted: Bool) {
        lock.lock()
        pendingMute = muted
        rescheduleLocked()
        lock.unlock()
    }

    func cancelAll() {
        lock.lock()
        scheduledWork?.cancel()
        scheduledWork = nil
        pendingBrightness = nil
        pendingVolume = nil
        pendingMute = nil
        lock.unlock()
    }

    /// 供测试或退出前同步冲刷待写目标值
    func flushSynchronously() {
        lock.lock()
        scheduledWork?.cancel()
        scheduledWork = nil
        lock.unlock()
        queue.sync {
            self.drainPending()
        }
    }

    private func rescheduleLocked() {
        scheduledWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.drainPending()
        }
        scheduledWork = work
        if debounceSeconds <= 0 {
            queue.async(execute: work)
        } else {
            queue.asyncAfter(deadline: .now() + debounceSeconds, execute: work)
        }
    }

    private func drainPending() {
        lock.lock()
        let b = pendingBrightness
        let m = pendingMute
        let v = pendingVolume
        pendingBrightness = nil
        pendingMute = nil
        pendingVolume = nil
        scheduledWork = nil
        lock.unlock()

        // 若同时存在取消静音与音量调整，先发静音指令再发音量值，确保取消静音后音量立即生效
        if let m {
            onFlushMute(m)
        }
        if let v {
            onFlushVolume(v)
        }
        if let b {
            onFlushBrightness(b)
        }
    }
}

// MARK: - 5. 媒体键事件解析与核心状态管理器（DisplayControlManager）

enum MediaKeyHUDFeedback: Equatable, Sendable {
    case brightness(Int)
    case volume(Int, muted: Bool)
}

enum MediaKeyDecision: Equatable, Sendable {
    case passThrough
    case consumeOnly
    case consumed(MediaKeyHUDFeedback)
}

struct DisplayControlSnapshot: Equatable, Sendable {
    let hasExternalDisplay: Bool
    let displayName: String
    let brightnessSupported: Bool
    let brightness: Int
    let volumeSupported: Bool
    let volume: Int
    let muteSupported: Bool
    let muted: Bool
    let audioRoutingMode: AudioVolumeRoutingMode
    let mediaKeysEnabled: Bool
    let monitorControlRunning: Bool
    let accessibilityGranted: Bool

    var shouldShowMenuControls: Bool {
        hasExternalDisplay && brightnessSupported
    }

    var isActivelyInterceptingKeys: Bool {
        shouldShowMenuControls && mediaKeysEnabled && !monitorControlRunning && accessibilityGranted
    }
}

@MainActor
final class DisplayControlManager {
    static let mediaKeysPreferenceKey = "ScreenClipDisplayControlMediaKeysEnabled"
    static let regularStep = 6
    static let fineStep = 1

    // 标准 macOS NX_KEYTYPE_* 媒体键编码（IOKit/hidsystem/ev_keymap.h）
    static let nxKeySoundUp: Int32 = 0
    static let nxKeySoundDown: Int32 = 1
    static let nxKeyBrightnessUp: Int32 = 2
    static let nxKeyBrightnessDown: Int32 = 3
    static let nxKeyMute: Int32 = 7

    private let logger = Logger(subsystem: "com.local.screenclip", category: "DisplayControl")
    private let ddcService: ExternalDDCService
    private let userDefaults: UserDefaults
    private let audioRoutingProvider: () -> AudioVolumeRoutingMode
    private let externalDisplayNameProvider: @MainActor () -> String?
    private let accessibilityProvider: () -> Bool
    private let installSystemHooks: Bool
    private let ddcProbeQueue = DispatchQueue(label: "com.local.screenclip.displaycontrol.probe", qos: .userInitiated)
    private lazy var coalescer: DisplayDDCWriteCoalescer = DisplayDDCWriteCoalescer(
        debounceSeconds: writeDebounceSeconds,
        onFlushBrightness: { [ddcService] value in
            _ = ddcService.setBrightness(value)
        },
        onFlushVolume: { [ddcService] value in
            _ = ddcService.setVolume(value)
        },
        onFlushMute: { [ddcService] muted in
            _ = ddcService.setMuted(muted)
        }
    )
    private let writeDebounceSeconds: TimeInterval

    private var hasExternalDisplay = false
    private var displayName = "外接显示器"
    private var brightnessSupported = false
    private var brightness = 50
    private var volumeSupported = false
    private var volume = 50
    private var muteSupported = false
    private var muted = false
    private var audioRoutingMode: AudioVolumeRoutingMode = .nativeMacOS
    private var mediaKeysEnabled: Bool
    private var monitorControlRunning = false
    private var accessibilityGranted = false

    private var eventTap: CFMachPort?
    private var eventTapRunLoopSource: CFRunLoopSource?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var notificationObservers: [NSObjectProtocol] = []
    private var displayReconfigRegistered = false
    private var reconfigRefreshWork: DispatchWorkItem?
    private var audioListenerInstalled = false

    var onSnapshotChanged: ((DisplayControlSnapshot) -> Void)?
    var onShowHUD: ((MediaKeyHUDFeedback, String) -> Void)?

    init(
        ddcService: ExternalDDCService = ExternalDDCService(),
        userDefaults: UserDefaults = .standard,
        writeDebounceSeconds: TimeInterval = 0.04,
        installSystemHooks: Bool = true,
        audioRoutingProvider: @escaping () -> AudioVolumeRoutingMode = { CoreAudioOutputRouter.currentRoutingMode() },
        externalDisplayNameProvider: (@MainActor () -> String?)? = nil,
        accessibilityProvider: @escaping () -> Bool = { AXIsProcessTrusted() }
    ) {
        self.ddcService = ddcService
        self.userDefaults = userDefaults
        self.writeDebounceSeconds = writeDebounceSeconds
        self.installSystemHooks = installSystemHooks
        self.audioRoutingProvider = audioRoutingProvider
        self.externalDisplayNameProvider = externalDisplayNameProvider ?? { DisplayControlManager.detectExternalDisplayName() }
        self.accessibilityProvider = accessibilityProvider

        if userDefaults.object(forKey: Self.mediaKeysPreferenceKey) == nil {
            self.mediaKeysEnabled = true
        } else {
            self.mediaKeysEnabled = userDefaults.bool(forKey: Self.mediaKeysPreferenceKey)
        }
    }

    deinit {
        // 清理非 MainActor 依赖的底层资源交由 stop()，此处仅防御性确保不崩溃
    }

    var snapshot: DisplayControlSnapshot {
        DisplayControlSnapshot(
            hasExternalDisplay: hasExternalDisplay,
            displayName: displayName,
            brightnessSupported: brightnessSupported,
            brightness: brightness,
            volumeSupported: volumeSupported,
            volume: volume,
            muteSupported: muteSupported,
            muted: muted,
            audioRoutingMode: audioRoutingMode,
            mediaKeysEnabled: mediaKeysEnabled,
            monitorControlRunning: monitorControlRunning,
            accessibilityGranted: accessibilityGranted
        )
    }

    // MARK: - 生命周期启动与停止

    func start() {
        accessibilityGranted = accessibilityProvider()
        audioRoutingMode = audioRoutingProvider()
        if installSystemHooks {
            monitorControlRunning = MonitorControlDetector.isCurrentlyRunning()
            installWorkspaceObservers()
            installDisplayReconfigCallback()
            installAudioRouteListener()
            syncEventTapState()
        }
        refreshFromHardwareAsync(invalidateCache: false)
    }

    func stop() {
        reconfigRefreshWork?.cancel()
        reconfigRefreshWork = nil
        coalescer.cancelAll()
        teardownEventTap()
        removeDisplayReconfigCallback()
        removeAudioRouteListener()
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        for obs in notificationObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        notificationObservers.removeAll()
    }

    // MARK: - 状态刷新与硬件回读

    func refreshFromHardwareAsync(invalidateCache: Bool = false, completion: (() -> Void)? = nil) {
        accessibilityGranted = accessibilityProvider()
        audioRoutingMode = audioRoutingProvider()
        if installSystemHooks {
            monitorControlRunning = MonitorControlDetector.isCurrentlyRunning()
        }
        let detectedName = externalDisplayNameProvider()
        let service = ddcService

        ddcProbeQueue.async { [weak self] in
            if invalidateCache {
                service.invalidateCachedService()
            }
            let ddcSnap = service.probeSnapshot()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyProbedSnapshot(ddcSnap, externalDisplayName: detectedName)
                completion?()
            }
        }
    }

    /// 同步注入/应用探测结果（主线程调用，也供单测直接驱动状态）
    func applyProbedSnapshot(_ ddcSnap: ExternalDisplayDDCSnapshot, externalDisplayName: String?) {
        let nameTrimmed = externalDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.hasExternalDisplay = ddcSnap.supported || !nameTrimmed.isEmpty
        if !nameTrimmed.isEmpty {
            self.displayName = nameTrimmed
        } else if ddcSnap.supported {
            self.displayName = "外接显示器"
        }
        self.brightnessSupported = ddcSnap.supported
        if ddcSnap.supported {
            self.brightness = ddcSnap.brightness
            self.volumeSupported = ddcSnap.volumeSupported
            self.volume = ddcSnap.volume
            self.muteSupported = ddcSnap.muteSupported
            self.muted = ddcSnap.muted
        } else {
            self.volumeSupported = false
            self.muteSupported = false
            self.muted = false
        }
        self.accessibilityGranted = accessibilityProvider()
        self.audioRoutingMode = audioRoutingProvider()
        if installSystemHooks {
            syncEventTapState()
        }
        emitSnapshot()
    }

    // MARK: - 用户交互接口（滑块 / 静音 / 接管开关 / 共存状态更新）

    func setBrightnessFromUI(_ value: Int) {
        let clamped = max(0, min(100, value))
        brightness = clamped
        coalescer.enqueueBrightness(clamped)
        emitSnapshot()
    }

    func setVolumeFromUI(_ value: Int) {
        let clamped = max(0, min(100, value))
        let wasMuted = muted
        volume = clamped
        if wasMuted && clamped > 0 {
            muted = false
            coalescer.enqueueMute(false)
        }
        coalescer.enqueueVolume(clamped)
        emitSnapshot()
    }

    func toggleMuteFromUI() {
        let nextMuted = !muted
        muted = nextMuted
        if muteSupported {
            coalescer.enqueueMute(nextMuted)
        } else {
            // 兼容极少数不支持 0x8D 的显示器：降级写 0 / 恢复原音量
            coalescer.enqueueVolume(nextMuted ? 0 : volume)
        }
        emitSnapshot()
    }

    func setMediaKeysEnabled(_ enabled: Bool) {
        mediaKeysEnabled = enabled
        userDefaults.set(enabled, forKey: Self.mediaKeysPreferenceKey)
        accessibilityGranted = accessibilityProvider()
        if installSystemHooks {
            syncEventTapState()
        }
        emitSnapshot()
    }

    /// 供 MonitorControl 启停监听与单测调用：当 MonitorControl 运行时自动暂让键盘，退出后立即无感恢复接管
    func setMonitorControlRunning(_ running: Bool) {
        guard monitorControlRunning != running else { return }
        monitorControlRunning = running
        logger.info("MonitorControl coexistence state changed: running=\(running, privacy: .public)")
        if installSystemHooks {
            syncEventTapState()
        }
        emitSnapshot()
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 供单测同步冲刷防抖队列
    func flushPendingWritesForTesting() {
        coalescer.flushSynchronously()
    }

    // MARK: - 键盘媒体键纯决策与执行核心

    func handleMediaKeyEvent(keyCode: Int32, isKeyDown: Bool, isFineStep: Bool) -> MediaKeyDecision {
        guard mediaKeysEnabled, !monitorControlRunning, hasExternalDisplay, brightnessSupported else {
            return .passThrough
        }

        let step = isFineStep ? Self.fineStep : Self.regularStep

        switch keyCode {
        case Self.nxKeyBrightnessUp, Self.nxKeyBrightnessDown:
            guard isKeyDown else { return .consumeOnly }
            let delta = (keyCode == Self.nxKeyBrightnessUp) ? step : -step
            let next = max(0, min(100, brightness + delta))
            brightness = next
            coalescer.enqueueBrightness(next)
            let feedback = MediaKeyHUDFeedback.brightness(next)
            emitSnapshot()
            onShowHUD?(feedback, displayName)
            return .consumed(feedback)

        case Self.nxKeySoundUp, Self.nxKeySoundDown, Self.nxKeyMute:
            // 实时核对默认音频输出：AirPods / 蓝牙 / 内置扬声器 / USB 声卡 100% 放行原生 macOS！
            audioRoutingMode = audioRoutingProvider()
            guard audioRoutingMode == .externalDisplayDDC, volumeSupported else {
                return .passThrough
            }
            guard isKeyDown else { return .consumeOnly }

            switch keyCode {
            case Self.nxKeyMute:
                let nextMuted = !muted
                muted = nextMuted
                if muteSupported {
                    coalescer.enqueueMute(nextMuted)
                } else {
                    coalescer.enqueueVolume(nextMuted ? 0 : volume)
                }
                let feedback = MediaKeyHUDFeedback.volume(volume, muted: nextMuted)
                emitSnapshot()
                onShowHUD?(feedback, displayName)
                return .consumed(feedback)

            case Self.nxKeySoundUp:
                // 静音态按音量+：自动取消静音并升 1 格
                if muted {
                    muted = false
                    if muteSupported {
                        coalescer.enqueueMute(false)
                    }
                }
                let next = max(0, min(100, volume + step))
                volume = next
                coalescer.enqueueVolume(next)
                let feedback = MediaKeyHUDFeedback.volume(next, muted: false)
                emitSnapshot()
                onShowHUD?(feedback, displayName)
                return .consumed(feedback)

            case Self.nxKeySoundDown:
                let next = max(0, min(100, volume - step))
                volume = next
                if !muted {
                    coalescer.enqueueVolume(next)
                } else {
                    // 静音态按音量-保持静音，仅同步音量目标值
                    coalescer.enqueueVolume(next)
                }
                let feedback = MediaKeyHUDFeedback.volume(next, muted: muted)
                emitSnapshot()
                onShowHUD?(feedback, displayName)
                return .consumed(feedback)

            default:
                return .passThrough
            }

        default:
            return .passThrough
        }
    }

    // MARK: - CGEventTap 媒体键监听

    private func syncEventTapState() {
        let shouldIntercept = mediaKeysEnabled && !monitorControlRunning && accessibilityProvider() && hasExternalDisplay && brightnessSupported
        if shouldIntercept {
            ensureEventTapInstalled()
        } else {
            teardownEventTap()
        }
    }

    private func ensureEventTapInstalled() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            return
        }
        // NX_SYSDEFINED = 14
        let mask = CGEventMask(1 << 14)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: displayControlMediaKeyCallback,
            userInfo: refcon
        ) else {
            logger.notice("CGEventTap creation skipped (likely waiting for Accessibility permission)")
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        eventTapRunLoopSource = source
        logger.notice("DisplayControl media key CGEventTap active")
    }

    private func teardownEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = eventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        eventTapRunLoopSource = nil
    }

    fileprivate func processSystemDefinedCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard let nsEvent = NSEvent(cgEvent: event),
              nsEvent.type == .systemDefined,
              nsEvent.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }

        let data1 = nsEvent.data1
        let keyCode = Int32((data1 & 0xFFFF_0000) >> 16)
        let keyFlags = data1 & 0x0000_FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        let isKeyDown = (keyState == 0x0A)
        let isKeyUp = (keyState == 0x0B)
        guard isKeyDown || isKeyUp else {
            return Unmanaged.passUnretained(event)
        }

        let isFineStep = nsEvent.modifierFlags.contains([.option, .shift])
        let decision = handleMediaKeyEvent(keyCode: keyCode, isKeyDown: isKeyDown, isFineStep: isFineStep)
        switch decision {
        case .passThrough:
            return Unmanaged.passUnretained(event)
        case .consumeOnly, .consumed:
            return nil
        }
    }

    // MARK: - 外部事件监听（MonitorControl 启停 / 显示器热插拔唤醒 / 默认音频输出切换 / 远控联动）

    private func installWorkspaceObservers() {
        let wsNC = NSWorkspace.shared.notificationCenter
        let launchObs = wsNC.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if MonitorControlDetector.isMonitorControlApplication(bundleIdentifier: app?.bundleIdentifier, localizedName: app?.localizedName) {
                Task { @MainActor [weak self] in
                    self?.setMonitorControlRunning(true)
                }
            }
        }
        let termObs = wsNC.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if MonitorControlDetector.isMonitorControlApplication(bundleIdentifier: app?.bundleIdentifier, localizedName: app?.localizedName) {
                Task { @MainActor [weak self] in
                    // 复核是否还有其他 MonitorControl 实例，若无则立即无感接管键盘按键
                    self?.setMonitorControlRunning(MonitorControlDetector.isCurrentlyRunning())
                }
            }
        }
        let wakeObs = wsNC.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleDisplayHardwareRefresh()
            }
        }
        workspaceObservers = [launchObs, termObs, wakeObs]

        let remoteObs = NotificationCenter.default.addObserver(
            forName: .screenClipExternalDisplayBrightnessDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let syncedBrightness = note.userInfo?["brightness"] as? Int
            Task { @MainActor [weak self] in
                self?.handleExternalBrightnessSyncNotification(brightness: syncedBrightness)
            }
        }
        let screenObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // 延迟 2.2s 再只读刷新，避开远控切分辨率后的 DisplayPort 重握手与 Helper DDC 压暗窗口，绝不与 Helper 争抢 I2C 总线
                self?.scheduleDisplayHardwareRefresh(delaySeconds: 2.2)
            }
        }
        notificationObservers = [remoteObs, screenObs]
    }

    private func installDisplayReconfigCallback() {
        guard !displayReconfigRegistered else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        if CGDisplayRegisterReconfigurationCallback(displayControlReconfigCallback, refcon) == .success {
            displayReconfigRegistered = true
        }
    }

    private func removeDisplayReconfigCallback() {
        guard displayReconfigRegistered else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRemoveReconfigurationCallback(displayControlReconfigCallback, refcon)
        displayReconfigRegistered = false
    }

    /// 收到远控 Helper 亮度变化通知时：仅更新内存缓存与菜单栏滑块 UI 并失效旧 I2C 句柄，绝不回写 DDC 也不立即抢占 I2C 总线
    func handleExternalBrightnessSyncNotification(brightness syncedBrightness: Int?) {
        ddcService.invalidateCachedService()
        reconfigRefreshWork?.cancel()
        reconfigRefreshWork = nil
        if let syncedBrightness {
            self.brightness = max(0, min(100, syncedBrightness))
            emitSnapshot()
        }
    }

    fileprivate func scheduleDisplayHardwareRefresh(delaySeconds: TimeInterval = 2.2) {
        ddcService.invalidateCachedService()
        reconfigRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshFromHardwareAsync(invalidateCache: true)
            }
        }
        reconfigRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds, execute: work)
    }

    private func installAudioRouteListener() {
        guard !audioListenerInstalled else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let status = AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            displayControlAudioRouteChangedCallback,
            refcon
        )
        if status == noErr {
            audioListenerInstalled = true
        }
    }

    private func removeAudioRouteListener() {
        guard audioListenerInstalled else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        AudioObjectRemovePropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            displayControlAudioRouteChangedCallback,
            refcon
        )
        audioListenerInstalled = false
    }

    fileprivate func handleAudioOutputDeviceChanged() {
        audioRoutingMode = audioRoutingProvider()
        emitSnapshot()
    }

    private func emitSnapshot() {
        onSnapshotChanged?(snapshot)
    }

    // MARK: - 外接显示器名称探测（NSScreen.localizedName，排除内建屏）

    static func detectExternalDisplayName() -> String? {
        for screen in NSScreen.screens {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let displayID = CGDirectDisplayID(num.uint32Value)
            if CGDisplayIsBuiltin(displayID) == 0 {
                let name = screen.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
                return name.isEmpty ? "外接显示器" : name
            }
        }
        return nil
    }

    static func externalTargetScreen() -> NSScreen? {
        for screen in NSScreen.screens {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            if CGDisplayIsBuiltin(CGDirectDisplayID(num.uint32Value)) == 0 {
                return screen
            }
        }
        return NSScreen.main ?? NSScreen.screens.first
    }
}

// MARK: - C 回调函数桥接（无捕获闭包）

private func displayControlMediaKeyCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else {
        return Unmanaged.passUnretained(event)
    }
    let manager = Unmanaged<DisplayControlManager>.fromOpaque(refcon).takeUnretainedValue()
    return MainActor.assumeIsolated {
        manager.processSystemDefinedCGEvent(type: type, event: event)
    }
}

private func displayControlReconfigCallback(
    display: CGDirectDisplayID,
    flags: CGDisplayChangeSummaryFlags,
    userInfo: UnsafeMutableRawPointer?
) {
    guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
    let manager = Unmanaged<DisplayControlManager>.fromOpaque(userInfo).takeUnretainedValue()
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            manager.scheduleDisplayHardwareRefresh()
        }
    }
}

private func displayControlAudioRouteChangedCallback(
    objectID: AudioObjectID,
    numberAddresses: UInt32,
    addresses: UnsafePointer<AudioObjectPropertyAddress>,
    clientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let clientData else { return noErr }
    let manager = Unmanaged<DisplayControlManager>.fromOpaque(clientData).takeUnretainedValue()
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            manager.handleAudioOutputDeviceChanged()
        }
    }
    return noErr
}
