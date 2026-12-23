import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import CryptoKit
import Network
import Security
import Darwin

// MARK: - 网络地址探测（局域网 IPv4 + Tailscale 5G CGNAT 100.64.0.0/10）

public enum CompanionNetworkHelper {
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
            if isUp && !isLoopback,
               let sa = current.pointee.ifa_addr,
               sa.pointee.sa_family == UInt8(AF_INET) {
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

    /// 探测 Tailscale 虚拟内网 IPv4（utun 接口上位于 100.64.0.0/10 网段的地址）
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

    /// 判断 IPv4 是否位于 RFC 6598 Tailscale CGNAT 网段（100.64.0.0 - 100.127.255.255）
    public static func isTailscaleCGNAT(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }

    /// 19450 伴随服务极简来源 IP 白名单：仅放行 Loopback、RFC1918 局域网、Tailscale CGNAT/ULA 与链路本地；
    /// 其余全部公网 IPv4 / 公网 IPv6 一律拒绝，防止公网扫描打爆鉴权限流配额。
    public static func isAllowedCompanionSourceIP(_ rawIP: String) -> Bool {
        let trimmed = rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let noScope = trimmed.split(separator: "%", maxSplits: 1).first.map(String.init) ?? trimmed
        let lower = noScope.lowercased()
        let candidate = lower.hasPrefix("::ffff:") ? String(lower.dropFirst(7)) : lower

        // 1) IPv4 校验（POSIX inet_pton 严格校验合法 4 字节）
        var v4 = in_addr()
        if candidate.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            let bytes = withUnsafeBytes(of: v4.s_addr) { Array($0) }
            guard bytes.count == 4 else { return false }
            return isAllowedIPv4Bytes(bytes[0], bytes[1], bytes[2], bytes[3])
        }

        // 2) IPv6 校验（自动兼容缩写、展开及十六进制 IPv4-mapped 形式）
        var v6 = in6_addr()
        if lower.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            guard b.count == 16 else { return false }
            // IPv4-mapped IPv6 (::ffff:a.b.c.d)
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xFF && b[11] == 0xFF {
                return isAllowedIPv4Bytes(b[12], b[13], b[14], b[15])
            }
            // Loopback ::1
            if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 {
                return true
            }
            // Tailscale IPv6 ULA: fd7a:115c:a1e0::/48
            if b[0] == 0xFD && b[1] == 0x7A && b[2] == 0x11 && b[3] == 0x5C && b[4] == 0xA1 && b[5] == 0xE0 {
                return true
            }
            // Link-local: fe80::/10
            if b[0] == 0xFE && (b[1] & 0xC0) == 0x80 {
                return true
            }
            return false
        }

        return false
    }

    private static func isAllowedIPv4Bytes(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> Bool {
        _ = (b2, b3)
        if b0 == 127 { return true }                          // 127.0.0.0/8 Loopback
        if b0 == 10 { return true }                           // 10.0.0.0/8 RFC1918
        if b0 == 172 && (16...31).contains(b1) { return true } // 172.16.0.0/12 RFC1918
        if b0 == 192 && b1 == 168 { return true }             // 192.168.0.0/16 RFC1918
        if b0 == 100 && (64...127).contains(b1) { return true } // 100.64.0.0/10 Tailscale CGNAT
        if b0 == 169 && b1 == 254 { return true }             // 169.254.0.0/16 Link-local
        return false
    }

    /// 自动探测 en0/en1 非临时全局单播 IPv6（2xxx:/3xxx:，仅内存返回，绝不写入日志）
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
                    // 仅保留全球单播 2000::/3（2xxx: / 3xxx:），自动剔除 fe80: 链路本地与 fc/fd ULA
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

        // 若网卡存在多条全局单播 IPv6（如 RFC 4941 隐私临时地址 + 稳定地址），优先筛选非 temporary / 非 deprecated 的稳定地址
        let targetIface = candidates[0].iface
        if let stable = pickNonTemporaryIPv6(interface: targetIface, candidates: candidates.filter { $0.iface == targetIface }.map(\.ip)) {
            return stable
        }
        return candidates[0].ip
    }

    private static func pickNonTemporaryIPv6(interface: String, candidates: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        proc.arguments = [interface]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return nil }

        let candidateSet = Set(candidates.map { $0.lowercased() })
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
        return nil
    }
}

// MARK: - AES-256-GCM 一次性挑战-响应锁屏解锁管理器（CryptoKit，严防重放与爆破）

public enum UnlockDecryptOutcome {
    case decrypted(String)
    case invalidOrExpiredChallenge
    case decryptionFailed
    case rateLimited(retryAfterSeconds: Int)
}

public final class UnlockChallengeManager {
    private struct Entry {
        let id: String
        let nonceData: Data
        let createdAt: Date
        let expiresAt: Date
    }

    private let maxChallenges: Int
    private let challengeTTLSeconds: TimeInterval
    private let maxFailedAttempts: Int
    private let lockoutSeconds: TimeInterval

    private let lock = NSLock()
    private var challenges: [String: Entry] = [:]
    private var failedAttempts: Int = 0
    private var lockedUntil: Date? = nil

    public init(
        maxChallenges: Int = 8,
        challengeTTLSeconds: TimeInterval = 30.0,
        maxFailedAttempts: Int = 5,
        lockoutSeconds: TimeInterval = 60.0
    ) {
        self.maxChallenges = max(1, maxChallenges)
        self.challengeTTLSeconds = max(5.0, challengeTTLSeconds)
        self.maxFailedAttempts = max(1, maxFailedAttempts)
        self.lockoutSeconds = max(5.0, lockoutSeconds)
    }

    /// 签发一次性 32 字节随机挑战（内存上限 8 个，30s 自动过期）
    public func issueChallenge(now: Date = Date()) -> CompanionUnlockChallengeResponse {
        var nonceBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes)
        let nonceData = Data(nonceBytes)
        let challengeId = UUID().uuidString
        let entry = Entry(
            id: challengeId,
            nonceData: nonceData,
            createdAt: now,
            expiresAt: now.addingTimeInterval(challengeTTLSeconds)
        )

        lock.lock()
        pruneExpiredLocked(now: now)
        while challenges.count >= maxChallenges {
            if let oldestKey = challenges.values.min(by: { $0.createdAt < $1.createdAt })?.id {
                challenges.removeValue(forKey: oldestKey)
            } else {
                break
            }
        }
        challenges[challengeId] = entry
        lock.unlock()

        return CompanionUnlockChallengeResponse(
            ok: true,
            challengeId: challengeId,
            nonceBase64: nonceData.base64EncodedString(),
            expiresInSeconds: Int(challengeTTLSeconds.rounded())
        )
    }

    /// 单次消费挑战并使用与 iOS 端比特级一致的 SHA-256 + AES-256-GCM 契约解密密码
    public func consumeAndDecrypt(
        challengeId: String,
        ciphertextBase64: String,
        token: String,
        now: Date = Date()
    ) -> UnlockDecryptOutcome {
        let trimmedId = challengeId.trimmingCharacters(in: .whitespacesAndNewlines)

        lock.lock()
        pruneExpiredLocked(now: now)
        if let until = lockedUntil {
            if now < until {
                let retry = max(1, Int(ceil(until.timeIntervalSince(now))))
                lock.unlock()
                return .rateLimited(retryAfterSeconds: retry)
            } else {
                lockedUntil = nil
                failedAttempts = 0
            }
        }

        // 单次消费立即删除，彻底防止重放攻击
        let entry = challenges.removeValue(forKey: trimmedId)
        guard let entry else {
            let limited = recordFailureLocked(now: now)
            lock.unlock()
            if let retry = limited {
                return .rateLimited(retryAfterSeconds: retry)
            }
            return .invalidOrExpiredChallenge
        }
        lock.unlock()

        guard let cipherData = Data(base64Encoded: ciphertextBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              !cipherData.isEmpty else {
            let limited = recordFailure(now: now)
            if let retry = limited {
                return .rateLimited(retryAfterSeconds: retry)
            }
            return .decryptionFailed
        }

        do {
            // 与 iOS 端严格一字不差的密钥派生与 AES-256-GCM 认证解密契约（双方统一 trim + uppercased）
            let tokenTrimmed = token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            var keyMaterial = Data("ScreenClipUnlockV1:".utf8)
            keyMaterial.append(Data(tokenTrimmed.utf8))
            keyMaterial.append(Data(":".utf8))
            keyMaterial.append(entry.nonceData) // 32-byte decoded raw nonce
            let key = SymmetricKey(data: SHA256.hash(data: keyMaterial))
            let box = try AES.GCM.SealedBox(combined: cipherData)
            let plainData = try AES.GCM.open(box, using: key, authenticating: Data(trimmedId.utf8))
            guard let password = String(data: plainData, encoding: .utf8), !password.isEmpty else {
                let limited = recordFailure(now: now)
                if let retry = limited {
                    return .rateLimited(retryAfterSeconds: retry)
                }
                return .decryptionFailed
            }
            return .decrypted(password)
        } catch {
            let limited = recordFailure(now: now)
            if let retry = limited {
                return .rateLimited(retryAfterSeconds: retry)
            }
            return .decryptionFailed
        }
    }

    /// 记录实际解锁动作结果：成功清零失败计数，失败累加并在连续 5 次后限流 60 秒
    public func recordUnlockOutcome(succeeded: Bool, now: Date = Date()) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        if succeeded {
            failedAttempts = 0
            lockedUntil = nil
            return nil
        }
        return recordFailureLocked(now: now)
    }

    private func recordFailure(now: Date) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return recordFailureLocked(now: now)
    }

    private func recordFailureLocked(now: Date) -> Int? {
        failedAttempts += 1
        if failedAttempts >= maxFailedAttempts {
            lockedUntil = now.addingTimeInterval(lockoutSeconds)
            return max(1, Int(ceil(lockoutSeconds)))
        }
        return nil
    }

    private func pruneExpiredLocked(now: Date) {
        challenges = challenges.filter { $0.value.expiresAt > now }
    }
}

// MARK: - 办公伴随运行时协调器（整合 Sunshine 托管 + 显示/DDC/黑幕 + 键鼠/切屏 + 本地语音）

public final class OfficeCompanionController {
    private let ddcController = Arm64DDCController()
    private let displayController = DisplayModeController()
    private let portraitVirtualController = PortraitVirtualDisplayController()
    private let headlessVirtualController = HeadlessVirtualDisplayController()
    private let powerHelper: LockAndPowerHelper
    private let inputInjector = InputInjector()
    private let speechRecognizer = LocalSpeechRecognizer()
    private let unlockManager = UnlockChallengeManager()
    public let sunshineManager: SunshineManager

    private let stateLock = NSLock()

    private var displayPreset: String = "original"
    private var ddcSupported: Bool = false
    private var ddcDimmed: Bool = false
    private var blackoutEnabled: Bool = false
    private var currentBrightness: Int? = nil
    private var simulatedVirtualPortrait: Bool = false
    private var simulatedHeadlessVirtualActive: Bool = false
    private var standbyModeEnabled: Bool = false
    private var preventSystemSleepInStandby: Bool = false
    private var lockAndSleepOnDisconnect: Bool = true
    private var restoreStatePath: String?
    private var standbyMode: StandbyModeKind = .off
    private var isCleanedUp: Bool = false
    private var activePrepared: Bool = false
    private var hardwareActionsEnabled: Bool = true
    private var hostName: String
    private var resolutionBusy: Bool = false
    private var resolutionWaiters: [CheckedContinuation<Void, Never>] = []
    private var privacyBusy: Bool = false
    private var privacyWaiters: [CheckedContinuation<Void, Never>] = []
    private var wakeBusy: Bool = false
    private var wakeWaiters: [CheckedContinuation<Void, Never>] = []
    private var screenObserverToken: NSObjectProtocol?
    private var displayLossTask: Task<Void, Never>?
    private var sessionGeneration: UInt64 = 0
    private var pendingLockTask: Task<Void, Never>? = nil
    private var pendingGraceDisconnectTask: Task<Void, Never>? = nil
    private var pendingOrphanUnlockTask: Task<Void, Never>? = nil
    private var pendingIdleTimeoutTask: Task<Void, Never>? = nil
    private var lastCompanionActivityUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var simulatedVoiceChunkCounts: [String: Int] = [:]
    private var lockTransitionInFlight: Bool = false

    // 上层回调（供 IPCClient 向主进程回报）
    public var onInvokeHostAction: ((_ action: String, _ hotkeyId: String?) -> Bool)?
    public var onSafePasteRequest: ((_ text: String) -> Bool)?
    public var onStatusChanged: (() -> Void)?
    /// 手机端主动调用 POST /api/session/disconnect 且非待命模式时触发优雅停服并还原显示
    public var onClientRequestedDisconnect: (() -> Void)?
    /// 仅用于无硬件测试模式注入模拟分辨率切换结果（默认 nil 不影响真实硬件模式）
    public var simulatedResolutionHandler: ((_ preset: String, _ width: Int?, _ height: Int?) -> (switched: Bool, matched: Bool, width: Int, height: Int, cgError: Int32))?
    /// 仅用于无硬件测试模式观测 /api/privacy 串行互斥与状态同步（默认 nil 不影响真实硬件模式）
    public var simulatedPrivacyHandler: ((_ ddcDim: Bool?, _ blackout: Bool?) -> (ddcDimmed: Bool?, blackoutEnabled: Bool?))?
    /// 仅用于单测覆盖锁屏判定（默认 nil，真实硬件读 CGSessionCopyCurrentDictionary）
    public var simulatedScreenLocked: Bool? = nil
    /// 仅用于单测覆盖在线物理显示器数（默认 nil，真实硬件枚举 CGGetOnlineDisplayList 并排除虚拟屏）
    public var simulatedOnlinePhysicalDisplayCount: Int? = nil
    /// Sunshine 就绪时探测的本地 TCP 端口（默认 47989；单测置 nil 跳过端口探测）
    public var sunshineReadyTCPPort: UInt16? = 47989
    /// 仅用于无硬件单测注入模拟解锁执行结果（接收明文密码并返回是否解锁成功；绝不记录密码）
    public var simulatedUnlockExecutor: ((_ password: String) -> Bool)? = nil
    /// 仅用于单测观测「退出远程还原后自动锁屏」回调（真实硬件模式下直接调用 SACLockScreenImmediate 后回调）
    public var onLockAndSleepExecuted: (() -> Void)? = nil
    /// 仅用于无硬件单测注入 returnToStandby 的分辨率/DDC 还原结果（测试基线清理与失败保留负例）
    public var simulatedRestoreOutcome: ((_ restoreStatePath: String?) -> (resolutionOK: Bool, ddcOK: Bool))? = nil
    /// 方案 A 还原后延迟锁屏时长（默认 1.2s，单测可按需缩短）
    public var postRestoreLockDelayNanoseconds: UInt64 = 1_200_000_000
    /// 孤儿解锁看门狗超时时长（默认 45s，解锁后未拉起推流则自动释放电源断言并按开关锁屏；单测可按需缩短）
    public var orphanUnlockWatchdogNanoseconds: UInt64 = 45_000_000_000
    /// 切换音频推流模式重启 Sunshine 等待就绪超时（默认 5.0s；单测可按需缩短以快速验证失败回滚路径）
    public var audioRestartTimeoutSeconds: TimeInterval = 5.0
    /// 远控空闲二道兜底守卫轮询周期（默认 15s；单测可按需缩短）
    public var idleWatchdogPollNanoseconds: UInt64 = 15_000_000_000
    /// 远控空闲二道兜底守卫在手机设定时长基础上额外留出的宽限秒数（默认 120s，确保正常时由手机先优雅断流，手机失联/断电后由 Mac 兜底锁屏）
    public var idleFallbackGraceSeconds: TimeInterval = 120.0
    /// 分钟转秒比例（默认 60.0s/min；仅用于单测缩放加速验证）
    public var idleTimeoutUnitSeconds: TimeInterval = 60.0
    /// 系统 HID 空闲秒数提供器（默认硬件模式下读取 CGEventSource.secondsSinceLastEventType；单测可注入）
    public var hidIdleSecondsProvider: (() -> TimeInterval)? = nil
    /// 二道空闲超时守卫触发归位时的观测回调（用于写入脱敏运行日志与单测断言）
    public var onIdleAutoDisconnectTriggered: ((_ effectiveIdleSeconds: TimeInterval, _ thresholdSeconds: TimeInterval) -> Void)? = nil
    /// 异步锁屏生效轮询上限（默认 1.5s）
    public var lockTransitionPollingTimeoutSeconds: TimeInterval = 1.5
    /// 仅用于无硬件单测注入模拟锁屏执行（用于验证 lockTransitionInFlight 守卫与异步生效窗口）
    public var simulatedLockExecutor: (() -> Void)? = nil

