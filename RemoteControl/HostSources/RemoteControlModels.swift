import Foundation
import Security

// MARK: - 待命态枚举与显示基线模型（与 HelperCore.swift JSON 字段 100% 对齐）

public enum RemoteStandbyMode: String, Codable, Equatable, CaseIterable, Sendable {
    case off = "off"
    case screenOffGuard = "screen_off_guard"
    case privacyKeepAwake = "privacy_keep_awake"

    public var statusDescription: String {
        switch self {
        case .off: return "已停止"
        case .screenOffGuard: return "熄屏护屏待命"
        case .privacyKeepAwake: return "隐私防锁屏待命"
        }
    }
}

/// 原始显示器模式全特征（与 HelperCore.DisplayModeSpec 字段完全一致）
public struct RemoteDisplayModeSpec: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshRate: Double
    public let isHiDPI: Bool

    public init(
        width: Int,
        height: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        refreshRate: Double,
        isHiDPI: Bool
    ) {
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.isHiDPI = isHiDPI
    }

    public var summary: String {
        let hz = refreshRate > 0 ? String(format: "%.0fHz", refreshRate) : "默认刷新率"
        return "\(width)×\(height) (px \(pixelWidth)×\(pixelHeight)) @ \(hz)\(isHiDPI ? " HiDPI" : "")"
    }
}

/// 持久化于 ~/Library/Application Support/ScreenClip/remote-restore-state.json 的原始工作基线
public struct RemoteRestoreBaseline: Codable, Equatable, Sendable {
    public let displayID: UInt32
    public let originalMode: RemoteDisplayModeSpec
    public let originalDDCBrightness: Int?
    public let originalDDCContrast: Int?
    public let originalDDCRedGain: Int?
    public let originalDDCGreenGain: Int?
    public let originalDDCBlueGain: Int?
    public let standbyMode: RemoteStandbyMode
    public let recordedAt: TimeInterval

    public init(
        displayID: UInt32,
        originalMode: RemoteDisplayModeSpec,
        originalDDCBrightness: Int?,
        originalDDCContrast: Int? = nil,
        originalDDCRedGain: Int? = nil,
        originalDDCGreenGain: Int? = nil,
        originalDDCBlueGain: Int? = nil,
        standbyMode: RemoteStandbyMode,
        recordedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.displayID = displayID
        self.originalMode = originalMode
        self.originalDDCBrightness = originalDDCBrightness
        self.originalDDCContrast = originalDDCContrast
        self.originalDDCRedGain = originalDDCRedGain
        self.originalDDCGreenGain = originalDDCGreenGain
        self.originalDDCBlueGain = originalDDCBlueGain
        self.standbyMode = standbyMode
        self.recordedAt = recordedAt
    }

    public var hasAnyDDCBaseline: Bool {
        originalDDCBrightness != nil
            || originalDDCContrast != nil
            || originalDDCRedGain != nil
            || originalDDCGreenGain != nil
            || originalDDCBlueGain != nil
    }

    public func withStandbyMode(_ nextMode: RemoteStandbyMode) -> RemoteRestoreBaseline {
        RemoteRestoreBaseline(
            displayID: displayID,
            originalMode: originalMode,
            originalDDCBrightness: originalDDCBrightness,
            originalDDCContrast: originalDDCContrast,
            originalDDCRedGain: originalDDCRedGain,
            originalDDCGreenGain: originalDDCGreenGain,
            originalDDCBlueGain: originalDDCBlueGain,
            standbyMode: nextMode,
            recordedAt: recordedAt
        )
    }
}

public enum RemoteRestoreDecision: Equatable {
    case noop
    case restoreDisplayOnlyKeepPrivacy(RemoteRestoreBaseline)
    case restoreAllAndClearState(RemoteRestoreBaseline)
}

// MARK: - RemoteRestoreStateStore（权限 0600，严守 GREEN_LOCK-1 绝不覆写原始基线）

