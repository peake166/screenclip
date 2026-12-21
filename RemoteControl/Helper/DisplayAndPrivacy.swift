import Foundation
import AppKit
import CoreGraphics
import IOKit
import IOKit.pwr_mgt

// MARK: - 1. Arm64DDCController（Apple Silicon 外接屏纯硬件亮度 VCP 0x10 单通道安全控制）

/// 可注入 DDC/CI I2C 传输层（生产默认走真实 IOAVService，单测可注入模拟实现实现零硬件副作用验证）
public struct Arm64DDCTransport {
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

public final class Arm64DDCController {
    /// 唯一允许读写的 DDC/CI 通道：纯背光亮度（绝不写入 0x12 对比度或 0x16/0x18/0x1A RGB 校色增益）
    public static let brightnessVCP: UInt8 = 0x10
    private static let verifyWaitMicroseconds: UInt32 = 120_000
    private static let maxVerifyAttempts: Int = 3
    private static let rediscoveryWaitMicroseconds: UInt32 = 300_000
    private static let maxRediscoveryAttempts: Int = 6

    private typealias IOAVServiceRef = CFTypeRef
    private typealias IOAVServiceCreateWithServiceFunc = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<IOAVServiceRef>?
    private typealias IOAVServiceWriteI2CFunc = @convention(c) (IOAVServiceRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias IOAVServiceReadI2CFunc = @convention(c) (IOAVServiceRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private let fnCreateWith: IOAVServiceCreateWithServiceFunc?
    private let fnWrite: IOAVServiceWriteI2CFunc?
    private let fnRead: IOAVServiceReadI2CFunc?
    private let customTransport: Arm64DDCTransport?

    private var cachedService: AnyObject?
    private var savedOriginalBrightness: Int?
    private var didDimBrightness = false
    private var didModifyBrightness = false
    private let lock = NSLock()

    public init(transport: Arm64DDCTransport? = nil) {
        self.customTransport = transport
        if transport == nil, let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) {
            if let sym = dlsym(handle, "IOAVServiceCreateWithService") {
                fnCreateWith = unsafeBitCast(sym, to: IOAVServiceCreateWithServiceFunc.self)
            } else {
                fnCreateWith = nil
            }
            if let sym = dlsym(handle, "IOAVServiceWriteI2C") {
                fnWrite = unsafeBitCast(sym, to: IOAVServiceWriteI2CFunc.self)
            } else {
                fnWrite = nil
            }
            if let sym = dlsym(handle, "IOAVServiceReadI2C") {
                fnRead = unsafeBitCast(sym, to: IOAVServiceReadI2CFunc.self)
            } else {
                fnRead = nil
            }
        } else {
            fnCreateWith = nil
            fnWrite = nil
            fnRead = nil
        }
    }

    public var isDimmedState: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didDimBrightness
    }

    public var hasModifiedBrightness: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didModifyBrightness
    }

    public var savedBrightnessSnapshot: Int? {
        lock.lock()
        defer { lock.unlock() }
        return savedOriginalBrightness
    }

    /// 探测并缓存支持 VCP 0x10 的外接屏 IOAVService。
    /// 若当前仅接 HDMI 诱骗器或显示器不支持 DDC，静默返回 nil。
    private func resolveExternalAVServiceLocked(deadline: Date? = nil) -> AnyObject? {
        if let deadline, Date() >= deadline {
            return nil
        }
        if let cached = cachedService {
            return cached
        }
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

        var fallbackCandidates: [AnyObject] = []
        var externalCandidates: [AnyObject] = []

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

        // 先试明确标记为 External 的服务，确认能真实读出 VCP 0x10 才认可（自动过滤诱骗器）
        for av in externalCandidates + fallbackCandidates {
            if let deadline, Date() >= deadline {
                return nil
            }
            if readVCPLocked(av, vcp: Self.brightnessVCP, deadline: deadline) != nil {
                cachedService = av
                return av
            }
        }
        return nil
    }

    private func sleepLocked(_ us: UInt32, deadline: Date? = nil) {
        let effectiveUs: UInt32
        if let deadline {
            let remainingSec = deadline.timeIntervalSinceNow
            if remainingSec <= 0 {
                return
            }
            let remainingUs = UInt32(min(Double(us), remainingSec * 1_000_000.0))
            if remainingUs == 0 {
                return
            }
            effectiveUs = remainingUs
        } else {
            effectiveUs = us
        }

        if let customTransport {
            customTransport.sleepMicroseconds(effectiveUs)
        } else {
            usleep(effectiveUs)
        }
    }

    private func readVCPLocked(_ av: AnyObject, vcp: UInt8, deadline: Date? = nil) -> (current: Int, max: Int)? {
        if let deadline, Date() >= deadline {
            return nil
        }
        if let customTransport {
            return customTransport.readVCP(av, vcp)
        }
        guard let fnWrite, let fnRead else { return nil }
        var send: [UInt8] = [0x82, 0x01, vcp, 0x00]
        send[3] = 0x6E ^ 0x51 ^ send[0] ^ send[1] ^ send[2]

        for _ in 1...4 {
            if let deadline, Date() >= deadline {
                return nil
            }
            let w = fnWrite(av, 0x37, 0x51, &send, UInt32(send.count))
            sleepLocked(40_000, deadline: deadline)
            if let deadline, Date() >= deadline {
                return nil
            }
            var recv = [UInt8](repeating: 0, count: 12)
            let r = fnRead(av, 0x37, 0x00, &recv, UInt32(recv.count))
            if w == KERN_SUCCESS && r == KERN_SUCCESS && recv[2] == 0x02 && recv[3] == 0x00 && recv[4] == vcp {
                let maxVal = (Int(recv[6]) << 8) | Int(recv[7])
                let curVal = (Int(recv[8]) << 8) | Int(recv[9])
                return (curVal, maxVal)
            }
            sleepLocked(40_000, deadline: deadline)
        }
        return nil
    }

