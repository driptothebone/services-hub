import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The few HTTP/1.0 pieces pairing needs (#28 phase 3), over plain BSD
/// sockets like `WebPageProbe` (Visualizer found Network.framework listeners
/// miss Tailscale connections, and URLSession's ATS refuses plain HTTP). One
/// request per connection, `Connection: close`, capped sizes, a deadline.
enum PeerHTTP {
    struct Reply: Equatable {
        let status: Int
        let body: [UInt8]
    }

    enum Failure: Error, Equatable {
        /// Connection refused, no route, or no answer before the deadline.
        case unreachable
        /// Not HTTP, cut short, or larger than allowed.
        case invalidReply
    }

    struct Request: Equatable {
        let method: String
        let path: String
        /// Lower-cased names, trimmed values, in order.
        let headers: [(name: String, value: String)]

        static func == (a: Request, b: Request) -> Bool {
            a.method == b.method && a.path == b.path
                && a.headers.map(\.name) == b.headers.map(\.name) && a.headers.map(\.value) == b.headers.map(\.value)
        }

        func values(_ name: String) -> [String] { headers.filter { $0.name == name }.map(\.value) }
    }

    // MARK: - Parsing (pure)

    /// The request line and headers of a request head (everything before the
    /// blank line). nil when it is not an HTTP/1.x request line.
    static func parseRequest(_ head: [UInt8]) -> Request? {
        let lines = WebPageProbe.headLines(head)
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1."), !parts[0].isEmpty, parts[1].hasPrefix("/") else { return nil }
        var headers: [(String, String)] = []
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            headers.append((line[..<colon].trimmingCharacters(in: .whitespaces).lowercased(),
                            line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
        return Request(method: String(parts[0]), path: String(parts[1]), headers: headers)
    }

    /// Status and body of a whole reply read to EOF. A `Content-Length` must
    /// match the body exactly.
    static func parseReply(_ bytes: [UInt8]) -> Reply? {
        guard let split = WebPageProbe.headSplit(bytes) else { return nil }
        let lines = WebPageProbe.headLines(Array(bytes[..<split.headEnd]))
        guard let status = lines.first, status.hasPrefix("HTTP/1.") else { return nil }
        let parts = status.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let code = Int(parts[1]), (100...599).contains(code) else { return nil }
        let body = Array(bytes[split.bodyStart...])
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"),
                  line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" else { continue }
            guard Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)) == body.count else { return nil }
        }
        return Reply(status: code, body: body)
    }

    /// A whole response with `Connection: close` and an exact length.
    static func response(status: Int, reason: String, body: [UInt8], contentType: String = "application/json",
                         extraHeaders: [String] = []) -> [UInt8] {
        var head = "HTTP/1.0 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n"
        for header in extraHeaders { head += header + "\r\n" }
        return Array((head + "\r\n").utf8) + body
    }

    // MARK: - Client

    /// One `GET` to an IP literal; reads the whole reply (at most `maxBytes`).
    static func get(host: String, port: Int, path: String, headers: [String], timeout: TimeInterval,
                    maxBytes: Int = PeerScan.maximumReplyBytes + 4 * 1024) -> Result<Reply, Failure> {
        let deadline = Date().addingTimeInterval(timeout)
        guard let fd = connect(host: host, port: port, deadline: deadline) else { return .failure(.unreachable) }
        defer { close(fd) }
        let hostHeader = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        var text = "GET \(path) HTTP/1.0\r\nHost: \(hostHeader)\r\nUser-Agent: services-hub\r\nAccept: application/json\r\nConnection: close\r\n"
        for header in headers { text += header + "\r\n" }
        guard send(fd, Array((text + "\r\n").utf8), deadline: deadline) else { return .failure(.unreachable) }
        var reply: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count > 0 {
                reply.append(contentsOf: buffer.prefix(count))
                if reply.count > maxBytes { return .failure(.invalidReply) }
                continue
            }
            if count == 0 { break }
            guard errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR,
                  wait(fd, for: Int16(POLLIN), until: deadline) else {
                return .failure(reply.isEmpty ? .unreachable : .invalidReply)
            }
        }
        guard let parsed = parseReply(reply) else { return .failure(reply.isEmpty ? .unreachable : .invalidReply) }
        return .success(parsed)
    }

    // MARK: - Sockets

    /// A non-blocking socket connected to `host:port` before the deadline.
    static func connect(host: String, port: Int, deadline: Date) -> Int32? {
        guard (1...65_535).contains(port), var storage = socketAddress(host, port: port) else { return nil }
        let fd = socket(Int32(storage.family), socketStream, 0)
        guard fd >= 0 else { return nil }
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { close(fd); return nil }
        #if canImport(Darwin)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        let result = withUnsafePointer(to: &storage.address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glue.connect(fd, $0, storage.length) }
        }
        if result != 0 {
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard errno == EINPROGRESS, wait(fd, for: Int16(POLLOUT), until: deadline),
                  getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else { close(fd); return nil }
        }
        return fd
    }

    static var socketStream: Int32 {
        #if canImport(Darwin)
        return SOCK_STREAM
        #else
        return Int32(SOCK_STREAM.rawValue)
        #endif
    }

    struct SocketAddress {
        var address: sockaddr_storage
        let length: socklen_t
        let family: Int32
    }

    /// A numeric IPv4 or IPv6 literal (never a name lookup).
    static func socketAddress(_ host: String, port: Int) -> SocketAddress? {
        var storage = sockaddr_storage()
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            var address = sockaddr_in()
            #if canImport(Darwin)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(UInt16(port).bigEndian)
            address.sin_addr = v4
            withUnsafeMutableBytes(of: &storage) { raw in withUnsafeBytes(of: &address) { raw.copyMemory(from: $0) } }
            return SocketAddress(address: storage, length: socklen_t(MemoryLayout<sockaddr_in>.size), family: AF_INET)
        }
        var v6 = in6_addr()
        guard !host.contains("%"), inet_pton(AF_INET6, host, &v6) == 1 else { return nil }
        var address = sockaddr_in6()
        #if canImport(Darwin)
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        #endif
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = in_port_t(UInt16(port).bigEndian)
        address.sin6_addr = v6
        withUnsafeMutableBytes(of: &storage) { raw in withUnsafeBytes(of: &address) { raw.copyMemory(from: $0) } }
        return SocketAddress(address: storage, length: socklen_t(MemoryLayout<sockaddr_in6>.size), family: AF_INET6)
    }

    /// Writes all bytes before the deadline (non-blocking socket).
    static func send(_ fd: Int32, _ bytes: [UInt8], deadline: Date) -> Bool {
        var sent = 0
        while sent < bytes.count {
            #if canImport(Darwin)
            let count = bytes[sent...].withUnsafeBytes { Glue.send(fd, $0.baseAddress, $0.count, 0) }
            #else
            let count = bytes[sent...].withUnsafeBytes { Glue.send(fd, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
            #endif
            if count > 0 { sent += count; continue }
            guard count < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR,
                  wait(fd, for: Int16(POLLOUT), until: deadline) else { return false }
        }
        return true
    }

    static func wait(_ fd: Int32, for events: Int16, until deadline: Date) -> Bool {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let ready = poll(&descriptor, 1, Int32(max(1, (remaining * 1_000).rounded(.up))))
            if ready > 0 { return true }
            if ready == 0 { return false }
            if errno != EINTR { return false }
        }
    }

    /// The libc functions whose names `PeerHTTP` reuses for its own helpers.
    enum Glue {
        #if canImport(Darwin)
        static let connect: @convention(c) (Int32, UnsafePointer<sockaddr>?, socklen_t) -> Int32 = Darwin.connect
        static let send: @convention(c) (Int32, UnsafeRawPointer?, Int, Int32) -> Int = Darwin.send
        #else
        static let connect: @convention(c) (Int32, UnsafePointer<sockaddr>?, socklen_t) -> Int32 = Glibc.connect
        static let send: @convention(c) (Int32, UnsafeRawPointer?, Int, Int32) -> Int = Glibc.send
        #endif
    }
}
