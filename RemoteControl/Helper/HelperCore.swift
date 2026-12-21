import Foundation
import CoreGraphics
import Security

// MARK: - 常量与标准错误文案

public enum HelperConstants {
    public static let version = "2.0.0"
    public static let defaultCompanionPort: UInt16 = 19450
    public static let defaultHostName = "ScreenClip-Mac"
    public static let screenLockedErrorCode = "screen_locked"
    public static let screenLockedMessage = "Mac 当前处于锁屏状态，请在手机端使用面容 ID 加密解锁，或在电脑解锁后重试"
    public static let defaultLandscapeLogicalWidth = 1152
    public static let defaultLandscapeLogicalHeight = 648
    public static let defaultLandscapeRefreshRate = 60.0
    public static let defaultPortraitLogicalWidth = 1680
    public static let defaultPortraitLogicalHeight = 945
    public static let portraitVirtualLogicalWidth = 540
    public static let portraitVirtualLogicalHeight = 1170
    public static let portraitVirtualPixelWidth = 1080
    public static let portraitVirtualPixelHeight = 2340
}

// MARK: - 1. UnicodeChunker（<=16 UTF-16 码元分块，严禁截断代理对）

public enum UnicodeChunker {
    @inline(__always)
    public static func isHighSurrogate(_ unit: UInt16) -> Bool {
        unit >= 0xD800 && unit <= 0xDBFF
    }

    @inline(__always)
    public static func isLowSurrogate(_ unit: UInt16) -> Bool {
        unit >= 0xDC00 && unit <= 0xDFFF
    }

    /// 将任意字符串切分为 UTF-16 码元块，每块长度严格 <= maxUTF16CodeUnits（默认 16），
    /// 且绝不在高代理与低代理之间截断（保护 Emoji / 罕见 CJK 扩展汉字）。
    public static func chunk(_ text: String, maxUTF16CodeUnits: Int = 16) -> [[UInt16]] {
        guard !text.isEmpty else { return [] }
        let limit = max(2, maxUTF16CodeUnits)
        let units = Array(text.utf16)
        var chunks: [[UInt16]] = []
        chunks.reserveCapacity((units.count + limit - 1) / limit)

        var offset = 0
        while offset < units.count {
            var end = min(offset + limit, units.count)
            if end < units.count && end > offset {
                let lastUnit = units[end - 1]
                let nextUnit = units[end]
                if isHighSurrogate(lastUnit) && isLowSurrogate(nextUnit) {
                    end -= 1
                }
            }
            if end == offset {
                end = min(offset + 2, units.count)
            }
            chunks.append(Array(units[offset..<end]))
            offset = end
        }
        return chunks
    }

    public static func chunkStrings(_ text: String, maxUTF16CodeUnits: Int = 16) -> [String] {
        chunk(text, maxUTF16CodeUnits: maxUTF16CodeUnits).map { String(utf16CodeUnits: $0, count: $0.count) }
    }

    public static func containsIsolatedSurrogate(_ units: [UInt16]) -> Bool {
        var i = 0
        while i < units.count {
            let u = units[i]
            if isHighSurrogate(u) {
                if i + 1 < units.count && isLowSurrogate(units[i + 1]) {
                    i += 2
                    continue
                }
                return true
            } else if isLowSurrogate(u) {
                return true
            }
            i += 1
        }
        return false
    }
}

// MARK: - 2. W3CKeyMap（W3C KeyboardEvent code -> macOS CGKeyCode + 高危键拦截）