public final class RemoteRestoreStateStore {
    public let fileURL: URL
    private let fileManager: FileManager
    private let lock = NSLock()

    public static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("ScreenClip", isDirectory: true)
            .appendingPathComponent("remote-restore-state.json", isDirectory: false)
    }

    public init(fileURL: URL = RemoteRestoreStateStore.defaultFileURL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
    }

    public func load() -> RemoteRestoreBaseline? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()
    }

    @discardableResult
    public func recordBaselineIfAbsent(_ candidate: RemoteRestoreBaseline) throws -> (baseline: RemoteRestoreBaseline, created: Bool) {
        lock.lock()
        defer { lock.unlock() }

        if let existing = loadLocked() {
            if existing.standbyMode != candidate.standbyMode {
                let updated = existing.withStandbyMode(candidate.standbyMode)
                try writeLocked(updated)
                return (updated, false)
            }
            return (existing, false)
        }

        try writeLocked(candidate)
        return (candidate, true)
    }

    @discardableResult
    public func updateStandbyMode(_ mode: RemoteStandbyMode) throws -> RemoteRestoreBaseline? {
        lock.lock()
        defer { lock.unlock() }

        guard let existing = loadLocked() else { return nil }
        let updated = existing.withStandbyMode(mode)
        try writeLocked(updated)
        return updated
    }

    public func decisionOnLayer2Exit(currentStandby: RemoteStandbyMode) -> RemoteRestoreDecision {
        lock.lock()
        let baseline = loadLocked()
        lock.unlock()

        guard let baseline else { return .noop }
        if currentStandby == .privacyKeepAwake {
            return .restoreDisplayOnlyKeepPrivacy(baseline)
        }
        return .restoreAllAndClearState(baseline)
    }

    public func pendingColdStartBaseline() -> RemoteRestoreBaseline? {
        load()
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        if fileManager.fileExists(atPath: fileURL.path) {
            try? fileManager.removeItem(at: fileURL)
        }
    }

    private func loadLocked() -> RemoteRestoreBaseline? {
        guard fileManager.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        return try? JSONDecoder().decode(RemoteRestoreBaseline.self, from: data)
    }

    private func writeLocked(_ baseline: RemoteRestoreBaseline) throws {
        let dir = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(baseline)
        try RemoteFileSecurity.writeRestrictedFile(data: data, to: fileURL, fileManager: fileManager)
    }
}

// MARK: - 安全落盘工具（权限 0600 原子写入）