    /// 暴露当前是否处于异步锁屏生效过渡窗口（供单测核验）
    public var isLockTransitionInFlight: Bool {
        stateLock.withLock { lockTransitionInFlight }
    }

    /// 暴露当前是否持有显示防息屏或持久用户活动电源断言（供单测核验断言释放）
    public var isHoldingDisplayPowerAssertions: Bool {
        powerHelper.isHoldingPreventDisplaySleep || powerHelper.isHoldingUserActivity
    }

    /// 暴露当前会话代次（供 HTTP 入口抓取并传给延迟断开/隐私操作防跨会话反杀）
    public func currentSessionGeneration() -> UInt64 {
        stateLock.withLock { sessionGeneration }
    }

    /// 暴露当前是否持有已捕获的内存显示基线（供单测验证 resetCapturedBaseline）
    public var hasCapturedDisplayBaseline: Bool {
        displayController.currentOriginalSpec != nil
    }

    public init(
        sunshineManager: SunshineManager = SunshineManager(),
        hostName: String = HelperConstants.defaultHostName,
        hardwareActionsEnabled: Bool = true,
        powerHelper: LockAndPowerHelper = LockAndPowerHelper()
    ) {
        self.sunshineManager = sunshineManager
        self.hostName = hostName
        self.hardwareActionsEnabled = hardwareActionsEnabled
        self.powerHelper = powerHelper
        if !hardwareActionsEnabled {
            self.sunshineReadyTCPPort = nil
        }

        self.inputInjector.onInvokeHostAction = { [weak self] action, hotkeyId in
            self?.onInvokeHostAction?(action, hotkeyId) ?? false
        }
        self.inputInjector.onSafePasteRequest = { [weak self] text in
            self?.onSafePasteRequest?(text) ?? false
        }
        self.sunshineManager.onRunningStateChanged = { [weak self] _ in
            self?.onStatusChanged?()
        }
        // 实时边说边上屏：在 speechQueue 串行触发最小退格 + 逐标量 Unicode 注入，全程零剪贴板触碰（PROTECT-2）
        self.speechRecognizer.onIncrementalInject = { [weak self] _, deleteCount, appendText in
            guard let self, self.hardwareActionsEnabled else { return }
            guard deleteCount > 0 || !appendText.isEmpty else { return }
            self.inputInjector.injectIncrementalEdit(deleteCount: deleteCount, appendText: appendText)
        }
    }

    deinit {
        removeScreenParametersObserver()
        displayLossTask?.cancel()
        pendingLockTask?.cancel()
        pendingGraceDisconnectTask?.cancel()
        pendingOrphanUnlockTask?.cancel()
        pendingIdleTimeoutTask?.cancel()
    }

    /// 刷新最近一次有效伴随交互时间戳（仅由真实交互接口调用，GET /api/status 轮询绝不调用）
    public func recordCompanionActivity() {
        let now = ProcessInfo.processInfo.systemUptime
        stateLock.withLock {
            lastCompanionActivityUptime = now
        }
    }

    /// 统一锁屏判定：若正处于 SACLockScreenImmediate 异步生效过渡期，一律视为已锁屏，防止重连跳过 Face ID
    public func isEffectivelyScreenLocked() -> Bool {
        let inFlight = stateLock.withLock { lockTransitionInFlight }
        if inFlight {
            return true
        }
        return simulatedScreenLocked ?? (hardwareActionsEnabled ? LockAndPowerHelper.isScreenLocked() : false)
    }

    @discardableResult
    private func cancelPendingLockAndBumpGeneration() -> UInt64 {
        let (nextGen, oldLockTask, oldGraceTask, oldWatchdogTask, oldIdleTask) = stateLock.withLock {
            () -> (UInt64, Task<Void, Never>?, Task<Void, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
            sessionGeneration &+= 1
            let lockT = pendingLockTask
            let graceT = pendingGraceDisconnectTask
            let watchdogT = pendingOrphanUnlockTask
            let idleT = pendingIdleTimeoutTask
            pendingLockTask = nil
            pendingGraceDisconnectTask = nil
            pendingOrphanUnlockTask = nil
            pendingIdleTimeoutTask = nil
            return (sessionGeneration, lockT, graceT, watchdogT, idleT)
        }
        oldLockTask?.cancel()
        oldGraceTask?.cancel()
        oldWatchdogTask?.cancel()
        oldIdleTask?.cancel()
        return nextGen
    }

    public var isStandbyModeEnabled: Bool {
        stateLock.withLock { standbyModeEnabled }
    }

    public var isHeadlessVirtualActive: Bool {
        if hardwareActionsEnabled {
            return headlessVirtualController.isActive
        }
        return stateLock.withLock { simulatedHeadlessVirtualActive }
    }

    /// 返回当前真实在线的物理显示器数量（已剔除本进程创建的虚拟屏 ID）
    public func currentOnlinePhysicalDisplayCount() -> Int {
        if let simCount = simulatedOnlinePhysicalDisplayCount {
            return max(0, simCount)
        }
        guard hardwareActionsEnabled else {
            return 1
        }
        var excluded: Set<CGDirectDisplayID> = []
        if portraitVirtualController.isActive && portraitVirtualController.virtualDisplayID != kCGNullDirectDisplay {
            excluded.insert(portraitVirtualController.virtualDisplayID)
        }
        if headlessVirtualController.isActive && headlessVirtualController.virtualDisplayID != kCGNullDirectDisplay {
            excluded.insert(headlessVirtualController.virtualDisplayID)
        }
        return DisplayModeController.onlinePhysicalDisplaySummaries(excludingDisplayIDs: excluded).count
    }

    /// 动态更新零紫点待命、待命防系统休眠及退出自动锁屏熄屏开关
    public func setStandbyOptions(
        standbyModeEnabled: Bool,
        preventSystemSleepInStandby: Bool,
        lockAndSleepOnDisconnect: Bool? = nil
    ) {
        stateLock.withLock {
            self.standbyModeEnabled = standbyModeEnabled
            self.preventSystemSleepInStandby = preventSystemSleepInStandby
            if let lockOnDisc = lockAndSleepOnDisconnect {
                self.lockAndSleepOnDisconnect = lockOnDisc
            }
        }
        if hardwareActionsEnabled {
            if standbyModeEnabled && preventSystemSleepInStandby {
                powerHelper.acquirePreventSystemSleep()
            } else {
                powerHelper.releasePreventSystemSleep()
            }
        }
        onStatusChanged?()
    }

    public var isLockAndSleepOnDisconnectEnabled: Bool {
        stateLock.withLock { lockAndSleepOnDisconnect }
    }

    /// 启动伴随运行态：
    /// - 若处于零紫点轻量待命（standbyModeEnabled=true && enableSunshine=false）：仅监听 19450 + 可选防系统休眠，0 录屏、0 紫点、不改分辨率、不调亮度；
    /// - 否则：记录原始基线（GREEN_LOCK-1）、无物理屏时自动挂起 16:9 虚拟横屏兜底、按需启动外部 Sunshine。
    public func prepareSession(
        enableSunshine: Bool,
        defaultDDCDim: Bool = false,
        defaultBlackout: Bool = false,
        restoreStatePath: String? = nil,
        standbyMode: StandbyModeKind = .off,
        hostPID: Int32? = nil,
        standbyModeEnabled: Bool = false,
        preventSystemSleepInStandby: Bool = false,
        lockAndSleepOnDisconnect: Bool = true
    ) async -> (sunshineError: String?, screenLocked: Bool) {
        if let hostPID, hostPID > 0 {
            inputInjector.updateHostPID(hostPID)
        }

        stateLock.withLock {
            self.restoreStatePath = restoreStatePath
            self.standbyMode = standbyMode
            self.standbyModeEnabled = standbyModeEnabled
            self.preventSystemSleepInStandby = preventSystemSleepInStandby
            self.lockAndSleepOnDisconnect = lockAndSleepOnDisconnect
            self.isCleanedUp = false
        }

        installScreenParametersObserverIfNeeded()

        // 零紫点轻量待命分支：绝不启动 Sunshine、不申请防息屏、不改分辨率、不调亮度
        if standbyModeEnabled && !enableSunshine {
            if hardwareActionsEnabled && preventSystemSleepInStandby {
                powerHelper.acquirePreventSystemSleep()
            } else if hardwareActionsEnabled {
                powerHelper.releasePreventSystemSleep()
            }
            stateLock.withLock {
                activePrepared = true
            }
            onStatusChanged?()
            return (nil, false)
        }

        if hardwareActionsEnabled {
            let isLocked = simulatedScreenLocked ?? LockAndPowerHelper.isScreenLocked()
            if isLocked {
                return (nil, true)
            }
            if standbyModeEnabled && preventSystemSleepInStandby {
                powerHelper.acquirePreventSystemSleep()
            }
            powerHelper.acquirePreventDisplaySleep(reason: "ScreenClipRemoteSessionActive")
            powerHelper.acquireOrRefreshUserActivity(reason: "ScreenClipRemoteSessionActive")

            if currentOnlinePhysicalDisplayCount() == 0 {
                _ = activateHeadlessVirtualFallbackIfNeeded(
                    width: HelperConstants.defaultLandscapeLogicalWidth,
                    height: HelperConstants.defaultLandscapeLogicalHeight
                )
            } else {
                ensureDisplayBaselineCaptured()
                if defaultDDCDim {
                    await applyPrivacy(ddcDim: true, blackout: nil)
                }
            }
            _ = defaultBlackout
        } else if currentOnlinePhysicalDisplayCount() == 0 {
            _ = activateHeadlessVirtualFallbackIfNeeded(
                width: HelperConstants.defaultLandscapeLogicalWidth,
                height: HelperConstants.defaultLandscapeLogicalHeight
            )
        }

        var sunshineErr: String?
        if enableSunshine {
            do {
                try sunshineManager.start()
            } catch {
                sunshineErr = error.localizedDescription
            }
        }

        stateLock.withLock {
            activePrepared = true
        }

        onStatusChanged?()
        return (sunshineErr, false)
    }

    // MARK: - 一键唤醒秒连（POST /api/session/wake）与断开回归零紫点待命

    private func acquireWakeTurn() async {
        let acquiredImmediately = stateLock.withLock { () -> Bool in
            if !wakeBusy {
                wakeBusy = true
                return true
            }
            return false
        }
        if acquiredImmediately { return }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let acquiredNow = stateLock.withLock { () -> Bool in
                if !wakeBusy {
                    wakeBusy = true
                    return true
                }
                wakeWaiters.append(cont)
                return false
            }
            if acquiredNow {
                cont.resume()
            }
        }
    }

    private func releaseWakeTurn() {
        let next = stateLock.withLock { () -> CheckedContinuation<Void, Never>? in
            if !wakeWaiters.isEmpty {
                return wakeWaiters.removeFirst()
            }
            wakeBusy = false
            return nil
        }
        next?.resume()
    }

    /// 手机一键唤醒秒连：取消未触发的延迟锁屏 -> 锁屏检测(423) -> 唤亮与防息屏 -> 无物理屏自动挂起虚拟横屏 -> 快照基线 -> 预切目标分辨率(切后稳 700ms) -> 按需启动 Sunshine 并等待就绪(<=6.0s)
    public func wakeSession(_ req: CompanionWakeRequest = CompanionWakeRequest()) async -> (ok: Bool, status: Int, body: [String: Any]) {
        await acquireWakeTurn()
        defer { releaseWakeTurn() }

        // 先递增会话代次并取消尚未触发的 1.2s 延迟锁屏任务，防止重连后被旧断开任务反手锁屏
        _ = cancelPendingLockAndBumpGeneration()

        if isEffectivelyScreenLocked() {
            return (false, 423, [
                "ok": false,
                "error": HelperConstants.screenLockedErrorCode,
                "message": HelperConstants.screenLockedMessage
            ])
        }

        stateLock.withLock {
            self.isCleanedUp = false
        }
        installScreenParametersObserverIfNeeded()

        let alreadyRunning = sunshineManager.isRunning
        let shouldManagePowerAssertions = hardwareActionsEnabled || powerHelper.usesCustomBackend
        if shouldManagePowerAssertions {
            powerHelper.acquirePreventDisplaySleep(reason: "ScreenClipRemoteSessionActive")
            powerHelper.acquireOrRefreshUserActivity(reason: "ScreenClipRemoteSessionActive")
        }
        defer {
            // 任何失败提前返回路径若 Sunshine 未在运行，必须立刻释放两项电源断言，绝不泄漏导致 Mac 永久不息屏
            if shouldManagePowerAssertions && !sunshineManager.isRunning {
                powerHelper.releasePreventDisplaySleep()
                powerHelper.releaseUserActivity()
            }
        }

        let targetDims = resolveTargetDimensions(for: req)
        let physicalCount = currentOnlinePhysicalDisplayCount()
        if physicalCount == 0 {
            let activated = activateHeadlessVirtualFallbackIfNeeded(
                width: targetDims.width,
                height: targetDims.height
            )
            if !activated {
                return (false, 500, [
                    "ok": false,
                    "error": "headless_virtual_display_failed",
                    "message": "当前无在线物理显示器，且创建 16:9 虚拟横屏兜底失败"
                ])
            }
        } else {
            ensureDisplayBaselineCaptured()
        }

        // 若请求携带了预设或自定义宽高，先预切好目标分辨率（在启动 Sunshine 之前完成，免去二次重协商）
        var appliedPresetName: String? = nil
        var didSwitchPhysicalResolution = false
        if let rawPreset = req.preset?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPreset.isEmpty {
            let resReq = CompanionResolutionRequest(preset: rawPreset, width: req.width, height: req.height)
            let resOutcome = await applyResolution(resReq)
            if !resOutcome.ok {
                return (false, resOutcome.status, resOutcome.body)
            }
            appliedPresetName = resOutcome.body["displayPreset"] as? String
            if (resOutcome.body["switched"] as? Bool) == true && !isHeadlessVirtualActive && !portraitVirtualController.isActive {
                didSwitchPhysicalResolution = true
            }
        } else if let w = req.width, let h = req.height {
            let resReq = CompanionResolutionRequest(preset: "custom", width: w, height: h)
            let resOutcome = await applyResolution(resReq)
            if !resOutcome.ok {
                return (false, resOutcome.status, resOutcome.body)
            }
            appliedPresetName = resOutcome.body["displayPreset"] as? String
            if (resOutcome.body["switched"] as? Bool) == true && !isHeadlessVirtualActive && !portraitVirtualController.isActive {
                didSwitchPhysicalResolution = true
            }
        }

        // 切完物理分辨率后留出 700ms 让 DisplayPort 重握手彻底稳定，避免 Sunshine 抢跑采集黑屏
        if hardwareActionsEnabled && didSwitchPhysicalResolution && !alreadyRunning {
            try? await Task.sleep(nanoseconds: 700_000_000)
        }

        let wantAudio = req.streamAudio ?? false
        var sunshineReady = alreadyRunning && sunshineManager.isReady
        if !alreadyRunning {
            sunshineManager.setStreamAudioEnabled(wantAudio)
            guard sunshineManager.isInstalled else {
                return (false, 503, [
                    "ok": false,
                    "error": "sunshine_not_installed",
                    "message": SunshineManagerError.notInstalled(path: sunshineManager.executablePath).localizedDescription
                ])
            }
            do {
                sunshineReady = try await sunshineManager.startAndWaitUntilReady(
                    timeoutSeconds: 6.0,
                    tcpPortToProbe: sunshineReadyTCPPort
                )
            } catch {
                return (false, 500, [
                    "ok": false,
                    "error": "sunshine_launch_failed",
                    "message": error.localizedDescription
                ])
            }
            if !sunshineManager.isRunning {
                return (false, 503, [
                    "ok": false,
                    "error": "sunshine_not_ready",
                    "sunshineRunning": false,
                    "sunshineReady": false,
                    "message": "Sunshine 启动后意外退出，请检查录屏权限或日志"
                ])
            }
        } else if req.streamAudio != nil && sunshineManager.streamAudioEnabled != wantAudio {
            // 热保活重连期间若手机端更改了「同步 Mac 声音」开关，更新配置并安全重启 Sunshine 等待就绪
            sunshineManager.setStreamAudioEnabled(wantAudio)
            sunshineReady = await sunshineManager.restartAndWaitUntilReady(
                timeoutSeconds: 5.0,
                tcpPortToProbe: sunshineReadyTCPPort
            )
        } else if let tcpPort = sunshineReadyTCPPort, !sunshineReady {
            sunshineReady = SunshineManager.probeLocalTCPPortReachable(port: tcpPort, timeoutSeconds: 0.15)
        }

        // 严格校验推流就绪：无论新启还是已运行，只要进程未运行或未就绪一律返回 HTTP 503，绝不放行手机撞 47989
        if !sunshineManager.isRunning || !sunshineReady {
            if !alreadyRunning && sunshineManager.isRunning {
                sunshineManager.stop()
            }
            onStatusChanged?()
            return (false, 503, [
                "ok": false,
                "error": "sunshine_not_ready",
                "sunshineRunning": sunshineManager.isRunning,
                "sunshineReady": false,
                "message": "Sunshine 推流尚未就绪，请稍后重试或检查录屏权限"
            ])
        }

        if req.ddcDim == true && !isHeadlessVirtualActive {
            _ = await applyPrivacy(ddcDim: true, blackout: nil)
        }

        // 启动或关闭远控空闲超时二道兜底守卫（防手机断电/断网失联后 Mac 永不锁屏、紫点常驻）
        let activeGen = currentSessionGeneration()
        recordCompanionActivity()
        let timeoutMins = max(0, min(120, req.idleTimeoutMinutes ?? 0))
        if timeoutMins > 0 {
            let thresholdSeconds = max(0.05, TimeInterval(timeoutMins) * max(0.01, idleTimeoutUnitSeconds) + max(0.0, idleFallbackGraceSeconds))
            scheduleIdleFallbackWatchdog(generation: activeGen, timeoutSeconds: thresholdSeconds)
        } else {
            cancelIdleFallbackWatchdog()
        }

        let currentPreset = appliedPresetName ?? stateLock.withLock { self.displayPreset }
        onStatusChanged?()
        return (true, 200, [
            "ok": true,
            "alreadyRunning": alreadyRunning,
            "sunshineRunning": sunshineManager.isRunning,
            "sunshineReady": sunshineReady,
            "streamAudioEnabled": sunshineManager.streamAudioEnabled,
            "idleTimeoutMinutes": timeoutMins,
            "standbyMode": isStandbyModeEnabled,
            "headlessVirtualActive": isHeadlessVirtualActive,
            "onlineDisplayCount": currentOnlinePhysicalDisplayCount(),
            "displayPreset": currentPreset
        ])
    }

