import Darwin
import Foundation

enum ControlIPCError: LocalizedError {
    case socketPathTooLong(String)
    case socketCreationFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case connectFailed(Int32, String)
    case invalidResponse(String)
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path):
            return "Control socket path exceeds macOS limit: \(path)"
        case .socketCreationFailed(let code):
            return "Could not create control socket (errno \(code))."
        case .bindFailed(let code):
            return "Could not bind control socket (errno \(code))."
        case .listenFailed(let code):
            return "Could not listen on control socket (errno \(code))."
        case .connectFailed(let code, let path):
            return "Could not connect to ReelConverter at \(path) (errno \(code))."
        case .invalidResponse(let detail):
            return "Invalid response from ReelConverter: \(detail)"
        case .launchFailed(let detail):
            return "Could not launch ReelConverter: \(detail)"
        }
    }
}

enum ControlIPC {
    static var socketPath: String {
        if let override = ProcessInfo.processInfo.environment["REELCONVERTER_SOCKET_PATH"], !override.isEmpty {
            return override
        }
        let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return supportDir
            .appendingPathComponent("ReelConverter", isDirectory: true)
            .appendingPathComponent("control.sock")
            .path
    }

    fileprivate static func makeUnixAddress(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        let utf8 = Array(path.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count <= maxLen else {
            throw ControlIPCError.socketPathTooLong(path)
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
                for i in 0..<utf8.count { dest[i] = utf8[i] }
            }
        }
        return addr
    }

    fileprivate static func connectRaw(to path: String) throws -> Int32 {
        var addr = try makeUnixAddress(path: path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlIPCError.socketCreationFailed(errno) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            let code = errno
            Darwin.close(fd)
            throw ControlIPCError.connectFailed(code, path)
        }
        return fd
    }

    fileprivate static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var sent = 0
            while sent < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: sent), rawBuffer.count - sent)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ControlIPCError.invalidResponse("Socket write failed (errno \(errno))")
                }
                if written == 0 { break }
                sent += written
            }
        }
    }

    fileprivate static func readLine(from fd: Int32, maxBytes: Int = 1_048_576) -> Data? {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while result.count < maxBytes {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            if let newline = buffer[0..<count].firstIndex(of: 0x0A) {
                result.append(contentsOf: buffer[0..<newline])
                return result
            }
            result.append(contentsOf: buffer[0..<count])
        }
        return result.isEmpty ? nil : result
    }
}

final class LocalControlServer: @unchecked Sendable {
    typealias RequestHandler = @Sendable (_ method: String, _ params: [String: Any]) async -> (ok: Bool, result: [String: Any]?, error: String?)

    private let socketPath: String
    private let queue = DispatchQueue(label: "dev.aleradev12.ReelConverter.controlServer")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    init(socketPath: String = ControlIPC.socketPath) {
        self.socketPath = socketPath
    }

    deinit {
        stop()
    }

    func start(handler: @escaping RequestHandler) throws {
        stop()

        let parentURL = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        if FileManager.default.fileExists(atPath: socketPath) {
            if let existing = try? ControlIPC.connectRaw(to: socketPath) {
                Darwin.close(existing)
                throw ControlIPCError.bindFailed(EADDRINUSE)
            }
            unlink(socketPath)
        }

        var addr = try ControlIPC.makeUnixAddress(path: socketPath)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlIPCError.socketCreationFailed(errno) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw ControlIPCError.bindFailed(code)
        }

        chmod(socketPath, 0o600)
        guard Darwin.listen(fd, 16) == 0 else {
            let code = errno
            Darwin.close(fd)
            unlink(socketPath)
            throw ControlIPCError.listenFailed(code)
        }

        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptConnections(handler: handler)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        acceptSource = source
        source.resume()
    }

    func stop() {
        if let source = acceptSource {
            acceptSource = nil
            source.cancel()
        } else if listenFD >= 0 {
            Darwin.close(listenFD)
        }
        listenFD = -1
        unlink(socketPath)
    }

    private func acceptConnections(handler: @escaping RequestHandler) {
        while listenFD >= 0 {
            var clientAddr = sockaddr_un()
            var addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &addrLen)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                if errno == EINTR { continue }
                break
            }

            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
            }
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            Task.detached(priority: .userInitiated) {
                defer { Darwin.close(clientFD) }
                guard let lineData = ControlIPC.readLine(from: clientFD),
                      let payload = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      let method = payload["method"] as? String else {
                    Self.writeResponse(["ok": false, "error": "Invalid JSON request."], to: clientFD)
                    return
                }
                let params = payload["params"] as? [String: Any] ?? [:]
                let outcome = await handler(method, params)
                var response: [String: Any] = ["ok": outcome.ok]
                if let result = outcome.result { response["result"] = result }
                if let error = outcome.error { response["error"] = error }
                Self.writeResponse(response, to: clientFD)
            }
        }
    }

    private static func writeResponse(_ object: [String: Any], to fd: Int32) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        try? ControlIPC.writeAll(data, to: fd)
    }
}

enum LocalControlClient {
    static func send(
        method: String,
        params: [String: Any] = [:],
        socketPath: String = ControlIPC.socketPath,
        autoLaunch: Bool = true
    ) throws -> [String: Any] {
        do {
            return try exchange(method: method, params: params, socketPath: socketPath)
        } catch let error as ControlIPCError {
            guard autoLaunch, case .connectFailed(let code, _) = error, code == ENOENT || code == ECONNREFUSED else {
                throw error
            }
            try launchAppInBackground()
            let deadline = Date().addingTimeInterval(8.0)
            while Date() < deadline {
                usleep(100_000)
                if let response = try? exchange(method: method, params: params, socketPath: socketPath) {
                    return response
                }
            }
            return try exchange(method: method, params: params, socketPath: socketPath)
        }
    }

    private static func exchange(method: String, params: [String: Any], socketPath: String) throws -> [String: Any] {
        let fd = try ControlIPC.connectRaw(to: socketPath)
        defer { Darwin.close(fd) }

        let request: [String: Any] = ["method": method, "params": params]
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(0x0A)
        try ControlIPC.writeAll(data, to: fd)

        guard let line = ControlIPC.readLine(from: fd),
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw ControlIPCError.invalidResponse("Empty or malformed JSON reply.")
        }
        return object
    }

    private static func launchAppInBackground() throws {
        let bundlePath = Bundle.main.bundleURL.pathExtension == "app"
            ? Bundle.main.bundleURL.path
            : "/Applications/ReelConverter.app"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if FileManager.default.fileExists(atPath: bundlePath) {
            process.arguments = ["-g", "-a", bundlePath]
        } else {
            process.arguments = ["-g", "-a", "ReelConverter"]
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus != 0 {
                throw ControlIPCError.launchFailed("open exited with status \(process.terminationStatus).")
            }
        } catch let error as ControlIPCError {
            throw error
        } catch {
            throw ControlIPCError.launchFailed(error.localizedDescription)
        }
    }
}