public enum W3CKeyMap {
    private static let codeTable: [String: CGKeyCode] = [
        // 字母键 A-Z
        "KeyA": 0x00, "KeyS": 0x01, "KeyD": 0x02, "KeyF": 0x03,
        "KeyH": 0x04, "KeyG": 0x05, "KeyZ": 0x06, "KeyX": 0x07,
        "KeyC": 0x08, "KeyV": 0x09, "KeyB": 0x0B, "KeyQ": 0x0C,
        "KeyW": 0x0D, "KeyE": 0x0E, "KeyR": 0x0F, "KeyY": 0x10,
        "KeyT": 0x11, "KeyO": 0x1F, "KeyU": 0x20, "KeyI": 0x22,
        "KeyP": 0x23, "KeyL": 0x25, "KeyJ": 0x26, "KeyK": 0x28,
        "KeyN": 0x2D, "KeyM": 0x2E,

        // 主键盘数字 0-9
        "Digit1": 0x12, "Digit2": 0x13, "Digit3": 0x14, "Digit4": 0x15,
        "Digit6": 0x16, "Digit5": 0x17, "Digit9": 0x19, "Digit7": 0x1A,
        "Digit8": 0x1C, "Digit0": 0x1D,

        // 标点与符号
        "Equal": 0x18, "Minus": 0x1B, "BracketRight": 0x1E, "BracketLeft": 0x21,
        "Quote": 0x27, "Semicolon": 0x29, "Backslash": 0x2A, "Comma": 0x2B,
        "Slash": 0x2C, "Period": 0x2F, "Backquote": 0x32, "IntlBackslash": 0x0A,

        // 编辑与控制键
        "Enter": 0x24, "Return": 0x24,
        "Tab": 0x30,
        "Space": 0x31,
        "Backspace": 0x33,
        "Escape": 0x35, "Esc": 0x35,
        "Delete": 0x75, "ForwardDelete": 0x75,
        "Help": 0x72, "Insert": 0x72,
        "Home": 0x73, "PageUp": 0x74, "End": 0x77, "PageDown": 0x79,

        // 方向键
        "ArrowLeft": 0x7B, "ArrowRight": 0x7C, "ArrowDown": 0x7D, "ArrowUp": 0x7E,

        // 功能键 F1-F20
        "F1": 0x7A, "F2": 0x78, "F3": 0x63, "F4": 0x76,
        "F5": 0x60, "F6": 0x61, "F7": 0x62, "F8": 0x64,
        "F9": 0x65, "F10": 0x6D, "F11": 0x67, "F12": 0x6F,
        "F13": 0x69, "F14": 0x6B, "F15": 0x71, "F16": 0x6A,
        "F17": 0x40, "F18": 0x4F, "F19": 0x50, "F20": 0x5A,

        // 修饰键
        "MetaLeft": 0x37, "CommandLeft": 0x37, "OSLeft": 0x37,
        "MetaRight": 0x36, "CommandRight": 0x36, "OSRight": 0x36,
        "ShiftLeft": 0x38, "ShiftRight": 0x3C,
        "CapsLock": 0x39,
        "AltLeft": 0x3A, "OptionLeft": 0x3A,
        "AltRight": 0x3D, "OptionRight": 0x3D,
        "ControlLeft": 0x3B, "ControlRight": 0x3E,
        "Fn": 0x3F, "Function": 0x3F,

        // 小键盘
        "NumpadDecimal": 0x41, "NumpadMultiply": 0x43, "NumpadAdd": 0x45,
        "NumLock": 0x47, "NumpadDivide": 0x4B, "NumpadEnter": 0x4C,
        "NumpadSubtract": 0x4E, "NumpadEqual": 0x51,
        "Numpad0": 0x52, "Numpad1": 0x53, "Numpad2": 0x54, "Numpad3": 0x55,
        "Numpad4": 0x56, "Numpad5": 0x57, "Numpad6": 0x58, "Numpad7": 0x59,
        "Numpad8": 0x5B, "Numpad9": 0x5C,

        // 媒体音量键
        "AudioVolumeUp": 0x48, "AudioVolumeDown": 0x49, "AudioVolumeMute": 0x4A
    ]

    private static let blockedSingleCodes: Set<String> = [
        "power", "sleep", "suspend", "wakeup", "wake",
        "eject", "mediaeject", "lockscreen", "screenlock",
        "shutdown", "restart", "logout", "touchid"
    ]