    private func writeVCPLocked(_ av: AnyObject, vcp: UInt8, value: UInt16, deadline: Date? = nil) -> Bool {
        // 硬保护：绝不允许写入除纯亮度 VCP 0x10 以外的任何面板通道（保护对比度与 RGB 校色）
        guard vcp == Self.brightnessVCP else { return false }
        if let deadline, Date() >= deadline {
            return false
        }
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
            if let deadline, Date() >= deadline {
                break
            }
            let w = fnWrite(av, 0x37, 0x51, &send, UInt32(send.count))
            if w == KERN_SUCCESS { ok = true }
            sleepLocked(40_000, deadline: deadline)
        }
        return ok
    }

    /// DisplayPort 切分辨率重握手期（1–2s）有界退避发现并读取 VCP 0x10：
    /// 最多尝试 6 次，每次失败清空 cachedService 并等待 300ms；支持总时间预算 deadline 截断，绝不拖死线程。
    private func readBrightnessWithRetryLocked(
        maxAttempts: Int = Arm64DDCController.maxRediscoveryAttempts,
        deadline: Date? = nil
    ) -> (current: Int, max: Int)? {
        let attempts = max(1, maxAttempts)
        for attempt in 1...attempts {
            if let deadline, Date() >= deadline {
                return nil
            }
            if let av = resolveExternalAVServiceLocked(deadline: deadline),
               let reading = readVCPLocked(av, vcp: Self.brightnessVCP, deadline: deadline) {
                return reading
            }
            cachedService = nil
            if let deadline, Date() >= deadline {
                return nil
            }
            if attempt < attempts {
                sleepLocked(Self.rediscoveryWaitMicroseconds, deadline: deadline)
            }
        }
        return nil
    }

    /// 写入纯亮度 VCP 0x10 后强制等待 120ms 回读验证（允许 ±1 误差）；未生效时清空 cachedService 并退避重试最多 3 次；支持总时间预算 deadline。
    private func writeBrightnessVerifiedLocked(
        _ target: Int,
        maxAttempts: Int = Arm64DDCController.maxVerifyAttempts,
        deadline: Date? = nil
    ) -> Bool {
        let clamped = max(0, min(100, target))
        let attempts = max(1, maxAttempts)

        for attempt in 1...attempts {
            if let deadline, Date() >= deadline {
                return false
            }
            guard let av = resolveExternalAVServiceLocked(deadline: deadline) else {
                cachedService = nil
                if let deadline, Date() >= deadline {
                    return false
                }
                if attempt < attempts {
                    sleepLocked(UInt32(attempt) * Self.verifyWaitMicroseconds, deadline: deadline)
                }
                continue
            }

            let wrote = writeVCPLocked(av, vcp: Self.brightnessVCP, value: UInt16(clamped), deadline: deadline)
            if let deadline, Date() >= deadline {
                return false
            }
            sleepLocked(Self.verifyWaitMicroseconds, deadline: deadline)
            if let deadline, Date() >= deadline {
                return false
            }

            if wrote,
               let verified = readVCPLocked(av, vcp: Self.brightnessVCP, deadline: deadline),
               abs(verified.current - clamped) <= 1 {
                return true
            }

            // 未通过回读验证：释放旧 IOAVService 缓存并按次退避重试
            cachedService = nil
            if let deadline, Date() >= deadline {
                return false
            }
            if attempt < attempts {
                sleepLocked(UInt32(attempt) * Self.verifyWaitMicroseconds, deadline: deadline)
            }
        }
        return false
    }

    /// 只读探测当前是否具备外接屏 DDC 亮度控制能力（不修改任何亮度）
    public func probeSupport() -> (supported: Bool, currentBrightness: Int?, maxBrightness: Int?) {
        lock.lock()
        defer { lock.unlock() }
        guard let av = resolveExternalAVServiceLocked(),
              let reading = readVCPLocked(av, vcp: Self.brightnessVCP) else {
            return (false, nil, nil)
        }
        return (true, reading.current, reading.max)
    }

    /// 读取当前外接屏亮度（0...max），不支持时返回 nil
    public func readBrightness() -> (current: Int, max: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard let av = resolveExternalAVServiceLocked() else { return nil }
        return readVCPLocked(av, vcp: Self.brightnessVCP)
    }

    /// 写入指定亮度值（含写后 120ms 回读验证与退避重试）
    @discardableResult
    public func setBrightness(_ value: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return writeBrightnessVerifiedLocked(value)
    }

    /// 分辨率或刷新率切换导致 DisplayPort/HDMI 链路重握手后，清空旧 IOAVService 缓存，
    /// 强制后续 DDC 读写重新发现最新的外部显示服务。
    public func invalidateCachedService() {
        lock.lock()
        cachedService = nil
        lock.unlock()
    }

    /// 只读快照原始工作亮度（仅 VCP 0x10）；绝不读写对比度/RGB 增益。
    /// 仅当 savedOriginalBrightness == nil 且读到 current > 0 时才记录，防止把 0 覆写成原亮度！
    @discardableResult
    public func snapshotOriginalLevelsIfNeeded() -> (
        supported: Bool,
        brightness: Int?,
        contrast: Int?,
        redGain: Int?,
        greenGain: Int?,
        blueGain: Int?
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard let av = resolveExternalAVServiceLocked() else {
            return (false, savedOriginalBrightness, nil, nil, nil, nil)
        }
        guard let b = readVCPLocked(av, vcp: Self.brightnessVCP) else {
            return (false, savedOriginalBrightness, nil, nil, nil, nil)
        }
        if savedOriginalBrightness == nil && b.current > 0 {
            savedOriginalBrightness = b.current
        }
        return (true, savedOriginalBrightness, nil, nil, nil, nil)
    }

    /// 仅将纯背光亮度（VCP 0x10）压至 0 并执行 120ms 写后回读校验（最多 3 次退避重试）。
    /// 首次发现/读取包进最多 6 次 × 300ms 有界退避重试（覆盖切分辨率后 DisplayPort 1–2s 链路重握手期），
    /// 并受总时间预算 maxDurationSeconds（默认 4.5s，短于客户端 6.0s 超时）硬截断；
    /// 绝不触碰对比度（0x12）与 RGB 增益（0x16/0x18/0x1A）；绝不把 0 覆写成原始亮度快照。
    @discardableResult
    public func dimToZeroVerified(
        maxDurationSeconds: TimeInterval = 4.5
    ) -> (ok: Bool, supported: Bool, originalBrightness: Int?) {
        lock.lock()
        defer { lock.unlock() }
        let deadline = Date().addingTimeInterval(max(0.05, maxDurationSeconds))
        guard let reading = readBrightnessWithRetryLocked(deadline: deadline) else {
            return (false, false, savedOriginalBrightness)
        }

        if savedOriginalBrightness == nil && reading.current > 0 {
            savedOriginalBrightness = reading.current
        }

        let verified = writeBrightnessVerifiedLocked(0, deadline: deadline)
        if verified {
            didDimBrightness = true
            didModifyBrightness = true
        }
        return (verified, true, savedOriginalBrightness)
    }

    /// 按手机滑块设定指定亮度（0...100，纯单通道 VCP 0x10 + 120ms 回读验证 + 最多 3 次退避重试）。
    /// 首次发现/读取同样带最多 6 次 × 300ms 重握手期退避重试，并受总时间预算 maxDurationSeconds（默认 4.5s）硬截断；
    /// 若尚未快照原亮度且当前值 > 0，自动快照供退出还原。
    @discardableResult
    public func setBrightnessVerified(
        _ targetValue: Int,
        maxDurationSeconds: TimeInterval = 4.5
    ) -> (ok: Bool, supported: Bool, brightness: Int?) {
        let clamped = max(0, min(100, targetValue))
        lock.lock()
        defer { lock.unlock() }
        let deadline = Date().addingTimeInterval(max(0.05, maxDurationSeconds))
        guard let reading = readBrightnessWithRetryLocked(deadline: deadline) else {
            return (false, false, nil)
        }
        if savedOriginalBrightness == nil && reading.current > 0 {
            savedOriginalBrightness = reading.current
        }
        let verified = writeBrightnessVerifiedLocked(clamped, deadline: deadline)
        if verified {
            didModifyBrightness = true
            didDimBrightness = (clamped == 0)
            return (true, true, clamped)
        }
        return (false, true, reading.current)
    }

    /// 兼容入口：压低纯亮度至 0 并验证通过后返回原亮度快照（失败或不支持 DDC 返回 nil）
    @discardableResult
    public func dimToZeroIfSupported() -> Int? {
        let res = dimToZeroVerified()
        guard res.ok else { return nil }
        return res.originalBrightness ?? 0
    }

    /// 仅将纯亮度（VCP 0x10）精确恢复到进入会话前的原始值并强制写后 120ms 回读验证（最多 3 次退避重试）。
    /// 具备总时间预算 maxDurationSeconds（默认 3.5s）上限，防止熄屏态 I2C 阻塞拖死队列 19 秒；
    /// 超过预算或写校验失败时立即返回 false 并严守 GREEN_LOCK-1 保留快照供兜底恢复。
    @discardableResult
    public func restoreOriginalBrightness(
        overrideValue: Int? = nil,
        maxDurationSeconds: TimeInterval = 3.5
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard didDimBrightness || didModifyBrightness || overrideValue != nil else {
            return true
        }

        let deadline = Date().addingTimeInterval(max(0.05, maxDurationSeconds))

        let target: Int
        if let overrideValue {
            target = overrideValue
        } else if let saved = savedOriginalBrightness {
            target = saved
        } else {
            // 无有效原亮度快照：若未超时且确认当前显示器不支持 DDC 则安全清状态，超时或有 DDC 则不静默宣称成功
            if readBrightnessWithRetryLocked(maxAttempts: 2, deadline: deadline) == nil {
                if Date() >= deadline {
                    return false
                }
                didDimBrightness = false
                didModifyBrightness = false
                savedOriginalBrightness = nil
                return true
            }
            return false
        }

        // 切回原分辨率后 DisplayPort 链路可能正处于 1–2s 重握手期：先通过有界重试等待活跃 IOAVService 就绪
        guard readBrightnessWithRetryLocked(deadline: deadline) != nil else {
            // 若是因为熄屏/I2C 阻塞耗尽总时间预算而退出，绝不清空快照也绝不虚报 true（严守 GREEN_LOCK-1）
            if Date() >= deadline {
                return false
            }
            // 预算内连续 6 次均无支持 DDC 的外接屏（如外接屏已断开或不支持 DDC），安全清理状态返回 true
            didDimBrightness = false
            didModifyBrightness = false
            savedOriginalBrightness = nil
            return true
        }

        let verified = writeBrightnessVerifiedLocked(target, deadline: deadline)
        if verified {
            didDimBrightness = false
            didModifyBrightness = false
            savedOriginalBrightness = nil
            return true
        }
        // 恢复回读失败：严禁清空快照，保留供后续重试
        return false
    }
}

