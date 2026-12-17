import Darwin
import Foundation

/// 本地 MCP Unix Domain Socket 桥接服务端（100% 离线 AF_UNIX，仅当前用户可读写，事件驱动 0 轮询）
@MainActor
final class MCPBridgeServer {
    static let shared = MCPBridgeServer()

    nonisolated static var defaultSocketURL: URL {
        let appSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Snapcut", isDirectory: true)
            .appendingPathComponent("mcp.sock", isDirectory: false)
    }

    private(set) var isRunning: Bool = false
    let socketURL: URL

    var socketPath: String { socketURL.path }

    private var captureHandler: (@MainActor (MCPCaptureIPCRequest) async -> MCPCaptureIPCResponse)?
    private var isCaptureInFlight: Bool = false
    private let listenerState = ListenerState()

    init(socketURL: URL = MCPBridgeServer.defaultSocketURL) {
        self.socketURL = socketURL
    }

    deinit {
        listenerState.cancelFromDeinit()
    }

    /// 启动 Unix Socket 监听；若已在运行则仅更新 capture 请求回调（幂等）
    func start(
        onCaptureRequest: @escaping @MainActor (MCPCaptureIPCRequest) async -> MCPCaptureIPCResponse
    ) {
        captureHandler = onCaptureRequest
        if isRunning {
            return
        }

        let directoryURL = socketURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        } catch {
            Log.error(.app, "mcp.bridge.mkdir.failed", [
                "path": directoryURL.path,
                "error": error.localizedDescription,
            ])
            return
        }

        let path = socketPath
        let startupError = listenerState.startListening(socketPath: path) { [weak self] clientFD in
            MCPBridgeServer.dispatchAcceptedClient(clientFD, server: self)
        }

        if let startupError {
            Log.error(.app, "mcp.bridge.start.failed", [
                "path": path,
                "reason": startupError,
            ])
            return
        }

        isRunning = true
        Log.event(.app, "mcp.bridge.started", ["path": path])
    }

    /// 幂等停止监听、关闭文件描述符并清理 socket 文件
    func stop() {
        captureHandler = nil
        guard isRunning || listenerState.hasActiveSource else {
            return
        }
        listenerState.stopListening(socketPath: socketPath)
        isRunning = false
        Log.event(.app, "mcp.bridge.stopped")
    }

    // MARK: - 请求路由与单飞锁

    private func handleCaptureRequest(_ request: MCPCaptureIPCRequest) async -> MCPCaptureIPCResponse {
        if isCaptureInFlight {
            return MCPCaptureIPCResponse(
                requestID: request.requestID,
                status: "busy",
                errorMessage: "another capture session is already in progress"
            )
        }
        guard let handler = captureHandler else {
            return MCPCaptureIPCResponse(
                requestID: request.requestID,
                status: "error",
                errorMessage: "bridge stopped"
            )
        }

        isCaptureInFlight = true
        defer { isCaptureInFlight = false }
        return await handler(request)
    }

    private nonisolated static func dispatchAcceptedClient(
        _ clientFD: Int32,
        server: MCPBridgeServer?
    ) {
        let worker = MCPBridgeWorker(clientFD: clientFD)
        DispatchQueue.global(qos: .userInitiated).async {
            worker.process { request, completion in
                Task { @MainActor in
                    let response: MCPCaptureIPCResponse
                    if let server {
                        response = await server.handleCaptureRequest(request)
                    } else {
                        response = MCPCaptureIPCResponse(
                            requestID: request.requestID,
                            status: "error",
                            errorMessage: "bridge unavailable"
                        )
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        completion(response)
                    }
                }
            }
        }
    }
}

// MARK: - 监听队列状态管理