    public static func keyCode(for code: String) -> CGKeyCode? {
        if let exact = codeTable[code] {
            return exact
        }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exactTrimmed = codeTable[trimmed] {
            return exactTrimmed
        }
        switch trimmed.lowercased() {
        case "enter", "return": return codeTable["Enter"]
        case "tab": return codeTable["Tab"]
        case "space": return codeTable["Space"]
        case "backspace": return codeTable["Backspace"]
        case "esc", "escape": return codeTable["Escape"]
        case "delete", "forwarddelete": return codeTable["Delete"]
        case "left", "arrowleft": return codeTable["ArrowLeft"]
        case "right", "arrowright": return codeTable["ArrowRight"]
        case "up", "arrowup": return codeTable["ArrowUp"]
        case "down", "arrowdown": return codeTable["ArrowDown"]
        default: break
        }
        if trimmed.count == 1, let ch = trimmed.first {
            if ch >= "a" && ch <= "z" {
                return codeTable["Key\(ch.uppercased())"]
            }
            if ch >= "A" && ch <= "Z" {
                return codeTable["Key\(ch)"]
            }
            if ch >= "0" && ch <= "9" {
                return codeTable["Digit\(ch)"]
            }
            switch ch {
            case " ": return codeTable["Space"]
            case "-": return codeTable["Minus"]
            case "=": return codeTable["Equal"]
            case "[": return codeTable["BracketLeft"]
            case "]": return codeTable["BracketRight"]
            case "\\": return codeTable["Backslash"]
            case ";": return codeTable["Semicolon"]
            case "'": return codeTable["Quote"]
            case "`": return codeTable["Backquote"]
            case ",": return codeTable["Comma"]
            case ".": return codeTable["Period"]
            case "/": return codeTable["Slash"]
            default: break
            }
        }
        return nil
    }

    public static func eventFlags(from modifiers: [String]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for raw in modifiers {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cmd", "command", "meta", "super", "⌘":
                flags.insert(.maskCommand)
            case "shift", "⇧":
                flags.insert(.maskShift)
            case "ctrl", "control", "⌃":
                flags.insert(.maskControl)
            case "alt", "opt", "option", "⌥":
                flags.insert(.maskAlternate)
            case "fn", "function":
                flags.insert(.maskSecondaryFn)
            case "caps", "capslock":
                flags.insert(.maskAlphaShift)
            default:
                break
            }
        }
        return flags
    }

    public static func isBlockedSystemShortcut(code: String, modifiers: [String] = []) -> Bool {
        let normalizedCode = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if blockedSingleCodes.contains(normalizedCode) {
            return true
        }
        let flags = eventFlags(from: modifiers)
        let isQ = (normalizedCode == "keyq" || normalizedCode == "q")
        if isQ && flags.contains(.maskControl) && flags.contains(.maskCommand) {
            return true
        }
        if isQ && flags.contains(.maskShift) && flags.contains(.maskCommand) {
            return true
        }
        return false
    }

    public static func splitKeyCombo(_ keys: [String]) -> (code: String, modifiers: [String])? {
        var modifiers: [String] = []
        var primaryCode: String?

        for raw in keys {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            switch trimmed.lowercased() {
            case "metaleft", "metaright", "commandleft", "commandright", "osleft", "osright", "cmd", "command", "meta":
                if !modifiers.contains("cmd") { modifiers.append("cmd") }
            case "shiftleft", "shiftright", "shift":
                if !modifiers.contains("shift") { modifiers.append("shift") }
            case "controlleft", "controlright", "ctrl", "control":
                if !modifiers.contains("ctrl") { modifiers.append("ctrl") }
            case "altleft", "altright", "optionleft", "optionright", "alt", "opt", "option":
                if !modifiers.contains("alt") { modifiers.append("alt") }
            case "fn", "function":
                if !modifiers.contains("fn") { modifiers.append("fn") }
            default:
                primaryCode = trimmed
            }
        }

        guard let code = primaryCode else { return nil }
        return (code, modifiers)
    }

    private static let hostIPCActions: Set<String> = [
        "screenclip_clipboard", "clipboard",
        "sticky_notes", "screenclip_notes",
        "capture", "screenclip_capture",
        "translate", "screenclip_translate",
        "host_hotkey"
    ]

    public static func isHostIPCAction(_ rawAction: String) -> Bool {
        let normalized = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        return hostIPCActions.contains(normalized)
    }

    public static func isScreenClipClipboardHotkey(code: String, modifiers: [String]) -> Bool {
        let normalizedCode = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedCode == "keyv" || normalizedCode == "v" else { return false }
        let flags = eventFlags(from: modifiers)
        return flags.contains(.maskShift)
            && flags.contains(.maskCommand)
            && !flags.contains(.maskControl)
            && !flags.contains(.maskAlternate)
    }
}

