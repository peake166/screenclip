import Foundation
import Darwin

// MARK: - SunshineManager（进程级按需托管外部 Sunshine，严格遵循 GPLv3 进程隔离）

public enum SunshineManagerError: LocalizedError, Equatable {
    case notInstalled(path: String)
    case invalidPIN
    case notRunning
    case launchFailed(String)
    case pinWriteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled(let path):
            return "未检测到 Sunshine（期望路径：\(path)）。请从 https://github.com/LizardByte/Sunshine/releases 下载安装 Sunshine.app 到「应用程序」文件夹后重试。"
        case .invalidPIN:
            return "配对 PIN 码必须是 4 位数字（例如 1234）"
        case .notRunning:
            return "Sunshine 当前未运行，请先开启远程控制"
        case .launchFailed(let detail):
            return "启动外部 Sunshine 进程失败：\(detail)"
        case .pinWriteFailed(let detail):
            return "向 Sunshine 传递配对 PIN 失败：\(detail)"
        }
    }
}

public final class SunshineManager {
    /// 可选环境变量：显式指定外部 Sunshine（如自定义无光标版）可执行路径
    public static let customPathEnvironmentKey = "SCREENCLIP_SUNSHINE_PATH"
    /// 应用程序目录中的自定义无光标版 Sunshine 路径
    public static let applicationsCustomExecutablePath = "/Applications/ScreenClipSunshine.app/Contents/MacOS/Sunshine"
    /// 官方原版 Sunshine 兜底路径
    public static let defaultExecutablePath = "/Applications/Sunshine.app/Contents/MacOS/Sunshine"