// MARK: - 2. DisplayModeController（1152×648 HiDPI 精确切换与 100% 精确还原）

public struct DisplayInfoSummary: Codable, Equatable {
    public let displayID: UInt32
    public let isMain: Bool
    public let isBuiltin: Bool
    public let isAsleep: Bool
    public let mode: DisplayModeSpec
}

public enum DisplayModeSwitchOutcome: Equatable {
    case switched
    case alreadyMatched
    case failed(cgError: Int32)
}

public final class DisplayModeController {
    private var capturedDisplayID: CGDirectDisplayID?
    private var originalModeRef: CGDisplayMode?
    private var originalModeSpec: DisplayModeSpec?
    private var didSwitchMode = false
    private var lastApplyError: Int32 = 0
    private let lock = NSLock()

    public init() {}

    /// 列出所有当前在线显示器（只读）
    public static func onlineDisplaySummaries() -> [DisplayInfoSummary] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }

        return ids.compactMap { d in
            guard let m = CGDisplayCopyDisplayMode(d) else { return nil }
            let spec = DisplayModeSpec(
                width: m.width,
                height: m.height,
                pixelWidth: m.pixelWidth,
                pixelHeight: m.pixelHeight,
                refreshRate: m.refreshRate,
                isHiDPI: m.pixelWidth > m.width
            )
            return DisplayInfoSummary(
                displayID: d,
                isMain: CGDisplayIsMain(d) != 0,
                isBuiltin: CGDisplayIsBuiltin(d) != 0,
                isAsleep: CGDisplayIsAsleep(d) != 0,
                mode: spec
            )
        }
    }

    /// 列出当前在线的真实物理显示器（自动剔除由本进程创建的虚拟显示器 ID）
    public static func onlinePhysicalDisplaySummaries(excludingDisplayIDs: Set<CGDirectDisplayID> = []) -> [DisplayInfoSummary] {
        onlineDisplaySummaries().filter { summary in
            summary.displayID != kCGNullDirectDisplay && !excludingDisplayIDs.contains(summary.displayID)
        }
    }

    /// 选取当前主显示器 ID（合盖态优先外接主屏，绝不唤醒内屏）
    public static func primaryDisplayID() -> CGDirectDisplayID {
        let displays = onlineDisplaySummaries()
        if let extMain = displays.first(where: { $0.isMain && !$0.isBuiltin }) {
            return extMain.displayID
        }
        if let anyMain = displays.first(where: { $0.isMain }) {
            return anyMain.displayID
        }
        if let ext = displays.first(where: { !$0.isBuiltin }) {
            return ext.displayID
        }
        return CGMainDisplayID()
    }

    /// 首次快照原始工作显示模式（已快照时绝不覆写，防止重连把临时 1152×648 当成原模式！）
    @discardableResult
    public func captureOriginalModeIfNeeded(for displayID: CGDirectDisplayID? = nil,
                                            restoreStatePath: String? = nil,
                                            originalDDCBrightness: Int? = nil,
                                            originalDDCContrast: Int? = nil,
                                            originalDDCRedGain: Int? = nil,
                                            originalDDCGreenGain: Int? = nil,
                                            originalDDCBlueGain: Int? = nil,
                                            standbyMode: StandbyModeKind = .off) -> DisplayModeSpec? {
        lock.lock()
        defer { lock.unlock() }

        if let existing = originalModeSpec {
            return existing
        }

        let targetID = displayID ?? Self.primaryDisplayID()
        guard let currentMode = CGDisplayCopyDisplayMode(targetID) else { return nil }

        let spec = DisplayModeSpec(
            width: currentMode.width,
            height: currentMode.height,
            pixelWidth: currentMode.pixelWidth,
            pixelHeight: currentMode.pixelHeight,
            refreshRate: currentMode.refreshRate,
            isHiDPI: currentMode.pixelWidth > currentMode.width
        )
        capturedDisplayID = targetID
        originalModeRef = currentMode
        originalModeSpec = spec

        // 遵守 GREEN_LOCK-1：仅在 restoreStatePath 尚不存在时首次写入，绝不覆写主进程已记录的原始工作基线
        if let path = restoreStatePath, !path.isEmpty {
            writeRestoreBaselineIfAbsent(
                path: path,
                baseline: RestoreBaselineState(
                    displayID: targetID,
                    originalMode: spec,
                    originalDDCBrightness: originalDDCBrightness,
                    originalDDCContrast: originalDDCContrast,
                    originalDDCRedGain: originalDDCRedGain,
                    originalDDCGreenGain: originalDDCGreenGain,
                    originalDDCBlueGain: originalDDCBlueGain,
                    standbyMode: standbyMode,
                    recordedAt: Date().timeIntervalSince1970
                )
            )
        }

        return spec
    }

    /// 供无硬件测试模式按与生产完全一致的 GREEN_LOCK-1 规则写入并缓存基线快照（文件已存在时绝不覆写）
    @discardableResult
    public func captureSyntheticBaselineIfNeeded(
        displayID: CGDirectDisplayID = 1,
        spec: DisplayModeSpec = DisplayModeSpec(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 120.0, isHiDPI: true),
        restoreStatePath: String?,
        originalDDCBrightness: Int? = 50,
        standbyMode: StandbyModeKind = .off
    ) -> DisplayModeSpec {
        lock.lock()
        defer { lock.unlock() }

        if let existing = originalModeSpec {
            return existing
        }

        capturedDisplayID = displayID
        originalModeRef = nil
        originalModeSpec = spec

        if let path = restoreStatePath, !path.isEmpty {
            writeRestoreBaselineIfAbsent(
                path: path,
                baseline: RestoreBaselineState(
                    displayID: displayID,
                    originalMode: spec,
                    originalDDCBrightness: originalDDCBrightness,
                    originalDDCContrast: nil,
                    originalDDCRedGain: nil,
                    originalDDCGreenGain: nil,
                    originalDDCBlueGain: nil,
                    standbyMode: standbyMode,
                    recordedAt: Date().timeIntervalSince1970
                )
            )
        }
        return spec
    }

    /// 彻底清空已捕获的原始模式内存快照（仅在物理分辨率与 DDC 均成功还原并清理磁盘基线后调用，确保二次待命唤醒重新采集最新桌面基线）
    public func resetCapturedBaseline() {
        lock.lock()
        capturedDisplayID = nil
        originalModeRef = nil
        originalModeSpec = nil
        didSwitchMode = false
        lastApplyError = 0
        lock.unlock()
    }

    public var currentOriginalDisplayID: CGDirectDisplayID {
        lock.lock()
        defer { lock.unlock() }
        return capturedDisplayID ?? Self.primaryDisplayID()
    }

    public var currentOriginalSpec: DisplayModeSpec? {
        lock.lock()
        defer { lock.unlock() }
        return originalModeSpec
    }

    public var hasSwitchedMode: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didSwitchMode
    }

    public var lastApplyErrorCode: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return lastApplyError
    }

    /// 保证 CoreGraphics 显示模式枚举与切换在主线程安全执行（调用前严禁持有 lock，防死锁）
    private static func performOnMainThread<T>(_ body: () -> T) -> T {
        if Thread.isMainThread {
            return body()
        }
        return DispatchQueue.main.sync(execute: body)
    }

    /// 枚举指定物理显示器真实支持的 16:9 竖屏模式 A HiDPI 档位（按白名单顺序过滤，无匹配时回退默认白名单）。
    public static func supportedPortraitHiDPIResolutions(for displayID: CGDirectDisplayID) -> [String] {
        let opts: CFDictionary = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue!] as CFDictionary
        guard let allModes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode], !allModes.isEmpty else {
            return PortraitResolutionOption.whitelistLabels
        }
        var matched: [String] = []
        for option in PortraitResolutionOption.whitelist {
            let expectedPW = option.width * 2
            let expectedPH = option.height * 2
            let hasHiDPI = allModes.contains { mode in
                mode.width == option.width &&
                mode.height == option.height &&
                mode.pixelWidth == expectedPW &&
                mode.pixelHeight == expectedPH
            }
            if hasHiDPI {
                matched.append(option.label)
            }
        }
        return matched.isEmpty ? PortraitResolutionOption.whitelistLabels : matched
    }

    public func supportedPortraitHiDPIResolutions(for displayID: CGDirectDisplayID? = nil) -> [String] {
        Self.supportedPortraitHiDPIResolutions(for: displayID ?? currentOriginalDisplayID)
    }

    /// 切换主屏至目标横屏 HiDPI 模式（默认 1152×648 px 2304×1296 @60Hz HiDPI），返回详细结果并回读核实生效。
    @discardableResult
    public func switchToLandscapeHiDPIDetailed(
        width: Int = HelperConstants.defaultLandscapeLogicalWidth,
        height: Int = HelperConstants.defaultLandscapeLogicalHeight,
        refreshRate: Double = HelperConstants.defaultLandscapeRefreshRate
    ) -> DisplayModeSwitchOutcome {
        lock.lock()
        let displayID = capturedDisplayID ?? Self.primaryDisplayID()
        lock.unlock()

        if captureOriginalModeIfNeeded(for: displayID) == nil {
            let errCode = CGError.illegalArgument.rawValue
            lock.lock()
            lastApplyError = errCode
            lock.unlock()
            return .failed(cgError: errCode)
        }

        let outcome: DisplayModeSwitchOutcome = Self.performOnMainThread {
            let opts: CFDictionary = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue!] as CFDictionary
            guard let allModes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] else {
                return .failed(cgError: CGError.cannotComplete.rawValue)
            }

            let expectedPW = width * 2
            let expectedPH = height * 2

            // 优先级 1：精确匹配逻辑宽高 + 2x 像素宽高 + 指定刷新率（如 60Hz）
            // 优先级 2：精确匹配逻辑宽高 + 2x 像素宽高 + 任意刷新率（优先最接近 60Hz）
            // 优先级 3：精确匹配逻辑宽高 + 任意像素（适配无 HiDPI 的低配诱骗器）
            let targetMode: CGDisplayMode? =
                allModes.first(where: {
                    $0.width == width && $0.height == height &&
                    $0.pixelWidth == expectedPW && $0.pixelHeight == expectedPH &&
                    abs($0.refreshRate - refreshRate) < 0.5
                })
                ?? allModes
                    .filter { $0.width == width && $0.height == height && $0.pixelWidth == expectedPW && $0.pixelHeight == expectedPH }
                    .min(by: { abs($0.refreshRate - refreshRate) < abs($1.refreshRate - refreshRate) })
                ?? allModes
                    .filter { $0.width == width && $0.height == height }
                    .min(by: { abs($0.refreshRate - refreshRate) < abs($1.refreshRate - refreshRate) })

            guard let mode = targetMode else {
                return .failed(cgError: CGError.cannotComplete.rawValue)
            }

            // 若当前显示器已处于目标逻辑宽高且 HiDPI 特征一致，直接返回 alreadyMatched 免闪屏
            if let cur = CGDisplayCopyDisplayMode(displayID),
               cur.width == width,
               cur.height == height,
               (cur.pixelWidth > cur.width) == (mode.pixelWidth > mode.width) {
                return .alreadyMatched
            }

            let err = Self.applyMode(displayID, mode)
            guard err == .success else {
                return .failed(cgError: err.rawValue)
            }

            // 切换后立即回读 CGDisplayCopyDisplayMode 核实逻辑宽高真实生效，绝不假报成功
            for attempt in 0..<2 {
                if let verified = CGDisplayCopyDisplayMode(displayID),
                   verified.width == width && verified.height == height {
                    return .switched
                }
                if attempt == 0 {
                    usleep(30_000)
                }
            }
            return .failed(cgError: CGError.failure.rawValue)
        }

        lock.lock()
        switch outcome {
        case .switched:
            didSwitchMode = true
            lastApplyError = 0
        case .alreadyMatched:
            lastApplyError = 0
        case .failed(let code):
            lastApplyError = code
        }
        lock.unlock()
        return outcome
    }

    /// 兼容入口：切换主屏至目标横屏 HiDPI 模式（`.switched` 或 `.alreadyMatched` 均返回 true）
    @discardableResult
    public func switchToLandscapeHiDPI(width: Int = HelperConstants.defaultLandscapeLogicalWidth,
                                       height: Int = HelperConstants.defaultLandscapeLogicalHeight,
                                       refreshRate: Double = HelperConstants.defaultLandscapeRefreshRate) -> Bool {
        switch switchToLandscapeHiDPIDetailed(width: width, height: height, refreshRate: refreshRate) {
        case .switched, .alreadyMatched:
            return true
        case .failed:
            return false
        }
    }

    /// 100% 精确还原进入会话前记录的原始工作显示模式（含逻辑宽高、像素宽高、120Hz 刷新率、HiDPI）。
    @discardableResult
    public func restoreOriginalMode() -> Bool {
        lock.lock()
        let displayID = capturedDisplayID
        let savedRef = originalModeRef
        let savedSpec = originalModeSpec
        lock.unlock()

        guard let targetID = displayID else { return true }

        let (restored, errCode): (Bool, Int32) = Self.performOnMainThread {
            // 先查当前是否已经是原模式（避免无谓闪屏）
            if let cur = CGDisplayCopyDisplayMode(targetID), let spec = savedSpec {
                if cur.width == spec.width &&
                   cur.height == spec.height &&
                   cur.pixelWidth == spec.pixelWidth &&
                   cur.pixelHeight == spec.pixelHeight &&
                   abs(cur.refreshRate - spec.refreshRate) < 0.5 {
                    return (true, 0)
                }
            }

            // 优先复用保存的 CGDisplayMode 对象
            if let savedRef {
                let err = Self.applyMode(targetID, savedRef)
                if err == .success {
                    return (true, 0)
                }
            }

            // 兜底：按完整特征重新枚举精确匹配
            if let spec = savedSpec {
                let opts: CFDictionary = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue!] as CFDictionary
                if let allModes = CGDisplayCopyAllDisplayModes(targetID, opts) as? [CGDisplayMode],
                   let exact = allModes.first(where: {
                       $0.width == spec.width &&
                       $0.height == spec.height &&
                       $0.pixelWidth == spec.pixelWidth &&
                       $0.pixelHeight == spec.pixelHeight &&
                       abs($0.refreshRate - spec.refreshRate) < 0.5
                   }) {
                    let err = Self.applyMode(targetID, exact)
                    if err == .success {
                        return (true, 0)
                    }
                    return (false, err.rawValue)
                }
            }

            return (false, CGError.cannotComplete.rawValue)
        }

        lock.lock()
        if restored {
            didSwitchMode = false
            lastApplyError = 0
        } else {
            lastApplyError = errCode
        }
        lock.unlock()
        return restored
    }

    private static func applyMode(_ display: CGDirectDisplayID, _ mode: CGDisplayMode) -> CGError {
        var cfg: CGDisplayConfigRef?
        var err = CGBeginDisplayConfiguration(&cfg)
        guard err == .success, let cfg else { return err }
        err = CGConfigureDisplayWithDisplayMode(cfg, display, mode, nil)
        guard err == .success else {
            CGCancelDisplayConfiguration(cfg)
            return err
        }
        return CGCompleteDisplayConfiguration(cfg, .forSession)
    }

    private func writeRestoreBaselineIfAbsent(path: String, baseline: RestoreBaselineState) {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) {
            // 严格遵守 GREEN_LOCK-1：不覆写已存在的原始工作基线
            return
        }
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(baseline) else { return }
        if fm.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600]) {
            return
        }
    }
}