// MARK: - 3. CompanionResolutionOption（8 档 16:9 物理 HiDPI 白名单，与 iOS 办公壳 100% 对齐）

public struct CompanionResolutionOption: Codable, Equatable, Hashable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var label: String { "\(width)x\(height)" }

    /// 严格与伴随 API `/api/status` 契约一致的 8 档 16:9 分辨率白名单
    public static let whitelist: [CompanionResolutionOption] = [
        CompanionResolutionOption(width: 1152, height: 648),
        CompanionResolutionOption(width: 1280, height: 720),
        CompanionResolutionOption(width: 1440, height: 810),
        CompanionResolutionOption(width: 1536, height: 864),
        CompanionResolutionOption(width: 1680, height: 945),
        CompanionResolutionOption(width: 1920, height: 1080),
        CompanionResolutionOption(width: 2048, height: 1152),
        CompanionResolutionOption(width: 2560, height: 1440)
    ]

    public static let defaultLandscape = CompanionResolutionOption(width: 1152, height: 648)
    public static let defaultPortrait = CompanionResolutionOption(width: 1680, height: 945)

    public static var whitelistLabels: [String] {
        whitelist.map(\.label)
    }

    /// 严格校验客户端自定义分辨率，仅放行白名单内合法 16:9 档位（兼容历史 1504x846 / 1600x900 / 2304x1296）
    public static func validated(width: Int?, height: Int?) -> CompanionResolutionOption? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        if let exact = whitelist.first(where: { $0.width == width && $0.height == height }) {
            return exact
        }
        let extendedAllowed: [(Int, Int)] = [(1504, 846), (1600, 900), (2304, 1296)]
        if extendedAllowed.contains(where: { $0.0 == width && $0.1 == height }) {
            return CompanionResolutionOption(width: width, height: height)
        }
        return nil
    }
}

/// 兼容旧名别名，保持 DisplayAndPrivacy 等引用稳定
public typealias PortraitResolutionOption = CompanionResolutionOption

// MARK: - 4. CompanionTokenStore 与 CompanionAuthLimiter（8 位配对码 0600 持久化 + 10 次失败限流）

public enum CompanionTokenGenerator {
    /// 8 位易读大写字母数字（剔除 0/O/1/I）
    public static func generate(length: Int = 8) -> String {
        let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
        let count = max(6, length)
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }

    /// 恒定时间字符串比对，防时序侧信道泄露 token
    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard !ab.isEmpty, ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= (ab[i] ^ bb[i])
        }
        return diff == 0
    }
}

public final class CompanionTokenStore {
    public let fileURL: URL
    private let fileManager: FileManager

