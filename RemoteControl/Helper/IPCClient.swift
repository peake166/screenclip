import Foundation
import Darwin

// MARK: - Unix Domain Socket NDJSON IPC 客户端（Host <-> Helper 双向通信）

public final class IPCClient {
    private let socketPath: String
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let ioQueue = DispatchQueue(label: "com.local.screenclip.remote.ipc", qos: .userInteractive)
    private var readBuffer = Data()
    private var isClosed = false

    public var onMessage: ((HostToHelperIPCMessage) -> Void)?
    public var onDisconnected: (() -> Void)?

    public init(socketPath: String) {
        self.socketPath = socketPath
    }

    deinit {
        close()
    }

    /// 连接到主进程 Unix Domain Socket 并启动异步按行读取
    public func connect() throws {
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "创建 Unix Socket 失败"])
        }

        // 防止对端断开时触发 SIGPIPE 杀掉进程，留给优雅清理路径处理
        var one: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard pathBytes.count <= maxLen else {
            Darwin.close(sock)
            throw NSError(domain: "com.local.screenclip.remote.ipc", code: 1, userInfo: [NSLocalizedDescriptionKey: "IPC Socket 路径过长"])
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen + 1) { dst in
                for i in 0..<pathBytes.count {
                    dst[i] = pathBytes[i]
                }
                dst[pathBytes.count] = 0
            }
        }

        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count + 1)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(sock, sockPtr, addrLen)
            }
        }
        guard connectResult == 0 else {
            let errCode = Int(errno)
            Darwin.close(sock)
            throw NSError(domain: NSPOSIXErrorDomain, code: errCode, userInfo: [NSLocalizedDescriptionKey: "连接主进程 IPC Socket 失败: \(socketPath)"])
        }

        // 设置非阻塞读取，配合 DispatchSourceRead 异步处理
        let flags = fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }

        self.fd = sock
        self.isClosed = false

        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainReadableBytes()
        }
        source.setCancelHandler {
            Darwin.close(sock)
        }
        self.readSource = source
        source.resume()
    }

    /// 异步发送一条 NDJSON 消息给主进程
    @discardableResult
    public func send(_ message: HelperToHostIPCMessage) -> Bool {
        guard let lineData = try? NDJSONCodec.encodeLine(message) else { return false }
        var sentOk = false
        ioQueue.sync {
            guard !self.isClosed, self.fd >= 0 else { return }
            sentOk = self.writeAllLocked(lineData)
        }
        return sentOk
    }

    /// 主动关闭 IPC 连接（幂等；有活跃 readSource 时由 cancelHandler 关闭 fd 防并发竞态）
    public func close() {
        ioQueue.sync {
            guard !self.isClosed else { return }
            self.isClosed = true
            if let src = self.readSource {
                self.readSource = nil
                self.fd = -1
                src.cancel()
            } else if self.fd >= 0 {
                Darwin.close(self.fd)
                self.fd = -1
            }
        }
    }

    private func writeAllLocked(_ data: Data) -> Bool {
        let total = data.count
        var offset = 0
        return data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            while offset < total {
                let n = Darwin.write(self.fd, base.advanced(by: offset), total - offset)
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

    private func drainReadableBytes() {
        var temp = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(fd, &temp, temp.count)
            if n > 0 {
                readBuffer.append(contentsOf: temp[0..<n])
                processBufferedLines()
            } else if n == 0 {
                // 主进程关闭或退出（EOF）-> 立即触发断连清理
                handleDisconnectLocked()
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                if errno == EINTR {
                    continue
                }
                handleDisconnectLocked()
                return
            }
        }
    }

    private func processBufferedLines() {
        while let newlineIdx = readBuffer.firstIndex(of: 0x0A) {
            let lineData = readBuffer.subdata(in: readBuffer.startIndex..<newlineIdx)
            readBuffer.removeSubrange(readBuffer.startIndex...newlineIdx)
            guard !lineData.isEmpty else { continue }
            if let msg = try? NDJSONCodec.decodeLine(HostToHelperIPCMessage.self, from: lineData) {
                onMessage?(msg)
            }
        }
    }

    private func handleDisconnectLocked() {
        guard !isClosed else { return }
        isClosed = true
        if let src = readSource {
            readSource = nil
            fd = -1
            src.cancel()
        } else if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        let cb = onDisconnected
        DispatchQueue.global(qos: .userInitiated).async {
            cb?()
        }
    }
}