    /// 取消当前挂起的远控空闲二道兜底守卫任务
    private func cancelIdleFallbackWatchdog() {
        let oldTask = stateLock.withLock { () -> Task<Void, Never>? in
            let prev = pendingIdleTimeoutTask
            pendingIdleTimeoutTask = nil
            return prev
        }
        oldTask?.cancel()
    }

    /// 调度远控空闲超时二道兜底守卫：每 idleWatchdogPollNanoseconds 检查一次系统 HID 空闲时间与伴随交互空闲时间；
    /// 语音录音中不视为空闲；超时后自动零紫点归位（停 Sunshine -> 还原显示/亮度 -> 1.2s 自动锁屏）。
    private func scheduleIdleFallbackWatchdog(generation: UInt64, timeoutSeconds: TimeInterval) {
        let pollNs = max(10_000_000, idleWatchdogPollNanoseconds)
        let oldTask = stateLock.withLock { () -> Task<Void, Never>? in
            let prev = pendingIdleTimeoutTask
            pendingIdleTimeoutTask = Task { [weak self] in
                await self?.runIdleFallbackWatchdog(
                    generation: generation,
                    timeoutSeconds: timeoutSeconds,
                    pollNanoseconds: pollNs
                )
            }
            return prev
        }
        oldTask?.cancel()
    }