public enum RemoteFileSecurity {
    public static func writeRestrictedFile(data: Data, to url: URL, fileManager: FileManager = .default) throws {
        let dir = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let tempURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        guard fileManager.createFile(atPath: tempURL.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw NSError(domain: "com.local.screenclip.remote.io", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建受限临时文件"])
        }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
        if fileManager.fileExists(atPath: url.path) {
            _ = try fileManager.replaceItemAt(url, withItemAt: tempURL)
        } else {
            try fileManager.moveItem(at: tempURL, to: url)
        }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// MARK: - 伴随服务 8 位配对码持久化存储（~/Library/Application Support/ScreenClip/companion-token，0600）

public final class HostCompanionTokenStore {
    public let fileURL: URL
    private let fileManager: FileManager

    public static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("ScreenClip", isDirectory: true)
            .appendingPathComponent("companion-token", isDirectory: false)
    }

    public init(fileURL: URL = HostCompanionTokenStore.defaultFileURL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
    }

    public func loadOrCreate() -> String {
        if let existing = readExisting(), existing.count >= 6 {
            return existing
        }
        let fresh = HostNetworkAddressHelper.generateCompanionToken(length: 8)
        try? save(fresh)
        return fresh
    }

    public func readExisting() -> String? {
        guard fileManager.fileExists(atPath: fileURL.path),
              let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    public func regenerate() throws -> String {
        let fresh = HostNetworkAddressHelper.generateCompanionToken(length: 8)
        try save(fresh)
        return fresh
    }

    public func save(_ token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        try RemoteFileSecurity.writeRestrictedFile(
            data: Data("\(trimmed)\n".utf8),
            to: fileURL,
            fileManager: fileManager
        )
    }
}

// MARK: - RemoteControlConfig & 持久化存储（极简化，0600）

public struct RemoteControlConfig: Codable, Equatable {
    public var companionPort: UInt16
    public var autoLaunchSunshine: Bool
    public var defaultDDCDim: Bool
    public var defaultBlackout: Bool
    public var standbyMode: RemoteStandbyMode
    /// 是否开启零紫点轻量待命模式（平时仅监听伴随端口 19450，0 录屏、0 紫点；手机点连接自动唤醒）
    public var lightweightStandbyEnabled: Bool
    /// 待命期间是否持有 PreventUserIdleSystemSleep（允许显示器息屏但不让系统网络睡死）
    public var preventSystemSleepInStandby: Bool
    /// 退出远程还原完成后是否自动锁屏并立即熄屏（仅手机正常断开触发，本机紧急退出绝不锁屏）
    public var lockAndSleepOnDisconnect: Bool

    public init(
        companionPort: UInt16 = 19450,
        autoLaunchSunshine: Bool = true,
        defaultDDCDim: Bool = false,
        defaultBlackout: Bool = false,
        standbyMode: RemoteStandbyMode = .off,
        lightweightStandbyEnabled: Bool = false,
        preventSystemSleepInStandby: Bool = true,
        lockAndSleepOnDisconnect: Bool = true
    ) {
        self.companionPort = companionPort
        self.autoLaunchSunshine = autoLaunchSunshine
        self.defaultDDCDim = defaultDDCDim
        self.defaultBlackout = defaultBlackout
        self.standbyMode = standbyMode
        self.lightweightStandbyEnabled = lightweightStandbyEnabled
        self.preventSystemSleepInStandby = preventSystemSleepInStandby
        self.lockAndSleepOnDisconnect = lockAndSleepOnDisconnect
    }

    private enum CodingKeys: String, CodingKey {
        case companionPort
        case autoLaunchSunshine
        case defaultDDCDim
        case defaultBlackout
        case standbyMode
        case lightweightStandbyEnabled
        case preventSystemSleepInStandby
        case lockAndSleepOnDisconnect
    }

    /// 兼容旧版 remote-config.json 缺省字段平滑解码
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.companionPort = try c.decodeIfPresent(UInt16.self, forKey: .companionPort) ?? 19450
        self.autoLaunchSunshine = try c.decodeIfPresent(Bool.self, forKey: .autoLaunchSunshine) ?? true
        self.defaultDDCDim = try c.decodeIfPresent(Bool.self, forKey: .defaultDDCDim) ?? false
        self.defaultBlackout = try c.decodeIfPresent(Bool.self, forKey: .defaultBlackout) ?? false
        self.standbyMode = try c.decodeIfPresent(RemoteStandbyMode.self, forKey: .standbyMode) ?? .off
        self.lightweightStandbyEnabled = try c.decodeIfPresent(Bool.self, forKey: .lightweightStandbyEnabled) ?? false
        self.preventSystemSleepInStandby = try c.decodeIfPresent(Bool.self, forKey: .preventSystemSleepInStandby) ?? true
        self.lockAndSleepOnDisconnect = try c.decodeIfPresent(Bool.self, forKey: .lockAndSleepOnDisconnect) ?? true
    }
}

public final class RemoteControlConfigStore {
    public let fileURL: URL
    private let fileManager: FileManager

    public static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("ScreenClip", isDirectory: true)
            .appendingPathComponent("remote-config.json", isDirectory: false)
    }

    public init(fileURL: URL = RemoteControlConfigStore.defaultFileURL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
    }

    public func load() -> RemoteControlConfig {
        guard fileManager.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let config = try? JSONDecoder().decode(RemoteControlConfig.self, from: data) else {
            return RemoteControlConfig()
        }
        return config
    }

    public func save(_ config: RemoteControlConfig) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try RemoteFileSecurity.writeRestrictedFile(data: data, to: fileURL, fileManager: fileManager)
    }
}

