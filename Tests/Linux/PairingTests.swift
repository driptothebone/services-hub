// Linux only (#40): on macOS this file compiles to nothing, so plain
// `swift build` / `swift test` there build just the shared core.
#if os(Linux)
import XCTest
#if canImport(Glibc)
import Glibc
#endif
@testable import ServicesHubLinuxKit

/// A private scratch folder per test (`/tmp/shp3.*` style names under the
/// test's temporary directory); never the live configuration.
func scratchDirectory() throws -> String {
    let path = NSTemporaryDirectory() + "shp3.test." + UUID().uuidString
    XCTAssertEqual(mkdir(path, 0o700), 0)
    return path
}

func mode(_ path: String) -> mode_t {
    var info = stat()
    _ = lstat(path, &info)
    return info.st_mode & 0o777
}

final class PeerTokenTests: XCTestCase {
    func testSHA256KnownVectors() {
        XCTAssertEqual(PeerToken.hex(SHA256Digest.hash([])), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(PeerToken.hex(SHA256Digest.hash(Array("abc".utf8))), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(PeerToken.hex(SHA256Digest.hash(Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        XCTAssertEqual(PeerToken.hex(SHA256Digest.hash([UInt8](repeating: 0x61, count: 1_000))),
                       "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    func testTokensAreRandomAndWellFormed() {
        let a = PeerToken.generate(), b = PeerToken.generate()
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(PeerToken.isWellFormed(a))
        XCTAssertEqual(a.count, 68)
        XCTAssertFalse(PeerToken.isWellFormed("shp_" + String(repeating: "A", count: 64)))
        XCTAssertFalse(PeerToken.isWellFormed("shp_" + String(repeating: "a", count: 63)))
        XCTAssertFalse(PeerToken.isWellFormed(String(repeating: "a", count: 68)))
        XCTAssertEqual(PeerToken.parse("  \(a)\n"), a)
        XCTAssertNil(PeerToken.parse("\(a) \(b)"))
    }

    func testConstantTimeEqualComparesEveryPosition() {
        XCTAssertTrue(PeerToken.constantTimeEqual("abc", "abc"))
        XCTAssertFalse(PeerToken.constantTimeEqual("abc", "abd"))
        XCTAssertFalse(PeerToken.constantTimeEqual("abc", "abcd"))
        XCTAssertFalse(PeerToken.constantTimeEqual("", "a"))
        XCTAssertTrue(PeerToken.constantTimeEqual("", ""))
        // A NUL tail must not make a shorter value equal.
        XCTAssertFalse(PeerToken.constantTimeEqual("ab", "ab\0"))
    }

    func testScopes() {
        XCTAssertEqual(PeerNetworkScope.classify("127.0.0.1"), .loopback)
        XCTAssertEqual(PeerNetworkScope.classify("::1"), .loopback)
        XCTAssertEqual(PeerNetworkScope.classify("192.168.1.4"), .lan)
        XCTAssertEqual(PeerNetworkScope.classify("10.2.3.4"), .lan)
        XCTAssertEqual(PeerNetworkScope.classify("172.20.0.1"), .lan)
        XCTAssertEqual(PeerNetworkScope.classify("100.100.1.2"), .tailscale)
        XCTAssertEqual(PeerNetworkScope.classify("fd7a:115c:a1e0::2"), .tailscale)
        XCTAssertNil(PeerNetworkScope.classify("8.8.8.8"))
        XCTAssertNil(PeerNetworkScope.classify("example.com"))
        XCTAssertNil(PeerNetworkScope.classify("fe80::1%eth0"))
        XCTAssertEqual(PeerNetworkScope.normalized("::FFFF:192.168.1.4"), "192.168.1.4")
        XCTAssertEqual(PeerNetworkScope.normalized("[::1]"), "::1")
    }
}

final class PeerClientStoreTests: XCTestCase {
    func testPairStoresOnlyTheDigestAndRevokeWorks() throws {
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = PeerClientStore(directory: dir + "/config")
        let (client, token) = try store.pair(name: "Desk Mac")
        XCTAssertTrue(PeerToken.isWellFormed(token))
        let file = try String(contentsOfFile: store.path, encoding: .utf8)
        XCTAssertFalse(file.contains(token))
        XCTAssertTrue(file.contains(PeerToken.digest(token)))
        XCTAssertEqual(mode(store.path), 0o600)
        XCTAssertEqual(mode(dir + "/config"), 0o700)
        XCTAssertEqual(store.client(presenting: token)?.id, client.id)
        XCTAssertNil(store.client(presenting: PeerToken.generate()))

        let (other, otherToken) = try store.pair(name: "Laptop")
        try store.revoke(client.id)
        XCTAssertNil(store.client(presenting: token))
        XCTAssertEqual(store.client(presenting: otherToken)?.id, other.id)
        XCTAssertEqual(try store.clients().map(\.revoked), [true, false])
        XCTAssertThrowsError(try store.revoke("c00000000"))
    }

    /// A `pair` (or `revoke`) held between building its snapshot and saving it,
    /// while a second writer starts. `second` runs on its own thread and must
    /// NOT finish while the first still holds the lock; then the first is
    /// released and both finish. Returns whether `second` was blocked.
    private func overlap(first: @escaping (PeerClientStore) throws -> Void, second: @escaping (PeerClientStore) throws -> Void,
                         in dir: String) throws -> Bool {
        var held = PeerClientStore(directory: dir)
        let reached = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hold = NSLock()
        var armed = true
        held.beforeSave = {
            hold.lock(); let first = armed; armed = false; hold.unlock()
            guard first else { return }
            reached.signal()
            _ = release.wait(timeout: .now() + 20)
        }
        let finished = DispatchGroup()
        var errors: [Error] = []
        let errorLock = NSLock()
        func launch(_ work: @escaping () throws -> Void) {
            finished.enter()
            DispatchQueue.global().async {
                do { try work() } catch { errorLock.lock(); errors.append(error); errorLock.unlock() }
                finished.leave()
            }
        }
        launch { try first(held) }
        XCTAssertEqual(reached.wait(timeout: .now() + 10), .success, "the first writer never reached its save")
        let secondDone = DispatchSemaphore(value: 0)
        // The second writer uses its own handle (a separate open lock file, as a
        // separate CLI process has); its beforeSave is the plain store's: none.
        let other = PeerClientStore(directory: dir)
        DispatchQueue.global().async {
            do { try second(other) } catch { errorLock.lock(); errors.append(error); errorLock.unlock() }
            secondDone.signal()
        }
        let blocked = secondDone.wait(timeout: .now() + 0.4) == .timedOut
        release.signal()
        XCTAssertEqual(secondDone.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(finished.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        return blocked
    }

    /// The reviewer's overlap: an older `pair` is held right before its
    /// replace while `revoke` runs. Without a transaction lock the revoke
    /// succeeds at once and the older snapshot then restores the revoked
    /// credential; with it the revoke waits and both changes stay.
    func testRevokeCannotBeUndoneByAnOverlappingPair() throws {
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = PeerClientStore(directory: dir + "/config")
        let (victim, victimToken) = try store.pair(name: "Desk Mac")
        var newToken = ""
        let blocked = try overlap(first: { held in newToken = try held.pair(name: "Laptop").token },
                                  second: { try $0.revoke(victim.id) }, in: dir + "/config")
        XCTAssertTrue(blocked, "revoke must wait for the pair's whole read/modify/write")
        XCTAssertNil(store.client(presenting: victimToken), "the revoked credential stays revoked")
        XCTAssertNotNil(store.client(presenting: newToken), "the pairing is kept too")
        XCTAssertEqual(try store.clients().map(\.revoked), [true, false])
    }

    /// And the other way round: a held `revoke` must not drop a pairing made meanwhile.
    func testPairCannotBeUndoneByAnOverlappingRevoke() throws {
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = PeerClientStore(directory: dir + "/config")
        let (victim, victimToken) = try store.pair(name: "Desk Mac")
        var newToken = ""
        let blocked = try overlap(first: { held in try held.revoke(victim.id) },
                                  second: { newToken = try $0.pair(name: "Laptop").token }, in: dir + "/config")
        XCTAssertTrue(blocked, "pair must wait for the revoke's whole read/modify/write")
        XCTAssertNil(store.client(presenting: victimToken))
        XCTAssertNotNil(store.client(presenting: newToken), "the acknowledged pairing is not lost")
        XCTAssertEqual(try store.clients().count, 2)
    }

    func testOverlappingPairingsKeepBothClients() throws {
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var tokens: [String] = ["", ""]
        let blocked = try overlap(first: { held in tokens[0] = try held.pair(name: "One").token },
                                  second: { tokens[1] = try $0.pair(name: "Two").token }, in: dir + "/config")
        XCTAssertTrue(blocked)
        let store = PeerClientStore(directory: dir + "/config")
        XCTAssertEqual(try store.clients().map(\.name).sorted(), ["One", "Two"])
        for token in tokens { XCTAssertNotNil(store.client(presenting: token)) }
    }

    func testManyConcurrentPairingsAllSurvive() throws {
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = PeerClientStore(directory: dir + "/config")
        let lock = NSLock()
        var tokens: [String] = []
        var failures = 0
        DispatchQueue.concurrentPerform(iterations: 16) { index in
            do {
                let token = try store.pair(name: "Client \(index)").token
                lock.lock(); tokens.append(token); lock.unlock()
            } catch { lock.lock(); failures += 1; lock.unlock() }
        }
        XCTAssertEqual(failures, 0)
        XCTAssertEqual(try store.clients().count, 16)
        for token in tokens { XCTAssertNotNil(store.client(presenting: token)) }
    }

    func testWriterLockIsPrivateBoundedAndNotFollowedThroughSymlinks() throws {
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var store = PeerClientStore(directory: dir + "/config")
        _ = try store.pair(name: "Desk Mac")
        XCTAssertEqual(mode(store.lockPath), 0o600)

        // Another writer holds the lock: a bounded wait, then a clean failure, file untouched.
        let before = try Data(contentsOf: URL(fileURLWithPath: store.path))
        let holder = open(store.lockPath, O_RDWR)
        XCTAssertEqual(flock(holder, LOCK_EX), 0)
        store.lockTimeout = 0.2
        let started = Date()
        XCTAssertThrowsError(try store.pair(name: "Late")) { XCTAssertEqual($0 as? PeerClientStore.Failure, .writeFailed) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertThrowsError(try store.revoke("c00000000"))
        close(holder)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: store.path)), before)
        _ = try store.pair(name: "After release")

        // A symlink in place of the lock file is refused, never followed.
        let target = dir + "/elsewhere"
        FileManager.default.createFile(atPath: target, contents: Data(), attributes: [.posixPermissions: 0o600])
        unlink(store.lockPath)
        XCTAssertEqual(symlink(target, store.lockPath), 0)
        XCTAssertThrowsError(try store.pair(name: "Via link")) { XCTAssertEqual($0 as? PeerClientStore.Failure, .writeFailed) }
    }

    func testLooseOrForeignFilesAreRefused() throws {
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = PeerClientStore(directory: dir)
        let (_, token) = try store.pair(name: "Desk Mac")
        chmod(store.path, 0o644)
        XCTAssertThrowsError(try store.clients())
        XCTAssertNil(store.client(presenting: token))
        chmod(store.path, 0o600)
        XCTAssertNotNil(store.client(presenting: token))
        try "not json".write(toFile: store.path, atomically: false, encoding: .utf8)
        XCTAssertNil(store.client(presenting: token))
        XCTAssertThrowsError(try store.pair(name: "Again"))
        XCTAssertEqual(try String(contentsOfFile: store.path, encoding: .utf8), "not json")
    }
}

final class PeerServePolicyTests: XCTestCase {
    let request = { (headers: [(String, String)]) in
        PeerHTTP.Request(method: "GET", path: "/v1/scan", headers: headers)
    }
    let known = PeerClientStore.Client(id: "c12345678", name: "Mac", createdAt: "x", revokedAt: nil, digest: "d")

    func lookup(_ token: String) -> PeerClientStore.Client? { token == "good" ? known : nil }

    func testScopesMustMatch() {
        let ok = request([("authorization", "Bearer good")])
        XCTAssertEqual(PeerServePolicy.decide(ok, remoteHost: "127.0.0.1", listenerHost: "127.0.0.1", client: lookup), .scan(clientID: "c12345678"))
        XCTAssertEqual(PeerServePolicy.decide(ok, remoteHost: "192.168.1.9", listenerHost: "127.0.0.1", client: lookup), .forbidden)
        XCTAssertEqual(PeerServePolicy.decide(ok, remoteHost: "100.64.0.9", listenerHost: "192.168.1.2", client: lookup), .forbidden)
        XCTAssertEqual(PeerServePolicy.decide(ok, remoteHost: "8.8.8.8", listenerHost: "192.168.1.2", client: lookup), .forbidden)
        XCTAssertEqual(PeerServePolicy.decide(ok, remoteHost: "::ffff:192.168.1.9", listenerHost: "192.168.1.2", client: lookup), .scan(clientID: "c12345678"))
    }

    func testTokenRequiredEvenOnLoopback() {
        func decide(_ headers: [(String, String)], method: String = "GET", path: String = "/v1/scan") -> PeerServePolicy.Decision {
            PeerServePolicy.decide(PeerHTTP.Request(method: method, path: path, headers: headers),
                                   remoteHost: "127.0.0.1", listenerHost: "127.0.0.1", client: lookup)
        }
        XCTAssertEqual(decide([]), .unauthorized)
        XCTAssertEqual(decide([("authorization", "Bearer bad")]), .unauthorized)
        XCTAssertEqual(decide([("authorization", "Basic good")]), .unauthorized)
        XCTAssertEqual(decide([("authorization", "good")]), .unauthorized)
        XCTAssertEqual(decide([("authorization", "Bearer good"), ("authorization", "Bearer good")]), .unauthorized)
        XCTAssertEqual(decide([("x-token", "good")]), .unauthorized)
        // Routes and methods are only revealed to a paired client.
        XCTAssertEqual(decide([], path: "/other"), .unauthorized)
        XCTAssertEqual(decide([("authorization", "Bearer good")], path: "/other"), .notFound)
        XCTAssertEqual(decide([("authorization", "Bearer good")], path: "/v1/scan?x=1"), .notFound)
        XCTAssertEqual(decide([("authorization", "Bearer good")], method: "POST"), .methodNotAllowed)
        XCTAssertEqual(PeerServePolicy.decide(nil, remoteHost: "127.0.0.1", listenerHost: "127.0.0.1", client: lookup), .badRequest)
    }

    func testAddressSelectionNeverWildcardAndSwitchesOffByDefault() {
        let interfaces = [
            PeerServeAddresses.Interface(address: "192.168.1.20", name: "eth0"),
            PeerServeAddresses.Interface(address: "172.17.0.1", name: "docker0"),
            PeerServeAddresses.Interface(address: "100.100.1.2", name: "tailscale0"),
            PeerServeAddresses.Interface(address: "fd7a:115c:a1e0::1", name: "tailscale0"),
            PeerServeAddresses.Interface(address: "100.64.0.3", name: "eth0"),
            PeerServeAddresses.Interface(address: "203.0.113.5", name: "eth1"),
            PeerServeAddresses.Interface(address: "fe80::1", name: "eth0"),
        ]
        XCTAssertEqual(PeerServeAddresses.select(interfaces: interfaces, lan: false, tailscale: false, bind: []), .success(["127.0.0.1"]))
        XCTAssertEqual(PeerServeAddresses.select(interfaces: interfaces, lan: true, tailscale: false, bind: []), .success(["127.0.0.1", "192.168.1.20"]))
        XCTAssertEqual(PeerServeAddresses.select(interfaces: interfaces, lan: false, tailscale: true, bind: []),
                       .success(["127.0.0.1", "100.100.1.2", "fd7a:115c:a1e0::1"]))
        XCTAssertEqual(PeerServeAddresses.select(interfaces: interfaces, lan: false, tailscale: true, bind: ["100.100.1.2"]),
                       .success(["127.0.0.1", "100.100.1.2"]))
        XCTAssertEqual(PeerServeAddresses.select(interfaces: interfaces, lan: false, tailscale: false, bind: ["100.100.1.2"]),
                       .failure(.notAllowed("100.100.1.2")))
        XCTAssertEqual(PeerServeAddresses.select(interfaces: interfaces, lan: true, tailscale: true, bind: ["0.0.0.0"]),
                       .failure(.notAllowed("0.0.0.0")))
        XCTAssertEqual(PeerServeAddresses.select(interfaces: interfaces, lan: true, tailscale: false, bind: ["172.17.0.1"]),
                       .failure(.notAllowed("172.17.0.1")))
        XCTAssertEqual(PeerServeAddresses.select(interfaces: interfaces, lan: false, tailscale: false, bind: ["::1"]),
                       .success(["127.0.0.1", "::1"]))
        XCTAssertEqual(PeerServeAddresses.select(interfaces: [], lan: false, tailscale: true, bind: []), .failure(.noAddress(.tailscale)))
    }
}

/// Real sockets on 127.0.0.1 with a kernel-chosen port; the server is
/// stopped at the end of each test.
final class PeerScanServerTests: XCTestCase {
    var dir = ""
    var store: PeerClientStore!
    var server: PeerScanServer!
    let row = DiscoveredService(id: "port-8080-python3", name: "python3", source: "Listening port",
                                classification: .observationOnly, reason: "r", group: .web,
                                endpoints: [DiscoveredEndpoint(proto: "tcp", address: "*", port: 8080)],
                                pid: 101, process: "python3", pageURL: "http://127.0.0.1:8080/")

    override func setUpWithError() throws {
        dir = try scratchDirectory()
        store = PeerClientStore(directory: dir)
        let row = self.row
        server = PeerScanServer(addresses: ["127.0.0.1"], port: 0, clients: store, scanner: { [row] })
        try server.start()
    }

    override func tearDown() {
        server.stop()
        try? FileManager.default.removeItem(atPath: dir)
    }

    func get(_ headers: [String], path: String = PeerScan.route) -> PeerHTTP.Reply? {
        try? PeerHTTP.get(host: "127.0.0.1", port: Int(server.boundPort), path: path, headers: headers, timeout: 3).get()
    }

    func raw(_ text: String) -> Int? {
        guard let fd = PeerHTTP.connect(host: "127.0.0.1", port: Int(server.boundPort), deadline: Date().addingTimeInterval(2)) else { return nil }
        defer { close(fd) }
        _ = PeerHTTP.send(fd, Array(text.utf8), deadline: Date().addingTimeInterval(2))
        var reply: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while PeerHTTP.wait(fd, for: Int16(POLLIN), until: Date().addingTimeInterval(3)) {
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else { break }
            reply.append(contentsOf: buffer.prefix(count))
        }
        return PeerHTTP.parseReply(reply)?.status
    }

    func testTokenIsRequiredAndScansOnlyOnRequest() throws {
        XCTAssertNotEqual(server.boundPort, 0)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(server.scanCount, 0, "no scan without a request")

        XCTAssertEqual(get([])?.status, 401)
        XCTAssertEqual(get(["Authorization: Bearer \(PeerToken.generate())"])?.status, 401)
        XCTAssertEqual(get(["Authorization: Bearer not-a-token"])?.status, 401)
        XCTAssertEqual(server.scanCount, 0, "refused requests never scan")

        let (client, token) = try store.pair(name: "Desk Mac")
        let reply = try XCTUnwrap(get(["Authorization: Bearer \(token)"]))
        XCTAssertEqual(reply.status, 200)
        let response = try JSONDecoder().decode(PeerScanResponse.self, from: Data(reply.body))
        XCTAssertEqual(response.schema, PeerScan.schema)
        XCTAssertEqual(response.platform, "linux")
        XCTAssertEqual(response.results, [row])
        XCTAssertEqual(server.scanCount, 1)

        XCTAssertEqual(get(["Authorization: Bearer \(token)"], path: "/").map(\.status), 404)
        XCTAssertEqual(raw("POST /v1/scan HTTP/1.0\r\nAuthorization: Bearer \(token)\r\n\r\n"), 405)
        XCTAssertEqual(raw("garbage\r\n\r\n"), 400)
        XCTAssertEqual(raw("GET /v1/scan HTTP/1.0\r\nAuthorization: Bearer \(token)\r\nAuthorization: Bearer \(token)\r\n\r\n"), 401)
        XCTAssertEqual(server.scanCount, 1)

        // Revoke: the next request is refused, without restarting serve.
        try store.revoke(client.id)
        XCTAssertEqual(get(["Authorization: Bearer \(token)"])?.status, 401)
        XCTAssertEqual(server.scanCount, 1)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(server.scanCount, 1, "still nothing in the background")
    }

    func testOversizedHeadIsRefusedUnread() throws {
        let (_, token) = try store.pair(name: "Desk Mac")
        XCTAssertEqual(raw("GET /v1/scan HTTP/1.0\r\nAuthorization: Bearer \(token)\r\nX: " + String(repeating: "a", count: 9_000) + "\r\n\r\n"), 400)
        XCTAssertEqual(server.scanCount, 0)
    }

    func testRemoteClientEndToEnd() throws {
        let (_, token) = try store.pair(name: "Desk Mac")
        let machine = PairedMachine(id: "box", name: "Box", address: "127.0.0.1", port: Int(server.boundPort), addedAt: "x")
        guard case .scanned(let response) = RemoteMachines.fetch(machine, token: token) else { return XCTFail("not scanned") }
        XCTAssertEqual(response.results.map(\.id), ["port-8080-python3"])
        XCTAssertEqual(RemoteMachines.fetch(machine, token: PeerToken.generate()), .unauthorized)
        server.stop()
        XCTAssertEqual(RemoteMachines.fetch(machine, token: token, timeout: 1), .unreachable)
    }
}

final class RemoteMachineTests: XCTestCase {
    let machine = PairedMachine(id: "build-box", name: "Build box", address: "100.100.1.2", port: 7788, addedAt: "2026-11-16T00:00:00Z")

    func service(_ id: String, _ endpoints: [DiscoveredEndpoint], page: String? = nil, name: String = "x", system: Bool = false) -> DiscoveredService {
        DiscoveredService(id: id, name: name, source: "Listening port", classification: .observationOnly, reason: "r",
                          system: system, endpoints: endpoints, pageURL: page)
    }

    func testReplyParsing() throws {
        let response = PeerScanResponse(schema: PeerScan.schema, platform: "linux", scannedAt: "2026-11-16T10:00:00Z",
                                        results: [service("port-8080-python3", [.init(proto: "tcp", address: "*", port: 8080)])])
        let body = Array(try JSONEncoder().encode(response))
        XCTAssertEqual(RemoteMachines.outcome(.init(status: 200, body: body)), .scanned(response))
        XCTAssertEqual(RemoteMachines.outcome(.init(status: 200, body: Array("{}".utf8))), .invalidReply)
        XCTAssertEqual(RemoteMachines.outcome(.init(status: 200, body: Array("{\"schema\":\"other/9\",\"platform\":\"x\",\"scannedAt\":\"x\",\"results\":[]}".utf8))), .invalidReply)
        XCTAssertEqual(RemoteMachines.outcome(.init(status: 401, body: [])), .unauthorized)
        XCTAssertEqual(RemoteMachines.outcome(.init(status: 403, body: [])), .invalidReply)
        XCTAssertEqual(RemoteMachines.outcome(.init(status: 500, body: [])), .invalidReply)
        // An older/newer server's row with only the v1 fields still decodes, section from the rules.
        let old = Array("{\"schema\":\"services-hub-peer/1\",\"platform\":\"linux\",\"scannedAt\":\"x\",\"results\":[{\"id\":\"job-a\",\"name\":\"a-gateway\",\"source\":\"s\",\"classification\":\"observation_only\",\"reason\":\"r\"}]}".utf8)
        guard case .scanned(let decoded) = RemoteMachines.outcome(.init(status: 200, body: old)) else { return XCTFail() }
        XCTAssertEqual(decoded.results.first?.section, .gateways)
    }

    func testHTTPReplyFraming() {
        XCTAssertEqual(PeerHTTP.parseReply(Array("HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nhi".utf8)), .init(status: 200, body: Array("hi".utf8)))
        XCTAssertNil(PeerHTTP.parseReply(Array("HTTP/1.0 200 OK\r\nContent-Length: 5\r\n\r\nhi".utf8)), "cut short")
        XCTAssertNil(PeerHTTP.parseReply(Array("SSH-2.0-OpenSSH\r\n\r\n".utf8)))
        XCTAssertEqual(PeerHTTP.parseRequest(Array("GET /v1/scan HTTP/1.1\r\nAuthorization: Bearer x\r\nHost: a".utf8))?.values("authorization"), ["Bearer x"])
        XCTAssertNil(PeerHTTP.parseRequest(Array("GET /v1/scan\r\n".utf8)))
        XCTAssertNil(PeerHTTP.parseRequest(Array("GET v1 HTTP/1.1\r\n".utf8)))
    }

    func testUnreachableShowsLastSeenNeverAnEmptyList() throws {
        var state = RemoteMachineState(machine: machine)
        XCTAssertEqual(state.status, .notYetReached)
        XCTAssertEqual(state.groups, [])
        let seen = Date(timeIntervalSince1970: 1_000)
        let response = PeerScanResponse(schema: PeerScan.schema, platform: "linux", scannedAt: "2026-11-16T10:00:00Z",
                                        results: [service("port-8080-python3", [.init(proto: "tcp", address: "*", port: 8080)], page: "http://127.0.0.1:8080/", name: "python3"),
                                                  service("job-x-gateway", [], name: "x-gateway")])
        state.apply(.scanned(response), at: seen)
        XCTAssertEqual(state.status, .reachable)
        XCTAssertEqual(state.groups.map(\.section), [.dashboards, .gateways])
        XCTAssertEqual(state.groups.first?.entries.first?.pageURL, "http://100.100.1.2:8080/")

        state.apply(.unreachable, at: Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(state.status, .unreachable)
        XCTAssertEqual(state.lastSeen, seen, "last seen is the last good answer")
        XCTAssertEqual(state.results, [])
        XCTAssertEqual(state.groups, [], "no stale rows: the view shows the unreachable line instead")
        state.apply(.unauthorized, at: Date(timeIntervalSince1970: 3_000))
        XCTAssertEqual(state.status, .unauthorized)
        XCTAssertEqual(state.lastSeen, seen)
    }

    func testOpenLinkOnlyWhereReachableFromHere() {
        let wildcard = service("a", [.init(proto: "tcp", address: "*", port: 8080)], page: "http://127.0.0.1:8080/")
        XCTAssertEqual(RemoteMachines.openURL(wildcard, machine: machine), "http://100.100.1.2:8080/")
        let loopback = service("b", [.init(proto: "tcp", address: "127.0.0.1", port: 8081)], page: "http://127.0.0.1:8081/")
        XCTAssertNil(RemoteMachines.openURL(loopback, machine: machine))
        let own = service("c", [.init(proto: "tcp", address: "100.100.1.2", port: 9000)], page: "http://100.100.1.2:9000/")
        XCTAssertEqual(RemoteMachines.openURL(own, machine: machine), "http://100.100.1.2:9000/")
        let other = service("d", [.init(proto: "tcp", address: "192.168.1.3", port: 9001)], page: "http://192.168.1.3:9001/")
        XCTAssertNil(RemoteMachines.openURL(other, machine: machine))
        // The page's own port, not another port of the same row.
        let mixed = service("e", [.init(proto: "tcp", address: "*", port: 7000), .init(proto: "tcp", address: "127.0.0.1", port: 7001)],
                            page: "http://127.0.0.1:7001/")
        XCTAssertNil(RemoteMachines.openURL(mixed, machine: machine))
        XCTAssertNil(RemoteMachines.openURL(service("f", [.init(proto: "tcp", address: "*", port: 80)]), machine: machine), "not a page")
        let v6 = PairedMachine(id: "v6", name: "v6", address: "fd7a:115c:a1e0::1", port: 7788, addedAt: "x")
        // A wildcard verified over IPv4 (127.0.0.1) says nothing about the IPv6 address.
        XCTAssertNil(RemoteMachines.openURL(wildcard, machine: v6))
        let wildcard6 = service("a6", [.init(proto: "tcp", address: "::", port: 8080)], page: "http://[::1]:8080/")
        XCTAssertEqual(RemoteMachines.openURL(wildcard6, machine: v6), "http://[fd7a:115c:a1e0::1]:8080/")
    }

    private func tcp(_ address: String, _ port: Int = 8080) -> DiscoveredEndpoint { .init(proto: "tcp", address: address, port: port) }

    /// Review pass 1, finding 2: the Open address must come from the endpoint
    /// that supplied `pageURL`, never from another listener on its port.
    func testOpenUsesTheEndpointThatSuppliedThePage() {
        let lan = PairedMachine(id: "lan", name: "lan", address: "10.20.30.40", port: 7788, addedAt: "x")
        // Loopback serves the HTML, the LAN address serves an API on the same port:
        // the LAN endpoint was never asked, so it cannot be opened.
        let mixed = service("mixed", [tcp("127.0.0.1"), tcp("10.20.30.40")], page: "http://127.0.0.1:8080/")
        XCTAssertNil(RemoteMachines.openURL(mixed, machine: lan), "loopback HTML + LAN API must not open the LAN API")
        // Control: the LAN address itself verified as the page opens.
        let own = service("own", [tcp("127.0.0.1"), tcp("10.20.30.40")], page: "http://10.20.30.40:8080/")
        XCTAssertEqual(RemoteMachines.openURL(own, machine: lan), "http://10.20.30.40:8080/")
        XCTAssertNil(RemoteMachines.openURL(own, machine: PairedMachine(id: "o", name: "o", address: "10.20.30.41", port: 7788, addedAt: "x")),
                     "another address of the same port is a different endpoint")
        // Controls: verified wildcards (every spelling of the IPv4 one) open.
        for spelling in ["*", "0.0.0.0"] {
            let wild = service("wild", [tcp(spelling)], page: "http://127.0.0.1:8080/")
            XCTAssertEqual(RemoteMachines.openURL(wild, machine: lan), "http://10.20.30.40:8080/", spelling)
        }
        // A wildcard plus a loopback bind on the page's own address: the more specific bind answered.
        let shadowed = service("shadowed", [tcp("*"), tcp("127.0.0.1")], page: "http://127.0.0.1:8080/")
        XCTAssertNil(RemoteMachines.openURL(shadowed, machine: lan))
        // A page address no endpoint of that port could have supplied is forged or stale.
        XCTAssertNil(RemoteMachines.openURL(service("forged", [tcp("*")], page: "http://10.20.30.40:8080/"), machine: lan))
        XCTAssertNil(RemoteMachines.openURL(service("port", [tcp("10.20.30.40", 9000)], page: "http://10.20.30.40:8080/"), machine: lan))
        XCTAssertNil(RemoteMachines.openURL(service("name", [tcp("*")], page: "http://example.com:8080/"), machine: lan))
    }

    func testOpenComparesNumericAddresses() {
        let v6 = PairedMachine(id: "v6", name: "v6", address: "fd7a:115c:a1e0:0:0:0:0:1", port: 7788, addedAt: "x")
        let spelled = service("a", [tcp("fd7a:115c:a1e0::1")], page: "http://[fd7a:115c:a1e0::1]:8080/")
        XCTAssertEqual(RemoteMachines.openURL(spelled, machine: v6), "http://[fd7a:115c:a1e0:0:0:0:0:1]:8080/",
                       "the same address in two spellings is one endpoint")
        let loop = PairedMachine(id: "l", name: "l", address: "0:0:0:0:0:0:0:1", port: 7788, addedAt: "x")
        XCTAssertEqual(RemoteMachines.openURL(service("b", [tcp("::1")], page: "http://[::1]:8080/"), machine: loop),
                       "http://[0:0:0:0:0:0:0:1]:8080/")
        let lan = PairedMachine(id: "lan", name: "lan", address: "192.168.1.5", port: 7788, addedAt: "x")
        XCTAssertEqual(RemoteMachines.openURL(service("c", [tcp("::ffff:192.168.1.5")], page: "http://192.168.1.5:8080/"), machine: lan),
                       "http://192.168.1.5:8080/", "an IPv4-mapped bind is the IPv4 address")
        let mapped = PairedMachine(id: "m", name: "m", address: "::ffff:192.168.1.5", port: 7788, addedAt: "x")
        XCTAssertEqual(RemoteMachines.openURL(service("d", [tcp("192.168.1.5")], page: "http://192.168.1.5:8080/"), machine: mapped),
                       "http://192.168.1.5:8080/")
        // A scoped literal is not a verified address.
        let scoped = PairedMachine(id: "s", name: "s", address: "fe80::1%eth0", port: 7788, addedAt: "x")
        XCTAssertNil(RemoteMachines.openURL(service("e", [tcp("*")], page: "http://127.0.0.1:8080/"), machine: scoped))
    }

    /// Review pass 1, finding 3: the IPv6 wildcard keeps its family, so an
    /// IPv4 wildcard never opens over an IPv6 address and vice versa.
    func testOpenRespectsAddressFamilyOfWildcards() {
        let v4 = PairedMachine(id: "v4", name: "v4", address: "100.100.1.2", port: 7788, addedAt: "x")
        let v6 = PairedMachine(id: "v6", name: "v6", address: "fd7a:115c:a1e0::1", port: 7788, addedAt: "x")
        let only4 = service("only4", [tcp("*")], page: "http://127.0.0.1:8080/")
        let only6 = service("only6", [tcp("::")], page: "http://[::1]:8080/")
        XCTAssertEqual(RemoteMachines.openURL(only4, machine: v4), "http://100.100.1.2:8080/")
        XCTAssertNil(RemoteMachines.openURL(only4, machine: v6), "an IPv4 wildcard is not an IPv6 listener")
        XCTAssertEqual(RemoteMachines.openURL(only6, machine: v6), "http://[fd7a:115c:a1e0::1]:8080/")
        XCTAssertNil(RemoteMachines.openURL(only6, machine: v4), "an IPv6-only wildcard is not an IPv4 listener")
        // Distinct IPv4 and IPv6 wildcards on one port: the family that served the page decides.
        let page4 = service("both4", [tcp("*"), tcp("::")], page: "http://127.0.0.1:8080/")
        XCTAssertEqual(RemoteMachines.openURL(page4, machine: v4), "http://100.100.1.2:8080/")
        XCTAssertNil(RemoteMachines.openURL(page4, machine: v6))
        let page6 = service("both6", [tcp("*"), tcp("::")], page: "http://[::1]:8080/")
        XCTAssertEqual(RemoteMachines.openURL(page6, machine: v6), "http://[fd7a:115c:a1e0::1]:8080/")
        XCTAssertNil(RemoteMachines.openURL(page6, machine: v4))
    }
}

final class MachineStoreTests: XCTestCase {
    func testAddRemoveAndValidation() throws {
        let dir = try scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = MachineStore(directory: dir + "/config")
        let token = PeerToken.generate()
        let added = try store.add(name: "Build box 2", address: "100.100.1.2", port: 7788, token: token)
        XCTAssertEqual(added.id, "build-box-2")
        XCTAssertEqual(mode(store.path), 0o600)
        XCTAssertEqual(try store.entries().first?.token, token)
        XCTAssertThrowsError(try store.add(name: "Build box 2", address: "10.0.0.2", port: 7788, token: token)) { XCTAssertEqual($0 as? MachineStore.Failure, .duplicate) }
        XCTAssertThrowsError(try store.add(name: "Public", address: "8.8.8.8", port: 7788, token: token)) { XCTAssertEqual($0 as? MachineStore.Failure, .invalidAddress) }
        XCTAssertThrowsError(try store.add(name: "Named", address: "box.example.ts.net", port: 7788, token: token)) { XCTAssertEqual($0 as? MachineStore.Failure, .invalidAddress) }
        XCTAssertThrowsError(try store.add(name: "Bad token", address: "10.0.0.2", port: 7788, token: "secret")) { XCTAssertEqual($0 as? MachineStore.Failure, .invalidToken) }
        XCTAssertThrowsError(try store.add(name: "token=abc", address: "10.0.0.2", port: 7788, token: token)) { XCTAssertEqual($0 as? MachineStore.Failure, .invalidName) }
        XCTAssertThrowsError(try store.add(name: "Port", address: "10.0.0.2", port: 0, token: token)) { XCTAssertEqual($0 as? MachineStore.Failure, .invalidPort) }
        let v6 = try store.add(name: "Six", address: "[::1]", port: 7788, token: token)
        XCTAssertEqual(v6.address, "::1")
        XCTAssertEqual(try store.remove("Build box 2").id, "build-box-2")
        XCTAssertEqual(try store.machines().map(\.id), ["six"])
        XCTAssertThrowsError(try store.remove("nope")) { XCTAssertEqual($0 as? MachineStore.Failure, .notFound) }
        chmod(store.path, 0o640)
        XCTAssertThrowsError(try store.machines()) { XCTAssertEqual($0 as? MachineStore.Failure, .unreadable) }
    }
}

final class LinuxCLITests: XCTestCase {
    var dir = ""
    var cli = LinuxCLI()

    override func setUpWithError() throws {
        dir = try scratchDirectory()
        cli.environment = ["SERVICES_HUB_HOME_DIRECTORY": dir, "XDG_CONFIG_HOME": "/nonexistent/live", "HOME": "/nonexistent/home"]
        cli.scanner = {
            [DiscoveredService(id: "port-8080-python3", name: "python3", source: "Listening port", classification: .observationOnly,
                               reason: "r", endpoints: [.init(proto: "tcp", address: "*", port: 8080)], pageURL: "http://127.0.0.1:8080/"),
             DiscoveredService(id: "job-pipewire", name: "pipewire", source: "systemd user unit", classification: .protectedSystem,
                               reason: "r", system: true, launchdLabel: "pipewire.service")]
        }
        cli.readStdin = { nil }
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    func object(_ output: LinuxCLI.Output) -> [String: ControlValue] {
        if case .object(let fields)? = output.envelope.result { return fields }
        return [:]
    }

    func testConfigFollowsTheScratchHomeNeverXDG() {
        XCTAssertEqual(cli.configDirectory, dir + "/.config/services-hub")
        XCTAssertEqual(LinuxPaths.configDirectory(["XDG_CONFIG_HOME": "/x/cfg", "HOME": "/h"]), "/x/cfg/services-hub")
        XCTAssertEqual(LinuxPaths.configDirectory(["HOME": "/h"]), "/h/.config/services-hub")
    }

    func testPairNeedsYesAndShowsTheTokenOnce() throws {
        let refused = cli.execute(["pair", "--name", "Desk Mac"])
        XCTAssertEqual(refused.exit, 4)
        XCTAssertEqual(refused.envelope.error?.code, "confirmation_required")
        XCTAssertTrue(refused.envelope.error!.message.hasPrefix("This shares a secret: check with the user first"))
        XCTAssertTrue(refused.json, "mutations always emit JSON")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cli.clients.path))

        let paired = cli.execute(["pair", "--name", "Desk Mac", "--yes"])
        XCTAssertEqual(paired.exit, 0)
        guard case .string(let token)? = object(paired)["token"] else { return XCTFail("no token") }
        XCTAssertTrue(PeerToken.isWellFormed(token))
        XCTAssertEqual(paired.human, token, "human mode prints the token alone, for a pipe")
        XCTAssertNotNil(cli.clients.client(presenting: token))

        let listed = cli.execute(["--json", "pair", "list"])
        let text = String(decoding: try JSONEncoder().encode(listed.envelope), as: UTF8.self)
        XCTAssertFalse(text.contains(token))
        XCTAssertFalse(text.contains(PeerToken.digest(token)))

        guard case .object(let client)? = object(paired)["client"], case .string(let id)? = client["id"] else { return XCTFail() }
        XCTAssertEqual(cli.execute(["pair", "revoke", id]).exit, 0)
        XCTAssertNil(cli.clients.client(presenting: token))
        XCTAssertEqual(cli.execute(["pair", "revoke", "c00000000"]).exit, 6)
        XCTAssertEqual(cli.execute(["pair", "--name", "x", "--yes", "--token", token]).exit, 2)
    }

    func testPairTokenFileIsNewAndPrivate() throws {
        let path = dir + "/token.txt"
        let paired = cli.execute(["pair", "--name", "Desk Mac", "--yes", "--token-file", path])
        XCTAssertEqual(paired.exit, 0)
        XCTAssertNil(object(paired)["token"])
        XCTAssertEqual(mode(path), 0o600)
        let token = try XCTUnwrap(PeerToken.parse(try String(contentsOfFile: path, encoding: .utf8)))
        XCTAssertNotNil(cli.clients.client(presenting: token))
        XCTAssertEqual(cli.execute(["pair", "--name", "Other", "--yes", "--token-file", path]).exit, 5, "never overwrites")
    }

    func testMachineAddNeedsYesAndATokenFromStdinOrFile() throws {
        let token = PeerToken.generate()
        XCTAssertEqual(cli.execute(["machine", "add", "Box", "127.0.0.1", "--token-stdin"]).exit, 4)
        XCTAssertEqual(cli.execute(["machine", "add", "Box", "127.0.0.1", "--yes"]).exit, 2, "a token source is required")
        XCTAssertEqual(cli.execute(["machine", "add", "Box", "127.0.0.1", "--yes", "--token", token]).exit, 2, "never on argv")
        XCTAssertEqual(cli.execute(["machine", "add", "Box", "127.0.0.1", "--yes", "--token-stdin"]).envelope.error?.code, "invalid_token")
        var piped = cli
        piped.readStdin = { Data((token + "\n").utf8) }
        let added = piped.execute(["machine", "add", "Box", "127.0.0.1", "--port", "7799", "--yes", "--token-stdin"])
        XCTAssertEqual(added.exit, 0)
        XCTAssertEqual(try cli.machines.entries().first?.token, token)
        let file = dir + "/t"
        try (token + "\n").write(toFile: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(cli.execute(["machine", "add", "Box two", "10.0.0.5", "--yes", "--token-file", file]).exit, 0)
        XCTAssertEqual(cli.execute(["machine", "add", "Pub", "8.8.8.8", "--yes", "--token-file", file]).exit, 2)

        var unreachable = cli
        unreachable.fetch = { machine, _ in machine.id == "box" ? .unreachable : .unauthorized }
        let listed = unreachable.execute(["--json", "machine", "list"])
        let text = String(decoding: try JSONEncoder().encode(listed.envelope), as: UTF8.self)
        XCTAssertFalse(text.contains(token), "machine list never shows a token")
        XCTAssertTrue(text.contains("\"status\":\"unreachable\""))
        XCTAssertTrue(text.contains("\"status\":\"unauthorized\""))
        XCTAssertEqual(cli.execute(["machine", "remove", "box"]).exit, 0)
        XCTAssertEqual(cli.execute(["machine", "remove", "box"]).exit, 6)
    }

    func testScanListAndFavorites() throws {
        let scan = cli.execute(["scan"])
        XCTAssertFalse(scan.json)
        guard case .array(let rows)? = object(scan)["results"] else { return XCTFail() }
        XCTAssertEqual(rows.count, 1, "system rows only with --system")
        guard case .array(let all)? = object(cli.execute(["scan", "--system"]))["results"] else { return XCTFail() }
        XCTAssertEqual(all.count, 2)

        XCTAssertEqual(cli.execute(["favorite", "port-9999-nothing"]).exit, 6)
        XCTAssertEqual(cli.execute(["favorite", "port-8080-python3"]).exit, 0)
        XCTAssertEqual(mode(cli.curation.path), 0o600)
        guard case .array(let sections)? = object(cli.execute(["list"]))["sections"],
              case .object(let first)? = sections.first else { return XCTFail() }
        XCTAssertEqual(first["section"], .string("favorites"))
        guard case .object(let system)? = sections.last else { return XCTFail() }
        XCTAssertEqual(system["section"], ControlValue.string("system"))
        XCTAssertEqual(system["rows"], ControlValue.array([]))
        XCTAssertEqual(cli.execute(["unfavorite", "port-8080-python3"]).exit, 0)
        XCTAssertEqual(try cli.curation.favorites(), [])
    }

    func testUsageAndOffline() {
        XCTAssertEqual(cli.execute(["bogus"]).exit, 2)
        XCTAssertEqual(cli.execute(["scan", "--json", "--json"]).exit, 2)
        XCTAssertEqual(cli.execute(["version"]).exit, 0)
        XCTAssertEqual(cli.execute(["commands", "--json"]).exit, 0)
        XCTAssertEqual(cli.execute(["serve", "--help"]).exit, 0)
        XCTAssertNil(LinuxCLI.parseServe(["--port", "x"]))
        XCTAssertNil(LinuxCLI.parseServe(["--everywhere"]))
        XCTAssertEqual(LinuxCLI.parseServe([]), LinuxCLI.ServeOptions())
        XCTAssertEqual(LinuxCLI.parseServe(["--tailscale", "--bind", "100.100.1.2", "--port", "7799"]),
                       LinuxCLI.ServeOptions(port: 7799, lan: false, tailscale: true, bind: ["100.100.1.2"]))
    }
}
#endif
