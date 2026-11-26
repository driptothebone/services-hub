import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Where a listening port is asked for its front page: this machine only.
struct WebPageTarget: Hashable {
    let host: String
    let port: Int

    /// `http://127.0.0.1:8080/`, `http://[::1]:5173/`.
    var url: String { host.contains(":") ? "http://[\(host)]:\(port)/" : "http://\(host):\(port)/" }
}

/// Is this port a dashboard? One `GET /` per port per scan (#28): plain HTTP,
/// to the loopback or the port's own bound address only, a short deadline,
/// a capped read, and redirects are never followed. Nothing but the status
/// line, `Content-Type`, `Location` and the first body bytes are looked at,
/// and none of it is kept.
enum WebPageProbe {
    /// Per-port deadline (connect + request + reply) for the app.
    static let timeout: TimeInterval = 0.5
    /// The CLI scan shares the control socket's 3 s budget with lsof and launchctl.
    static let cliTimeout: TimeInterval = 0.35
    static let maximumReplyBytes = 4 * 1024
    /// A scan never sends more requests than this.
    static let maximumPorts = 64

    /// Wildcard and loopback binds are asked on the loopback; a port bound to
    /// one specific address of this machine is asked there. Host names and
    /// scoped (link-local) addresses are not probed.
    static func target(address: String, port: Int) -> WebPageTarget? {
        guard (1...65_535).contains(port) else { return nil }
        switch address {
        case "*", "0.0.0.0", "127.0.0.1", "localhost": return WebPageTarget(host: "127.0.0.1", port: port)
        case "::", "::1": return WebPageTarget(host: "::1", port: port)
        default: break
        }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, address, &v4) == 1 || (!address.contains("%") && inet_pton(AF_INET6, address, &v6) == 1) {
            return WebPageTarget(host: address, port: port)
        }
        return nil
    }

    /// The ports among `targets` that serve a web page, with the address to
    /// open. At most one request per port (the first target listed for a port
    /// wins, so callers list the loopback first), all ports in parallel, so a
    /// scan costs about one `timeout`, not one per port.
    static func pages(_ targets: [WebPageTarget], timeout: TimeInterval = WebPageProbe.timeout,
                      probe: (WebPageTarget, TimeInterval) -> Bool = WebPageProbe.servesPage) -> [Int: String] {
        var seen = Set<Int>()
        let unique = targets.filter { seen.insert($0.port).inserted }.prefix(maximumPorts).map { $0 }
        guard !unique.isEmpty else { return [:] }
        let lock = NSLock()
        var found: [Int: String] = [:]
        DispatchQueue.concurrentPerform(iterations: unique.count) { index in
            let target = unique[index]
            guard probe(target, timeout) else { return }
            lock.lock(); found[target.port] = target.url; lock.unlock()
        }
        return found
    }

    /// The page address a listener can claim from `pages` (port → the address
    /// that was actually asked). Only an endpoint whose own probe address is
    /// that address counts: another listener on the same port but a different
    /// bind was not asked, so the answer says nothing about it. nil: none of
    /// the endpoints was verified to serve a page.
    static func pageURL(endpoints: [(address: String, port: Int)], pages: [Int: String]) -> String? {
        endpoints.sorted { ($0.port, $0.address) < ($1.port, $1.address) }.lazy.compactMap { endpoint -> String? in
            guard let asked = pages[endpoint.port],
                  target(address: endpoint.address, port: endpoint.port)?.url == asked else { return nil }
            return asked
        }.first
    }

    /// A web page: a 2xx reply with an HTML type (or, untyped, an HTML body),
    /// or a redirect that stays on this machine (a web UI sending you to its
    /// login or start page; not followed). JSON, plain text, errors and
    /// anything that is not HTTP are not pages.
    static func isPage(_ reply: [UInt8], host: String) -> Bool {
        let bytes = Array(reply.prefix(maximumReplyBytes))
        let split = headSplit(bytes)
        let lines = headLines(Array(bytes[..<(split?.headEnd ?? bytes.count)]))
        guard let status = lines.first, status.hasPrefix("HTTP/") else { return false }
        let parts = status.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let code = Int(parts[1]) else { return false }
        func header(_ name: String) -> String? {
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                if line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == name {
                    return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
            }
            return nil
        }
        switch code {
        case 200...299:
            if let type = header("content-type")?.lowercased() {
                return type.hasPrefix("text/html") || type.hasPrefix("application/xhtml+xml")
            }
            guard let split else { return false }
            let body = String(decoding: bytes[split.bodyStart...], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return body.hasPrefix("<!doctype html") || body.hasPrefix("<html")
        case 301, 302, 303, 307, 308:
            guard let location = header("location"), !location.isEmpty else { return false }
            return staysOnHost(location, host: host)
        default:
            return false
        }
    }

    /// Where the head ends (the blank line) and the body starts. Bytes, not
    /// Characters: Swift treats CR LF as one Character.
    static func headSplit(_ bytes: [UInt8]) -> (headEnd: Int, bodyStart: Int)? {
        var index = 0
        while index < bytes.count {
            if bytes[index] == 10 {
                if index + 1 < bytes.count, bytes[index + 1] == 10 { return (index, index + 2) }
                if index + 2 < bytes.count, bytes[index + 1] == 13, bytes[index + 2] == 10 { return (index, index + 3) }
            }
            index += 1
        }
        return nil
    }

    /// Head lines without CR, trimmed.
    static func headLines(_ head: [UInt8]) -> [String] {
        String(decoding: head.filter { $0 != 13 }, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// A relative path, or an absolute http(s) address on the loopback or the
    /// probed address. `//other.host/` and any other host are off-host.
    static func staysOnHost(_ location: String, host: String) -> Bool {
        if location.hasPrefix("//") { return false }
        if location.hasPrefix("/") || location.hasPrefix("?") { return true }
        guard let components = URLComponents(string: location), let scheme = components.scheme?.lowercased() else {
            // A bare relative path (`login`, `./ui`) also stays here.
            return !location.contains(":")
        }
        guard ["http", "https"].contains(scheme), let target = components.host?.lowercased() else { return false }
        let bare = target.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return ["127.0.0.1", "localhost", "::1", host.lowercased()].contains(bare)
    }

    // MARK: - Transport

    /// One `GET /` with `Connection: close`; false on refusal, timeout,
    /// reset, a non-HTTP reply or anything that is not a page.
    static func servesPage(_ target: WebPageTarget, timeout: TimeInterval) -> Bool {
        guard let reply = fetchFront(target, timeout: timeout) else { return false }
        return isPage(reply, host: target.host)
    }

    static func fetchFront(_ target: WebPageTarget, timeout: TimeInterval) -> [UInt8]? {
        let deadline = Date().addingTimeInterval(timeout)
        let ipv6 = target.host.contains(":")
        #if canImport(Darwin)
        let fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(ipv6 ? AF_INET6 : AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return nil }
        #if canImport(Darwin)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif

        let connected: Int32
        if ipv6 {
            var address = sockaddr_in6()
            #if canImport(Darwin)
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            #endif
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = in_port_t(UInt16(target.port).bigEndian)
            guard inet_pton(AF_INET6, target.host, &address.sin6_addr) == 1 else { return nil }
            connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        } else {
            var address = sockaddr_in()
            #if canImport(Darwin)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(UInt16(target.port).bigEndian)
            guard inet_pton(AF_INET, target.host, &address.sin_addr) == 1 else { return nil }
            connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        if connected != 0 {
            guard errno == EINPROGRESS, wait(fd, for: Int16(POLLOUT), until: deadline) else { return nil }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else { return nil }
        }

        let hostHeader = ipv6 ? "[\(target.host)]:\(target.port)" : "\(target.host):\(target.port)"
        let request = Array("GET / HTTP/1.0\r\nHost: \(hostHeader)\r\nUser-Agent: services-hub\r\nAccept: text/html, */*;q=0.1\r\nConnection: close\r\n\r\n".utf8)
        var sent = 0
        while sent < request.count {
            #if canImport(Darwin)
            let count = request[sent...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            #else
            let count = request[sent...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
            #endif
            if count > 0 { sent += count; continue }
            guard count < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR,
                  wait(fd, for: Int16(POLLOUT), until: deadline) else { return nil }
        }

        var reply: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 2_048)
        while reply.count < maximumReplyBytes {
            let count = recv(fd, &buffer, min(buffer.count, maximumReplyBytes - reply.count), 0)
            if count > 0 {
                reply.append(contentsOf: buffer.prefix(count))
                if decided(reply) { break }
                continue
            }
            if count == 0 { break }
            guard errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR,
                  wait(fd, for: Int16(POLLIN), until: deadline) else { break }
        }
        return reply.isEmpty ? nil : reply
    }

    /// Enough has arrived to judge: the head is complete and either typed
    /// or followed by the first body bytes.
    private static func decided(_ reply: [UInt8]) -> Bool {
        guard let split = headSplit(reply) else { return false }
        let names = headLines(Array(reply[..<split.headEnd])).dropFirst().map { $0.lowercased() }
        return names.contains { $0.hasPrefix("content-type:") || $0.hasPrefix("location:") } || reply.count - split.bodyStart >= 64
    }

    private static func wait(_ fd: Int32, for events: Int16, until deadline: Date) -> Bool {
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
}