// MARK: - 3. PortraitVirtualDisplayController（竖屏模式 B：锁定 540×1170 HiDPI）

public final class PortraitVirtualDisplayController {
    private let session = SCVirtualDisplaySession()

    public init() {}

    public static var isSupported: Bool {
        SCVirtualDisplaySession.isVirtualDisplaySupported()
    }

    public var isActive: Bool {
        session.isActive
    }

    public var virtualDisplayID: CGDirectDisplayID {
        session.virtualDisplayID
    }

    /// 开启竖屏模式 B：创建 540×1170 (px 1080×2340) @60Hz HiDPI 虚拟屏并将物理主屏镜像至该虚拟屏。
    /// 返回可供 SCStream 采集的虚拟显示器 ID。
    public func activate(mirroring physicalDisplayID: CGDirectDisplayID) throws -> CGDirectDisplayID {
        try session.activatePortrait540x1170HiDPI(forPhysicalDisplay: physicalDisplayID)
        return session.virtualDisplayID
    }

    /// 立即解除镜像并销毁竖屏虚拟屏（幂等）
    public func deactivate() {
        session.teardown()
    }
}

// MARK: - 3.5 HeadlessVirtualDisplayController（显示器切信号源无在线物理屏时的 16:9 虚拟横屏兜底）

