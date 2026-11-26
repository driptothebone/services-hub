// Linux only (#40): on macOS this file compiles to nothing, so plain
// `swift build` / `swift test` there build just the shared core.
#if os(Linux)
import Foundation
import Dispatch
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Who may be answered, and with what (#28 phase 3). Pure: the server below
/// is only sockets around it.
///
/// 1. The caller's address must be in the same network as the address it
///    reached (loopback↔loopback, LAN↔LAN, Tailscale↔Tailscale); anything
///    else is 403. A public address is never served.
/// 2. Exactly one `Authorization: Bearer <token>` naming a live paired
///    client, on every listener including the loopback; else 401.
/// 3. `GET /v1/scan` only: another method is 405, another path 404.
enum PeerServePolicy {
    enum Decision: Equatable {
        case scan(clientID: String)
        case forbidden
        case unauthorized
        case methodNotAllowed
        case notFound
        case badRequest
    }

    static func decide(_ request: PeerHTTP.Request?, remoteHost: String, listenerHost: String,
                       client: (String) -> PeerClientStore.Client?) -> Decision {
        guard let remote = PeerNetworkScope.classify(PeerNetworkScope.normalized(remoteHost)),
              let listener = PeerNetworkScope.classify(PeerNetworkScope.normalized(listenerHost)),
              remote == listener else { return .forbidden }
        guard let request else { return .badRequest }
        let credentials = request.values("authorization")
        guard credentials.count == 1 else { return .unauthorized }
        let parts = credentials[0].split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer", let known = client(String(parts[1])) else { return .unauthorized }
        guard request.method == "GET" else { return .methodNotAllowed }
        guard request.path == PeerScan.route else { return .notFound }
        return .scan(clientID: known.id)
    }
}

/// Which local addresses `serve` listens on. Never a wildcard: the loopback
/// always, LAN and Tailscale addresses only when their own switch is on (both
/// off by default), and with `--bind` only the addresses named.
enum PeerServeAddresses {
    struct Interface: Equatable {
        let address: String
        let name: String
    }

    enum Failure: Error, Equatable {
        /// `--bind` named an address this machine does not have, or whose
        /// network's switch is off.
        case notAllowed(String)
        /// A switch is on but this machine has no address in that network.
        case noAddress(PeerNetworkScope)
    }

    /// Container and VM bridges carry private addresses but are not the local network.
    static let virtualPrefixes = ["docker", "br-", "veth", "virbr", "lxc", "lxd", "cni", "flannel", "podman", "vmnet", "zt"]

    /// The scope an interface address may be served in; nil when never.
    static func scope(_ interface: Interface) -> PeerNetworkScope? {
        guard let scope = PeerNetworkScope.classify(interface.address) else { return nil }
        let tunnel = interface.name.hasPrefix("tailscale") || interface.name.hasPrefix("utun")
        switch scope {
        case .loopback: return nil
        case .tailscale: return tunnel ? .tailscale : nil
        case .lan: return tunnel || virtualPrefixes.contains(where: interface.name.hasPrefix) ? nil : .lan
        }
    }

    static func select(interfaces: [Interface], lan: Bool, tailscale: Bool, bind: [String]) -> Result<[String], Failure> {
        var allowed: [String: PeerNetworkScope] = [:]
        for interface in interfaces {
            guard let scope = scope(interface), (scope == .lan && lan) || (scope == .tailscale && tailscale) else { continue }
            allowed[PeerNetworkScope.normalized(interface.address)] = scope
        }
        var chosen = ["127.0.0.1"]
        if bind.isEmpty {
            if lan && !allowed.values.contains(.lan) { return .failure(.noAddress(.lan)) }
            if tailscale && !allowed.values.contains(.tailscale) { return .failure(.noAddress(.tailscale)) }
            chosen += allowed.keys.sorted()
        } else {
            for raw in bind {
                let address = PeerNetworkScope.normalized(raw)
                if PeerNetworkScope.classify(address) == .loopback {
                    if !chosen.contains(address) { chosen.append(address) }
                    continue
                }
                guard allowed[address] != nil else { return .failure(.notAllowed(raw)) }
                if !chosen.contains(address) { chosen.append(address) }
            }
        }
        return .success(chosen)
    }

    /// This machine's up, non-loopback IPv4/IPv6 addresses and their interfaces.
    static func active() -> [Interface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var found: [Interface] = []
        var item = list
        while let entry = item?.pointee {
            defer { item = entry.ifa_next }
            let flags = UInt32(entry.ifa_flags)
            let up = UInt32(truncatingIfNeeded: IFF_UP) | UInt32(truncatingIfNeeded: IFF_RUNNING)
            guard flags & up == up, flags & UInt32(truncatingIfNeeded: IFF_LOOPBACK) == 0, let address = entry.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            var buffer = [CChar](repeating: 0, count: 64)
            let ok: Bool
            if Int32(address.pointee.sa_family) == AF_INET {
                var ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                ok = inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count)) != nil
            } else {
                var ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
                ok = inet_ntop(AF_INET6, &ip, &buffer, socklen_t(buffer.count)) != nil
            }
            if ok { found.append(Interface(address: String(cString: buffer), name: String(cString: entry.ifa_name))) }
        }
        return found
    }
}

