import Foundation
import Darwin

// MARK: - Unix Domain Socket NDJSON IPC 服务端（Host 监听，Helper 作为客户端接入）

public final class RemoteIPCServer {
    public private(set) var socketPath: String = ""
    private var socketDirectory: URL?
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var clientReadSource: DispatchSourceRead?
    private var readBuffer = Data()
    private var isStopped = false
    private let ioQueue = DispatchQueue(label: "com.local.screenclip.remote.host.ipc", qos: .userInteractive)

    public var onClientConnected: (() -> Void)?
    public var onMessage: ((HelperToHostMessage) -> Void)?
    public var onClientDisconnected: (() -> Void)?

    public init() {}

    deinit {
        stop()
    }

    /// 创建权限 0700 的临时子目录并开始监听 Unix Domain Socket
    public func start() throws -> String {
        var resolvedPath = ""
        try ioQueue.sync {
            if !self.isStopped && self.listenFD >= 0 && !self.socketPath.isEmpty {
                resolvedPath = self.socketPath
                return
            }
            self.isStopped = false

            let (dirURL, sockPath) = try self.prepareRestrictedSocketPath()
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "创建 IPC Socket 失败"])
            }

            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(sockPath.utf8)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
            guard pathBytes.count <= maxLen else {
                Darwin.close(fd)
                throw NSError(domain: "com.local.screenclip.remote.ipc", code: 1, userInfo: [NSLocalizedDescriptionKey: "IPC Socket 路径过长"])
            }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen + 1) { dst in
                    for i in 0..<pathBytes.count { dst[i] = pathBytes[i] }
                    dst[pathBytes.count] = 0
                }
            }

            _ = Darwin.unlink(sockPath)
            let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count + 1)
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(fd, sockPtr, addrLen)
                }
            }
            guard bindResult == 0 else {
                let errCode = Int(errno)
                Darwin.close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: errCode, userInfo: [NSLocalizedDescriptionKey: "绑定 IPC Socket 失败"])
            }

            _ = Darwin.chmod(sockPath, mode_t(0o600))
            guard Darwin.listen(fd, 4) == 0 else {
                let errCode = Int(errno)
                Darwin.close(fd)
                _ = Darwin.unlink(sockPath)
                throw NSError(domain: NSPOSIXErrorDomain, code: errCode, userInfo: [NSLocalizedDescriptionKey: "监听 IPC Socket 失败"])
            }

            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }

            self.socketDirectory = dirURL
            self.socketPath = sockPath
            self.listenFD = fd
            resolvedPath = sockPath

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.ioQueue)
            source.setEventHandler { [weak self] in
                self?.acceptIncomingLocked()
            }
            source.setCancelHandler {
                Darwin.close(fd)
            }
            self.acceptSource = source
            source.resume()
        }
        return resolvedPath
    }

    /// 向已连接的 Helper 发送一条 NDJSON 指令
    @discardableResult
    public func send(_ message: HostToHelperMessage) -> Bool {
        guard let data = try? RemoteNDJSONCodec.encodeLine(message) else { return false }
        var ok = false
        ioQueue.sync {
            guard !self.isStopped, self.clientFD >= 0 else { return }
            ok = self.writeAllLocked(fd: self.clientFD, data: data)
        }
        return ok
    }

    /// 停止监听、断开客户端并清理临时目录（幂等）
    public func stop() {
        ioQueue.sync {
            self.isStopped = true
            self.closeClientLocked(notify: false)
            if let acceptSource = self.acceptSource {
                self.acceptSource = nil
                self.listenFD = -1
                acceptSource.cancel()
            } else if self.listenFD >= 0 {
                Darwin.close(self.listenFD)
                self.listenFD = -1
            }
            if !self.socketPath.isEmpty {
                _ = Darwin.unlink(self.socketPath)
                self.socketPath = ""
            }
            if let dir = self.socketDirectory {
                try? FileManager.default.removeItem(at: dir)
                self.socketDirectory = nil
            }
        }
    }

    // MARK: - 内部实现

    private func prepareRestrictedSocketPath() throws -> (URL, String) {
        let shortID = String(UUID().uuidString.prefix(6)).lowercased()
        let pid = ProcessInfo.processInfo.processIdentifier
        let subName = "sc-r-\(pid)-\(shortID)"

        let primaryBase = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let primaryDir = primaryBase.appendingPathComponent(subName, isDirectory: true)
        let primarySock = primaryDir.appendingPathComponent("h.sock").path

        // macOS sockaddr_un.sun_path 上限 104 字节，保留安全余量
        let targetDir: URL
        if primarySock.utf8.count < 96 {
            targetDir = primaryDir
        } else {
            let uid = getuid()
            targetDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
                .appendingPathComponent("sc-r-\(uid)-\(pid)-\(shortID)", isDirectory: true)
        }

        try FileManager.default.createDirectory(
            at: targetDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: targetDir.path)
        return (targetDir, targetDir.appendingPathComponent("h.sock").path)
    }

    private func acceptIncomingLocked() {
        guard !isStopped, listenFD >= 0 else { return }
        while true {
            var clientAddr = sockaddr()
            var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
            let conn = Darwin.accept(listenFD, &clientAddr, &clientLen)
            if conn < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    return
                }
                return
            }

            var one: Int32 = 1
            _ = setsockopt(conn, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(conn, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(conn, F_SETFL, flags | O_NONBLOCK)
            }

            // 单 Helper 互斥：接入新连接前先关闭旧连接
            closeClientLocked(notify: false)
            clientFD = conn
            readBuffer.removeAll(keepingCapacity: true)

            let readSrc = DispatchSource.makeReadSource(fileDescriptor: conn, queue: ioQueue)
            readSrc.setEventHandler { [weak self] in
                self?.drainClientLocked()
            }
            readSrc.setCancelHandler {
                Darwin.close(conn)
            }
            clientReadSource = readSrc
            readSrc.resume()

            let connectedCb = onClientConnected
            DispatchQueue.main.async {
                connectedCb?()
            }
        }
    }

    private func drainClientLocked() {
        guard clientFD >= 0 else { return }
        var temp = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(clientFD, &temp, temp.count)
            if n > 0 {
                readBuffer.append(contentsOf: temp[0..<n])
                // 防御极端异常单行超过 1 MB
                if readBuffer.count > 1_048_576 {
                    readBuffer.removeAll(keepingCapacity: false)
                    closeClientLocked(notify: true)
                    return
                }
                processLinesLocked()
            } else if n == 0 {
                closeClientLocked(notify: true)
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                if errno == EINTR {
                    continue
                }
                closeClientLocked(notify: true)
                return
            }
        }
    }

    private func processLinesLocked() {
        while let newlineIndex = readBuffer.firstIndex(of: 0x0A) {
            let lineData = readBuffer.subdata(in: readBuffer.startIndex..<newlineIndex)
            readBuffer.removeSubrange(readBuffer.startIndex...newlineIndex)
            guard !lineData.isEmpty else { continue }
            if let message = try? RemoteNDJSONCodec.decodeLine(HelperToHostMessage.self, from: lineData) {
                let handler = onMessage
                DispatchQueue.main.async {
                    handler?(message)
                }
            }
        }
    }

    private func closeClientLocked(notify: Bool) {
        let hadClient = clientFD >= 0 || clientReadSource != nil
        readBuffer.removeAll(keepingCapacity: false)
        if let src = clientReadSource {
            clientReadSource = nil
            clientFD = -1
            src.cancel()
        } else if clientFD >= 0 {
            Darwin.close(clientFD)
            clientFD = -1
        }
        if notify && hadClient {
            let cb = onClientDisconnected
            DispatchQueue.main.async {
                cb?()
            }
        }
    }

    private func writeAllLocked(fd: Int32, data: Data) -> Bool {
        let total = data.count
        var offset = 0
        return data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            while offset < total {
                let n = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    usleep(1_000)
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}