public final class HeadlessVirtualDisplayController {
    private let session = SCVirtualDisplaySession()

    public init() {}

    public static var isSupported: Bool {
        SCVirtualDisplaySession.isVirtualDisplaySupported()
    }

    public var isActive: Bool {
        session.isActive
    }

    public var virtualDisplayID: CGDirectDisplayID {
        session.virtualDisplayID
    }

    /// 激活无头 16:9 虚拟横屏（默认 1152×648 或指定 16:9 档位，@60Hz 2x HiDPI，绝不唤醒合盖内屏）
    public func activate(
        width: Int = HelperConstants.defaultLandscapeLogicalWidth,
        height: Int = HelperConstants.defaultLandscapeLogicalHeight,
        refreshRate: Double = HelperConstants.defaultLandscapeRefreshRate
    ) throws -> CGDirectDisplayID {
        try session.activateHeadlessLandscapeHiDPI(
            withWidth: UInt32(max(640, width)),
            height: UInt32(max(360, height)),
            refreshRate: refreshRate
        )
        return session.virtualDisplayID
    }

    /// 在当前已激活的无头虚拟横屏上直接切换 16:9 HiDPI 逻辑分辨率
    @discardableResult
    public func switchMode(
        width: Int,
        height: Int,
        refreshRate: Double = HelperConstants.defaultLandscapeRefreshRate
    ) -> Bool {
        guard isActive else { return false }
        do {
            try session.switchMode(
                toWidth: UInt32(max(640, width)),
                height: UInt32(max(360, height)),
                refreshRate: refreshRate
            )
            return true
        } catch {
            return false
        }
    }