// MARK: - Host <-> Helper NDJSON IPC 消息模型（与 HelperCore.swift 100% 字段对齐，零 WebRTC）

public struct HostToHelperMessage: Codable, Equatable {
    public let type: String
    public let companionPort: UInt16?
    public let companionToken: String?
    public let enableSunshine: Bool?
    public let defaultDDCDim: Bool?
    public let defaultBlackout: Bool?
    public let hostPID: Int32?
    public let restoreStatePath: String?
    public let standbyMode: RemoteStandbyMode?
    public let standbyModeEnabled: Bool?
    public let preventSystemSleepInStandby: Bool?
    public let lockAndSleepOnDisconnect: Bool?
    public let pin: String?
    public let ddcDim: Bool?
    public let blackout: Bool?
    public let preset: String?
    public let width: Int?
    public let height: Int?
    public let keepPrivacyShell: Bool?
    public let reason: String?

    public init(
        type: String,
        companionPort: UInt16? = nil,
        companionToken: String? = nil,
        enableSunshine: Bool? = nil,
        defaultDDCDim: Bool? = nil,
        defaultBlackout: Bool? = nil,
        hostPID: Int32? = nil,
        restoreStatePath: String? = nil,
        standbyMode: RemoteStandbyMode? = nil,
        standbyModeEnabled: Bool? = nil,
        preventSystemSleepInStandby: Bool? = nil,
        lockAndSleepOnDisconnect: Bool? = nil,
        pin: String? = nil,
        ddcDim: Bool? = nil,
        blackout: Bool? = nil,
        preset: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        keepPrivacyShell: Bool? = nil,
        reason: String? = nil
    ) {
        self.type = type
        self.companionPort = companionPort
        self.companionToken = companionToken
        self.enableSunshine = enableSunshine
        self.defaultDDCDim = defaultDDCDim
        self.defaultBlackout = defaultBlackout
        self.hostPID = hostPID
        self.restoreStatePath = restoreStatePath
        self.standbyMode = standbyMode
        self.standbyModeEnabled = standbyModeEnabled
        self.preventSystemSleepInStandby = preventSystemSleepInStandby
        self.lockAndSleepOnDisconnect = lockAndSleepOnDisconnect
        self.pin = pin
        self.ddcDim = ddcDim
        self.blackout = blackout
        self.preset = preset
        self.width = width
        self.height = height
        self.keepPrivacyShell = keepPrivacyShell
        self.reason = reason
    }
}

public struct HelperToHostMessage: Codable, Equatable {
    public let type: String
    public let pid: Int32?
    public let version: String?
    public let companionPort: UInt16?
    public let companionToken: String?
    public let lanIP: String?
    public let tailscaleIP: String?
    public let sunshineInstalled: Bool?
    public let sunshineRunning: Bool?
    public let sunshinePermissionMissing: Bool?
    public let sunshinePID: Int32?
    public let displayPreset: String?
    public let displayWidth: Int?
    public let displayHeight: Int?
    public let ddcSupported: Bool?
    public let ddcDimmed: Bool?
    public let displayBrightness: Int?
    public let blackoutEnabled: Bool?
    public let virtualPortrait: Bool?
    public let standbyModeEnabled: Bool?
    public let headlessVirtualActive: Bool?
    public let onlineDisplayCount: Int?
    public let axTrusted: Bool?
    public let ok: Bool?
    public let action: String?
    public let hotkeyId: String?
    public let text: String?
    public let code: String?
    public let message: String?
    public let fatal: Bool?
    public let reason: String?
    public let restoredResolution: Bool?
    public let keptPrivacyShell: Bool?