    private func currentHIDIdleSeconds() -> TimeInterval? {
        if let customProvider = hidIdleSecondsProvider {
            let val = customProvider()
            return (val.isFinite && val >= 0) ? val : nil
        }
        guard hardwareActionsEnabled else {
            return nil
        }
        if let anyEvent = CGEventType(rawValue: ~0) {
            let secs = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEvent)
            if secs.isFinite && secs >= 0 {
                return secs
            }
        }
        return nil
    }

    private func runIdleFallbackWatchdog(
        generation: UInt64,
        timeoutSeconds: TimeInterval,
        pollNanoseconds: UInt64
    ) async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: pollNanoseconds)
            } catch {
                return
            }

            let stillCurrent = stateLock.withLock { () -> Bool in
                !Task.isCancelled && self.sessionGeneration == generation
            }
            guard stillCurrent, sunshineManager.isRunning else {
                return
            }

            // 正在语音录音中绝不视为空闲，刷新伴随活跃时间并跳过本拍
            if speechRecognizer.isSessionActive {
                recordCompanionActivity()
                continue
            }

            let now = ProcessInfo.processInfo.systemUptime
            let lastActivity = stateLock.withLock { self.lastCompanionActivityUptime }
            let companionIdle = max(0.0, now - lastActivity)
            let effectiveIdle: TimeInterval
            if let hidIdle = currentHIDIdleSeconds() {
                effectiveIdle = min(hidIdle, companionIdle)
            } else {
                effectiveIdle = companionIdle
            }

            if effectiveIdle >= timeoutSeconds {
                let shouldTrigger = stateLock.withLock { () -> Bool in
                    guard !Task.isCancelled, self.sessionGeneration == generation, self.sunshineManager.isRunning else {
                        return false
                    }
                    // 触发归位前先摘除自身句柄，避免 returnToStandby 取消 pendingIdleTimeoutTask 误伤当前归位流程
                    self.pendingIdleTimeoutTask = nil
                    return true
                }
                guard shouldTrigger else { return }

                onIdleAutoDisconnectTriggered?(effectiveIdle, timeoutSeconds)
                _ = await returnToStandby(
                    triggerLockAndSleepIfEnabled: true,
                    expectedGeneration: generation
                )
                return
            }
        }
    }

    /// 方案 B：动态切换「同步 Mac 声音到手机」（默认关闭 = 静音办公模式 zero Core Audio Tap）。
    /// 严守单向锁序（仅持 wakeTurn），校验会话代次防跨会话串扰；
    /// 若 Sunshine 正在运行且开关发生变化，则安全重启 Sunshine 并等待就绪；
    /// 重启失败或未就绪时必须回滚 streamAudioEnabled 并停止未就绪残余进程，杜绝状态漂移与残留紫点。
    public func applyAudioSync(
        enabled: Bool,
        expectedGeneration: UInt64? = nil
    ) async -> (ok: Bool, status: Int, body: [String: Any]) {
        await acquireWakeTurn()
        defer { releaseWakeTurn() }

        if let expectedGen = expectedGeneration {
            let currentGen = stateLock.withLock { self.sessionGeneration }
            if currentGen != expectedGen {
                return (false, 409, [
                    "ok": false,
                    "error": "stale_session",
                    "streamAudioEnabled": sunshineManager.streamAudioEnabled,
                    "sunshineRestarted": false,
                    "message": "远控会话已变更，请重试"
                ])
            }
        }

        let prevAudio = sunshineManager.streamAudioEnabled
        let changed = (prevAudio != enabled)
        if changed {
            sunshineManager.setStreamAudioEnabled(enabled)
        }

        var restarted = false
        if sunshineManager.isRunning && changed {
            restarted = true
            let ready = await sunshineManager.restartAndWaitUntilReady(
                timeoutSeconds: max(0.1, audioRestartTimeoutSeconds),
                tcpPortToProbe: sunshineReadyTCPPort
            )
            if !sunshineManager.isRunning || !ready {
                // 失败回滚内存开关，确保下次重试时 changed == true 绝不误判无变化返 200；同时清理未就绪残余进程防紫点滞留
                sunshineManager.setStreamAudioEnabled(prevAudio)
                if sunshineManager.isRunning {
                    sunshineManager.stop()
                }
                onStatusChanged?()
                return (false, 503, [
                    "ok": false,
                    "error": "sunshine_not_ready",
                    "streamAudioEnabled": prevAudio,
                    "sunshineRestarted": true,
                    "message": "切换音频推流模式后 Sunshine 尚未就绪，请稍后重试"
                ])
            }
        }

        onStatusChanged?()
        return (true, 200, [
            "ok": true,
            "streamAudioEnabled": sunshineManager.streamAudioEnabled,
            "sunshineRestarted": restarted
        ])
    }

    /// 零紫点待命模式下安排可取消的延迟归位任务（支持 0...120s 宽限期，若期间收到新 wake/unlock 自动取消，绝不反杀重连）
    @discardableResult
    public func scheduleStandbyDisconnect(graceSeconds: Double?, expectedGeneration: UInt64) -> Double {
        let clampedGrace = max(0.0, min(120.0, graceSeconds ?? 0.0))
        let effectiveDelay = clampedGrace > 0 ? clampedGrace : 0.12
        let delayNs = UInt64(effectiveDelay * 1_000_000_000)

        let oldTask = stateLock.withLock { () -> Task<Void, Never>? in
            let prev = pendingGraceDisconnectTask
            pendingGraceDisconnectTask = Task { [weak self] in
                if delayNs > 0 {
                    do {
                        try await Task.sleep(nanoseconds: delayNs)
                    } catch {
                        return
                    }
                }
                guard let self, !Task.isCancelled else { return }
                _ = await self.returnToStandby(
                    triggerLockAndSleepIfEnabled: true,
                    expectedGeneration: expectedGeneration
                )
            }
            return prev
        }
        oldTask?.cancel()
        return clampedGrace
    }

    /// 检测是否存在待还原的物理显示分辨率或纯亮度 DDC 修改基线
    private func hasPendingPhysicalRestoreBaseline() -> Bool {
        let path = stateLock.withLock { self.restoreStatePath }
        if let path, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
            return true
        }
        if displayController.hasSwitchedMode || displayController.currentOriginalSpec != nil {
            return true
        }
        if ddcController.isDimmedState || ddcController.hasModifiedBrightness || ddcController.savedBrightnessSnapshot != nil {
            return true
        }
        return false
    }

    /// 断开回归零紫点待命：与 wakeSession 共享串行门控（防断开收尾与快速重连撞车），
    /// 并遵循固定锁序 wakeTurn -> privacyTurn 互斥所有在途 /api/privacy；
    /// 若传入 expectedGeneration 且已被新会话推进，则立即空操作返回（绝不反杀重连会话）；
    /// 彻底停 Sunshine（熄灭紫点）、销毁临时虚拟屏、还原物理分辨率与纯亮度 DDC、释放防息屏断言，保持 Helper 轻量待命在线；
    /// 仅在物理分辨率与纯亮度 DDC 均成功还原（或无需物理还原）时清理磁盘基线文件并重置内存基线；任一还原失败（含 0 物理屏未还原）严守 GREEN_LOCK-1 保留基线文件；
    /// 还原完成并释放锁后，按开关异步调度可取消的 1.2s 延迟锁屏任务。
    @discardableResult
    public func returnToStandby(
        triggerLockAndSleepIfEnabled: Bool = false,
        expectedGeneration: UInt64? = nil
    ) async -> (restoredResolution: Bool, sunshineStopped: Bool) {
        let (result, shouldScheduleLock, lockGen) = await performReturnToStandbySerialized(
            triggerLockAndSleepIfEnabled: triggerLockAndSleepIfEnabled,
            expectedGeneration: expectedGeneration
        )
        // 在释放 wakeTurn 之后再异步调度可取消的延迟锁屏，绝不阻塞 1.2s 内到达的新重连/状态查询
        if shouldScheduleLock {
            scheduleCancellablePostRestoreLock(generation: lockGen)
        }
        return result
    }

    private func performReturnToStandbySerialized(
        triggerLockAndSleepIfEnabled: Bool,
        expectedGeneration: UInt64?
    ) async -> (result: (restoredResolution: Bool, sunshineStopped: Bool), shouldScheduleLock: Bool, lockGeneration: UInt64) {
        await acquireWakeTurn()
        defer { releaseWakeTurn() }

        // 代次校验：若已有更新的 wake/unlock/disconnect 推进了 sessionGeneration，立即空操作返回，绝不反杀新会话
        if let expectedGen = expectedGeneration {
            let currentGen = stateLock.withLock { self.sessionGeneration }
            if currentGen != expectedGen {
                return ((true, !sunshineManager.isRunning), false, currentGen)
            }
        }

        // 严格遵循固定锁序 wakeTurn -> privacyTurn，等待所有在途 /api/privacy 结束，再递增代次归位
        await acquirePrivacyTurn()
        defer { releasePrivacyTurn() }

        displayLossTask?.cancel()
        displayLossTask = nil

        speechRecognizer.cancelActiveSession()
        if hardwareActionsEnabled {
            inputInjector.releaseAllPressedInputs()
        }

        let (shouldLockAndSleep, lockGen, oldLockTask, oldGraceTask, oldWatchdogTask, oldIdleTask) = stateLock.withLock {
            () -> (Bool, UInt64, Task<Void, Never>?, Task<Void, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
            sessionGeneration &+= 1
            let lockT = pendingLockTask
            let graceT = pendingGraceDisconnectTask
            let watchdogT = pendingOrphanUnlockTask
            let idleT = pendingIdleTimeoutTask
            pendingLockTask = nil
            pendingGraceDisconnectTask = nil
            pendingOrphanUnlockTask = nil
            pendingIdleTimeoutTask = nil
            simulatedVirtualPortrait = false
            simulatedHeadlessVirtualActive = false
            ddcDimmed = false
            blackoutEnabled = false
            displayPreset = "original"
            return (triggerLockAndSleepIfEnabled && lockAndSleepOnDisconnect, sessionGeneration, lockT, graceT, watchdogT, idleT)
        }
        oldLockTask?.cancel()
        oldGraceTask?.cancel()
        oldWatchdogTask?.cancel()
        oldIdleTask?.cancel()

        // 无条件彻底终止托管 Sunshine，立即熄灭录屏紫点
        sunshineManager.stop()

        let shouldManagePowerAssertions = hardwareActionsEnabled || powerHelper.usesCustomBackend
        if !hardwareActionsEnabled {
            let path = stateLock.withLock { self.restoreStatePath }
            let outcome: (resolutionOK: Bool, ddcOK: Bool)
            if let simRestore = simulatedRestoreOutcome {
                outcome = simRestore(path)
            } else if currentOnlinePhysicalDisplayCount() == 0 && hasPendingPhysicalRestoreBaseline() {
                // 0 物理屏且存在待还原物理基线：严守 GREEN_LOCK-1，绝不误判还原成功并删除 remote-restore-state.json
                outcome = (resolutionOK: false, ddcOK: false)
            } else {
                outcome = (resolutionOK: true, ddcOK: true)
            }
            if outcome.resolutionOK && outcome.ddcOK {
                clearRestoreBaselineAfterFullRestore()
            }
            if shouldManagePowerAssertions {
                powerHelper.releasePreventDisplaySleep()
                powerHelper.releaseUserActivity()
            }
            onStatusChanged?()
            return ((outcome.resolutionOK, !sunshineManager.isRunning), shouldLockAndSleep, lockGen)
        }

        if portraitVirtualController.isActive {
            portraitVirtualController.deactivate()
        }
        if headlessVirtualController.isActive {
            headlessVirtualController.deactivate()
        }

        var resolutionRestoredOK = true
        var ddcRestoredOK = true
        let onlinePhysicalCount = currentOnlinePhysicalDisplayCount()
        if onlinePhysicalCount > 0 {
            let hadSwitchedResolution = displayController.hasSwitchedMode
            resolutionRestoredOK = displayController.restoreOriginalMode()
            if hadSwitchedResolution {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            // 若物理屏正处于熄屏态（例如异常中途熄屏），先唤亮并最多等 1.2s，再执行有界（<=3.5s）DDC 还原，防 19s I2C 卡死
            let mainID = CGMainDisplayID()
            if CGDisplayIsAsleep(mainID) != 0 {
                _ = powerHelper.acquireOrRefreshUserActivity(reason: "ScreenClipRemoteRestoreWake")
                let wakeDeadline = Date().addingTimeInterval(1.2)
                while CGDisplayIsAsleep(mainID) != 0 && Date() < wakeDeadline {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
            ddcController.invalidateCachedService()
            let savedOrigBright = ddcController.savedBrightnessSnapshot
            let ddcNeededRestore = ddcController.isDimmedState || ddcController.hasModifiedBrightness || (savedOrigBright != nil)
            let restoredBright = ddcController.restoreOriginalBrightness(maxDurationSeconds: 3.5)
            ddcRestoredOK = ddcNeededRestore ? restoredBright : true
            // 严禁在超时或失败后追加无上限 ddcController.readBrightness() 造成二次阻塞
            if restoredBright, let savedOrigBright {
                stateLock.withLock {
                    currentBrightness = savedOrigBright
                }
            }
        } else if hasPendingPhysicalRestoreBaseline() {
            // 严守 GREEN_LOCK-1：存在待还原的物理分辨率/亮度记录但当前物理屏为 0，绝不可删除基线文件和内存快照
            resolutionRestoredOK = false
            ddcRestoredOK = false
        }

        // 当且仅当分辨率与纯亮度 DDC 均成功还原（或无需物理还原）时，删除磁盘基线文件并重置内存基线缓存；
        // 任一还原失败（含 0 物理屏未还原或熄屏 DDC 超时）时严守 GREEN_LOCK-1 保留 remote-restore-state.json 供异常兜底
        if resolutionRestoredOK && ddcRestoredOK {
            clearRestoreBaselineAfterFullRestore()
        }

        // 统一释放防息屏断言与持久 UserIsActive 断言；若用户开启了「待命期防系统休眠断网」，继续保持 PreventUserIdleSystemSleep
        powerHelper.releasePreventDisplaySleep()
        powerHelper.releaseUserActivity()
        let keepSystemAwake = stateLock.withLock { standbyModeEnabled && preventSystemSleepInStandby }
        if keepSystemAwake {
            powerHelper.acquirePreventSystemSleep()
        }

        onStatusChanged?()
        return ((resolutionRestoredOK, !sunshineManager.isRunning), shouldLockAndSleep, lockGen)
    }

    private func clearRestoreBaselineAfterFullRestore() {
        let path = stateLock.withLock { self.restoreStatePath }
        if let path, !path.isEmpty {
            let fm = FileManager.default
            if fm.fileExists(atPath: path) {
                try? fm.removeItem(atPath: path)
            }
        }
        displayController.resetCapturedBaseline()
    }

    /// 异步调度可取消的方案 A 延迟锁屏任务：
    /// 1) 延时 1.2s 让外接屏切回 1920x1080 @120Hz 亮稳桌面，期间若有新 wake/unlock 到来则取消绝不反锁；
    /// 2) 一旦决定锁屏，先置 lockTransitionInFlight = true，调用 SACLockScreenImmediate() 后每 50ms 轮询直至系统确认已锁屏或满 1.5s 再释放守卫。
    private func scheduleCancellablePostRestoreLock(generation: UInt64) {
        let oldTask = stateLock.withLock { () -> Task<Void, Never>? in
            let prev = pendingLockTask
            pendingLockTask = Task { [weak self] in
                await self?.executeCancellablePostRestoreLock(generation: generation)
            }
            return prev
        }
        oldTask?.cancel()
    }

    private func executeCancellablePostRestoreLock(generation: UInt64) async {
        let delayNs = postRestoreLockDelayNanoseconds
        if delayNs > 0 {
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
        }

        let canStartLock = stateLock.withLock { () -> Bool in
            guard !Task.isCancelled, self.sessionGeneration == generation else { return false }
            self.lockTransitionInFlight = true
            return true
        }
        guard canStartLock else { return }

        defer {
            stateLock.withLock {
                self.lockTransitionInFlight = false
                if self.sessionGeneration == generation {
                    self.pendingLockTask = nil
                }
            }
            self.onStatusChanged?()
        }

        if let simLock = simulatedLockExecutor {
            simLock()
            let pollDeadline = Date().addingTimeInterval(max(0.05, lockTransitionPollingTimeoutSeconds))
            while (simulatedScreenLocked != true) && Date() < pollDeadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            onLockAndSleepExecuted?()
            return
        }

        if !hardwareActionsEnabled {
            onLockAndSleepExecuted?()
            return
        }

        _ = LockAndPowerHelper.lockScreenImmediate()
        let pollDeadline = Date().addingTimeInterval(max(0.2, lockTransitionPollingTimeoutSeconds))
        while !LockAndPowerHelper.isScreenLocked() && Date() < pollDeadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        onLockAndSleepExecuted?()
    }

    /// 供非待命模式退出（clientEnded）同步执行的方案 A 延迟锁屏
    private func triggerPostRestoreLockAndSleep() async {
        let gen = stateLock.withLock { self.sessionGeneration }
        await executeCancellablePostRestoreLock(generation: gen)
    }

    // MARK: - 免 root AES-256-GCM 锁屏加密解锁（GET /api/unlock/challenge & POST /api/session/unlock）

    public func issueUnlockChallenge() -> CompanionUnlockChallengeResponse {
        unlockManager.issueChallenge()
    }

    public func performEncryptedUnlock(
        challengeId: String,
        ciphertextBase64: String,
        token: String
    ) async -> (ok: Bool, status: Int, body: [String: Any], retryAfter: Int?) {
        let decrypted = unlockManager.consumeAndDecrypt(
            challengeId: challengeId,
            ciphertextBase64: ciphertextBase64,
            token: token
        )

        var password: String
        switch decrypted {
        case .rateLimited(let retryAfter):
            return (
                false,
                429,
                [
                    "ok": false,
                    "unlocked": false,
                    "error": "unlock_rate_limited",
                    "retryAfterSeconds": retryAfter,
                    "message": "解锁失败次数过多，请 \(retryAfter) 秒后再试"
                ],
                retryAfter
            )
        case .invalidOrExpiredChallenge:
            return (
                false,
                400,
                [
                    "ok": false,
                    "unlocked": false,
                    "error": "invalid_or_expired_challenge",
                    "message": "解锁挑战已失效或已使用，请重试"
                ],
                nil
            )
        case .decryptionFailed:
            return (
                false,
                403,
                [
                    "ok": false,
                    "unlocked": false,
                    "error": "decrypt_failed",
                    "message": "解锁密文校验失败，请确认配对码一致"
                ],
                nil
            )
        case .decrypted(let pw):
            password = pw
        }

        defer { password = "" }

        // 与 returnToStandby / wakeSession 共享 wakeTurn 串行互斥，彻底杜绝解锁与在途断开还原对撞
        await acquireWakeTurn()
        defer { releaseWakeTurn() }

        // 先取消任何尚未触发的延迟锁屏/宽限断开/旧看门狗，并推进会话代次
        let unlockGen = cancelPendingLockAndBumpGeneration()

        // 若正处于 SACLockScreenImmediate 异步生效过渡期，稍等其落定后再检查/解锁
        let settleDeadline = Date().addingTimeInterval(1.5)
        while stateLock.withLock({ lockTransitionInFlight }) && Date() < settleDeadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        let shouldManagePowerAssertions = hardwareActionsEnabled || powerHelper.usesCustomBackend
        let currentlyLocked = isEffectivelyScreenLocked()
        if !currentlyLocked {
            if shouldManagePowerAssertions {
                powerHelper.acquirePreventDisplaySleep(reason: "ScreenClipRemoteSessionActive")
                powerHelper.acquireOrRefreshUserActivity(reason: "ScreenClipRemoteSessionActive")
            }
            if !sunshineManager.isRunning {
                scheduleOrphanUnlockWatchdog(generation: unlockGen)
            }
            _ = unlockManager.recordUnlockOutcome(succeeded: true)
            return (true, 200, ["ok": true, "unlocked": true, "alreadyUnlocked": true], nil)
        }

        // 硬件解锁前先持久持留 PreventUserIdleDisplaySleep + UserIsActive，防止 WindowServer DMGrace 10s 到期把屏幕强行熄灭
        if shouldManagePowerAssertions {
            powerHelper.acquirePreventDisplaySleep(reason: "ScreenClipRemoteUnlockWake")
            powerHelper.acquireOrRefreshUserActivity(reason: "ScreenClipRemoteUnlockWake")
        }

        let unlocked: Bool
        if let simExec = simulatedUnlockExecutor {
            unlocked = simExec(password)
            if unlocked {
                simulatedScreenLocked = false
            }
        } else if hardwareActionsEnabled {
            let pwCopy = password
            unlocked = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    var ephemeral = pwCopy
                    let ok = LockAndPowerHelper.performHardwareScreenUnlock(password: ephemeral, maxWaitSeconds: 2.2)
                    ephemeral = ""
                    cont.resume(returning: ok)
                }
            }
        } else {
            unlocked = KeyCodeMapper.mapString(password) != nil
        }

        if unlocked {
            _ = unlockManager.recordUnlockOutcome(succeeded: true)
            // 硬件模式解锁后等待 800ms 让 WindowServer 完整退出 loginwindow 并稳住物理屏，随后二次刷新持久 UserIsActive 彻底清除 DMGrace 倒计时
            if hardwareActionsEnabled {
                try? await Task.sleep(nanoseconds: 800_000_000)
                powerHelper.acquirePreventDisplaySleep(reason: "ScreenClipRemoteSessionActive")
                powerHelper.acquireOrRefreshUserActivity(reason: "ScreenClipRemoteSessionActive")
            } else if shouldManagePowerAssertions {
                powerHelper.acquirePreventDisplaySleep(reason: "ScreenClipRemoteSessionActive")
                powerHelper.acquireOrRefreshUserActivity(reason: "ScreenClipRemoteSessionActive")
            }
            if !sunshineManager.isRunning {
                scheduleOrphanUnlockWatchdog(generation: unlockGen)
            }
            onStatusChanged?()
            return (true, 200, ["ok": true, "unlocked": true, "alreadyUnlocked": false], nil)
        }

        // 解锁未成功且非活跃远控态时，及时释放临时防息屏与 UserIsActive 断言避免电源断言残留
        if shouldManagePowerAssertions && !sunshineManager.isRunning {
            powerHelper.releasePreventDisplaySleep()
            powerHelper.releaseUserActivity()
        }

        if let retryAfter = unlockManager.recordUnlockOutcome(succeeded: false) {
            return (
                false,
                429,
                [
                    "ok": false,
                    "unlocked": false,
                    "error": "unlock_rate_limited",
                    "retryAfterSeconds": retryAfter,
                    "message": "解锁失败次数过多，请 \(retryAfter) 秒后再试"
                ],
                retryAfter
            )
        }

        return (
            false,
            403,
            [
                "ok": false,
                "unlocked": false,
                "error": "unlock_failed",
                "message": "解锁未生效，请核对开机密码或检查 Mac 辅助功能权限"
            ],
            nil
        )
    }

    /// 孤儿解锁看门狗：解锁成功后若 45 秒内未收到 POST /api/session/wake（代次未推进且 Sunshine 未启动），
    /// 自动释放 PreventDisplaySleep 与 UserIsActive 电源断言，并按 lockAndSleepOnDisconnect 开关安全回锁，避免 Mac 裸奔不息屏。
    private func scheduleOrphanUnlockWatchdog(generation: UInt64) {
        let timeoutNs = orphanUnlockWatchdogNanoseconds
        let oldTask = stateLock.withLock { () -> Task<Void, Never>? in
            let prev = pendingOrphanUnlockTask
            pendingOrphanUnlockTask = Task { [weak self] in
                await self?.executeOrphanUnlockWatchdog(generation: generation, timeoutNanoseconds: timeoutNs)
            }
            return prev
        }
        oldTask?.cancel()
    }

    private func executeOrphanUnlockWatchdog(generation: UInt64, timeoutNanoseconds: UInt64) async {
        if timeoutNanoseconds > 0 {
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
            } catch {
                return
            }
        }

        let (shouldCleanup, shouldLock) = stateLock.withLock { () -> (Bool, Bool) in
            guard !Task.isCancelled, self.sessionGeneration == generation else {
                return (false, false)
            }
            if self.sunshineManager.isRunning {
                self.pendingOrphanUnlockTask = nil
                return (false, false)
            }
            self.pendingOrphanUnlockTask = nil
            return (true, self.lockAndSleepOnDisconnect)
        }
        guard shouldCleanup else { return }

        if hardwareActionsEnabled || powerHelper.usesCustomBackend {
            powerHelper.releasePreventDisplaySleep()
            powerHelper.releaseUserActivity()
        }
        guard shouldLock else {
            onStatusChanged?()
            return
        }

        let canLock = stateLock.withLock { () -> Bool in
            guard !Task.isCancelled, self.sessionGeneration == generation, !self.sunshineManager.isRunning else {
                return false
            }
            self.lockTransitionInFlight = true
            return true
        }
        guard canLock else { return }

        defer {
            stateLock.withLock {
                self.lockTransitionInFlight = false
            }
            self.onStatusChanged?()
        }

        if let simLock = simulatedLockExecutor {
            simLock()
            let pollDeadline = Date().addingTimeInterval(max(0.05, lockTransitionPollingTimeoutSeconds))
            while (simulatedScreenLocked != true) && Date() < pollDeadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            onLockAndSleepExecuted?()
            return
        }

        if !hardwareActionsEnabled {
            onLockAndSleepExecuted?()
            return
        }

        _ = LockAndPowerHelper.lockScreenImmediate()
        let pollDeadline = Date().addingTimeInterval(max(0.2, lockTransitionPollingTimeoutSeconds))
        while !LockAndPowerHelper.isScreenLocked() && Date() < pollDeadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        onLockAndSleepExecuted?()
    }

    // MARK: - 显示器切信号源掉线自动兜底（去抖 450ms 二次确认 -> 挂起 16:9 虚拟横屏 + 重启 Sunshine）

    private func installScreenParametersObserverIfNeeded() {
        let alreadyInstalled = stateLock.withLock { screenObserverToken != nil }
        guard !alreadyInstalled else { return }
        let token = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleDisplayConfigurationChanged()
        }
        stateLock.withLock {
            if screenObserverToken == nil {
                screenObserverToken = token
            } else {
                NotificationCenter.default.removeObserver(token)
            }
        }
    }

    private func removeScreenParametersObserver() {
        let token = stateLock.withLock { () -> NSObjectProtocol? in
            let t = screenObserverToken
            screenObserverToken = nil
            return t
        }
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }

    /// 监听到屏幕拓扑变更时触发：远控活跃期间若物理屏掉线导致在线物理屏归零（450ms 二次确认），自动挂起 16:9 虚拟横屏并重启 Sunshine 不断流
    public func handleDisplayConfigurationChanged(debounceNanoseconds: UInt64 = 450_000_000) {
        let shouldMonitor = sunshineManager.isRunning && !isHeadlessVirtualActive && !portraitVirtualController.isActive
        guard shouldMonitor else { return }

        stateLock.withLock {
            displayLossTask?.cancel()
            displayLossTask = Task { [weak self] in
                if debounceNanoseconds > 0 {
                    try? await Task.sleep(nanoseconds: debounceNanoseconds)
                }
                guard let self, !Task.isCancelled else { return }
                await self.confirmDisplayLossAndActivateHeadlessFallback()
            }
        }
    }

    private func confirmDisplayLossAndActivateHeadlessFallback() async {
        guard sunshineManager.isRunning, !isHeadlessVirtualActive, !portraitVirtualController.isActive else {
            return
        }
        guard currentOnlinePhysicalDisplayCount() == 0 else {
            return
        }

        let currentPreset = stateLock.withLock { displayPreset }
        let fallbackDims: (width: Int, height: Int) = {
            if currentPreset == "portrait_1680" {
                return (HelperConstants.defaultPortraitLogicalWidth, HelperConstants.defaultPortraitLogicalHeight)
            }
            if currentPreset == "landscape_1152" {
                return (HelperConstants.defaultLandscapeLogicalWidth, HelperConstants.defaultLandscapeLogicalHeight)
            }
            return (1920, 1080)
        }()

        let activated = activateHeadlessVirtualFallbackIfNeeded(
            width: fallbackDims.width,
            height: fallbackDims.height
        )
        guard activated else { return }

        _ = await sunshineManager.restartAndWaitUntilReady(
            timeoutSeconds: 3.5,
            tcpPortToProbe: sunshineReadyTCPPort
        )
        onStatusChanged?()
    }

    @discardableResult
    private func activateHeadlessVirtualFallbackIfNeeded(width: Int, height: Int) -> Bool {
        if !hardwareActionsEnabled {
            stateLock.withLock {
                simulatedHeadlessVirtualActive = true
                ddcDimmed = false
            }
            return true
        }
        if headlessVirtualController.isActive {
            _ = headlessVirtualController.switchMode(width: width, height: height)
            inputInjector.updateTargetDisplay(headlessVirtualController.virtualDisplayID)
            return true
        }
        guard HeadlessVirtualDisplayController.isSupported else {
            return false
        }
        do {
            let vID = try headlessVirtualController.activate(
                width: width,
                height: height,
                refreshRate: HelperConstants.defaultLandscapeRefreshRate
            )
            inputInjector.updateTargetDisplay(vID)
            stateLock.withLock {
                ddcDimmed = false
            }
            return true
        } catch {
            return false
        }
    }

    private func resolveTargetDimensions(for req: CompanionWakeRequest) -> (width: Int, height: Int) {
        let preset = req.preset?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch preset {
        case "landscape_1152":
            return (HelperConstants.defaultLandscapeLogicalWidth, HelperConstants.defaultLandscapeLogicalHeight)
        case "portrait_1680":
            return (HelperConstants.defaultPortraitLogicalWidth, HelperConstants.defaultPortraitLogicalHeight)
        case "custom":
            if let valid = CompanionResolutionOption.validated(width: req.width, height: req.height) {
                return (valid.width, valid.height)
            }
        default:
            if let valid = CompanionResolutionOption.validated(width: req.width, height: req.height) {
                return (valid.width, valid.height)
            }
        }
        return (HelperConstants.defaultLandscapeLogicalWidth, HelperConstants.defaultLandscapeLogicalHeight)
    }

    /// 首次快照原始工作显示模式与纯亮度（VCP 0x10）基线（严守 GREEN_LOCK-1：已存在文件绝不覆写，绝不写入 0x12/0x16/0x18/0x1A）
    private func ensureDisplayBaselineCaptured() {
        if !hardwareActionsEnabled {
            let (path, standby) = stateLock.withLock { (self.restoreStatePath, self.standbyMode) }
            if let path, !path.isEmpty, !isHeadlessVirtualActive, currentOnlinePhysicalDisplayCount() > 0 {
                _ = displayController.captureSyntheticBaselineIfNeeded(
                    restoreStatePath: path,
                    standbyMode: standby
                )
            }
            return
        }
        guard !headlessVirtualController.isActive else { return }
        guard currentOnlinePhysicalDisplayCount() > 0 else { return }
        let primaryID = DisplayModeController.primaryDisplayID()
        inputInjector.updateTargetDisplay(primaryID)

        let probe = ddcController.probeSupport()
        let snapshot = probe.supported
            ? ddcController.snapshotOriginalLevelsIfNeeded()
            : (supported: false, brightness: nil, contrast: nil, redGain: nil, greenGain: nil, blueGain: nil)

        let (path, standby) = stateLock.withLock { () -> (String?, StandbyModeKind) in
            self.ddcSupported = probe.supported
            if let cur = probe.currentBrightness {
                self.currentBrightness = cur
            }
            return (self.restoreStatePath, self.standbyMode)
        }

        let safeOriginalBrightness: Int? = {
            if let b = snapshot.brightness, b > 0 { return b }
            if let cur = probe.currentBrightness, cur > 0 { return cur }
            return nil
        }()

        _ = displayController.captureOriginalModeIfNeeded(
            for: primaryID,
            restoreStatePath: path,
            originalDDCBrightness: safeOriginalBrightness,
            originalDDCContrast: nil,
            originalDDCRedGain: nil,
            originalDDCGreenGain: nil,
            originalDDCBlueGain: nil,
            standbyMode: standby
        )
    }

    // MARK: - 状态快照（严格对齐 GET /api/status）

    public func currentStatusResponse() -> CompanionStatusResponse {
        let (preset, dimmed, blackout, bright, name, standby) = stateLock.withLock {
            (displayPreset, ddcDimmed, blackoutEnabled, currentBrightness, hostName, standbyModeEnabled)
        }

        let isLocked = isEffectivelyScreenLocked()
        let unlockCap = AXIsProcessTrusted() || CGPreflightPostEventAccess()
        let ipv6 = CompanionNetworkHelper.detectPublicGlobalIPv6()

        return CompanionStatusResponse(
            ok: true,
            sunshineRunning: sunshineManager.isRunning,
            sunshineInstalled: sunshineManager.isInstalled,
            sunshinePermissionMissing: sunshineManager.screenCapturePermissionMissing,
            accessibilityGranted: AXIsProcessTrusted(),
            speechAvailable: LocalSpeechRecognizer.isSupported,
            displayPreset: preset,
            ddcDimmed: dimmed,
            blackoutEnabled: blackout,
            brightness: bright,
            virtualPortrait: portraitVirtualController.isActive,
            cursorHiddenInStream: sunshineManager.supportsCursorSuppression,
            standbyMode: standby,
            headlessVirtualActive: isHeadlessVirtualActive,
            onlineDisplayCount: currentOnlinePhysicalDisplayCount(),
            screenLocked: isLocked,
            unlockSupported: unlockCap,
            publicIPv6: ipv6,
            streamAudioEnabled: sunshineManager.streamAudioEnabled,
            resolutions: CompanionResolutionOption.whitelistLabels,
            hostName: name
        )
    }

    public func currentDisplayDimensions() -> (width: Int, height: Int, ddcSupported: Bool) {
        let targetID: CGDirectDisplayID
        if portraitVirtualController.isActive {
            targetID = portraitVirtualController.virtualDisplayID
        } else if headlessVirtualController.isActive {
            targetID = headlessVirtualController.virtualDisplayID
        } else {
            targetID = displayController.currentOriginalDisplayID
        }
        let mode = CGDisplayCopyDisplayMode(targetID)
        let ddcSup = stateLock.withLock { ddcSupported }
        return (mode?.width ?? 0, mode?.height ?? 0, ddcSup)
    }

    /// 当前已激活的虚拟显示器 DisplayID（优先竖屏虚拟屏，其次无头虚拟横屏；未激活时返回 0，仅数字 ID 用于脱敏诊断日志）
    public var activeVirtualDisplayID: CGDirectDisplayID {
        if portraitVirtualController.isActive {
            return portraitVirtualController.virtualDisplayID
        }
        if headlessVirtualController.isActive {
            return headlessVirtualController.virtualDisplayID
        }
        return 0
    }

    // MARK: - 1. 分辨率与虚拟竖屏切换（POST /api/resolution，严格 FIFO 串行防竞态 + 回读核实绝不假报 200）

    private func acquireResolutionTurn() async {
        let acquiredImmediately = stateLock.withLock { () -> Bool in
            if !resolutionBusy {
                resolutionBusy = true
                return true
            }
            return false
        }
        if acquiredImmediately { return }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let acquiredNow = stateLock.withLock { () -> Bool in
                if !resolutionBusy {
                    resolutionBusy = true
                    return true
                }
                resolutionWaiters.append(cont)
                return false
            }
            if acquiredNow {
                cont.resume()
            }
        }
    }

    private func releaseResolutionTurn() {
        let next = stateLock.withLock { () -> CheckedContinuation<Void, Never>? in
            if !resolutionWaiters.isEmpty {
                return resolutionWaiters.removeFirst()
            }
            resolutionBusy = false
            return nil
        }
        next?.resume()
    }

    public func applyResolution(_ req: CompanionResolutionRequest) async -> (ok: Bool, status: Int, body: [String: Any]) {
        await acquireResolutionTurn()
        defer { releaseResolutionTurn() }
        return await performApplyResolutionSerialized(req)
    }

    private func performApplyResolutionSerialized(_ req: CompanionResolutionRequest) async -> (ok: Bool, status: Int, body: [String: Any]) {
        let preset = req.preset.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if !hardwareActionsEnabled {
            let wasVirtualPortrait = stateLock.withLock { self.simulatedVirtualPortrait }
            var targetWidth: Int? = req.width
            var targetHeight: Int? = req.height
            var resolvedPresetName = preset
            switch preset {
            case "landscape_1152":
                targetWidth = HelperConstants.defaultLandscapeLogicalWidth
                targetHeight = HelperConstants.defaultLandscapeLogicalHeight
            case "portrait_1680":
                targetWidth = HelperConstants.defaultPortraitLogicalWidth
                targetHeight = HelperConstants.defaultPortraitLogicalHeight
            case "virtual_portrait":
                targetWidth = HelperConstants.portraitVirtualLogicalWidth
                targetHeight = HelperConstants.portraitVirtualLogicalHeight
            case "restore":
                resolvedPresetName = "original"
            case "custom":
                guard let valid = CompanionResolutionOption.validated(width: req.width, height: req.height) else {
                    return (false, 400, ["ok": false, "error": "invalid_resolution", "message": "分辨率不在受支持的 16:9 白名单内", "switched": false, "sunshineRestarted": false])
                }
                targetWidth = valid.width
                targetHeight = valid.height
                resolvedPresetName = valid.label
            default:
                return (false, 400, ["ok": false, "error": "invalid_preset", "message": "不支持的分辨率预设：\(req.preset)", "switched": false, "sunshineRestarted": false])
            }

            let nextVirtualPortrait = (preset == "virtual_portrait")
            if let sim = simulatedResolutionHandler {
                let r = sim(preset, targetWidth, targetHeight)
                let isPhysicalTarget = (preset == "landscape_1152" || preset == "portrait_1680" || preset == "custom")
                if isPhysicalTarget && !r.switched && !r.matched {
                    return (false, 500, [
                        "ok": false,
                        "error": "display_mode_switch_failed",
                        "message": "Mac 分辨率切换未生效（当前仍为 \(r.width)x\(r.height)，cgError=\(r.cgError)）",
                        "width": r.width,
                        "height": r.height,
                        "switched": false,
                        "sunshineRestarted": false
                    ])
                }
                stateLock.withLock {
                    displayPreset = resolvedPresetName
                    simulatedVirtualPortrait = nextVirtualPortrait
                }
                var sunshineRestarted = false
                if wasVirtualPortrait != nextVirtualPortrait && sunshineManager.isRunning {
                    sunshineRestarted = await sunshineManager.restartAndWaitUntilReady(timeoutSeconds: 2.5)
                }
                return (true, 200, [
                    "ok": true,
                    "displayPreset": resolvedPresetName,
                    "width": r.width,
                    "height": r.height,
                    "switched": r.switched,
                    "virtualPortrait": nextVirtualPortrait,
                    "sunshineRestarted": sunshineRestarted
                ])
            }

            stateLock.withLock {
                displayPreset = resolvedPresetName
                simulatedVirtualPortrait = nextVirtualPortrait
            }
            var sunshineRestarted = false
            if wasVirtualPortrait != nextVirtualPortrait && sunshineManager.isRunning {
                sunshineRestarted = await sunshineManager.restartAndWaitUntilReady(timeoutSeconds: 2.5)
            }
            return (true, 200, [
                "ok": true,
                "displayPreset": resolvedPresetName,
                "width": targetWidth ?? 0,
                "height": targetHeight ?? 0,
                "switched": true,
                "virtualPortrait": nextVirtualPortrait,
                "headlessVirtualActive": isHeadlessVirtualActive,
                "sunshineRestarted": sunshineRestarted
            ])
        }

        // 虚拟横屏兜底激活期间：直接切换虚拟横屏 16:9 HiDPI 模式，绝不触碰物理屏或物理 DDC
        if headlessVirtualController.isActive {
            let target: (width: Int, height: Int, presetName: String)
            switch preset {
            case "landscape_1152":
                target = (HelperConstants.defaultLandscapeLogicalWidth, HelperConstants.defaultLandscapeLogicalHeight, "landscape_1152")
            case "portrait_1680":
                target = (HelperConstants.defaultPortraitLogicalWidth, HelperConstants.defaultPortraitLogicalHeight, "portrait_1680")
            case "custom":
                guard let valid = CompanionResolutionOption.validated(width: req.width, height: req.height) else {
                    return (false, 400, ["ok": false, "error": "invalid_resolution", "message": "分辨率不在受支持的 16:9 白名单内", "switched": false, "sunshineRestarted": false])
                }
                target = (valid.width, valid.height, valid.label)
            case "restore":
                if currentOnlinePhysicalDisplayCount() > 0 {
                    headlessVirtualController.deactivate()
                    let restored = displayController.restoreOriginalMode()
                    inputInjector.updateTargetDisplay(displayController.currentOriginalDisplayID)
                    var restarted = false
                    if sunshineManager.isRunning {
                        restarted = await sunshineManager.restartAndWaitUntilReady(timeoutSeconds: 3.5, tcpPortToProbe: sunshineReadyTCPPort)
                    }
                    stateLock.withLock { displayPreset = "original" }
                    let dims = currentDisplayDimensions()
                    onStatusChanged?()
                    return (true, 200, [
                        "ok": true,
                        "displayPreset": "original",
                        "width": dims.width,
                        "height": dims.height,
                        "switched": restored,
                        "virtualPortrait": false,
                        "headlessVirtualActive": false,
                        "sunshineRestarted": restarted
                    ])
                }
                target = (1920, 1080, "1920x1080")
            case "virtual_portrait":
                return (false, 409, [
                    "ok": false,
                    "error": "headless_virtual_active",
                    "message": "当前处于无外接物理屏的 16:9 虚拟横屏兜底模式，暂不支持同时叠加竖屏镜像",
                    "switched": false,
                    "sunshineRestarted": false
                ])
            default:
                return (false, 400, ["ok": false, "error": "invalid_preset", "message": "不支持的分辨率预设：\(req.preset)", "switched": false, "sunshineRestarted": false])
            }

            let switchedVirtual = headlessVirtualController.switchMode(
                width: target.width,
                height: target.height,
                refreshRate: HelperConstants.defaultLandscapeRefreshRate
            )
            inputInjector.updateTargetDisplay(headlessVirtualController.virtualDisplayID)
            guard switchedVirtual else {
                let liveDims = currentDisplayDimensions()
                return (false, 500, [
                    "ok": false,
                    "error": "virtual_display_mode_switch_failed",
                    "message": "无头虚拟横屏切换至 \(target.width)x\(target.height) 失败（当前 \(liveDims.width)x\(liveDims.height)）",
                    "width": liveDims.width,
                    "height": liveDims.height,
                    "switched": false,
                    "headlessVirtualActive": true,
                    "sunshineRestarted": false
                ])
            }
            stateLock.withLock {
                displayPreset = target.presetName
            }
            let dims = currentDisplayDimensions()
            onStatusChanged?()
            return (true, 200, [
                "ok": true,
                "displayPreset": target.presetName,
                "width": dims.width,
                "height": dims.height,
                "switched": true,
                "virtualPortrait": false,
                "headlessVirtualActive": true,
                "sunshineRestarted": false
            ])
        }

        ensureDisplayBaselineCaptured()
        let physicalID = displayController.currentOriginalDisplayID
        let wasVirtualPortrait = portraitVirtualController.isActive

        var switchedPhysical = false
        var matchedTarget = false
        var lastCGError: Int32 = 0
        var expectedTargets: [(width: Int, height: Int)] = []
        var nextPresetName = preset

        switch preset {
        case "landscape_1152":
            if portraitVirtualController.isActive {
                portraitVirtualController.deactivate()
            }
            let tw = HelperConstants.defaultLandscapeLogicalWidth
            let th = HelperConstants.defaultLandscapeLogicalHeight
            expectedTargets = [(tw, th)]
            switch displayController.switchToLandscapeHiDPIDetailed(
                width: tw,
                height: th,
                refreshRate: HelperConstants.defaultLandscapeRefreshRate
            ) {
            case .switched:
                switchedPhysical = true
                matchedTarget = true
            case .alreadyMatched:
                switchedPhysical = false
                matchedTarget = true
            case .failed(let code):
                switchedPhysical = false
                matchedTarget = false
                lastCGError = code
            }
            inputInjector.updateTargetDisplay(physicalID)

        case "portrait_1680":
            if portraitVirtualController.isActive {
                portraitVirtualController.deactivate()
            }
            let fallbacks: [(Int, Int)] = [(1680, 945), (1536, 864), (1440, 810), (1152, 648)]
            expectedTargets = fallbacks
            for cand in fallbacks {
                switch displayController.switchToLandscapeHiDPIDetailed(
                    width: cand.0,
                    height: cand.1,
                    refreshRate: HelperConstants.defaultLandscapeRefreshRate
                ) {
                case .switched:
                    switchedPhysical = true
                    matchedTarget = true
                case .alreadyMatched:
                    switchedPhysical = false
                    matchedTarget = true
                case .failed(let code):
                    lastCGError = code
                }
                if matchedTarget {
                    break
                }
            }
            inputInjector.updateTargetDisplay(physicalID)

        case "virtual_portrait":
            guard PortraitVirtualDisplayController.isSupported else {
                return (false, 501, ["ok": false, "error": "virtual_portrait_unsupported", "message": "当前系统不支持 540×1170 虚拟竖屏", "switched": false])
            }
            do {
                let vID = try portraitVirtualController.activate(mirroring: physicalID)
                inputInjector.updateTargetDisplay(vID)
                switchedPhysical = true
                matchedTarget = true
            } catch {
                return (false, 500, ["ok": false, "error": "virtual_portrait_failed", "message": error.localizedDescription, "switched": false])
            }

        case "custom":
            guard let valid = CompanionResolutionOption.validated(width: req.width, height: req.height) else {
                return (false, 400, ["ok": false, "error": "invalid_resolution", "message": "分辨率不在受支持的 16:9 白名单内", "switched": false])
            }
            if portraitVirtualController.isActive {
                portraitVirtualController.deactivate()
            }
            expectedTargets = [(valid.width, valid.height)]
            switch displayController.switchToLandscapeHiDPIDetailed(
                width: valid.width,
                height: valid.height,
                refreshRate: HelperConstants.defaultLandscapeRefreshRate
            ) {
            case .switched:
                switchedPhysical = true
                matchedTarget = true
            case .alreadyMatched:
                switchedPhysical = false
                matchedTarget = true
            case .failed(let code):
                switchedPhysical = false
                matchedTarget = false
                lastCGError = code
            }
            inputInjector.updateTargetDisplay(physicalID)
            nextPresetName = valid.label

        case "restore":
            if portraitVirtualController.isActive {
                portraitVirtualController.deactivate()
            }
            let restored = displayController.restoreOriginalMode()
            switchedPhysical = restored
            matchedTarget = restored
            if !restored {
                lastCGError = displayController.lastApplyErrorCode
            }
            inputInjector.updateTargetDisplay(physicalID)
            nextPresetName = "original"

        default:
            return (false, 400, ["ok": false, "error": "invalid_preset", "message": "不支持的分辨率预设：\(req.preset)", "switched": false])
        }

        // 若物理切换失败，且当前实际逻辑宽高也不等于任何目标宽高，绝不假报 200！
        let isPhysicalModeSwitch = (preset == "landscape_1152" || preset == "portrait_1680" || preset == "custom")
        if isPhysicalModeSwitch && !switchedPhysical && !matchedTarget {
            let liveDims = currentDisplayDimensions()
            let actuallyMatched = expectedTargets.contains { $0.width == liveDims.width && $0.height == liveDims.height }
            if !actuallyMatched {
                let errCode = lastCGError != 0 ? lastCGError : displayController.lastApplyErrorCode
                return (false, 500, [
                    "ok": false,
                    "error": "display_mode_switch_failed",
                    "message": "Mac 分辨率切换未生效（当前仍为 \(liveDims.width)x\(liveDims.height)，cgError=\(errCode)）",
                    "width": liveDims.width,
                    "height": liveDims.height,
                    "switched": false,
                    "sunshineRestarted": false
                ])
            }
        }

        if switchedPhysical {
            try? await Task.sleep(nanoseconds: 500_000_000)
            let shouldKeepDim = stateLock.withLock { self.ddcDimmed && self.ddcSupported }
            if shouldKeepDim {
                ddcController.invalidateCachedService()
                let dimRes = ddcController.dimToZeroVerified()
                stateLock.withLock {
                    self.ddcDimmed = dimRes.ok
                    if dimRes.ok {
                        self.currentBrightness = 0
                    }
                }
            }
        }

        // 虚拟竖屏创建或销毁后，Sunshine macOS 必须重启以重新枚举并绑定新的主显示器（避免旧 AVCaptureSession 冻结）
        let nowVirtualPortrait = portraitVirtualController.isActive
        let virtualDisplayToggled = (preset == "virtual_portrait" && nowVirtualPortrait)
            || (wasVirtualPortrait && !nowVirtualPortrait)
        var sunshineRestarted = false
        if virtualDisplayToggled && sunshineManager.isRunning {
            sunshineRestarted = await sunshineManager.restartAndWaitUntilReady(
                timeoutSeconds: 5.0,
                tcpPortToProbe: sunshineReadyTCPPort
            )
        }

        stateLock.withLock {
            displayPreset = nextPresetName
        }

        let dims = currentDisplayDimensions()
        onStatusChanged?()
        return (true, 200, [
            "ok": true,
            "displayPreset": nextPresetName,
            "width": dims.width,
            "height": dims.height,
            "switched": switchedPhysical,
            "virtualPortrait": nowVirtualPortrait,
            "sunshineRestarted": sunshineRestarted
        ])
    }

    // MARK: - 2. 隐私控制：纯亮度单通道 DDC（VCP 0x10）与最高护屏黑幕独立开关（严格 FIFO 串行防并发竞态）

    private func acquirePrivacyTurn() async {
        let acquiredImmediately = stateLock.withLock { () -> Bool in
            if !privacyBusy {
                privacyBusy = true
                return true
            }
            return false
        }
        if acquiredImmediately { return }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let acquiredNow = stateLock.withLock { () -> Bool in
                if !privacyBusy {
                    privacyBusy = true
                    return true
                }
                privacyWaiters.append(cont)
                return false
            }
            if acquiredNow {
                cont.resume()
            }
        }
    }

    private func releasePrivacyTurn() {
        let next = stateLock.withLock { () -> CheckedContinuation<Void, Never>? in
            if !privacyWaiters.isEmpty {
                return privacyWaiters.removeFirst()
            }
            privacyBusy = false
            return nil
        }
        next?.resume()
    }

    @discardableResult
    public func applyPrivacy(
        ddcDim: Bool?,
        blackout: Bool?,
        brightness: Int? = nil,
        expectedGeneration: UInt64? = nil
    ) async -> (ddcDimmed: Bool, blackoutEnabled: Bool, brightness: Int?, rejected: Bool) {
        await acquirePrivacyTurn()
        defer { releasePrivacyTurn() }

        // 方案 A：彻底停用软件黑色隐私窗，若旧客户端传入 blackout 则安全忽略并固定保持 blackoutEnabled = false
        _ = blackout

        // Bug #1 守卫：若会话代次已过期，或在待命空闲态（Sunshine 未运行）试图执行硬件压暗/调亮，
        // 必须直接安全拒绝，绝不触碰 DDC 或把刚还原的外接屏反手压黑到 0%
        let wantsDimOrBright = (ddcDim == true || brightness != nil)
        if let expectedGen = expectedGeneration {
            let currentGen = stateLock.withLock { self.sessionGeneration }
            if currentGen != expectedGen {
                let snapshot = stateLock.withLock { (self.ddcDimmed, self.blackoutEnabled, self.currentBrightness) }
                return (snapshot.0, snapshot.1, snapshot.2, true)
            }
        }
        if isStandbyModeEnabled && !sunshineManager.isRunning && wantsDimOrBright {
            let snapshot = stateLock.withLock { (self.ddcDimmed, self.blackoutEnabled, self.currentBrightness) }
            return (snapshot.0, snapshot.1, snapshot.2, true)
        }

        // 无头虚拟横屏激活期间无物理屏可调背光：安全跳过 DDC 操作，不报错、不阻塞
        if isHeadlessVirtualActive {
            stateLock.withLock {
                self.ddcDimmed = false
                self.blackoutEnabled = false
            }
            onStatusChanged?()
            return (false, false, nil, false)
        }

        if !hardwareActionsEnabled {
            if let sim = simulatedPrivacyHandler {
                let res = sim(ddcDim, false)
                stateLock.withLock {
                    if let targetBright = brightness {
                        let clamped = max(0, min(100, targetBright))
                        self.currentBrightness = clamped
                        self.ddcDimmed = (clamped == 0)
                    } else if let d = res.ddcDimmed {
                        self.ddcDimmed = d
                        if d { self.currentBrightness = 0 }
                    } else if let wantDim = ddcDim {
                        self.ddcDimmed = wantDim
                        if wantDim { self.currentBrightness = 0 }
                    }
                    self.blackoutEnabled = false
                }
            } else {
                stateLock.withLock {
                    if let targetBright = brightness {
                        let clamped = max(0, min(100, targetBright))
                        self.currentBrightness = clamped
                        self.ddcDimmed = (clamped == 0)
                    } else if let wantDim = ddcDim {
                        self.ddcDimmed = wantDim
                        if wantDim {
                            self.currentBrightness = 0
                        } else if self.currentBrightness == 0 {
                            self.currentBrightness = 50
                        }
                    }
                    self.blackoutEnabled = false
                }
            }
            let out = stateLock.withLock { (self.ddcDimmed, self.blackoutEnabled, self.currentBrightness) }
            onStatusChanged?()
            return (out.0, out.1, out.2, false)
        }

        if let targetBright = brightness {
            let clamped = max(0, min(100, targetBright))
            ensureDisplayBaselineCaptured()
            ddcController.invalidateCachedService()
            let res = ddcController.setBrightnessVerified(clamped, maxDurationSeconds: 4.5)
            stateLock.withLock {
                self.ddcSupported = res.supported
                if res.ok {
                    self.currentBrightness = clamped
                    self.ddcDimmed = (clamped == 0)
                } else if let live = res.brightness {
                    self.currentBrightness = live
                    self.ddcDimmed = (live == 0)
                }
                self.blackoutEnabled = false
            }
        } else if let wantDim = ddcDim {
            ensureDisplayBaselineCaptured()
            if wantDim {
                ddcController.invalidateCachedService()
                let res = ddcController.dimToZeroVerified(maxDurationSeconds: 4.5)
                stateLock.withLock {
                    self.ddcSupported = res.supported
                    // 诚实上报真实回读结果：未验证压暗成功绝不虚报 ddcDimmed = true
                    self.ddcDimmed = res.ok
                    if res.ok {
                        self.currentBrightness = 0
                    }
                    self.blackoutEnabled = false
                }
            } else {
                ddcController.invalidateCachedService()
                let expectedOriginal = ddcController.savedBrightnessSnapshot
                let restored = ddcController.restoreOriginalBrightness(maxDurationSeconds: 3.5)
                // 超时或失败时绝不追加无上限 readBrightness() 阻塞；成功时回读校验已验证等于 expectedOriginal
                let liveAfterRestore = restored ? expectedOriginal : nil
                let actualStillDimmed = restored ? false : ddcController.isDimmedState
                stateLock.withLock {
                    self.ddcDimmed = actualStillDimmed
                    if let liveAfterRestore {
                        self.currentBrightness = liveAfterRestore
                    }
                    self.blackoutEnabled = false
                }
            }
        } else {
            stateLock.withLock {
                self.blackoutEnabled = false
            }
        }

        let out = stateLock.withLock { (self.ddcDimmed, self.blackoutEnabled, self.currentBrightness) }
        onStatusChanged?()
        return (out.0, out.1, out.2, false)
    }

    // MARK: - 3. 切桌面、剪贴板历史、滚轮、鼠标、键盘（PROTECT-2 零剪贴板触碰）

    public func switchSpace(direction rawDir: String) -> (ok: Bool, status: Int, error: String?) {
        let norm = rawDir.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let dir: DesktopSpaceDirection
        switch norm {
        case "left": dir = .left
        case "right": dir = .right
        default: return (false, 400, "invalid_direction")
        }
        guard hardwareActionsEnabled else { return (true, 200, nil) }
        let ok = inputInjector.switchDesktopSpace(dir)
        return (ok, ok ? 200 : 500, ok ? nil : "space_switch_failed")
    }

    public func openClipboardHistory() -> Bool {
        guard hardwareActionsEnabled else { return true }
        return inputInjector.performAction(name: "screenclip_clipboard", hotkeyId: "screenclip_clipboard")
    }

    public func triggerCapture() -> Bool {
        guard hardwareActionsEnabled else { return true }
        return inputInjector.performAction(name: "screenclip_capture", hotkeyId: "screenclip_capture")
    }

    public func scroll(dx: Double, dy: Double) {
        guard hardwareActionsEnabled else { return }
        inputInjector.handleScroll(dx: dx, dy: dy, smooth: true)
    }

    public func handleMouse(action rawAction: String) -> (ok: Bool, status: Int, error: String?) {
        let act = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch act {
        case "right_click":
            if hardwareActionsEnabled { inputInjector.handleMouseClick(button: "right", clicks: 1) }
            return (true, 200, nil)
        case "left_click":
            if hardwareActionsEnabled { inputInjector.handleMouseClick(button: "left", clicks: 1) }
            return (true, 200, nil)
        case "left_down":
            if hardwareActionsEnabled { inputInjector.handleMouseButton(button: "left", isDown: true) }
            return (true, 200, nil)
        case "left_up":
            if hardwareActionsEnabled { inputInjector.handleMouseButton(button: "left", isDown: false) }
            return (true, 200, nil)
        default:
            return (false, 400, "invalid_mouse_action")
        }
    }

    public func handleKey(_ req: CompanionKeyRequest) -> (ok: Bool, status: Int, error: String?) {
        let act = req.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch act {
        case "backspace", "delete_chars":
            let cnt = max(1, min(500, req.count ?? 1))
            if hardwareActionsEnabled { inputInjector.injectBackspaceRepeat(count: cnt) }
            return (true, 200, nil)

        case "enter":
            if hardwareActionsEnabled { _ = inputInjector.handleKeyEvent(code: "Enter", modifiers: [], isDown: nil) }
            return (true, 200, nil)

        case "text":
            let text = req.text ?? ""
            guard !text.isEmpty else { return (false, 400, "empty_text") }
            if hardwareActionsEnabled { inputInjector.injectUnicodeText(text) }
            return (true, 200, nil)

        case "shortcut":
            guard let key = req.key, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return (false, 400, "missing_key")
            }
            let mods = req.modifiers ?? []
            if W3CKeyMap.isBlockedSystemShortcut(code: key, modifiers: mods) {
                return (false, 403, "blocked_system_shortcut")
            }
            guard W3CKeyMap.keyCode(for: key) != nil else {
                return (false, 400, "unknown_key")
            }
            if hardwareActionsEnabled {
                _ = inputInjector.handleKeyEvent(code: key, modifiers: mods, isDown: nil)
            }
            return (true, 200, nil)

        default:
            return (false, 400, "invalid_key_action")
        }
    }

    // MARK: - 4. 离线中文语音（TCP 有序二进制 PCM 流 + 零剪贴板直输 + String.count）

    public func startVoiceSession(sampleRate: Int = 16000, lang: String = "zh-CN") async -> (ok: Bool, status: Int, body: [String: Any]) {
        let turnId = UUID().uuidString
        guard hardwareActionsEnabled else {
            stateLock.withLock {
                simulatedVoiceChunkCounts[turnId] = 0
            }
            return (true, 200, ["ok": true, "turnId": turnId])
        }
        let result = await speechRecognizer.startSessionAsync(id: turnId, sampleRate: sampleRate, channels: 1, lang: lang)
        if result.ok {
            return (true, 200, ["ok": true, "turnId": turnId])
        }
        let status = (result.errorCode == "speech_unauthorized") ? 403 : 503
        return (false, status, [
            "ok": false,
            "turnId": turnId,
            "error": result.errorCode ?? "speech_start_failed",
            "message": result.message ?? "启动语音识别失败"
        ])
    }

    public func appendVoiceChunk(turnId: String, seq: Int, pcmData: Data) -> (ok: Bool, status: Int, body: [String: Any]) {
        guard !turnId.isEmpty else {
            return (false, 400, ["ok": false, "error": "missing_turn_id"])
        }
        guard !pcmData.isEmpty else {
            return (false, 400, ["ok": false, "error": "empty_audio_chunk"])
        }
        guard pcmData.count % 2 == 0 else {
            return (false, 400, ["ok": false, "error": "unaligned_pcm16"])
        }
        if hardwareActionsEnabled {
            speechRecognizer.appendRawPCMChunk(id: turnId, seq: seq, pcmData: pcmData)
        } else {
            stateLock.withLock {
                simulatedVoiceChunkCounts[turnId, default: 0] += 1
            }
        }
        return (true, 200, ["ok": true, "turnId": turnId, "seq": seq, "receivedBytes": pcmData.count])
    }

    public func endVoiceSession(turnId: String) async -> (ok: Bool, status: Int, response: CompanionVoiceEndResponse, diagnostics: SpeechTurnDiagnostics?) {
        guard !turnId.isEmpty else {
            return (false, 400, CompanionVoiceEndResponse(ok: false, text: "", error: "missing_turn_id", message: "缺少 turnId"), nil)
        }
        guard hardwareActionsEnabled else {
            let chunks = stateLock.withLock { simulatedVoiceChunkCounts.removeValue(forKey: turnId) ?? 0 }
            let diag = SpeechTurnDiagnostics(
                durationSeconds: 0.0,
                chunkCount: chunks,
                rolloverCount: 0,
                engineResetCount: 0,
                degradedFallbackCount: 0,
                totalDeletedChars: 0,
                totalAppendedChars: 0,
                finalCharCount: 0
            )
            return (true, 200, CompanionVoiceEndResponse(ok: true, text: ""), diag)
        }
        let outcome = await speechRecognizer.endSessionAndWait(id: turnId)
        // 实时增量上屏回调已于 partial 节流与收敛阶段精确补齐尾差（alreadyInjected == true），严禁此处二次整段重复注入！
        if outcome.ok && !outcome.text.isEmpty && !outcome.alreadyInjected {
            inputInjector.injectUnicodeText(outcome.text)
        }
        let resp = CompanionVoiceEndResponse(
            ok: outcome.ok,
            text: outcome.text,
            error: outcome.errorCode,
            message: outcome.message
        )
        return (outcome.ok, 200, resp, outcome.diagnostics)
    }

    /// 零竞态光标移动重锚定：先切断旧语音识别段、清零文本追踪器并开新识别任务，再排空 InputInjector 串行队列，
    /// 确保旧光标上的残余退格/打字 100% 落定后才返回 HTTP 200 给 iPhone 触发移动光标点击。
    public func reanchorVoiceForCursorMove() async -> Bool {
        guard hardwareActionsEnabled else { return true }
        let reanchored = await speechRecognizer.reanchorForCursorMoveAsync()
        await inputInjector.drainPendingEventsAsync()
        return reanchored
    }

    // MARK: - 5. Sunshine 4 位 PIN 秒配对（stdin 直喂 -0）

    public func submitSunshinePIN(_ pin: String) -> (ok: Bool, status: Int, error: String?, message: String?) {
        do {
            try sunshineManager.submitPairingPIN(pin)
            return (true, 200, nil, nil)
        } catch let err as SunshineManagerError {
            switch err {
            case .invalidPIN:
                return (false, 400, "invalid_pin", err.localizedDescription)
            case .notRunning:
                return (false, 409, "sunshine_not_running", err.localizedDescription)
            default:
                return (false, 500, "sunshine_pin_failed", err.localizedDescription)
            }
        } catch {
            return (false, 500, "sunshine_pin_failed", error.localizedDescription)
        }
    }

    // MARK: - 6. 优雅停服、强杀托管 Sunshine 与精准还原显示（幂等）

    public func shutdownAndRestore(reason: SessionEndReason, keepPrivacyShell: Bool = false) async -> (restoredResolution: Bool, keptPrivacyShell: Bool) {
        let alreadyCleaned = stateLock.withLock { () -> Bool in
            if isCleanedUp { return true }
            isCleanedUp = true
            return false
        }
        if alreadyCleaned {
            return (true, keepPrivacyShell)
        }

        removeScreenParametersObserver()
        displayLossTask?.cancel()
        displayLossTask = nil
        cancelIdleFallbackWatchdog()
        if reason != .clientEnded {
            _ = cancelPendingLockAndBumpGeneration()
        }

        speechRecognizer.cancelActiveSession()
        if hardwareActionsEnabled {
            inputInjector.releaseAllPressedInputs()
        }
        stateLock.withLock {
            simulatedVirtualPortrait = false
            simulatedHeadlessVirtualActive = false
        }

        // 无条件彻底终止托管的 Sunshine 子进程（SIGTERM -> SIGKILL），保证 0 录屏、0 紫点
        sunshineManager.stop()

        let shouldLockAfterRestore = (reason == .clientEnded) && stateLock.withLock { lockAndSleepOnDisconnect }

        guard hardwareActionsEnabled else {
            if shouldLockAfterRestore {
                await triggerPostRestoreLockAndSleep()
            }
            return (true, keepPrivacyShell)
        }

        if portraitVirtualController.isActive {
            portraitVirtualController.deactivate()
        }
        if headlessVirtualController.isActive {
            headlessVirtualController.deactivate()
        }

        let hadSwitchedResolution = displayController.hasSwitchedMode
        let onlinePhysicalCount = currentOnlinePhysicalDisplayCount()
        let hadPendingBaseline = hasPendingPhysicalRestoreBaseline()
        var restoredResolution = true
        if onlinePhysicalCount > 0 {
            restoredResolution = displayController.restoreOriginalMode()
        } else if hadPendingBaseline {
            // 严守 GREEN_LOCK-1：0 物理屏且存在待还原物理基线时，绝不误判还原成功导致外层删除 remote-restore-state.json
            restoredResolution = false
        }

        if !keepPrivacyShell {
            if hadSwitchedResolution && onlinePhysicalCount > 0 {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if onlinePhysicalCount > 0 {
                ddcController.invalidateCachedService()
                let savedOrigBright = ddcController.savedBrightnessSnapshot
                let ddcNeededRestore = ddcController.isDimmedState || ddcController.hasModifiedBrightness || (savedOrigBright != nil)
                let restoredBright = ddcController.restoreOriginalBrightness(maxDurationSeconds: 3.5)
                if ddcNeededRestore && !restoredBright {
                    restoredResolution = false
                }
                if restoredBright, let savedOrigBright {
                    stateLock.withLock {
                        currentBrightness = savedOrigBright
                    }
                }
            }
            powerHelper.releasePreventDisplaySleep()
            powerHelper.releaseUserActivity()
            powerHelper.releasePreventSystemSleep()
            stateLock.withLock {
                ddcDimmed = false
                blackoutEnabled = false
                displayPreset = "original"
            }
            onStatusChanged?()
        } else {
            powerHelper.releasePreventDisplaySleep()
            powerHelper.releaseUserActivity()
            powerHelper.releasePreventSystemSleep()
        }

        // 严格顺序：仅当手机主动正常断开（clientEnded）且开关开启时，在分辨率/亮度全部还原后锁屏熄屏；紧急停止/本机 3 次 Esc 绝不触发
        if shouldLockAfterRestore {
            await triggerPostRestoreLockAndSleep()
        }

        return (restoredResolution, keepPrivacyShell)
    }
}