private final class ListenerState: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.snapcut.mcp-bridge", qos: .userInitiated)
    private let stateLock = NSLock()
    private var readSource: DispatchSourceRead?

    var hasActiveSource: Bool {
        stateLock.lock()
        let active = readSource != nil
        stateLock.unlock()
        return active
    }

    func startListening(
        socketPath: String,
        onAccept: @escaping @Sendable (Int32) -> Void
    ) -> String? {
        queue.sync {
            if currentSource() != nil {
                return nil
            }

            let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard listenFD >= 0 else {
                return "socket errno=\(errno)"
            }

            let flags = Darwin.fcntl(listenFD, F_GETFL, 0)
            if flags < 0 || Darwin.fcntl(listenFD, F_SETFL, flags | O_NONBLOCK) < 0 {
                let err = errno
                Darwin.close(listenFD)
                return "fcntl O_NONBLOCK errno=\(err)"
            }

            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(
                listenFD,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size)
            )

            // 清理残留旧 socket 文件后再绑定
            _ = Darwin.unlink(socketPath)

            var addr = sockaddr_un()
            addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            addr.sun_family = sa_family_t(AF_UNIX)

            let pathBytes = Array(socketPath.utf8)
            let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
            guard pathBytes.count < maxSunPath else {
                Darwin.close(listenFD)
                return "socket path exceeds sun_path limit (\(pathBytes.count) >= \(maxSunPath))"
            }

            withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
                sunPathPtr.withMemoryRebound(to: CChar.self, capacity: maxSunPath) { cStr in
                    pathBytes.withUnsafeBytes { rawBuf in
                        if let base = rawBuf.baseAddress {
                            memcpy(cStr, base, pathBytes.count)
                        }
                    }
                    cStr[pathBytes.count] = 0
                }
            }

            let bindResult = withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(listenFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                let err = errno
                Darwin.close(listenFD)
                return "bind errno=\(err)"
            }

            // 强制 0o600 权限，仅当前用户可读写
            guard Darwin.chmod(socketPath, S_IRUSR | S_IWUSR) == 0 else {
                let err = errno
                _ = Darwin.unlink(socketPath)
                Darwin.close(listenFD)
                return "chmod 0600 errno=\(err)"
            }

            guard Darwin.listen(listenFD, 8) == 0 else {
                let err = errno
                _ = Darwin.unlink(socketPath)
                Darwin.close(listenFD)
                return "listen errno=\(err)"
            }

            let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: queue)
            source.setEventHandler {
                while true {
                    let clientFD = Darwin.accept(listenFD, nil, nil)
                    if clientFD >= 0 {
                        onAccept(clientFD)
                        continue
                    }
                    if errno == EINTR {
                        continue
                    }
                    break
                }
            }
            source.setCancelHandler {
                Darwin.close(listenFD)
            }

            setSource(source)
            source.resume()
            return nil
        }
    }

    func stopListening(socketPath: String) {
        queue.sync {
            if let source = takeSource() {
                source.cancel()
            }
            _ = Darwin.unlink(socketPath)
        }
    }

    func cancelFromDeinit() {
        takeSource()?.cancel()
    }

    private func currentSource() -> DispatchSourceRead? {
        stateLock.lock()
        let source = readSource
        stateLock.unlock()
        return source
    }

    private func setSource(_ source: DispatchSourceRead) {
        stateLock.lock()
        readSource = source
        stateLock.unlock()
    }

    private func takeSource() -> DispatchSourceRead? {
        stateLock.lock()
        let source = readSource
        readSource = nil
        stateLock.unlock()
        return source
    }
}

// MARK: - 客户端单次请求非隔离处理

private struct MCPBridgeWorker: Sendable {
    private static let maxRequestBytes = 32 * 1024
    private static let ioTimeoutSeconds = 2

    private let socket: ClientSocket

    init(clientFD: Int32) {
        self.socket = ClientSocket(fd: clientFD)
    }

    func process(
        onCaptureRequest: @escaping @Sendable (
            MCPCaptureIPCRequest,
            @escaping @Sendable (MCPCaptureIPCResponse) -> Void
        ) -> Void
    ) {
        configureClientSocket()

        switch readRequestLine() {
        case .eofEmpty:
            socket.close()
        case .invalid, .tooLarge, .timeout:
            let errorResp = MCPCaptureIPCResponse(
                requestID: "",
                status: "error",
                errorMessage: "invalid request"
            )
            writeResponseAndClose(errorResp)
        case let .line(lineData):
            let request: MCPCaptureIPCRequest
            do {
                request = try JSONDecoder().decode(MCPCaptureIPCRequest.self, from: lineData)
            } catch {
                let errorResp = MCPCaptureIPCResponse(
                    requestID: "",
                    status: "error",
                    errorMessage: "invalid request"
                )
                writeResponseAndClose(errorResp)
                return
            }

            switch request.mode {
            case "ping":
                let okResp = MCPCaptureIPCResponse(
                    requestID: request.requestID,
                    status: "ok"
                )
                writeResponseAndClose(okResp)

            case "region", "recording":
                let clientSocket = socket
                onCaptureRequest(request) { response in
                    Self.writeResponseAndClose(response, to: clientSocket)
                }

            default:
                let errorResp = MCPCaptureIPCResponse(
                    requestID: request.requestID,
                    status: "error",
                    errorMessage: "unsupported mode: \(request.mode)"
                )
                writeResponseAndClose(errorResp)
            }
        }
    }