    /// 按优先级返回自定义无光标版候选路径（绝不硬编码任何用户名目录）：
    /// 1. 环境变量 SCREENCLIP_SUNSHINE_PATH
    /// 2. /Applications/ScreenClipSunshine.app/Contents/MacOS/Sunshine
    /// 3. ~/Library/Application Support/ScreenClip/ScreenClipSunshine.app/Contents/MacOS/Sunshine
    /// 4. ~/project/tools/screenclip-sunshine/dist/ScreenClipSunshine.app/Contents/MacOS/Sunshine
    public static func customCandidatePaths(
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var candidates: [String] = []
        if let envRaw = environment[customPathEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envRaw.isEmpty {
            candidates.append(envRaw)
        }
        candidates.append(applicationsCustomExecutablePath)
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

    /// 按优先级自动探测可用 Sunshine 可执行路径；均未命中时回退官方原版路径
    public static func resolvePreferredExecutablePath(
        candidatePaths: [String]? = nil,
        fallbackPath: String = defaultExecutablePath,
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

    public static var defaultConfigDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("ScreenClip", isDirectory: true)
            .appendingPathComponent("sunshine", isDirectory: true)
    }

    public static var defaultLogFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("ScreenClip", isDirectory: true)
            .appendingPathComponent("sunshine-last.log", isDirectory: false)
    }

    public let executablePath: String
    public let configDirectoryURL: URL
    public let hostName: String
    public let logFileURL: URL?
    private static let maxBufferedLogLines = 64
    private static let maxLogFileBytes = 128 * 1024 // 单次 Sunshine 日志硬上限 128 KB

    private let lock = NSLock()
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var isStopping = false
    private var readyObserved = false
    private var screenCapturePermissionMissingObserved = false
    private var logRingBuffer: [String] = []
    private var stdoutRemainder = ""
    private var stderrRemainder = ""
    private var logFileBytesWritten: Int = 0
    private var logFileTruncatedNoticeWritten = false
    private var _streamAudioEnabled = false

    public var onRunningStateChanged: ((Bool) -> Void)?

    public init(
        executablePath: String = SunshineManager.resolvePreferredExecutablePath(),
        configDirectoryURL: URL = SunshineManager.defaultConfigDirectoryURL,
        hostName: String = HelperConstants.defaultHostName,
        logFileURL: URL? = nil
    ) {
        self.executablePath = executablePath
        self.configDirectoryURL = configDirectoryURL
        self.hostName = hostName
        if let explicitLogURL = logFileURL {
            self.logFileURL = explicitLogURL
        } else if configDirectoryURL.standardizedFileURL == SunshineManager.defaultConfigDirectoryURL.standardizedFileURL {
            self.logFileURL = SunshineManager.defaultLogFileURL
        } else {
            self.logFileURL = configDirectoryURL.appendingPathComponent("sunshine-last.log", isDirectory: false)
        }
    }

    deinit {
        stop()
    }

    /// 配置文件路径（严格隔离在 ~/Library/Application Support/ScreenClip/sunshine/sunshine.conf）
    public var configFileURL: URL {
        configDirectoryURL.appendingPathComponent("sunshine.conf", isDirectory: false)
    }

    public var appsFileURL: URL {
        configDirectoryURL.appendingPathComponent("apps.json", isDirectory: false)
    }

    public var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: executablePath)
    }

    /// 当且仅当选用自定义无光标版 ScreenClipSunshine.app 时启用 capture_cursor = false
    public var supportsCursorSuppression: Bool {
        executablePath.contains("ScreenClipSunshine.app")
    }

    /// 是否允许 Sunshine 采集并推流 Mac 声音到手机（默认 false = 静音办公模式，写 stream_audio = disabled，零 Core Audio Tap 干扰）
    public var streamAudioEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _streamAudioEnabled
    }

    /// 线程安全更新 Sunshine 音频推流开关（下次启动或重启 Sunshine 时写入 sunshine.conf 生效）
    public func setStreamAudioEnabled(_ enabled: Bool) {
        lock.lock()
        _streamAudioEnabled = enabled
        lock.unlock()
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return process?.isRunning == true
    }

    public var processIdentifier: Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard let proc = process, proc.isRunning else { return nil }
        return proc.processIdentifier
    }

    /// 实时观测 Sunshine 是否已完成初始化/进入主循环或注册 DNS 服务
    public var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return readyObserved
    }

    /// 实时观测 Sunshine 是否上报缺少 macOS 录屏权限（"No screen capture permission"）
    public var screenCapturePermissionMissing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return screenCapturePermissionMissingObserved
    }

    /// 获取最近最多 64 行脱敏 stdout/stderr 日志快照
    public var recentLogLines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return logRingBuffer
    }

    /// 供单测与内部解析共享：摄入单行 Sunshine 日志并更新就绪/权限状态
    public func ingestLogLine(_ rawLine: String) {
        let shouldNotify: Bool
        lock.lock()
        shouldNotify = appendLogLineLocked(rawLine)
        lock.unlock()
        if shouldNotify {
            let running = isRunning
            let cb = onRunningStateChanged
            DispatchQueue.global(qos: .utility).async {
                cb?(running)
            }
        }
    }

    /// 校验并准备隔离目录、sunshine.conf 与极简桌面 apps.json（权限 0700 / 0600）
    @discardableResult
    public func prepareIsolatedConfiguration() throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(
            at: configDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: configDirectoryURL.path)

        let credentialsURL = configDirectoryURL.appendingPathComponent("credentials.json", isDirectory: false)
        let stateURL = configDirectoryURL.appendingPathComponent("sunshine_state.json", isDirectory: false)
        let pkeyURL = configDirectoryURL.appendingPathComponent("pkey.pem", isDirectory: false)
        let certURL = configDirectoryURL.appendingPathComponent("cert.pem", isDirectory: false)

        // 若 apps.json 尚不存在，写入极简桌面条目（不含游戏启动器）
        if !fm.fileExists(atPath: appsFileURL.path) {
            let minimalAppsJSON = """
            {
              "env": {
                "PATH": "$(PATH):$(HOME)/.local/bin"
              },
              "apps": [
                {
                  "name": "Desktop",
                  "image-path": "desktop.png"
                }
              ]
            }
            """
            try writeProtectedFile(Data(minimalAppsJSON.utf8), to: appsFileURL)
        }

        let audioSetting = streamAudioEnabled ? "enabled" : "disabled"
        var confLines = [
            "sunshine_name = \(hostName)",
            "address_family = both",
            "min_log_level = info",
            "encoder = videotoolbox",
            "stream_audio = \(audioSetting)",
            "credentials_file = \(credentialsURL.path)",
            "file_state = \(stateURL.path)",
            "pkey = \(pkeyURL.path)",
            "cert = \(certURL.path)",
            "file_apps = \(appsFileURL.path)"
        ]
        if supportsCursorSuppression {
            confLines.append("capture_cursor = false")
        }
        let confContent = confLines.joined(separator: "\n") + "\n"
        try writeProtectedFile(Data(confContent.utf8), to: configFileURL)
        return configFileURL
    }

    /// 构造标准 Sunshine 启动参数（-0 允许通过 stdin 管道直接传入 4 位配对 PIN 码）
    public func launchArguments() -> [String] {
        ["-0", configFileURL.path]
    }

    /// 精准清理任何残留的本配置托管 Sunshine 孤儿进程（命令行必须同时命中可执行名与配置路径，绝不误杀其他进程）
    @discardableResult
    public static func terminateOrphanedManagedProcesses(
        configPathMarker: String,
        executableNameContains: String = "Sunshine",
        excludingPID: Int32? = nil
    ) -> Int {
        let marker = configPathMarker.trimmingCharacters(in: .whitespacesAndNewlines)
        let execNeedle = executableNameContains.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !marker.isEmpty, !execNeedle.isEmpty else { return 0 }

        let selfPID = getpid()
        var pidsToStop: Set<pid_t> = []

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
                    guard line.contains(marker) && line.contains(execNeedle) else { continue }
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if let first = trimmed.split(separator: " ", maxSplits: 1).first,
                       let pid = Int32(first),
                       pid > 0,
                       pid != selfPID,
                       pid != excludingPID {
                        pidsToStop.insert(pid_t(pid))
                    }
                }
            }
        }

        guard !pidsToStop.isEmpty else { return 0 }
        for pid in pidsToStop {
            _ = Darwin.kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline {
            let anyAlive = pidsToStop.contains { Darwin.kill($0, 0) == 0 }
            if !anyAlive {
                return pidsToStop.count
            }
            usleep(20_000)
        }
        for pid in pidsToStop where Darwin.kill(pid, 0) == 0 {
            _ = Darwin.kill(pid, SIGKILL)
        }
        return pidsToStop.count
    }

    /// 按需拉起外部 Sunshine 进程（幂等：已在运行时直接返回；启动前先清理同配置残留孤儿进程）
    public func start() throws {
        lock.lock()
        if let existing = process, existing.isRunning {
            lock.unlock()
            return
        }
        lock.unlock()

        guard isInstalled else {
            throw SunshineManagerError.notInstalled(path: executablePath)
        }

        let confURL = try prepareIsolatedConfiguration()
        let execMarker = (executablePath == Self.defaultExecutablePath || executablePath.contains("ScreenClipSunshine.app"))
            ? "Sunshine"
            : URL(fileURLWithPath: executablePath).lastPathComponent
        _ = Self.terminateOrphanedManagedProcesses(
            configPathMarker: confURL.path,
            executableNameContains: execMarker
        )

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = ["-0", confURL.path]
        proc.currentDirectoryURL = configDirectoryURL

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        lock.lock()
        self.readyObserved = false
        self.screenCapturePermissionMissingObserved = false
        self.logRingBuffer.removeAll(keepingCapacity: true)
        self.stdoutRemainder = ""
        self.stderrRemainder = ""
        self.resetLogFileLocked()
        lock.unlock()

        // 持续按行读取 stdout / stderr 并缓存最近 64 行，实时识别就绪态与录屏权限缺失
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.consumePipeChunk(data, isStderr: false)
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.consumePipeChunk(data, isStderr: true)
        }

        proc.terminationHandler = { [weak self, weak proc] _ in
            guard let self else { return }
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            var notifyStopped = false
            self.lock.lock()
            if let proc, self.process === proc {
                self.process = nil
                self.stdinPipe = nil
                self.stdoutPipe = nil
                self.stderrPipe = nil
                self.readyObserved = false
                notifyStopped = !self.isStopping
            }
            self.lock.unlock()
            if notifyStopped {
                let cb = self.onRunningStateChanged
                DispatchQueue.global(qos: .utility).async {
                    cb?(false)
                }
            }
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            throw SunshineManagerError.launchFailed(error.localizedDescription)
        }

        lock.lock()
        self.isStopping = false
        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe
        lock.unlock()

        let cb = onRunningStateChanged
        DispatchQueue.global(qos: .utility).async {
            cb?(true)
        }
    }

    /// 通过 Sunshine `-0` 的 stdin 管道直接传入 4 位配对 PIN 码（无需打开浏览器后台）
    public func submitPairingPIN(_ rawPIN: String) throws {
        let pin = rawPIN.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pin.count == 4, pin.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
            throw SunshineManagerError.invalidPIN
        }

        lock.lock()
        let proc = process
        let pipe = stdinPipe
        lock.unlock()

        guard let proc, proc.isRunning, let pipe else {
            throw SunshineManagerError.notRunning
        }

        let payload = Data("\(pin)\n".utf8)
        do {
            try pipe.fileHandleForWriting.write(contentsOf: payload)
        } catch {
            throw SunshineManagerError.pinWriteFailed(error.localizedDescription)
        }
    }

    /// 无条件彻底停止托管的 Sunshine 子进程（SIGTERM -> 超时 0.6s 立即 SIGKILL），确保待命态 0 录屏进程、0 紫点
    public func stop(graceTimeoutSeconds: TimeInterval = 0.6) {
        lock.lock()
        isStopping = true
        let activeProc = process
        let activeIn = stdinPipe
        let activeOut = stdoutPipe
        let activeErr = stderrPipe
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        lock.unlock()

        activeOut?.fileHandleForReading.readabilityHandler = nil
        activeErr?.fileHandleForReading.readabilityHandler = nil
        try? activeIn?.fileHandleForWriting.close()

        guard let proc = activeProc else {
            lock.lock()
            isStopping = false
            lock.unlock()
            return
        }

        let pid = proc.processIdentifier
        if proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(max(0.1, graceTimeoutSeconds))
            while proc.isRunning && Date() < deadline {
                usleep(20_000)
            }
            if proc.isRunning {
                kill(pid, SIGKILL)
                let killDeadline = Date().addingTimeInterval(0.25)
                while proc.isRunning && Date() < killDeadline {
                    usleep(10_000)
                }
            }
        }

        lock.lock()
        isStopping = false
        readyObserved = false
        lock.unlock()

        let cb = onRunningStateChanged
        DispatchQueue.global(qos: .utility).async {
            cb?(false)
        }
    }

    /// 本地非阻塞 TCP 连通性探针（默认探测 Sunshine 47989 端口是否已监听就绪）
    public static func probeLocalTCPPortReachable(port: UInt16, timeoutSeconds: TimeInterval = 0.2) -> Bool {
        guard port > 0 else { return false }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let connectRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectRes == 0 {
            return true
        }
        if errno != EINPROGRESS {
            return false
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let timeoutMs = Int32(max(20, min(2000, timeoutSeconds * 1000.0)))
        let pollRes = Darwin.poll(&pfd, 1, timeoutMs)
        guard pollRes > 0, (pfd.revents & Int16(POLLOUT)) != 0 else {
            return false
        }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        if Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 {
            return soError == 0
        }
        return false
    }

    /// 按需启动托管 Sunshine 并等待其就绪（监听 isReady 与可选本地 TCP 47989 可达，上限 timeoutSeconds 默认 4.5s）
    public func startAndWaitUntilReady(
        timeoutSeconds: TimeInterval = 4.5,
        tcpPortToProbe: UInt16? = 47989
    ) async throws -> Bool {
        if !isRunning {
            try start()
        } else {
            if let port = tcpPortToProbe {
                if isReady || Self.probeLocalTCPPortReachable(port: port, timeoutSeconds: 0.15) {
                    return true
                }
            } else if isReady {
                return true
            }
        }

        let effectiveTimeout = max(0.3, timeoutSeconds)
        let startedAt = Date()
        while Date().timeIntervalSince(startedAt) < effectiveTimeout {
            if !isRunning {
                return false
            }
            let elapsed = Date().timeIntervalSince(startedAt)
            if let port = tcpPortToProbe {
                let tcpUp = Self.probeLocalTCPPortReachable(port: port, timeoutSeconds: 0.15)
                // 优先等待 isReady && tcpUp；兜底放行门槛收紧至 2.5s，避免在 Sunshine 编码探针半途放行导致客户端黑屏
                if (isReady && tcpUp) || (elapsed >= 2.5 && !screenCapturePermissionMissing && tcpUp) {
                    return true
                }
            } else {
                if isReady || (elapsed >= 0.6 && !screenCapturePermissionMissing) {
                    return true
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        guard isRunning else { return false }
        if let port = tcpPortToProbe {
            return isReady || Self.probeLocalTCPPortReachable(port: port, timeoutSeconds: 0.15)
        }
        return isReady || !screenCapturePermissionMissing
    }

    /// 重启托管 Sunshine 并轮询等待新进程就绪（用于虚拟竖屏或无头虚拟横屏创建/销毁后刷新 AVCaptureSession 绑定的主显示器）
    public func restartAndWaitUntilReady(
        timeoutSeconds: TimeInterval = 3.5,
        tcpPortToProbe: UInt16? = nil
    ) async -> Bool {
        stop()
        try? await Task.sleep(nanoseconds: 200_000_000)

        do {
            return try await startAndWaitUntilReady(
                timeoutSeconds: timeoutSeconds,
                tcpPortToProbe: tcpPortToProbe
            )
        } catch {
            return false
        }
    }

    private func consumePipeChunk(_ data: Data, isStderr: Bool) {
        let text = String(decoding: data, as: UTF8.self)
        guard !text.isEmpty else { return }
        var stateChanged = false
        var currentRunning = false

        lock.lock()
        var combined = (isStderr ? stderrRemainder : stdoutRemainder) + text
        combined = combined.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let parts = combined.components(separatedBy: "\n")
        let completeLines = parts.dropLast()
        let trailing = parts.last ?? ""
        if isStderr {
            stderrRemainder = trailing
        } else {
            stdoutRemainder = trailing
        }
        for line in completeLines {
            if appendLogLineLocked(line) {
                stateChanged = true
            }
        }
        currentRunning = (process?.isRunning == true)
        lock.unlock()

        if stateChanged {
            let cb = onRunningStateChanged
            DispatchQueue.global(qos: .utility).async {
                cb?(currentRunning)
            }
        }
    }

    /// 必须在持 lock 时调用；返回是否触发了关键状态变化（isReady 或 screenCapturePermissionMissing）
    private func appendLogLineLocked(_ rawLine: String) -> Bool {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        logRingBuffer.append(trimmed)
        if logRingBuffer.count > Self.maxBufferedLogLines {
            logRingBuffer.removeFirst(logRingBuffer.count - Self.maxBufferedLogLines)
        }
        appendLineToLogFileLocked(trimmed)

        let lower = trimmed.lowercased()
        var changed = false
        if lower.contains("no screen capture permission") {
            if !screenCapturePermissionMissingObserved {
                screenCapturePermissionMissingObserved = true
                changed = true
            }
        }
        if lower.contains("starting main loop")
            || lower.contains("successfully registered dns service")
            || lower.contains("configuration ui available") {
            if !readyObserved {
                readyObserved = true
                changed = true
            }
        }
        return changed
    }

    private func resetLogFileLocked() {
        logFileBytesWritten = 0
        logFileTruncatedNoticeWritten = false
        guard let url = logFileURL else { return }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        _ = fm.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func appendLineToLogFileLocked(_ line: String) {
        guard let url = logFileURL else { return }
        let lineData = Data("\(line)\n".utf8)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            resetLogFileLocked()
        }
        if logFileBytesWritten + lineData.count > Self.maxLogFileBytes {
            if !logFileTruncatedNoticeWritten {
                logFileTruncatedNoticeWritten = true
                let notice = Data("[LOG_TRUNCATED limitBytes=\(Self.maxLogFileBytes)]\n".utf8)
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
            logFileBytesWritten += lineData.count
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func writeProtectedFile(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let tempURL = configDirectoryURL.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        guard fm.createFile(atPath: tempURL.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw NSError(domain: "com.local.screenclip.sunshine", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法写入受限配置文件"])
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: url)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