    public static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("ScreenClip", isDirectory: true)
            .appendingPathComponent("companion-token", isDirectory: false)
    }

    public init(fileURL: URL = CompanionTokenStore.defaultFileURL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
    }

    /// 读取持久化 token；不存在或非法则自动生成并按 0600 落盘
    public func loadOrCreate() -> String {
        if let existing = readExisting(), existing.count >= 6 {
            return existing
        }
        let fresh = CompanionTokenGenerator.generate(length: 8)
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

    public func regenerate() throws -> String {
        let fresh = CompanionTokenGenerator.generate(length: 8)
        try save(fresh)
        return fresh
    }

    public func save(_ token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let dir = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let data = Data("\(trimmed)\n".utf8)
        let tempURL = dir.appendingPathComponent(".companion-token.tmp-\(UUID().uuidString)")
        guard fileManager.createFile(atPath: tempURL.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw NSError(domain: "com.local.screenclip.companion.token", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建 companion-token 文件"])
        }
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
        if fileManager.fileExists(atPath: fileURL.path) {
            _ = try fileManager.replaceItemAt(fileURL, withItemAt: tempURL)
        } else {
            try fileManager.moveItem(at: tempURL, to: fileURL)
        }
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

public enum CompanionAuthResult: Equatable {
    case authorized
    case unauthorized(remainingAttempts: Int)
    case rateLimited(retryAfterSeconds: Int)
}

/// 伴随 HTTP 服务鉴权与防爆破限流器（连续错 10 次触发临时冷却限流）
public final class CompanionAuthLimiter {
    public let maxFailedAttempts: Int
    public let lockoutDurationSeconds: TimeInterval

    private let lock = NSLock()
    private var currentToken: String
    private var failedAttempts: Int = 0
    private var lockedUntil: TimeInterval = 0

    public init(token: String, maxFailedAttempts: Int = 10, lockoutDurationSeconds: TimeInterval = 60.0) {
        self.currentToken = token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.maxFailedAttempts = max(1, maxFailedAttempts)
        self.lockoutDurationSeconds = max(1.0, lockoutDurationSeconds)
    }

    public var token: String {
        lock.lock()
        defer { lock.unlock() }
        return currentToken
    }

    public func updateToken(_ newToken: String) {
        lock.lock()
        defer { lock.unlock() }
        currentToken = newToken.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        failedAttempts = 0
        lockedUntil = 0
    }

    public func verify(headerToken: String?, now: TimeInterval = Date().timeIntervalSince1970) -> CompanionAuthResult {
        lock.lock()
        defer { lock.unlock() }

        if lockedUntil > now {
            let remaining = max(1, Int((lockedUntil - now).rounded(.up)))
            return .rateLimited(retryAfterSeconds: remaining)
        }
        if lockedUntil > 0 && now >= lockedUntil {
            lockedUntil = 0
            failedAttempts = 0
        }

        let provided = (headerToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if CompanionTokenGenerator.constantTimeEquals(provided, currentToken) {
            failedAttempts = 0
            lockedUntil = 0
            return .authorized
        }

        failedAttempts += 1
        if failedAttempts >= maxFailedAttempts {
            lockedUntil = now + lockoutDurationSeconds
            failedAttempts = 0
            return .rateLimited(retryAfterSeconds: Int(lockoutDurationSeconds.rounded(.up)))
        }
        return .unauthorized(remainingAttempts: maxFailedAttempts - failedAttempts)
    }
}

// MARK: - 5. 显示模式、待命态与持久化恢复基线模型（严守 GREEN_LOCK-1）

public enum StandbyModeKind: String, Codable, Equatable {
    case off = "off"
    case screenOffGuard = "screen_off_guard"
    case privacyKeepAwake = "privacy_keep_awake"
}

public enum SessionEndReason: String, Codable, Equatable {
    case clientRequested = "client_requested"
    case clientEnded = "client_ended"
    case hostShutdown = "host_shutdown"
    case screenLocked = "screen_locked"
    case hostDisconnected = "host_disconnected"
    case signalTerminated = "signal_terminated"
    case fatalError = "fatal_error"
}

public struct DisplayModeSpec: Codable, Equatable {
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshRate: Double
    public let isHiDPI: Bool

    public init(width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refreshRate: Double, isHiDPI: Bool) {
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.isHiDPI = isHiDPI
    }
}

/// 对应 ~/Library/Application Support/ScreenClip/remote-restore-state.json 原始工作基线（兼容历史缺省字段）
public struct RestoreBaselineState: Codable, Equatable {
    public let displayID: UInt32
    public let originalMode: DisplayModeSpec
    public let originalDDCBrightness: Int?
    public let originalDDCContrast: Int?
    public let originalDDCRedGain: Int?
    public let originalDDCGreenGain: Int?
    public let originalDDCBlueGain: Int?
    public let standbyMode: StandbyModeKind
    public let recordedAt: TimeInterval

    public init(
        displayID: UInt32,
        originalMode: DisplayModeSpec,
        originalDDCBrightness: Int?,
        originalDDCContrast: Int? = nil,
        originalDDCRedGain: Int? = nil,
        originalDDCGreenGain: Int? = nil,
        originalDDCBlueGain: Int? = nil,
        standbyMode: StandbyModeKind,
        recordedAt: TimeInterval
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
}

// MARK: - 7. 伴随 API JSON 契约模型（与 iOS 办公壳 100% 字节级对齐）

public struct CompanionStatusResponse: Codable, Equatable {
    public let ok: Bool
    public let sunshineRunning: Bool
    public let sunshineInstalled: Bool
    public let sunshinePermissionMissing: Bool?
    public let accessibilityGranted: Bool?
    public let speechAvailable: Bool?
    public let displayPreset: String
    public let ddcDimmed: Bool
    public let blackoutEnabled: Bool
    public let brightness: Int?
    public let virtualPortrait: Bool
    public let cursorHiddenInStream: Bool?
    public let standbyMode: Bool?
    public let headlessVirtualActive: Bool?
    public let onlineDisplayCount: Int?
    public let screenLocked: Bool?
    public let unlockSupported: Bool?
    public let publicIPv6: String?
    public let streamAudioEnabled: Bool?
    public let resolutions: [String]
    public let hostName: String

    public init(
        ok: Bool = true,
        sunshineRunning: Bool,
        sunshineInstalled: Bool,
        sunshinePermissionMissing: Bool? = nil,
        accessibilityGranted: Bool? = nil,
        speechAvailable: Bool? = nil,
        displayPreset: String,
        ddcDimmed: Bool,
        blackoutEnabled: Bool,
        brightness: Int? = nil,
        virtualPortrait: Bool,
        cursorHiddenInStream: Bool? = nil,
        standbyMode: Bool? = nil,
        headlessVirtualActive: Bool? = nil,
        onlineDisplayCount: Int? = nil,
        screenLocked: Bool? = nil,
        unlockSupported: Bool? = nil,
        publicIPv6: String? = nil,
        streamAudioEnabled: Bool? = nil,
        resolutions: [String] = CompanionResolutionOption.whitelistLabels,
        hostName: String = HelperConstants.defaultHostName
    ) {
        self.ok = ok
        self.sunshineRunning = sunshineRunning
        self.sunshineInstalled = sunshineInstalled
        self.sunshinePermissionMissing = sunshinePermissionMissing
        self.accessibilityGranted = accessibilityGranted
        self.speechAvailable = speechAvailable
        self.displayPreset = displayPreset
        self.ddcDimmed = ddcDimmed
        self.blackoutEnabled = blackoutEnabled
        self.brightness = brightness
        self.virtualPortrait = virtualPortrait
        self.cursorHiddenInStream = cursorHiddenInStream
        self.standbyMode = standbyMode
        self.headlessVirtualActive = headlessVirtualActive
        self.onlineDisplayCount = onlineDisplayCount
        self.screenLocked = screenLocked
        self.unlockSupported = unlockSupported
        self.publicIPv6 = publicIPv6
        self.streamAudioEnabled = streamAudioEnabled
        self.resolutions = resolutions
        self.hostName = hostName
    }
}

public struct CompanionUnlockChallengeResponse: Codable, Equatable {
    public let ok: Bool
    public let challengeId: String
    public let nonceBase64: String
    public let expiresInSeconds: Int

    public init(ok: Bool = true, challengeId: String, nonceBase64: String, expiresInSeconds: Int = 30) {
        self.ok = ok
        self.challengeId = challengeId
        self.nonceBase64 = nonceBase64
        self.expiresInSeconds = expiresInSeconds
    }
}

public struct CompanionUnlockRequest: Codable, Equatable {
    public let challengeId: String
    public let ciphertextBase64: String

    public init(challengeId: String, ciphertextBase64: String) {
        self.challengeId = challengeId
        self.ciphertextBase64 = ciphertextBase64
    }
}

public struct CompanionWakeRequest: Codable, Equatable {
    public let preset: String?
    public let width: Int?
    public let height: Int?
    public let ddcDim: Bool?
    public let streamAudio: Bool?
    public let idleTimeoutMinutes: Int?

    public init(
        preset: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        ddcDim: Bool? = nil,
        streamAudio: Bool? = nil,
        idleTimeoutMinutes: Int? = nil
    ) {
        self.preset = preset
        self.width = width
        self.height = height
        self.ddcDim = ddcDim
        self.streamAudio = streamAudio
        self.idleTimeoutMinutes = idleTimeoutMinutes
    }
}

public struct CompanionAudioRequest: Codable, Equatable {
    public let streamAudio: Bool

    public init(streamAudio: Bool) {
        self.streamAudio = streamAudio
    }
}

public struct CompanionResolutionRequest: Codable, Equatable {
    public let preset: String
    public let width: Int?
    public let height: Int?

    public init(preset: String, width: Int? = nil, height: Int? = nil) {
        self.preset = preset
        self.width = width
        self.height = height
    }
}

public struct CompanionSpaceRequest: Codable, Equatable {
    public let direction: String

    public init(direction: String) {
        self.direction = direction
    }
}

public struct CompanionScrollRequest: Codable, Equatable {
    public let dy: Double
    public let dx: Double?

    public init(dy: Double, dx: Double? = nil) {
        self.dy = dy
        self.dx = dx
    }
}

public struct CompanionMouseRequest: Codable, Equatable {
    public let action: String

    public init(action: String) {
        self.action = action
    }
}

public struct CompanionKeyRequest: Codable, Equatable {
    public let action: String
    public let count: Int?
    public let text: String?
    public let key: String?
    public let modifiers: [String]?

    public init(
        action: String,
        count: Int? = nil,
        text: String? = nil,
        key: String? = nil,
        modifiers: [String]? = nil
    ) {
        self.action = action
        self.count = count
        self.text = text
        self.key = key
        self.modifiers = modifiers
    }
}

public struct CompanionPrivacyRequest: Codable, Equatable {
    public let ddcDim: Bool?
    public let blackout: Bool?
    public let brightness: Int?

    public init(ddcDim: Bool? = nil, blackout: Bool? = nil, brightness: Int? = nil) {
        self.ddcDim = ddcDim
        self.blackout = blackout
        self.brightness = brightness
    }
}

public struct CompanionDisconnectRequest: Codable, Equatable {
    public let stopRemote: Bool?
    public let graceSeconds: Double?

    public init(stopRemote: Bool? = nil, graceSeconds: Double? = nil) {
        self.stopRemote = stopRemote
        self.graceSeconds = graceSeconds
    }
}

public struct CompanionSunshinePINRequest: Codable, Equatable {
    public let pin: String

    public init(pin: String) {
        self.pin = pin
    }
}

public struct CompanionVoiceEndResponse: Codable, Equatable {
    public let ok: Bool
    public let text: String
    public let charCount: Int
    public let error: String?
    public let message: String?

    public init(ok: Bool, text: String, error: String? = nil, message: String? = nil) {
        self.ok = ok
        self.text = text
        // 严格按 Swift String.count 字符簇计数，保护 Emoji 不多删
        self.charCount = text.count
        self.error = error
        self.message = message
    }
}

// MARK: - 8. Host <-> Helper NDJSON IPC 协议（轻量化，零 WebRTC）

public struct HostToHelperIPCMessage: Codable, Equatable {
    public let type: String
    public let companionPort: UInt16?
    public let companionToken: String?
    public let enableSunshine: Bool?
    public let defaultDDCDim: Bool?
    public let defaultBlackout: Bool?
    public let hostPID: Int32?
    public let restoreStatePath: String?
    public let standbyMode: StandbyModeKind?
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
        standbyMode: StandbyModeKind? = nil,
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

public struct HelperToHostIPCMessage: Codable, Equatable {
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

public enum NDJSONCodec {
    public static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        var data = try JSONEncoder().encode(value)
        data.append(0x0A)
        return data
    }

    public static func decodeLine<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}