    public init(
        type: String,
        pid: Int32? = nil,
        version: String? = nil,
        companionPort: UInt16? = nil,
        companionToken: String? = nil,
        lanIP: String? = nil,
        tailscaleIP: String? = nil,
        sunshineInstalled: Bool? = nil,
        sunshineRunning: Bool? = nil,
        sunshinePermissionMissing: Bool? = nil,
        sunshinePID: Int32? = nil,
        displayPreset: String? = nil,
        displayWidth: Int? = nil,
        displayHeight: Int? = nil,
        ddcSupported: Bool? = nil,
        ddcDimmed: Bool? = nil,
        displayBrightness: Int? = nil,
        blackoutEnabled: Bool? = nil,
        virtualPortrait: Bool? = nil,
        standbyModeEnabled: Bool? = nil,
        headlessVirtualActive: Bool? = nil,
        onlineDisplayCount: Int? = nil,
        axTrusted: Bool? = nil,
        ok: Bool? = nil,
        action: String? = nil,
        hotkeyId: String? = nil,
        text: String? = nil,
        code: String? = nil,
        message: String? = nil,
        fatal: Bool? = nil,
        reason: String? = nil,
        restoredResolution: Bool? = nil,
        keptPrivacyShell: Bool? = nil
    ) {
        self.type = type
        self.pid = pid
        self.version = version
        self.companionPort = companionPort
        self.companionToken = companionToken
        self.lanIP = lanIP
        self.tailscaleIP = tailscaleIP
        self.sunshineInstalled = sunshineInstalled
        self.sunshineRunning = sunshineRunning
        self.sunshinePermissionMissing = sunshinePermissionMissing
        self.sunshinePID = sunshinePID
        self.displayPreset = displayPreset
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.ddcSupported = ddcSupported
        self.ddcDimmed = ddcDimmed
        self.displayBrightness = displayBrightness
        self.blackoutEnabled = blackoutEnabled
        self.virtualPortrait = virtualPortrait
        self.standbyModeEnabled = standbyModeEnabled
        self.headlessVirtualActive = headlessVirtualActive
        self.onlineDisplayCount = onlineDisplayCount
        self.axTrusted = axTrusted
        self.ok = ok
        self.action = action
        self.hotkeyId = hotkeyId
        self.text = text
        self.code = code
        self.message = message
        self.fatal = fatal
        self.reason = reason
        self.restoredResolution = restoredResolution
        self.keptPrivacyShell = keptPrivacyShell
    }
}

public enum RemoteNDJSONCodec {
    public static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        var data = try JSONEncoder().encode(value)
        data.append(0x0A)
        return data
    }

    public static func decodeLine<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}

// MARK: - 连按 3 次 Esc 紧急撤幕纯逻辑检测器（禁止任意键解除，2.0s 宽松窗口）

public struct TripleEscapeDetector {
    public let windowSeconds: TimeInterval
    private var timestamps: [TimeInterval] = []

    public init(windowSeconds: TimeInterval = 2.0) {
        self.windowSeconds = max(0.3, windowSeconds)
    }

    public var currentCount: Int {
        timestamps.count
    }

    public mutating func recordKeyDownWithProgress(keyCode: UInt16, at now: TimeInterval) -> (triggered: Bool, count: Int) {
        guard keyCode == 53 else {
            timestamps.removeAll()
            return (false, 0)
        }
        timestamps = timestamps.filter { now - $0 <= windowSeconds }
        timestamps.append(now)
        if timestamps.count >= 3 {
            timestamps.removeAll()
            return (true, 3)
        }
        return (false, timestamps.count)
    }

    public mutating func recordKeyDown(keyCode: UInt16, at now: TimeInterval) -> Bool {
        recordKeyDownWithProgress(keyCode: keyCode, at: now).triggered
    }

    public mutating func reset() {
        timestamps.removeAll()
    }
}