// MARK: - OfficeCompanionServer（纯 Swift Network.framework HTTP/1.1 服务，监听 0.0.0.0:19450）

public final class OfficeCompanionServer {
    private static let maxRequestBytes = 1 * 1024 * 1024 // 单请求硬上限 1 MB 防内存暴涨
    private static let maxLogBytes = 200 * 1024          // 单次会话日志硬上限 200 KB 防磁盘膨胀

    public static var defaultLogFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("ScreenClip", isDirectory: true)
            .appendingPathComponent("companion-last.log", isDirectory: false)
    }

    private let port: UInt16
    private let authLimiter: CompanionAuthLimiter
    private let controller: OfficeCompanionController
    private let logFileURL: URL?
    private let logLock = NSLock()
    private var logBytesWritten: Int = 0
    private var logTruncatedNoticeWritten = false
    private let isoFormatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()
    private let serverQueue = DispatchQueue(label: "com.local.screenclip.companion.http", qos: .userInitiated)
    private var listener: NWListener?
    private var actualPort: UInt16 = 0

    public init(
        port: UInt16 = HelperConstants.defaultCompanionPort,
        token: String,
        controller: OfficeCompanionController,
        maxAuthFailures: Int = 10,
        lockoutSeconds: TimeInterval = 60.0,
        logFileURL: URL? = OfficeCompanionServer.defaultLogFileURL
    ) {
        self.port = port
        self.authLimiter = CompanionAuthLimiter(
            token: token,
            maxFailedAttempts: maxAuthFailures,
            lockoutDurationSeconds: lockoutSeconds
        )
        self.controller = controller
        self.logFileURL = logFileURL
    }

    deinit {
        stop()
    }

    public var currentToken: String {
        authLimiter.token
    }

    public var boundPort: UInt16 {
        actualPort != 0 ? actualPort : port
    }

    public func updateToken(_ newToken: String) {
        authLimiter.updateToken(newToken)
    }

    /// 启动 HTTP 监听（默认 0.0.0.0:19450，传 port=0 时由系统分配随机空闲端口便于测试）
    @discardableResult
    public func start() throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        let nwListener: NWListener
        if port == 0 {
            nwListener = try NWListener(using: params)
        } else {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw NSError(domain: "com.local.screenclip.companion.http", code: 1, userInfo: [NSLocalizedDescriptionKey: "无效监听端口：\(port)"])
            }
            nwListener = try NWListener(using: params, on: nwPort)
        }

        let readySem = DispatchSemaphore(value: 0)
        var startError: Error?
        var signaled = false

        nwListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.actualPort = nwListener.port?.rawValue ?? self?.port ?? 0
                if !signaled {
                    signaled = true
                    readySem.signal()
                }
            case .failed(let err):
                startError = err
                if !signaled {
                    signaled = true
                    readySem.signal()
                }
            default:
                break
            }
        }

        nwListener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }

        self.listener = nwListener
        nwListener.start(queue: serverQueue)

        let waitResult = readySem.wait(timeout: .now() + 3.0)
        if let err = startError {
            nwListener.cancel()
            self.listener = nil
            throw err
        }
        if waitResult == .timedOut {
            nwListener.cancel()
            self.listener = nil
            throw NSError(domain: "com.local.screenclip.companion.http", code: 2, userInfo: [NSLocalizedDescriptionKey: "启动伴随 HTTP 监听超时"])
        }

        // 启动时截断创建单次会话日志（0600，上限 200 KB）并记录脱敏权限与环境摘要
        resetSessionLog()
        appendSanitizedLog(
            "START port=\(boundPort) sunshineInstalled=\(controller.sunshineManager.isInstalled) accessibility=\(AXIsProcessTrusted()) postEvent=\(CGPreflightPostEventAccess()) speechAvailable=\(LocalSpeechRecognizer.isSupported)"
        )
        let existingIdleCallback = controller.onIdleAutoDisconnectTriggered
        controller.onIdleAutoDisconnectTriggered = { [weak self] effectiveIdle, threshold in
            self?.appendSanitizedLog(
                "IDLE_FALLBACK_DISCONNECT effectiveIdle=\(Int(effectiveIdle.rounded()))s threshold=\(Int(threshold.rounded()))s"
            )
            existingIdleCallback?(effectiveIdle, threshold)
        }
        return boundPort
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - HTTP/1.1 连接解析与路由分发

    private struct ParsedHTTPRequest {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
    }

    private static func extractRemoteIP(from endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let v4):
            var addr = in_addr()
            let raw = v4.rawValue
            guard raw.count == MemoryLayout<in_addr>.size else { return v4.debugDescription }
            _ = withUnsafeMutableBytes(of: &addr) { raw.copyBytes(to: $0) }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil else { return v4.debugDescription }
            return String(cString: buf)
        case .ipv6(let v6):
            var addr = in6_addr()
            let raw = v6.rawValue
            guard raw.count == MemoryLayout<in6_addr>.size else { return v6.debugDescription }
            _ = withUnsafeMutableBytes(of: &addr) { raw.copyBytes(to: $0) }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count)) != nil else { return v6.debugDescription }
            return String(cString: buf)
        case .name(let hostname, _):
            return hostname
        @unknown default:
            return nil
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        if let remoteIP = Self.extractRemoteIP(from: conn.endpoint),
           !CompanionNetworkHelper.isAllowedCompanionSourceIP(remoteIP) {
            // 仅记录脱敏拒收事件（绝不打印完整公网 IP），直接断连且不消耗鉴权限流配额
            appendSanitizedLog("REJECT_UNTRUSTED_SOURCE")
            conn.cancel()
            return
        }
        conn.start(queue: serverQueue)
        receiveHTTPMessage(on: conn, buffer: Data())
    }

    private func receiveHTTPMessage(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else {
                conn.cancel()
                return
            }
            var acc = buffer
            if let content, !content.isEmpty {
                acc.append(content)
            }
            if acc.count > Self.maxRequestBytes {
                self.sendJSON(conn, status: 413, reason: "Payload Too Large", object: ["ok": false, "error": "payload_too_large"])
                return
            }

            let sep = Data("\r\n\r\n".utf8)
            if let headerRange = acc.range(of: sep) {
                let headerData = acc[..<headerRange.lowerBound]
                let bodyStart = headerRange.upperBound
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    self.sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "invalid_header"])
                    return
                }
                let lines = headerText.components(separatedBy: "\r\n")
                guard let reqLine = lines.first else {
                    self.sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "empty_request"])
                    return
                }
                let parts = reqLine.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 2 else {
                    self.sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "malformed_request_line"])
                    return
                }
                let method = String(parts[0]).uppercased()
                let rawTarget = String(parts[1])

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                        let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }

                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                if contentLength < 0 || contentLength > Self.maxRequestBytes {
                    self.sendJSON(conn, status: 413, reason: "Payload Too Large", object: ["ok": false, "error": "payload_too_large"])
                    return
                }
                let currentBodyCount = acc.count - bodyStart
                if currentBodyCount < contentLength && !isComplete && error == nil {
                    self.receiveHTTPMessage(on: conn, buffer: acc)
                    return
                }

                let bodySlice = acc.subdata(in: bodyStart..<min(acc.count, bodyStart + contentLength))
                let (path, query) = Self.splitPathAndQuery(rawTarget)
                let req = ParsedHTTPRequest(
                    method: method,
                    path: path,
                    query: query,
                    headers: headers,
                    body: bodySlice
                )
                Task {
                    await self.dispatch(req, on: conn)
                }
                return
            }

            if isComplete || error != nil {
                conn.cancel()
                return
            }
            self.receiveHTTPMessage(on: conn, buffer: acc)
        }
    }

    private func dispatch(_ req: ParsedHTTPRequest, on conn: NWConnection) async {
        guard req.path.hasPrefix("/api/") else {
            sendJSON(conn, status: 404, reason: "Not Found", object: ["ok": false, "error": "not_found"])
            return
        }

        // 所有 /api/* 请求强制校验 X-SC-Token（连续错 10 次触发临时限流）
        let auth = authLimiter.verify(headerToken: req.headers["x-sc-token"])
        switch auth {
        case .authorized:
            break
        case .unauthorized:
            logRequest(req, status: 401, err: "unauthorized")
            sendJSON(conn, status: 401, reason: "Unauthorized", object: ["ok": false, "error": "unauthorized"])
            return
        case .rateLimited(let retryAfter):
            logRequest(req, status: 429, err: "rate_limited")
            sendJSON(
                conn,
                status: 429,
                reason: "Too Many Requests",
                object: ["ok": false, "error": "rate_limited", "retryAfterSeconds": retryAfter],
                extraHeaders: ["Retry-After": String(retryAfter)]
            )
            return
        }

        switch (req.method, req.path) {
        case ("GET", "/api/status"):
            let status = controller.currentStatusResponse()
            logRequest(req, status: 200, err: nil)
            sendEncodable(conn, status: 200, reason: "OK", value: status)

        case ("POST", "/api/resolution"):
            guard let payload = try? JSONDecoder().decode(CompanionResolutionRequest.self, from: req.body) else {
                logRequest(req, status: 400, err: "invalid_json")
                sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "invalid_json"])
                return
            }
            controller.recordCompanionActivity()
            let res = await controller.applyResolution(payload)
            let safePreset = payload.preset
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: " ", with: "_")
            let switchedFlag = (res.body["switched"] as? Bool) ?? false
            let liveW = (res.body["width"] as? Int) ?? 0
            let liveH = (res.body["height"] as? Int) ?? 0
            let sunshineRestarted = (res.body["sunshineRestarted"] as? Bool) ?? false
            let isVirtualPortraitResp = (res.body["virtualPortrait"] as? Bool) ?? false
            var resExtra = "preset=\(safePreset) switched=\(switchedFlag) dim=\(liveW)x\(liveH) sunshineRestarted=\(sunshineRestarted)"
            if safePreset == "virtual_portrait" || isVirtualPortraitResp {
                resExtra += " mainID=\(CGMainDisplayID()) vID=\(controller.activeVirtualDisplayID)"
            }
            logRequest(req, status: res.status, err: res.ok ? nil : (res.body["error"] as? String ?? "resolution_failed"), extra: resExtra)
            sendJSON(conn, status: res.status, reason: Self.httpReason(for: res.status), object: res.body)

        case ("GET", "/api/unlock/challenge"):
            let challenge = controller.issueUnlockChallenge()
            logRequest(req, status: 200, err: nil, extra: "expires=\(challenge.expiresInSeconds)")
            sendEncodable(conn, status: 200, reason: "OK", value: challenge)

        case ("POST", "/api/session/unlock"):
            guard let payload = try? JSONDecoder().decode(CompanionUnlockRequest.self, from: req.body) else {
                logRequest(req, status: 400, err: "invalid_json")
                sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "unlocked": false, "error": "invalid_json"])
                return
            }
            let res = await controller.performEncryptedUnlock(
                challengeId: payload.challengeId,
                ciphertextBase64: payload.ciphertextBase64,
                token: currentToken
            )
            let unlockedFlag = (res.body["unlocked"] as? Bool) ?? false
            logRequest(req, status: res.status, err: res.ok ? nil : (res.body["error"] as? String ?? "unlock_failed"), extra: "unlocked=\(unlockedFlag)")
            var extraHeaders: [String: String] = [:]
            if let retry = res.retryAfter {
                extraHeaders["Retry-After"] = String(retry)
            }
            sendJSON(conn, status: res.status, reason: Self.httpReason(for: res.status), object: res.body, extraHeaders: extraHeaders)

        case ("POST", "/api/session/wake"):
            let wakeReq: CompanionWakeRequest
            if req.body.isEmpty {
                wakeReq = CompanionWakeRequest()
            } else {
                guard let decoded = try? JSONDecoder().decode(CompanionWakeRequest.self, from: req.body) else {
                    logRequest(req, status: 400, err: "invalid_json")
                    sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "invalid_json"])
                    return
                }
                wakeReq = decoded
            }
            let res = await controller.wakeSession(wakeReq)
            let sRun = (res.body["sunshineRunning"] as? Bool) ?? false
            let hVirt = (res.body["headlessVirtualActive"] as? Bool) ?? false
            let onlineCnt = (res.body["onlineDisplayCount"] as? Int) ?? controller.currentOnlinePhysicalDisplayCount()
            let extra = "sunshineRunning=\(sRun) headless=\(hVirt) online=\(onlineCnt) standby=\(controller.isStandbyModeEnabled)"
            logRequest(req, status: res.status, err: res.ok ? nil : (res.body["error"] as? String ?? "wake_failed"), extra: extra)
            sendJSON(conn, status: res.status, reason: Self.httpReason(for: res.status), object: res.body)

        case ("POST", "/api/session/disconnect"):
            var stopRemote = true
            var requestedGraceSeconds: Double? = nil
            if !req.body.isEmpty {
                guard let payload = try? JSONDecoder().decode(CompanionDisconnectRequest.self, from: req.body) else {
                    logRequest(req, status: 400, err: "invalid_json")
                    sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "invalid_json"])
                    return
                }
                stopRemote = payload.stopRemote ?? true
                requestedGraceSeconds = payload.graceSeconds
            }
            let disconnectGen = controller.currentSessionGeneration()
            let stayStandby = controller.isStandbyModeEnabled
            let clampedGrace = max(0.0, min(120.0, requestedGraceSeconds ?? 0.0))
            if stopRemote && stayStandby {
                // 零紫点待命模式：立即记录当前代次并安排可取消的延迟归位任务（宽限期内重连自动取消，绝不反杀新会话）
                _ = controller.scheduleStandbyDisconnect(graceSeconds: clampedGrace, expectedGeneration: disconnectGen)
            }
            logRequest(req, status: 200, err: nil, extra: "stopRemote=\(stopRemote) standby=\(stayStandby) graceSeconds=\(clampedGrace) gen=\(disconnectGen)")
            sendJSON(conn, status: 200, reason: "OK", object: [
                "ok": true,
                "stopping": stopRemote && !stayStandby,
                "standby": stayStandby,
                "graceSeconds": clampedGrace
            ])
            if stopRemote && !stayStandby {
                // 非待命模式：等待 120ms 确保 HTTP 200 完整冲刷后，连同 Helper 一起停服并还原显示
                let disconnectHandler = controller.onClientRequestedDisconnect
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.12) {
                    disconnectHandler?()
                }
            }

        case ("POST", "/api/space"):
            guard let payload = try? JSONDecoder().decode(CompanionSpaceRequest.self, from: req.body) else {
                logRequest(req, status: 400, err: "invalid_json")
                sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "invalid_json"])
                return
            }
            controller.recordCompanionActivity()
            let res = controller.switchSpace(direction: payload.direction)
            logRequest(req, status: res.status, err: res.ok ? nil : (res.error ?? "space_failed"))
            if res.ok {
                sendJSON(conn, status: 200, reason: "OK", object: ["ok": true, "direction": payload.direction])
            } else {
                sendJSON(conn, status: res.status, reason: Self.httpReason(for: res.status), object: ["ok": false, "error": res.error ?? "space_failed"])
            }

        case ("POST", "/api/clipboard-history"):
            controller.recordCompanionActivity()
            let ok = controller.openClipboardHistory()
            logRequest(req, status: ok ? 200 : 500, err: ok ? nil : "clipboard_invoke_failed")
            sendJSON(conn, status: ok ? 200 : 500, reason: ok ? "OK" : "Internal Server Error", object: ["ok": ok])

        case ("POST", "/api/capture"):
            controller.recordCompanionActivity()
            let ok = controller.triggerCapture()
            logRequest(req, status: ok ? 200 : 500, err: ok ? nil : "capture_invoke_failed")
            sendJSON(conn, status: ok ? 200 : 500, reason: ok ? "OK" : "Internal Server Error", object: ["ok": ok])

        case ("POST", "/api/scroll"):
            guard let payload = try? JSONDecoder().decode(CompanionScrollRequest.self, from: req.body) else {
                logRequest(req, status: 400, err: "invalid_json")
                sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "invalid_json"])
                return
            }
            controller.recordCompanionActivity()
            controller.scroll(dx: payload.dx ?? 0.0, dy: payload.dy)
            logRequest(req, status: 200, err: nil)
            sendJSON(conn, status: 200, reason: "OK", object: ["ok": true])

        case ("POST", "/api/mouse"):
            guard let payload = try? JSONDecoder().decode(CompanionMouseRequest.self, from: req.body) else {
                logRequest(req, status: 400, err: "invalid_json")
                sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "invalid_json"])
                return
            }
            controller.recordCompanionActivity()
            let res = controller.handleMouse(action: payload.action)
            logRequest(req, status: res.status, err: res.ok ? nil : (res.error ?? "mouse_failed"))
            if res.ok {
                sendJSON(conn, status: 200, reason: "OK", object: ["ok": true, "action": payload.action])
            } else {
                sendJSON(conn, status: res.status, reason: Self.httpReason(for: res.status), object: ["ok": false, "error": res.error ?? "mouse_failed"])
            }

        case ("POST", "/api/key"):
            guard let payload = try? JSONDecoder().decode(CompanionKeyRequest.self, from: req.body) else {
                logRequest(req, status: 400, err: "invalid_json")
                sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "invalid_json"])
                return
            }
            controller.recordCompanionActivity()
            let res = controller.handleKey(payload)
            logRequest(req, status: res.status, err: res.ok ? nil : (res.error ?? "key_failed"))
            if res.ok {
                sendJSON(conn, status: 200, reason: "OK", object: ["ok": true])
            } else {
                sendJSON(conn, status: res.status, reason: Self.httpReason(for: res.status), object: ["ok": false, "error": res.error ?? "key_failed"])
            }

        case ("POST", "/api/privacy"):
            guard let payload = try? JSONDecoder().decode(CompanionPrivacyRequest.self, from: req.body) else {
                logRequest(req, status: 400, err: "invalid_json")
                sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "invalid_json"])
                return
            }
            controller.recordCompanionActivity()
            let requestGen = controller.currentSessionGeneration()
            let state = await controller.applyPrivacy(
                ddcDim: payload.ddcDim,
                blackout: payload.blackout,
                brightness: payload.brightness,
                expectedGeneration: requestGen
            )
            let brightStr = state.brightness.map(String.init) ?? "nil"
            if state.rejected {
                logRequest(req, status: 409, err: "stale_or_idle_session", extra: "ddcDimmed=\(state.ddcDimmed) blackout=\(state.blackoutEnabled) brightness=\(brightStr) gen=\(requestGen)")
                var respBody: [String: Any] = [
                    "ok": false,
                    "error": "stale_or_idle_session",
                    "ddcDimmed": state.ddcDimmed,
                    "blackoutEnabled": state.blackoutEnabled
                ]
                if let b = state.brightness {
                    respBody["brightness"] = b
                }
                sendJSON(conn, status: 409, reason: "Conflict", object: respBody)
            } else {
                logRequest(req, status: 200, err: nil, extra: "ddcDimmed=\(state.ddcDimmed) blackout=\(state.blackoutEnabled) brightness=\(brightStr)")
                var respBody: [String: Any] = [
                    "ok": true,
                    "ddcDimmed": state.ddcDimmed,
                    "blackoutEnabled": state.blackoutEnabled
                ]
                if let b = state.brightness {
                    respBody["brightness"] = b
                }
                sendJSON(conn, status: 200, reason: "OK", object: respBody)
            }

        case ("POST", "/api/audio"):
            guard let payload = try? JSONDecoder().decode(CompanionAudioRequest.self, from: req.body) else {
                logRequest(req, status: 400, err: "invalid_json")
                sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "invalid_json"])
                return
            }
            controller.recordCompanionActivity()
            let requestGen = controller.currentSessionGeneration()
            let res = await controller.applyAudioSync(enabled: payload.streamAudio, expectedGeneration: requestGen)
            let restartedFlag = (res.body["sunshineRestarted"] as? Bool) ?? false
            logRequest(
                req,
                status: res.status,
                err: res.ok ? nil : (res.body["error"] as? String ?? "audio_sync_failed"),
                extra: "streamAudio=\(payload.streamAudio) restarted=\(restartedFlag) gen=\(requestGen)"
            )
            sendJSON(conn, status: res.status, reason: Self.httpReason(for: res.status), object: res.body)

        case ("POST", "/api/voice/start"):
            var sampleRate = 16000
            var lang = "zh-CN"
            if !req.body.isEmpty,
               let dict = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] {
                if let sr = dict["sampleRate"] as? Int { sampleRate = sr }
                if let l = dict["lang"] as? String, !l.isEmpty { lang = l }
            }
            controller.recordCompanionActivity()
            let res = await controller.startVoiceSession(sampleRate: sampleRate, lang: lang)
            logRequest(req, status: res.status, err: res.ok ? nil : (res.body["error"] as? String ?? "voice_start_failed"))
            sendJSON(conn, status: res.status, reason: Self.httpReason(for: res.status), object: res.body)

        case ("POST", "/api/voice/chunk"):
            let turnId = req.query["turnId"] ?? ""
            let seq = Int(req.query["seq"] ?? "-1") ?? -1
            controller.recordCompanionActivity()
            let res = controller.appendVoiceChunk(turnId: turnId, seq: seq, pcmData: req.body)
            // 降噪：200ms 正常分片不逐片刷盘，防止 200 KB 日志被分片刷爆截断；仅出错时记录错误日志
            if !res.ok {
                logRequest(req, status: res.status, err: res.body["error"] as? String ?? "voice_chunk_failed")
            }
            sendJSON(conn, status: res.status, reason: Self.httpReason(for: res.status), object: res.body)

        case ("POST", "/api/voice/end"):
            var turnId = req.query["turnId"] ?? ""
            if turnId.isEmpty, !req.body.isEmpty,
               let dict = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
               let bodyTurn = dict["turnId"] as? String {
                turnId = bodyTurn
            }
            controller.recordCompanionActivity()
            let res = await controller.endVoiceSession(turnId: turnId)
            // 严禁记录用户识别文本，仅追加纯数值脱敏诊断摘要
            logRequest(
                req,
                status: res.status,
                err: res.ok ? nil : (res.response.error ?? "voice_end_failed"),
                extra: res.diagnostics?.sanitizedLogExtra
            )
            sendEncodable(conn, status: res.status, reason: Self.httpReason(for: res.status), value: res.response)

        case ("POST", "/api/voice/reanchor"):
            controller.recordCompanionActivity()
            let reanchored = await controller.reanchorVoiceForCursorMove()
            logRequest(req, status: 200, err: nil, extra: "reanchored=\(reanchored)")
            sendJSON(conn, status: 200, reason: "OK", object: ["ok": true, "reanchored": reanchored])

        case ("POST", "/api/sunshine/pin"):
            guard let payload = try? JSONDecoder().decode(CompanionSunshinePINRequest.self, from: req.body) else {
                logRequest(req, status: 400, err: "invalid_json")
                sendJSON(conn, status: 400, reason: "Bad Request", object: ["ok": false, "error": "invalid_json"])
                return
            }
            let res = controller.submitSunshinePIN(payload.pin)
            logRequest(req, status: res.status, err: res.ok ? nil : (res.error ?? "sunshine_pin_failed"))
            if res.ok {
                sendJSON(conn, status: 200, reason: "OK", object: ["ok": true])
            } else {
                sendJSON(conn, status: res.status, reason: Self.httpReason(for: res.status), object: [
                    "ok": false,
                    "error": res.error ?? "sunshine_pin_failed",
                    "message": res.message ?? "提交 PIN 失败"
                ])
            }

        default:
            logRequest(req, status: 404, err: "not_found")
            sendJSON(conn, status: 404, reason: "Not Found", object: ["ok": false, "error": "not_found"])
        }
    }

    // MARK: - 脱敏结构化运行日志（0600，单次会话上限 200 KB，绝不记录 Token/语音文本/键入文本）

    private func logRequest(_ req: ParsedHTTPRequest, status: Int, err: String?, extra: String? = nil) {
        let errField = (err?.isEmpty == false) ? err! : "none"
        if let extra, !extra.isEmpty {
            appendSanitizedLog("REQ method=\(req.method) path=\(req.path) status=\(status) err=\(errField) \(extra)")
        } else {
            appendSanitizedLog("REQ method=\(req.method) path=\(req.path) status=\(status) err=\(errField)")
        }
    }

    private func resetSessionLog() {
        guard let url = logFileURL else { return }
        logLock.withLock {
            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            // 重启新会话前保留前 1 份现场日志为 companion-prev.log（权限 0600），避免重启覆盖上一次排障现场
            if fm.fileExists(atPath: url.path),
               let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber,
               size.intValue > 0 {
                let prevName = url.lastPathComponent == "companion-last.log"
                    ? "companion-prev.log"
                    : "\(url.deletingPathExtension().lastPathComponent)-prev.log"
                let prevURL = dir.appendingPathComponent(prevName, isDirectory: false)
                if fm.fileExists(atPath: prevURL.path) {
                    try? fm.removeItem(at: prevURL)
                }
                try? fm.moveItem(at: url, to: prevURL)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: prevURL.path)
            }
            _ = fm.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            logBytesWritten = 0
            logTruncatedNoticeWritten = false
        }
    }

    private func appendSanitizedLog(_ payload: String) {
        guard let url = logFileURL else { return }
        let ts = isoFormatter.string(from: Date())
        let lineData = Data("\(ts) \(payload)\n".utf8)

        logLock.withLock {
            let fm = FileManager.default
            if !fm.fileExists(atPath: url.path) {
                let dir = url.deletingLastPathComponent()
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                _ = fm.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
                logBytesWritten = 0
                logTruncatedNoticeWritten = false
            }

            if logBytesWritten + lineData.count > Self.maxLogBytes {
                if !logTruncatedNoticeWritten {
                    logTruncatedNoticeWritten = true
                    let notice = Data("\(ts) LOG_TRUNCATED limitBytes=\(Self.maxLogBytes)\n".utf8)
                    if let fh = try? FileHandle(forWritingTo: url) {
                        defer { try? fh.close() }
                        _ = try? fh.seekToEnd()
                        try? fh.write(contentsOf: notice)
                    }
                }
                return
            }

            if let fh = try? FileHandle(forWritingTo: url) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: lineData)
                logBytesWritten += lineData.count
            }
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    private func sendEncodable<T: Encodable>(_ conn: NWConnection, status: Int, reason: String, value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else {
            sendJSON(conn, status: 500, reason: "Internal Server Error", object: ["ok": false, "error": "encode_failed"])
            return
        }
        sendRawResponse(conn, status: status, reason: reason, body: data)
    }

    private func sendJSON(
        _ conn: NWConnection,
        status: Int,
        reason: String,
        object: [String: Any],
        extraHeaders: [String: String] = [:]
    ) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{\"ok\":false}".utf8)
        sendRawResponse(conn, status: status, reason: reason, body: data, extraHeaders: extraHeaders)
    }

    private func sendRawResponse(
        _ conn: NWConnection,
        status: Int,
        reason: String,
        body: Data,
        extraHeaders: [String: String] = [:]
    ) {
        var headerLines = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "Connection: close"
        ]
        for (k, v) in extraHeaders {
            headerLines.append("\(k): \(v)")
        }
        var response = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        response.append(body)
        conn.send(content: response, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private static func splitPathAndQuery(_ rawTarget: String) -> (path: String, query: [String: String]) {
        guard let qIndex = rawTarget.firstIndex(of: "?") else {
            return (rawTarget, [:])
        }
        let path = String(rawTarget[..<qIndex])
        let queryStr = String(rawTarget[rawTarget.index(after: qIndex)...])
        var map: [String: String] = [:]
        for pair in queryStr.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if let rawK = kv.first {
                let k = String(rawK).removingPercentEncoding ?? String(rawK)
                let rawV = kv.count > 1 ? String(kv[1]) : ""
                let v = rawV.removingPercentEncoding ?? rawV
                map[k] = v
            }
        }
        return (path, map)
    }

    private static func httpReason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 423: return "Locked"
        case 429: return "Too Many Requests"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        default: return "Internal Server Error"
        }
    }
}