    private func configureClientSocket() {
        socket.withFD { fd in
            // macOS 上 accept() 可能继承 listenFD 的 O_NONBLOCK，显式清掉以使 SO_RCVTIMEO 生效
            let flags = Darwin.fcntl(fd, F_GETFL, 0)
            if flags >= 0, (flags & O_NONBLOCK) != 0 {
                _ = Darwin.fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
            }

            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(
                fd,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size)
            )

            var timeout = timeval(tv_sec: Self.ioTimeoutSeconds, tv_usec: 0)
            _ = Darwin.setsockopt(
                fd,
                SOL_SOCKET,
                SO_RCVTIMEO,
                &timeout,
                socklen_t(MemoryLayout<timeval>.size)
            )
            _ = Darwin.setsockopt(
                fd,
                SOL_SOCKET,
                SO_SNDTIMEO,
                &timeout,
                socklen_t(MemoryLayout<timeval>.size)
            )
        }
    }

    private enum ReadLineResult {
        case line(Data)
        case eofEmpty
        case invalid
        case tooLarge
        case timeout
    }

    private func readRequestLine() -> ReadLineResult {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let bytesRead = socket.withFD { fd -> Int in
                chunk.withUnsafeMutableBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return Darwin.recv(fd, base, rawBuf.count, 0)
                }
            } ?? -1

            if bytesRead > 0 {
                if let newlineIndex = chunk[0..<bytesRead].firstIndex(of: 0x0A) {
                    if buffer.count + newlineIndex > Self.maxRequestBytes {
                        return .tooLarge
                    }
                    buffer.append(contentsOf: chunk[0..<newlineIndex])
                    if buffer.last == 0x0D {
                        buffer.removeLast()
                    }
                    return .line(buffer)
                }

                if buffer.count + bytesRead > Self.maxRequestBytes {
                    return .tooLarge
                }
                buffer.append(contentsOf: chunk[0..<bytesRead])
                continue
            }

            if bytesRead == 0 {
                return buffer.isEmpty ? .eofEmpty : .invalid
            }

            let err = errno
            if err == EINTR {
                continue
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                return .timeout
            }
            return .invalid
        }
    }

    private func writeResponseAndClose(_ response: MCPCaptureIPCResponse) {
        Self.writeResponseAndClose(response, to: socket)
    }

    private static func writeResponseAndClose(
        _ response: MCPCaptureIPCResponse,
        to clientSocket: ClientSocket
    ) {
        defer { clientSocket.close() }
        guard var payload = try? JSONEncoder().encode(response) else {
            return
        }
        payload.append(0x0A)

        clientSocket.withFD { fd in
            payload.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var offset = 0
                let total = rawBuf.count
                while offset < total {
                    let sent = Darwin.send(fd, base.advanced(by: offset), total - offset, 0)
                    if sent > 0 {
                        offset += sent
                    } else if sent < 0 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
        }
    }
}

/// 保证客户端 fd 在任何路径下至多关闭一次且不泄漏
private final class ClientSocket: @unchecked Sendable {
    private var fd: Int32
    private let lock = NSLock()

    init(fd: Int32) {
        self.fd = fd
    }

    @discardableResult
    func withFD<T>(_ body: (Int32) -> T) -> T? {
        lock.lock()
        let current = fd
        lock.unlock()
        guard current >= 0 else { return nil }
        return body(current)
    }

    func close() {
        lock.lock()
        let current = fd
        fd = -1
        lock.unlock()
        if current >= 0 {
            Darwin.close(current)
        }
    }

    deinit {
        if fd >= 0 {
            Darwin.close(fd)
        }
    }
}