/// `services-hub serve`: answers `GET /v1/scan` from paired clients. It scans
/// only when asked (one scan at a time); there is no timer and no background
/// work between requests. Plain BSD sockets, one literal address each.
final class PeerScanServer {
    static let maximumHeadBytes = 8 * 1024
    static let maximumConnections = 4
    static let ioTimeoutSeconds = 2

    let addresses: [String]
    let requestedPort: UInt16
    private let clients: PeerClientStore
    private let platform: String
    private let scanner: () -> [DiscoveredService]
    private let log: (String) -> Void

    private var sources: [DispatchSourceRead] = []
    private let acceptQueue = DispatchQueue(label: "services-hub.serve.accept")
    private let connectionQueue = DispatchQueue(label: "services-hub.serve.connections", attributes: .concurrent)
    private let scanLock = NSLock()
    private let stateLock = NSLock()
    private var active = 0
    private var scans = 0
    private(set) var boundPort: UInt16 = 0

    /// How many scans ran (tests: none without a request).
    var scanCount: Int { stateLock.lock(); defer { stateLock.unlock() }; return scans }

    init(addresses: [String], port: UInt16, clients: PeerClientStore, platform: String = "linux",
         scanner: @escaping () -> [DiscoveredService], log: @escaping (String) -> Void = { _ in }) {
        self.addresses = addresses
        self.requestedPort = port
        self.clients = clients
        self.platform = platform
        self.scanner = scanner
        self.log = log
    }

    enum StartError: Error, Equatable {
        case bind(address: String, port: UInt16, code: Int32)
    }