    /// 销毁无头虚拟横屏（幂等）
    public func deactivate() {
        session.teardown()
    }
}

// MARK: - 4. LockAndPowerHelper（锁屏检测 + 持久 UserIsActive 唤亮 + 硬件锁屏解锁 + 锁屏 + 电源断言）

public struct PowerAssertionBackend {
    public let declareUserActivity: (_ reason: String) -> IOPMAssertionID?
    public let releaseAssertion: (_ id: IOPMAssertionID) -> Void
    public let acquirePreventDisplaySleep: ((_ reason: String) -> IOPMAssertionID?)?

    public init(
        declareUserActivity: @escaping (_ reason: String) -> IOPMAssertionID?,
        releaseAssertion: @escaping (_ id: IOPMAssertionID) -> Void,
        acquirePreventDisplaySleep: ((_ reason: String) -> IOPMAssertionID?)? = nil
    ) {
        self.declareUserActivity = declareUserActivity
        self.releaseAssertion = releaseAssertion
        self.acquirePreventDisplaySleep = acquirePreventDisplaySleep
    }
}

public final class LockAndPowerHelper {
    private var preventDisplaySleepAssertionID: IOPMAssertionID = 0
    private var preventSystemSleepAssertionID: IOPMAssertionID = 0
    private var userActivityAssertionID: IOPMAssertionID = 0
    private var userActivityRefreshCounter: Int = 0
    private let backend: PowerAssertionBackend?
    private let lock = NSLock()

    public init(backend: PowerAssertionBackend? = nil) {
        self.backend = backend
    }

    public var usesCustomBackend: Bool {
        backend != nil
    }

    deinit {
        releasePreventDisplaySleep()
        releaseUserActivity()
        releasePreventSystemSleep()
    }

    public var isHoldingPreventSystemSleep: Bool {
        lock.lock()
        defer { lock.unlock() }
        return preventSystemSleepAssertionID != 0
    }

    public var isHoldingPreventDisplaySleep: Bool {
        lock.lock()
        defer { lock.unlock() }
        return preventDisplaySleepAssertionID != 0
    }

    public var isHoldingUserActivity: Bool {
        lock.lock()
        defer { lock.unlock() }
        return userActivityAssertionID != 0
    }

