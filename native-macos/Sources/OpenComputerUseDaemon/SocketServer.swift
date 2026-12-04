import Darwin
import Foundation

final class SocketServer {
    private let socketPath: String
    private let handler: (RPCRequest) -> RPCResponse
    private let acceptQueue = DispatchQueue(label: "dev.opencomputeruse.socket.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "dev.opencomputeruse.socket.clients", qos: .userInitiated, attributes: .concurrent)

    private var serverFd: Int32 = -1
    private var running = false

    init(socketPath: String, handler: @escaping (RPCRequest) -> RPCResponse) {
        self.socketPath = socketPath
        self.handler = handler
    }

    func start() throws {
        OpenCUAPaths.ensureDirectories()
        let fm = FileManager.default
        if fm.fileExists(atPath: socketPath) {
            try? fm.removeItem(atPath: socketPath)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ServiceError(.internalError, "Failed to create Unix domain socket: errno=\(errno)")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            throw ServiceError(.internalError, "Socket path exceeds sun_path limit (\(maxLen)): \(socketPath)")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
                for i in 0..<pathBytes.count {
                    dest[i] = pathBytes[i]
                }
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ServiceError(.internalError, "Failed to bind Unix socket at \(socketPath): errno=\(err)")
        }

        // Restrict socket strictly to current user (owner read/write only)
        Darwin.chmod(socketPath, mode_t(0o600))

        guard Darwin.listen(fd, 32) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ServiceError(.internalError, "Failed to listen on Unix socket: errno=\(err)")
        }

        self.serverFd = fd
        self.running = true

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        running = false
        if serverFd >= 0 {
            Darwin.close(serverFd)
            serverFd = -1
        }
        try? FileManager.default.removeItem(atPath: socketPath)
    }

    private func acceptLoop() {
        while running && serverFd >= 0 {
            var clientAddr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(serverFd, sa, &len)
                }
            }
            if clientFd < 0 {
                if errno == EINTR { continue }
                if !running { break }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }

            // Prevent SIGPIPE on abrupt client disconnects
            var yes: Int32 = 1
            Darwin.setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFd)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }

        var readBuffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        while running {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                break
            }
            readBuffer.append(chunk, count: n)

            let frames: [Data]
            do {
                frames = try FrameCodec.extractFrames(from: &readBuffer)
            } catch {
                let resp = RPCResponse.failure(id: nil, code: OpenCUAErrorCode.parseError.rawValue, message: error.localizedDescription)
                if let data = try? encoder.encode(resp), let framed = try? FrameCodec.encode(data) {
                    writeAll(fd: fd, data: framed)
                }
                break
            }

            for frame in frames {
                let response: RPCResponse
                do {
                    let req = try decoder.decode(RPCRequest.self, from: frame)
                    response = handler(req)
                } catch {
                    response = RPCResponse.failure(
                        id: nil,
                        code: OpenCUAErrorCode.parseError.rawValue,
                        message: "Invalid JSON-RPC payload: \(error.localizedDescription)"
                    )
                }

                if let respData = try? encoder.encode(response),
                   let framed = try? FrameCodec.encode(respData) {
                    if !writeAll(fd: fd, data: framed) {
                        return
                    }
                }
            }
        }
    }

    @discardableResult
    private func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                written += n
            }
            return true
        }
    }
}