    /// Binds every address (port 0: the kernel picks one for the first, the
    /// rest use it). All or nothing.
    func start() throws {
        var port = requestedPort
        var opened: [(Int32, String)] = []
        for address in addresses {
            guard let (fd, chosen) = Self.listen(address, port: port) else {
                let code = errno
                for (fd, _) in opened { close(fd) }
                throw StartError.bind(address: address, port: port, code: code)
            }
            port = chosen
            opened.append((fd, address))
        }
        boundPort = port
        for (fd, address) in opened {
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
            source.setEventHandler { [weak self] in self?.acceptPending(fd, listener: address) }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
    }

    func stop() {
        for source in sources { source.cancel() }
        sources.removeAll()
        acceptQueue.sync {}
    }

    deinit { stop() }

    // MARK: - Requests

    /// The whole response to one request head (also the unit-test seam).
    func respond(head: [UInt8]?, remoteHost: String, listenerHost: String) -> (bytes: [UInt8], status: Int, client: String?) {
        let request = head.flatMap(PeerHTTP.parseRequest)
        let decision = PeerServePolicy.decide(request, remoteHost: remoteHost, listenerHost: listenerHost) { [clients] in
            clients.client(presenting: $0)
        }
        func plain(_ status: Int, _ reason: String, _ code: String, extra: [String] = []) -> ([UInt8], Int, String?) {
            (PeerHTTP.response(status: status, reason: reason, body: Array("{\"error\":\"\(code)\"}\n".utf8), extraHeaders: extra), status, nil)
        }
        switch decision {
        case .forbidden: return plain(403, "Forbidden", "forbidden")
        case .badRequest: return plain(400, "Bad Request", "bad_request")
        case .unauthorized: return plain(401, "Unauthorized", "unauthorized", extra: ["WWW-Authenticate: Bearer"])
        case .methodNotAllowed: return plain(405, "Method Not Allowed", "method_not_allowed", extra: ["Allow: GET"])
        case .notFound: return plain(404, "Not Found", "not_found")
        case .scan(let clientID):
            scanLock.lock()
            stateLock.lock(); scans += 1; stateLock.unlock()
            let results = scanner()
            let now = Date()
            scanLock.unlock()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let response = PeerScanResponse.fitted(platform: platform, scannedAt: now, results: results)
            guard let body = try? encoder.encode(response) else { return plain(500, "Internal Server Error", "encoding_failed") }
            return (PeerHTTP.response(status: 200, reason: "OK", body: Array(body)), 200, clientID)
        }
    }

    private func acceptPending(_ fd: Int32, listener: String) {
        while true {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &length) }
            }
            guard client >= 0 else { return }
            stateLock.lock()
            let full = active >= Self.maximumConnections
            if !full { active += 1 }
            stateLock.unlock()
            if full { close(client); continue }
            let remote = Self.literal(storage)
            connectionQueue.async { [weak self] in
                defer { close(client) }
                guard let self else { return }
                self.serve(client, remote: remote, listener: listener)
                self.stateLock.lock(); self.active -= 1; self.stateLock.unlock()
            }
        }
    }

    private func serve(_ fd: Int32, remote: String?, listener: String) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var timeout = timeval(tv_sec: Self.ioTimeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        let head = Self.readHead(fd)
        let answer = respond(head: head, remoteHost: remote ?? "", listenerHost: listener)
        _ = PeerHTTP.send(fd, answer.bytes, deadline: Date().addingTimeInterval(Double(Self.ioTimeoutSeconds)))
        log("\(answer.status) \(remote ?? "?") via \(listener)\(answer.client.map { " client \($0)" } ?? "")")
    }

    /// Everything up to the blank line, at most `maximumHeadBytes`, within
    /// the connection's deadline; nil otherwise. A body is never read.
    static func readHead(_ fd: Int32) -> [UInt8]? {
        let deadline = Date().addingTimeInterval(Double(ioTimeoutSeconds))
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 2_048)
        while Date() < deadline {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return nil }
            bytes.append(contentsOf: buffer.prefix(count))
            if let split = WebPageProbe.headSplit(bytes) {
                return split.headEnd <= maximumHeadBytes ? Array(bytes[..<split.headEnd]) : nil
            }
            if bytes.count > maximumHeadBytes { return nil }
        }
        return nil
    }

    // MARK: - Sockets

    /// One listening socket on one literal address. `SO_REUSEADDR` only lets
    /// a restart reuse a port held by closed connections (Linux never lets it
    /// take a port another socket listens on); IPv6 sockets are v6-only.
    static func listen(_ address: String, port: UInt16) -> (Int32, UInt16)? {
        guard var target = PeerHTTP.socketAddress(address, port: Int(port)) else { errno = EINVAL; return nil }
        let fd = socket(target.family, PeerHTTP.socketStream, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        #if canImport(Glibc)
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        if target.family == AF_INET6 {
            _ = setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        let bound = withUnsafePointer(to: &target.address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, target.length) }
        }
        guard bound == 0, Glibcish.listen(fd, 16) == 0 else { let code = errno; close(fd); errno = code; return nil }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var actual = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        let chosen: UInt16 = withUnsafePointer(to: &actual) { pointer in
            target.family == AF_INET
                ? pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
                : pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) }
        }
        return (fd, chosen)
    }

    static func literal(_ storage: sockaddr_storage) -> String? {
        var copy = storage
        var buffer = [CChar](repeating: 0, count: 64)
        let ok: Bool = withUnsafePointer(to: &copy) { pointer in
            switch Int32(storage.ss_family) {
            case AF_INET:
                return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    var ip = $0.pointee.sin_addr
                    return inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count)) != nil
                }
            case AF_INET6:
                return pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    var ip = $0.pointee.sin6_addr
                    return inet_ntop(AF_INET6, &ip, &buffer, socklen_t(buffer.count)) != nil
                }
            default:
                return false
            }
        }
        return ok ? String(cString: buffer) : nil
    }

    private enum Glibcish {
        #if canImport(Glibc)
        static let listen: @convention(c) (Int32, Int32) -> Int32 = Glibc.listen
        #else
        static let listen: @convention(c) (Int32, Int32) -> Int32 = Darwin.listen
        #endif
    }
}
#endif