    public var userActivityRefreshCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return userActivityRefreshCounter
    }

    /// 检测 macOS 当前是否已锁屏（CGSSessionScreenIsLocked == 1）
    public static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let num = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            return num.boolValue
        }
        if let flag = dict["CGSSessionScreenIsLocked"] as? Bool {
            return flag
        }
        return false
    }

    /// 兼容入口：声明用户活动以唤亮处于熄屏状态的外接显示器（合盖绝不点亮内屏）
    @discardableResult
    public static func wakeDisplayIfNeeded(reason: String = "ScreenClipRemoteWake") -> Bool {
        var assertionID: IOPMAssertionID = 0
        let ret = IOPMAssertionDeclareUserActivity(reason as CFString, kIOPMUserActiveLocal, &assertionID)
        if ret == kIOReturnSuccess && assertionID != 0 {
            IOPMAssertionRelease(assertionID)
            return true
        }
        return false
    }

    /// 持久声明/刷新 UserIsActive 断言（先建新断言再释旧断言，绝不 0ms 立即释放，彻底清除 WindowServer DMGrace 10s 熄屏倒计时）
    @discardableResult
    public func acquireOrRefreshUserActivity(reason: String = "ScreenClipRemoteSessionActive") -> Bool {
        let newID: IOPMAssertionID?
        if let backend {
            newID = backend.declareUserActivity(reason)
        } else {
            var aid: IOPMAssertionID = 0
            let ret = IOPMAssertionDeclareUserActivity(reason as CFString, kIOPMUserActiveLocal, &aid)
            newID = (ret == kIOReturnSuccess && aid != 0) ? aid : nil
        }

        guard let validNewID = newID, validNewID != 0 else {
            return false
        }

        let previousID: IOPMAssertionID
        lock.lock()
        previousID = userActivityAssertionID
        userActivityAssertionID = validNewID
        userActivityRefreshCounter += 1
        lock.unlock()

        if previousID != 0 && previousID != validNewID {
            if let backend {
                backend.releaseAssertion(previousID)
            } else {
                IOPMAssertionRelease(previousID)
            }
        }
        return true
    }

    /// 释放持久 UserIsActive 断言（远控断开归位时与 PreventUserIdleDisplaySleep 一并释放）
    public func releaseUserActivity() {
        lock.lock()
        let aid = userActivityAssertionID
        userActivityAssertionID = 0
        lock.unlock()
        if aid != 0 {
            if let backend {
                backend.releaseAssertion(aid)
            } else {
                IOPMAssertionRelease(aid)
            }
        }
    }

    /// 申请 PreventUserIdleDisplaySleep 电源断言，避免远控期间显示器自动熄屏触发锁屏
    @discardableResult
    public func acquirePreventDisplaySleep(reason: String = "ScreenClipRemoteSessionActive") -> Bool {
        lock.lock()
        if preventDisplaySleepAssertionID != 0 {
            lock.unlock()
            return true
        }
        lock.unlock()

        if let backend {
            let newID: IOPMAssertionID?
            if let acquireDisplay = backend.acquirePreventDisplaySleep {
                newID = acquireDisplay(reason)
            } else {
                newID = 9001
            }
            guard let validID = newID, validID != 0 else { return false }
            lock.lock()
            if preventDisplaySleepAssertionID == 0 {
                preventDisplaySleepAssertionID = validID
                lock.unlock()
                return true
            }
            lock.unlock()
            if backend.acquirePreventDisplaySleep != nil {
                backend.releaseAssertion(validID)
            }
            return true
        }

        lock.lock()
        defer { lock.unlock() }
        if preventDisplaySleepAssertionID != 0 {
            return true
        }
        var aid: IOPMAssertionID = 0
        let ret = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &aid
        )
        if ret == kIOReturnSuccess {
            preventDisplaySleepAssertionID = aid
            return true
        }
        return false
    }

    /// 释放 PreventUserIdleDisplaySleep 电源断言
    public func releasePreventDisplaySleep() {
        lock.lock()
        let aid = preventDisplaySleepAssertionID
        preventDisplaySleepAssertionID = 0
        lock.unlock()
        if aid != 0 {
            if let backend {
                if backend.acquirePreventDisplaySleep != nil {
                    backend.releaseAssertion(aid)
                }
            } else {
                IOPMAssertionRelease(aid)
            }
        }
    }

    /// 申请 PreventUserIdleSystemSleep 电源断言：允许显示器息屏，但阻止系统进入睡眠断网（供轻量待命模式使用）
    @discardableResult
    public func acquirePreventSystemSleep(reason: String = "ScreenClipRemoteLightweightStandby") -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if preventSystemSleepAssertionID != 0 {
            return true
        }
        var aid: IOPMAssertionID = 0
        let ret = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &aid
        )
        if ret == kIOReturnSuccess {
            preventSystemSleepAssertionID = aid
            return true
        }
        return false
    }

    /// 立即锁定当前登录会话屏幕（调用系统 login.framework SACLockScreenImmediate）
    @discardableResult
    public static func lockScreenImmediate() -> Bool {
        let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        guard let handle = dlopen(path, RTLD_LAZY) else { return false }
        defer { dlclose(handle) }
        guard let sym = dlsym(handle, "SACLockScreenImmediate") else { return false }
        typealias LockFn = @convention(c) () -> Void
        let fn = unsafeBitCast(sym, to: LockFn.self)
        fn()
        return true
    }

    /// 异步让显示器立即进入熄屏状态（仅熄屏不让系统休眠，待命态配合 PreventUserIdleSystemSleep 保持网络在线）
    public static func putDisplayToSleepAsync() {
        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            proc.arguments = ["displaysleepnow"]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
        }
    }

    /// 第 2 轮锁屏密码重试前安全清空输入框：仅发送硬件 ⌘A（0x00 + .maskCommand）+ Delete（0x33）；
    /// 严禁发送 0x35（Esc 键会在 macOS 锁屏界面立即触发显示器熄屏）。
    public static func clearLockScreenInputBox(
        source: CGEventSource? = nil,
        stepDelayMicroseconds: UInt32 = 12_000,
        postKey: ((CGKeyCode, CGEventFlags, Bool) -> Void)? = nil
    ) {
        let emit: (CGKeyCode, CGEventFlags, Bool) -> Void = postKey ?? { code, flags, down in
            postHardwareKey(keyCode: code, flags: flags, keyDown: down, source: source)
        }
        let keyCodeA: CGKeyCode = 0x00
        let keyCodeDelete: CGKeyCode = 0x33

        emit(keyCodeA, [.maskCommand], true)
        if stepDelayMicroseconds > 0 { usleep(stepDelayMicroseconds) }
        emit(keyCodeA, [.maskCommand], false)
        if stepDelayMicroseconds > 0 { usleep(stepDelayMicroseconds * 2) }

        emit(keyCodeDelete, [], true)
        if stepDelayMicroseconds > 0 { usleep(stepDelayMicroseconds) }
        emit(keyCodeDelete, [], false)
        if stepDelayMicroseconds > 0 { usleep(stepDelayMicroseconds * 2) }
    }

    /// 免 root 硬件 CGEvent 锁屏解锁引擎（根治熄屏首解黑屏空窗）：
    /// 1) 若处于熄屏态先轮询等待 CGDisplayIsAsleep == 0（每 50ms，最长 2.5s），亮屏后再等 600ms 让 loginwindow 稳住输入焦点；
    /// 2) 鼠标微移 + 单次纯 ShiftLeft 唤醒聚焦密码框（严禁发 Esc 0x35！）+ 400ms + 硬件 CGEvent 逐键 + Return + 轮询最长 2.2s；
    /// 3) 若从冷熄屏唤醒且首轮未解开，自动执行 1 次内部重试：先发送 ⌘A + Delete 安全清空残留半截字符，再完整重打密码并轮询。
    public static func performHardwareScreenUnlock(password: String, maxWaitSeconds: TimeInterval = 2.2) -> Bool {
        guard let strokes = KeyCodeMapper.mapString(password), !strokes.isEmpty else {
            return false
        }

        let mainDisplay = CGMainDisplayID()
        let initiallyAsleep = (CGDisplayIsAsleep(mainDisplay) != 0)
        waitForDisplayAwake(displayID: mainDisplay, maxWaitSeconds: 2.5)
        usleep(initiallyAsleep ? 600_000 : 300_000)

        let pollBudget = max(0.5, maxWaitSeconds)
        if attemptHardwareUnlockPass(
            strokes: strokes,
            focusWaitMicroseconds: 400_000,
            pollMaxSeconds: pollBudget,
            clearInputBoxBeforeTyping: false
        ) {
            return true
        }

        // 若从冷熄屏唤醒且首轮未解开（loginwindow 尚在淡入），自动执行 1 次内部重试，先 ⌘A + Delete 安全清框再打密码
        if initiallyAsleep && isScreenLocked() {
            waitForDisplayAwake(displayID: mainDisplay, maxWaitSeconds: 1.0)
            if attemptHardwareUnlockPass(
                strokes: strokes,
                focusWaitMicroseconds: 450_000,
                pollMaxSeconds: pollBudget,
                clearInputBoxBeforeTyping: true
            ) {
                return true
            }
        }
        return !isScreenLocked()
    }

    private static func waitForDisplayAwake(displayID: CGDirectDisplayID, maxWaitSeconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(max(0.1, maxWaitSeconds))
        while CGDisplayIsAsleep(displayID) != 0 && Date() < deadline {
            usleep(50_000)
        }
    }

    private static func attemptHardwareUnlockPass(
        strokes: [KeyStrokeSpec],
        focusWaitMicroseconds: UInt32,
        pollMaxSeconds: TimeInterval,
        clearInputBoxBeforeTyping: Bool
    ) -> Bool {
        let src = CGEventSource(stateID: .hidSystemState) ?? CGEventSource(stateID: .combinedSessionState)
        src?.localEventsSuppressionInterval = 0.0

        // 轻微移鼠 + 单次纯 ShiftLeft 按下抬起唤醒并聚焦锁屏密码框（严禁按 Esc 0x35，锁屏按 Esc 会直接熄屏）
        let cur = CGEvent(source: nil)?.location ?? CGPoint(x: 200, y: 200)
        let nudged = CGPoint(x: cur.x + 2, y: cur.y + 2)
        if let m1 = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: nudged, mouseButton: .left) {
            m1.flags = []
            m1.post(tap: .cghidEventTap)
        }
        usleep(30_000)
        if let m2 = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: cur, mouseButton: .left) {
            m2.flags = []
            m2.post(tap: .cghidEventTap)
        }
        usleep(30_000)
        postHardwareKey(keyCode: KeyCodeMapper.keyCodeShiftLeft, flags: [.maskShift], keyDown: true, source: src)
        usleep(18_000)
        postHardwareKey(keyCode: KeyCodeMapper.keyCodeShiftLeft, flags: [], keyDown: false, source: src)

        usleep(focusWaitMicroseconds)

        if clearInputBoxBeforeTyping {
            clearLockScreenInputBox(source: src)
        }

        for stroke in strokes {
            if stroke.needsShift {
                postHardwareKey(keyCode: KeyCodeMapper.keyCodeShiftLeft, flags: [.maskShift], keyDown: true, source: src)
                usleep(12_000)
                postHardwareKey(keyCode: stroke.keyCode, flags: [.maskShift], keyDown: true, source: src)
                usleep(12_000)
                postHardwareKey(keyCode: stroke.keyCode, flags: [.maskShift], keyDown: false, source: src)
                usleep(12_000)
                postHardwareKey(keyCode: KeyCodeMapper.keyCodeShiftLeft, flags: [], keyDown: false, source: src)
            } else {
                postHardwareKey(keyCode: stroke.keyCode, flags: [], keyDown: true, source: src)
                usleep(12_000)
                postHardwareKey(keyCode: stroke.keyCode, flags: [], keyDown: false, source: src)
            }
            usleep(20_000)
        }

        usleep(60_000)
        postHardwareKey(keyCode: KeyCodeMapper.keyCodeReturn, flags: [], keyDown: true, source: src)
        usleep(20_000)
        postHardwareKey(keyCode: KeyCodeMapper.keyCodeReturn, flags: [], keyDown: false, source: src)

        let deadline = Date().addingTimeInterval(pollMaxSeconds)
        var locked = isScreenLocked()
        while locked && Date() < deadline {
            usleep(250_000)
            locked = isScreenLocked()
        }
        return !locked
    }

    private static func postHardwareKey(keyCode: CGKeyCode, flags: CGEventFlags, keyDown: Bool, source: CGEventSource?) {
        guard let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else {
            return
        }
        ev.flags = flags
        ev.post(tap: .cghidEventTap)
    }

    /// 释放 PreventUserIdleSystemSleep 电源断言
    public func releasePreventSystemSleep() {
        lock.lock()
        let aid = preventSystemSleepAssertionID
        preventSystemSleepAssertionID = 0
        lock.unlock()
        if aid != 0 {
            IOPMAssertionRelease(aid)
        }
    }
}
