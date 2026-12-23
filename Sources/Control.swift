import Darwin
import Foundation

/// A line based protocol over a Unix socket that only the current user can open. One request line
/// in, one `OK <body>` or `ERR <reason>` reply out.
enum UnixSocket {
    static func open() throws -> Int32 {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw failure("control socket creation failed") }
        var noSignal: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        return descriptor
    }

    static func failure(_ context: String) -> OverlayError {
        .message("\(context): \(String(cString: strerror(errno)))")
    }

    static func setTimeout(_ descriptor: Int32, seconds: Int) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let copied = path.withCString { source in
            withUnsafeMutablePointer(to: &address.sun_path) { destination in
                destination.withMemoryRebound(to: CChar.self, capacity: capacity) { strlcpy($0, source, capacity) }
            }
        }
        guard copied < capacity else { throw OverlayError.message("control socket path is too long: \(path)") }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func writeAll(_ text: String, to descriptor: Int32) throws {
        try Array(text.utf8).withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard written > 0 else { throw failure("control socket write failed") }
                offset += written
            }
        }
    }
}

struct ControlReply {
    let body: String
    var quitAfterReply = false
}

final class ControlServer {
    private let handler: (String) throws -> ControlReply
    private let clientQueue = DispatchQueue(label: "\(CFG.label).control")
    private var descriptor: Int32 = -1
    private var source: DispatchSourceRead?

    init(handler: @escaping (String) throws -> ControlReply) {
        self.handler = handler
    }

    /// Call only while holding the instance lock: it replaces any socket left behind.
    func start() throws {
        try ensureStateDirectory()
        unlink(CFG.controlURL.path)
        descriptor = try UnixSocket.open()
        let path = CFG.controlURL.path
        guard try UnixSocket.withAddress(path, { Darwin.bind(descriptor, $0, $1) }) == 0 else {
            throw UnixSocket.failure("control socket bind failed")
        }
        guard chmod(path, S_IRUSR | S_IWUSR) == 0,
              Darwin.listen(descriptor, 8) == 0,
              fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
            throw UnixSocket.failure("control socket setup failed")
        }
        let readSource = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        readSource.setEventHandler { [weak self] in self?.acceptClients() }
        source = readSource
        readSource.resume()
    }

    func stop() {
        source?.cancel()
        source = nil
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
            unlink(CFG.controlURL.path)
        }
    }

    private func acceptClients() {
        while true {
            let client = Darwin.accept(descriptor, nil, nil)
            if client < 0 {
                if errno != EAGAIN && errno != EWOULDBLOCK {
                    Log.event("control", "\(UnixSocket.failure("accept failed"))")
                }
                return
            }
            clientQueue.async { [weak self] in
                self?.handle(client)
                Darwin.close(client)
            }
        }
    }

    private func handle(_ client: Int32) {
        var noSignal: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        UnixSocket.setTimeout(client, seconds: 3)
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
        var request = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 512)
        while request.count <= 4096 && !request.contains(10) {
            let count = Darwin.read(client, &buffer, buffer.count)
            if count <= 0 { break }
            request.append(contentsOf: buffer.prefix(count))
        }
        guard let end = request.firstIndex(of: 10),
              let line = String(bytes: request[..<end], encoding: .utf8) else {
            try? UnixSocket.writeAll("ERR a request is one UTF-8 line of at most 4096 bytes\n", to: client)
            return
        }
        let result: Result<ControlReply, Error> = DispatchQueue.main.sync {
            Result { try handler(line.trimmingCharacters(in: .whitespaces)) }
        }
        switch result {
        case .success(let reply):
            try? UnixSocket.writeAll("OK \(reply.body)\n", to: client)
            if reply.quitAfterReply {
                DispatchQueue.main.async { ControlServer.quitApplication() }
            }
        case .failure(let error):
            let detail = String(describing: error).replacingOccurrences(of: "\n", with: " ")
            try? UnixSocket.writeAll("ERR \(detail)\n", to: client)
        }
    }

    static var quitApplication: () -> Void = {}
}

enum ControlClient {
    static func request(_ command: String) throws -> String {
        let descriptor = try UnixSocket.open()
        defer { Darwin.close(descriptor) }
        // A refresh waits for Things 3, so the reply may take as long as a query.
        UnixSocket.setTimeout(descriptor, seconds: Int(CFG.queryTimeout) + 5)
        guard try UnixSocket.withAddress(CFG.controlURL.path, { Darwin.connect(descriptor, $0, $1) }) == 0 else {
            throw UnixSocket.failure("control connection failed, is the overlay running? (\(CFG.controlURL.path))")
        }
        try UnixSocket.writeAll("\(command)\n", to: descriptor)
        Darwin.shutdown(descriptor, SHUT_WR)
        var response = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { break }
            guard count > 0 else { throw UnixSocket.failure("control reply failed") }
            response.append(contentsOf: buffer.prefix(count))
            guard response.count <= 1_048_576 else { throw OverlayError.message("control reply was too large") }
        }
        let text = String(decoding: response, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("OK ") { return String(text.dropFirst(3)) }
        if text.hasPrefix("ERR ") { throw OverlayError.message(String(text.dropFirst(4))) }
        throw OverlayError.message("invalid control reply: \(text)")
    }

    static var isOverlayRunning: Bool { (try? request("displayed")) != nil }
}
