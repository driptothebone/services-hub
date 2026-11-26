import Foundation
import Darwin

private final class OneShotHTTPServer {
    enum Behavior { case hang, respondOK, headersThenHang }

    let port: Int
    private let listener: Int32
    private let behavior: Behavior
    private let lock = NSLock()
    private var accepted: Int32 = -1

    init?(behavior: Behavior, requestedPort: UInt16 = 0) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var reuse: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse))) == 0 else {
            close(fd)
            return nil
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = requestedPort.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            close(fd)
            return nil
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            close(fd)
            return nil
        }
        listener = fd
        self.behavior = behavior
        port = Int(UInt16(bigEndian: address.sin_port))
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let client = Darwin.accept(fd, nil, nil)
            lock.lock()
            if client >= 0 { accepted = client }
            lock.unlock()
            if client >= 0, behavior != .hang {
                let bodyLength = behavior == .headersThenHang ? 1_000_000_000 : 0
                // CFNetwork may sniff a small body prefix before delivering headers.
                // Keep the declared remainder open to model an unbounded stream.
                let prefix = behavior == .headersThenHang ? String(repeating: "x", count: 8_192) : ""
                let response = Array("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(bodyLength)\r\nConnection: close\r\n\r\n\(prefix)".utf8)
                response.withUnsafeBytes { bytes in
                    _ = send(client, bytes.baseAddress, bytes.count, 0)
                }
            }
        }
    }

    func stop() {
        lock.lock()
        let client = accepted
        accepted = -1
        lock.unlock()
        if client >= 0 {
            Darwin.shutdown(client, SHUT_RDWR)
            close(client)
        }
        Darwin.shutdown(listener, SHUT_RDWR)
        close(listener)
    }
}

/// Binds an ephemeral loopback port, reads it and closes it: nothing listens there.
private func reserveClosedPort() -> UInt16? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let ok = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 && getsockname(fd, $0, &length) == 0
        }
    }
    return ok ? UInt16(bigEndian: address.sin_port) : nil
}

/// A connect attempt the test controls. macOS loopback completes every connect
/// at once (it never drops SYNs past the backlog), so a connect that stays
/// pending cannot be made with a real socket there; the probe's wait is driven
/// through its `TCPProbeConnection` seam instead. No network is involved.
private final class ScriptedConnection: TCPProbeConnection, @unchecked Sendable {
    enum Script { case pending, readyAfter(TimeInterval) }

    private let script: Script
    private let lock = NSLock()
    private var report: (@Sendable (TCPProbeEvent) -> Void)?
    private var cancels = 0
    private var starts = 0

    init(_ script: Script) { self.script = script }

    var cancelCount: Int { lock.lock(); defer { lock.unlock() }; return cancels }
    var startCount: Int { lock.lock(); defer { lock.unlock() }; return starts }

    func start(report: @escaping @Sendable (TCPProbeEvent) -> Void) {
        lock.lock(); self.report = report; starts += 1; lock.unlock()
        if case .readyAfter(let delay) = script {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { report(.ready) }
        }
    }

    /// Like NWConnection: cancelling reports `.cancelled`.
    func cancel() {
        lock.lock(); cancels += 1; let report = report; lock.unlock()
        report?(.cancelled)
    }
}

@main
struct ManifestCompatibilityTests {
    private static var failures: [String] = []

    static func main() {
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--owned-listener" {
            guard let server = OneShotHTTPServer(behavior: .respondOK, requestedPort: UInt16(CommandLine.arguments[2])!) else { exit(1) }
            try! Data("ready".utf8).write(to: URL(fileURLWithPath: CommandLine.arguments[3]))
            Thread.sleep(forTimeInterval: 30)
            server.stop()
            return
        }
        testOwnedNetworkListener()
        testOwnedLaunchIdentityAndUnrelatedHealth()
        testExternalProcessIsNeverAdoptedForStop()
        testShellCommandDisguisesAreRefused()
        testPIDPersistenceFailureCleansUpChild()
        testLaunchdLabelsAreLiteral()
        testBoundedManifestAndPIDReads()
        testLegacyLifecycleFieldsStillDecode()
        testNewManifestsOmitLegacyLifecycleIntent()
        testHTTPFallbackDerivesURLPort()
        testHTTPProbeTimeoutIsBounded()
        testTCPProbeHonoursConfiguredTimeout()
        testExternalPIDFileIsAStopSource()
        testExternalStopCandidatesRequireManifestExecutable()
        testConditionalDeleteRejectsSameIDSuccessor()
        testStaleEditReplacementPreservesSuccessor()
        testReplacementSourceCollisionPreservesSuccessor()
        testGenerationBoundEditAndRenameSucceed()
        testExternalPIDFileReadIsNonMutating()
        testConditionalDeleteQuarantinesExactEntry()
        testPIDOutputKeepsEveryCandidate()
        testBoundedHelperDeadlineAndOutputCap()
        testHelperWaitIsEventDriven()
        testProbeLaunchesOnlyNeededHelpers()
        testProcessIdentityIncludesStartTime()
        testOwnedSymlinkAndSourceAreQuarantinedTogether()

        if failures.isEmpty {
            print("ManifestCompatibilityTests: PASS")
        } else {
            failures.forEach { fputs("FAIL: \($0)\n", stderr) }
            exit(1)
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { failures.append(message) }
    }

    private static func testOwnedNetworkListener() {
        guard let reservation = OneShotHTTPServer(behavior: .hang) else { failures.append("port fixture failed"); return }
        let port = reservation.port
        reservation.stop()
        let ready = Paths.home + "/owned-listener-ready"
        let manifest = ServiceManifest(id: "org.example.owned-listener", name: "Owned listener",
            command: URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path,
            args: ["--owned-listener", String(port), ready],
            healthcheck: HealthCheck(type: .http, url: "http://127.0.0.1:\(port)/", timeoutSeconds: 1))
        Services.startManifest(manifest)
        defer {
            Services.stopManifest(manifest)
            try? FileManager.default.removeItem(atPath: ready)
        }
        let deadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: ready) && Date() < deadline { usleep(10_000) }
        let observation = Services.observation(manifest)
        expect(observation.running && !observation.portInUseByOther, "verified owned HTTP listener reports running")
    }

    private static func testOwnedLaunchIdentityAndUnrelatedHealth() {
        ManifestStore.ensureScaffold()
        let manifest = ServiceManifest(id: "org.example.owned-sleep", name: "Owned fixture", command: "/bin/sleep", args: ["30"], healthcheck: HealthCheck(type: .pidfile))
        Services.startManifest(manifest)
        guard let identity = Services.ownedIdentity(manifest) else {
            failures.append("launch must persist recoverable kernel identity")
            return
        }
        defer { if Services.isCurrentProcess(identity) { kill(identity.pid, SIGKILL) } }
        let path = Paths.runtimeDirectory + "/serviceshub-" + ManifestStore.fileStem(manifest.id) + ".pid"
        let original = try! Data(contentsOf: URL(fileURLWithPath: path))
        Services.startManifest(manifest)
        expect(Services.ownedIdentity(manifest) == identity, "live owned child suppresses duplicate spawn")
        let reused = Services.ProcessIdentity(pid: identity.pid, executablePath: identity.executablePath,
            startSeconds: identity.startSeconds, startMicroseconds: identity.startMicroseconds + 1)
        let stale = Services.OwnershipRecord(identity: reused, manifestFingerprint: Services.fingerprint(manifest))
        try! PrivateFiles.atomicWrite(try! JSONEncoder().encode(stale), to: path)
        Services.stopManifest(manifest)
        expect(Services.isCurrentProcess(identity), "persisted stale start identity never signals a reused PID")
        try! PrivateFiles.atomicWrite(Data(String(identity.pid).utf8), to: path)
        Services.stopManifest(manifest)
        expect(Services.isCurrentProcess(identity), "legacy numeric PID record does not grant ownership")
        try! PrivateFiles.atomicWrite(original, to: path)
        Services.stopManifest(manifest)
        Thread.sleep(forTimeInterval: 0.1)
        expect(!Services.isCurrentProcess(identity), "owned process can be stopped from its persisted launch record")

        guard let server = OneShotHTTPServer(behavior: .respondOK) else { failures.append("HTTP fixture failed"); return }
        defer { server.stop() }
        let network = ServiceManifest(id: "org.example.unrelated-http", name: "HTTP fixture", command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .http, url: "http://127.0.0.1:\(server.port)/", timeoutSeconds: 0.2))
        let observation = Services.observation(network)
        expect(!observation.running && observation.portInUseByOther, "unrelated HTTP 200 is unknown port occupancy, not running")
        var tcp = network
        tcp.healthcheck = HealthCheck(type: .tcp, host: "127.0.0.1", port: server.port)
        let tcpObservation = Services.observation(tcp)
        expect(!tcpObservation.running && tcpObservation.portInUseByOther, "unrelated TCP listener is never adopted")
        // launchd-owned items: listeners that are the job's pid or its children are reported as the job.
        let printed = "gui/501/ai.example.job = {\n\tactive count = 1\n\tstate = running\n\tpid = 1459\n\tendpoints = {\n\t\tpid = 7\n\t}\n}"
        expect(Services.parseLaunchctlPID(printed) == 1459, "launchctl print: top-level pid line")
        expect(Services.parseLaunchctlPID("\tstate = not running\n") == nil, "no pid when the job is not running")
        let tree: [pid_t: pid_t] = [2000: 1459, 2001: 2000, 3000: 1]
        expect(Services.listenersBelong([1459], toJob: 1459, parent: { tree[$0] }), "the job itself listening")
        expect(Services.listenersBelong([2001], toJob: 1459, parent: { tree[$0] }), "a grandchild of the job listening")
        expect(!Services.listenersBelong([2001, 3000], toJob: 1459, parent: { tree[$0] }), "a foreign co-listener fails closed")
        expect(!Services.listenersBelong([], toJob: 1459, parent: { tree[$0] }), "no listener is not running")
        // A reachable unrelated endpoint must not suppress a requested spawn.
        let spawn = ServiceManifest(id: "org.example.health-not-identity", name: "Spawn", command: "/bin/sleep", args: ["30"], healthcheck: tcp.healthcheck)
        Services.startManifest(spawn)
        let spawned = Services.ownedIdentity(spawn)
        expect(spawned != nil, "unrelated health does not fake successful start")
        if let spawned {
            defer { if Services.isCurrentProcess(spawned) { kill(spawned.pid, SIGKILL) } }
            let stillOther = Services.observation(spawn)
            expect(!stillOther.running && stillOther.portInUseByOther, "owned child plus unrelated listener is still unknown")
            Services.stopManifest(spawn)
        }
    }

    private static func testExternalProcessIsNeverAdoptedForStop() {
        ManifestStore.ensureScaffold()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try! child.run()
        Thread.sleep(forTimeInterval: 0.1) // wait for posix_spawn's exec transition
        expect(Services.processIdentity(for: child.processIdentifier) != nil, "fixture identity must be observable")
        let path = Paths.home + "/external-sleep.pid"
        try! String(child.processIdentifier).write(toFile: path, atomically: true, encoding: .utf8)
        defer {
            if child.isRunning { child.terminate(); child.waitUntilExit() }
            try? FileManager.default.removeItem(atPath: path)
        }
        let manifest = ServiceManifest(id: "org.example.external-sleep", name: "External fixture",
            command: Services.processIdentity(for: child.processIdentifier)!.executablePath, stop: StopSpec(fallback: "pgrep"),
            healthcheck: HealthCheck(type: .pidfile, path: path))
        Services.stopManifest(manifest)
        Thread.sleep(forTimeInterval: 0.1)
        expect(Services.processIdentity(for: child.processIdentifier) != nil && child.isRunning, "an external pidfile with an identical executable is observation, never stop authority")
    }

    private static func testShellCommandDisguisesAreRefused() {
        ManifestStore.ensureScaffold()
        for args in [["-S", "sh -c true"], ["-Ssh -c true"],
                     ["env", "sh", "-c", "true"], ["-P", "/bin", "sh", "-c", "true"]] {
            expect(CommandSafety.isShellCommandString(command: "/usr/bin/env", args: args),
                   "env splitting/nesting/search-path wrappers cannot hide shell command strings")
        }
        expect(!CommandSafety.isShellCommandString(command: "/usr/bin/env", args: ["-u", "EXAMPLE", "sh", "script.sh"]),
               "ordinary env plus a script-file invocation remains allowed")
        let alias = Paths.home + "/shell-alias"
        try! FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: "/bin/sh")
        defer { try? FileManager.default.removeItem(atPath: alias) }
        expect(CommandSafety.isShellCommandString(command: alias, args: ["-c", "true"]),
               "a filesystem alias cannot hide the shell executable")
    }

    private static func testPIDPersistenceFailureCleansUpChild() {
        let root = "\(Paths.home)/pid-persistence-fixture"
        let pidPath = root + "/blocked.pid"
        try! FileManager.default.createDirectory(atPath: pidPath, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        proc.arguments = ["30"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        defer {
            if proc.isRunning { proc.terminate(); proc.waitUntilExit() }
        }
        Services.runAndRecordPid(proc, service: "Fixture", pidPath: pidPath, logPath: root + "/output.log")
        expect(!proc.isRunning, "failed PID persistence must not leave an untracked launched child")
        let fault = try? String(contentsOfFile: pidPath + ".fault", encoding: .utf8)
        expect(fault?.contains("persist") == true, "PID write failure must report persistence, not an invalid positive PID")
    }

    private static func testLaunchdLabelsAreLiteral() {
        let plist = Paths.home + "/label-fixture.plist"
        try! PropertyListSerialization.data(fromPropertyList: ["Label": "org.example.fixture"], format: .xml, options: 0).write(to: URL(fileURLWithPath: plist))
        expect(Services.launchdPlistMatches(plist, label: "org.example.fixture"), "native owner label matches plist")
        expect(!Services.launchdPlistMatches(plist, label: "org.example.other"), "cannot bootstrap a different native owner")
        try? FileManager.default.removeItem(atPath: plist)
        expect(Services.launchdLabelAllowed("com.example.worker-1"), "ordinary launchd labels remain valid")
        for label in ["", "com.apple.worker", "gui/123/worker", "\0worker", "worker\0other", "worker\nother"] {
            expect(!Services.launchdLabelAllowed(label), "launchd control rejects ambiguous/system label \(label.debugDescription)")
        }
    }

    private static func testBoundedManifestAndPIDReads() {
        let fm = FileManager.default
        ManifestStore.ensureScaffold()
        let path = "\(Paths.pluginsEnabled)/oversized.json"
        let manifest = ServiceManifest(id: "com.example.oversized", name: "Oversized",
                                       command: "/usr/bin/true", healthcheck: HealthCheck(type: .pidfile))
        var data = try! JSONEncoder().encode(manifest)
        data.append(Data(repeating: 32, count: 1_024 * 1_024))
        try! data.write(to: URL(fileURLWithPath: path))
        defer { try? fm.removeItem(atPath: path) }
        expect(!ManifestStore.loadEnabled().contains { $0.manifest.id == manifest.id },
               "oversized valid manifests are rejected before decoding")
        do {
            try ManifestStore.enableManifest(at: path)
            expect(false, "import must reject an oversized manifest")
        } catch {}
        let fifo = "\(Paths.pluginsEnabled)/pipe.json"
        expect(mkfifo(fifo, 0o600) == 0, "FIFO manifest fixture created")
        defer { try? fm.removeItem(atPath: fifo) }
        let readStart = ProcessInfo.processInfo.systemUptime
        expect(PrivateFiles.boundedRead(fifo) == nil, "FIFO reads fail closed without waiting for a writer")
        _ = ManifestStore.loadEnabled()
        expect(ProcessInfo.processInfo.systemUptime - readStart < 0.5, "manifest FIFO cannot block the scan")
        let pidPath = "\(Paths.home)/oversized.pid"
        try! ("123" + String(repeating: " ", count: 8_192)).write(toFile: pidPath, atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(atPath: pidPath) }
        expect(Services.pidFromFile(pidPath, removeIfInvalid: false) == nil,
               "PID input has a small hard read bound")
    }

    private static func testLegacyLifecycleFieldsStillDecode() {
        let json = #"""
        {
          "schema_version": 1,
          "id": "com.example.legacy",
          "name": "Legacy Service",
          "command": "/usr/bin/true",
          "autostart": true,
          "restart": "always",
          "healthcheck": { "type": "pidfile", "path": "/tmp/example.pid" }
        }
        """#.data(using: .utf8)!

        do {
            let manifest = try JSONDecoder().decode(ServiceManifest.self, from: json)
            expect(manifest.autostart, "legacy autostart remains decodable")
            expect(manifest.restart == "always", "legacy restart remains decodable")
            expect(manifest.id == "com.example.legacy", "legacy manifest identity is preserved")
        } catch {
            failures.append("legacy lifecycle manifest failed to decode: \(error)")
        }
    }

    private static func testNewManifestsOmitLegacyLifecycleIntent() {
        let manifest = ServiceManifest(
            id: "com.example.cooperative",
            name: "Cooperative Service",
            command: "/usr/bin/true",
            autostart: false,
            restart: nil,
            healthcheck: HealthCheck(type: .pidfile, path: "/tmp/example.pid")
        )
        do {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest)) as? [String: Any]
            expect(object?["autostart"] == nil, "new cooperative manifest omits autostart")
            expect(object?["restart"] == nil, "new cooperative manifest omits restart")
        } catch {
            failures.append("new cooperative manifest failed to encode: \(error)")
        }
    }

    private static func testHTTPFallbackDerivesURLPort() {
        let manifest = ServiceManifest(
            id: "com.example.http",
            name: "HTTP",
            command: "/usr/bin/python3",
            stop: StopSpec(fallback: "port"),
            healthcheck: HealthCheck(type: .http, url: "http://127.0.0.1:8123/health")
        )
        expect(Services.stopFallbackPort(for: manifest) == 8123, "HTTP stop fallback derives the URL port")

        for (url, expected) in [
            ("http://127.0.0.1/health", 80),
            ("https://127.0.0.1/health", 443),
            ("HTTP://127.0.0.1/health", 80),
            ("Https://127.0.0.1/health", 443),
        ] {
            var variant = manifest
            variant.healthcheck.url = url
            expect(
                Services.stopFallbackPort(for: variant) == expected,
                "HTTP stop fallback derives case-insensitive default port for \(url)"
            )
        }
    }

    private static func testHTTPProbeTimeoutIsBounded() {
        expect(Services.normalizedProbeTimeout(nil) == 2, "missing HTTP timeout uses the 2 second default")
        expect(Services.normalizedProbeTimeout(1.5) == 1.5, "ordinary positive HTTP timeout is preserved")
        expect(Services.normalizedProbeTimeout(1e300) == 5, "huge HTTP timeout is capped")
        for invalid in [0.0, -1.0, Double.nan, Double.infinity, -Double.infinity] {
            expect(Services.normalizedProbeTimeout(invalid) == nil, "invalid HTTP timeout \(invalid) fails closed")
        }

        guard let server = OneShotHTTPServer(behavior: .hang) else {
            failures.append("hanging HTTP fixture could not listen")
            return
        }
        defer { server.stop() }
        var manifest = ServiceManifest(
            id: "com.example.http-timeout",
            name: "HTTP timeout",
            command: "/usr/bin/true",
            healthcheck: HealthCheck(
                type: .http,
                url: "http://127.0.0.1:\(server.port)/health",
                timeoutSeconds: 1e300
            )
        )
        let hugeStart = Date()
        expect(!Services.healthResponds(manifest), "huge HTTP timeout fails closed")
        expect(Date().timeIntervalSince(hugeStart) < 6.5, "huge HTTP timeout is capped at the runtime boundary")

        for invalid in [0.0, -1.0, Double.nan, Double.infinity, -Double.infinity] {
            manifest.healthcheck.timeoutSeconds = invalid
            let start = Date()
            expect(!Services.healthResponds(manifest), "invalid HTTP timeout \(invalid) fails closed")
            expect(Date().timeIntervalSince(start) < 0.25, "invalid HTTP timeout \(invalid) returns immediately")
        }

        guard let healthy = OneShotHTTPServer(behavior: .respondOK) else {
            failures.append("healthy HTTP fixture could not listen")
            return
        }
        defer { healthy.stop() }
        manifest.healthcheck.url = "http://127.0.0.1:\(healthy.port)/health"
        manifest.healthcheck.timeoutSeconds = 1
        expect(Services.healthResponds(manifest), "a healthy probe still runs after adversarial timeout values")
        guard let streaming = OneShotHTTPServer(behavior: .headersThenHang) else {
            failures.append("streaming HTTP fixture could not listen")
            return
        }
        defer { streaming.stop() }
        manifest.healthcheck.url = "http://127.0.0.1:\(streaming.port)/health"
        let headersStart = Date()
        expect(Services.healthResponds(manifest), "HTTP probe checks status without consuming a response body")
        expect(Date().timeIntervalSince(headersStart) < 0.5, "headers-only probe cancels an unfinished huge body promptly")
    }

    /// Issue #14: the tcp check waits the manifest's `timeout_seconds` (not a
    /// hard-coded 0.35 s), names why it failed, answers a closed port at once
    /// and connects to a listener that accepts. A connect that stays pending
    /// (a server too busy to accept) cannot be made with a real socket on
    /// macOS, where loopback completes every connect at once; that part runs
    /// through the probe's `connection` seam with a scripted attempt, so it
    /// needs neither the outside network nor timing luck.
    private static func testTCPProbeHonoursConfiguredTimeout() {
        expect(Services.normalizedProbeTimeout(nil) == Services.defaultProbeTimeout
               && Services.defaultProbeTimeout == 2, "missing tcp timeout uses the 2 second default, not 0.35 s")

        // Real Network.framework: nothing listens, so the refusal is the answer.
        guard let closedPort = reserveClosedPort() else {
            failures.append("closed-port fixture could not reserve a port")
            return
        }
        let closedStart = Date()
        let closed = Services.tcpProbe(host: "127.0.0.1", port: closedPort, timeout: 3)
        expect(closed == .refused, "closed port is reported as refused (got \(String(describing: closed)))")
        expect(Date().timeIntervalSince(closedStart) < 1, "closed port answers promptly, not after the 3 s timeout")

        // Real Network.framework: a listener that accepts connects.
        guard let listener = OneShotHTTPServer(behavior: .hang) else {
            failures.append("accepting-listener fixture could not listen")
            return
        }
        defer { listener.stop() }
        var manifest = ServiceManifest(
            id: "com.example.tcp-timeout",
            name: "TCP timeout",
            command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .tcp, host: "127.0.0.1", port: listener.port, timeoutSeconds: 1.5)
        )
        let openStart = Date()
        expect(Services.healthProbe(manifest) == nil, "an accepting listener connects")
        expect(Date().timeIntervalSince(openStart) < 1, "and answers promptly")

        // A connect that stays pending is held for the configured timeout, with the reason.
        let pending = ScriptedConnection(.pending)
        let slowStart = Date()
        let slow = Services.tcpProbe(host: "127.0.0.1", port: 9, timeout: 1.5, connection: pending)
        let waited = Date().timeIntervalSince(slowStart)
        expect(slow == .timedOut(seconds: 1.5), "a pending connect times out with the reason (got \(String(describing: slow)))")
        expect(waited >= 1.49 && waited < 2.5, "tcp probe waits the configured 1.5 s (waited \(waited) s)")
        expect(pending.startCount == 1 && pending.cancelCount == 1, "the abandoned attempt is started and cancelled once")

        // A busy server that accepts again: the pending connect completes inside the timeout.
        let busy = ScriptedConnection(.readyAfter(0.4))
        let busyStart = Date()
        let connected = Services.tcpProbe(host: "127.0.0.1", port: 9, timeout: 2, connection: busy)
        let busyWaited = Date().timeIntervalSince(busyStart)
        expect(connected == nil, "a pending connect that completes within the timeout passes (got \(String(describing: connected)))")
        expect(busyWaited >= 0.39 && busyWaited < 1.5, "it passes when the connect completes, not at the timeout (waited \(busyWaited) s)")

        // The seam never bypasses validation: a bad host or timeout is an invalid check, not a connect.
        let untouched = ScriptedConnection(.pending)
        expect(Services.tcpProbe(host: "  ", port: 9, timeout: 1, connection: untouched) == .invalidCheck
               && Services.tcpProbe(host: "127.0.0.1", port: 9, timeout: .nan, connection: untouched) == .invalidCheck
               && untouched.startCount == 0, "an invalid host or timeout never starts a connect")

        for invalid in [0.0, -1.0, Double.nan] {
            manifest.healthcheck.timeoutSeconds = invalid
            let start = Date()
            expect(Services.healthProbe(manifest) == .invalidCheck, "invalid tcp timeout \(invalid) fails closed")
            expect(Date().timeIntervalSince(start) < 0.25, "invalid tcp timeout \(invalid) returns immediately")
        }
    }

    private static func testExternalPIDFileIsAStopSource() {
        let manifest = ServiceManifest(
            id: "com.example.pidfile",
            name: "PID file",
            command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .pidfile, path: "~/run/service.pid")
        )
        expect(
            Services.externalPIDFilePath(for: manifest) == ("~/run/service.pid" as NSString).expandingTildeInPath,
            "pidfile health source is also available to Stop"
        )
    }

    private static func testExternalStopCandidatesRequireManifestExecutable() {
        let manifest = ServiceManifest(
            id: "com.example.worker",
            name: "Worker",
            command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .pidfile, path: "/tmp/worker.pid")
        )
        expect(
            Services.isManifestExecutable("/usr/bin/true", for: manifest),
            "matching external process executable is eligible for cooperative stop"
        )
        expect(
            !Services.isManifestExecutable("/usr/bin/false", for: manifest),
            "unrelated external process executable is never signaled"
        )
    }

    private static func testConditionalDeleteRejectsSameIDSuccessor() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("services-hub-generation-test-\(UUID().uuidString)", isDirectory: true)
        let path = directory.appendingPathComponent("worker.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let successor = ServiceManifest(
                id: "com.example.worker",
                name: "Successor",
                command: "/usr/bin/true",
                healthcheck: HealthCheck(type: .pidfile, path: "/tmp/successor.pid")
            )
            let data = try JSONEncoder().encode(successor)
            try data.write(to: path)
            let stale = ManifestGeneration(
                id: successor.id,
                sourcePath: path.path,
                contentHash: String(repeating: "0", count: 64),
                filesystemIdentity: ManifestStore.filesystemIdentity(at: path.path) ?? "missing"
            )
            expect(!ManifestStore.deleteManifest(ifMatching: stale), "stale deletion rejects a same-id successor generation")
            expect(FileManager.default.fileExists(atPath: path.path), "stale deletion preserves successor bytes")
        } catch {
            failures.append("conditional deletion fixture failed: \(error)")
        }
    }

    private static func testStaleEditReplacementPreservesSuccessor() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("services-hub-stale-edit-\(UUID().uuidString)", isDirectory: true)
        let path = directory.appendingPathComponent("worker.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let original = ServiceManifest(
                id: "com.example.worker",
                name: "Original",
                command: "/usr/bin/true",
                healthcheck: HealthCheck(type: .pidfile, path: "/tmp/original.pid")
            )
            let successor = ServiceManifest(
                id: original.id,
                name: "External successor",
                command: "/usr/bin/true",
                healthcheck: HealthCheck(type: .pidfile, path: "/tmp/successor.pid")
            )
            let proposed = ServiceManifest(
                id: "com.example.renamed",
                name: "Stale form save",
                command: "/usr/bin/true",
                healthcheck: HealthCheck(type: .pidfile, path: "/tmp/proposed.pid")
            )
            let originalData = try JSONEncoder().encode(original)
            let successorData = try JSONEncoder().encode(successor)
            try originalData.write(to: path)
            let generation = ManifestGeneration(
                id: original.id,
                sourcePath: path.path,
                contentHash: ManifestStore.sha256(originalData),
                filesystemIdentity: ManifestStore.filesystemIdentity(at: path.path)!
            )
            do {
                _ = try ManifestStore.replaceManifest(
                    proposed,
                    ifMatching: generation,
                    phaseHook: { phase in
                        if phase == .predecessorQuarantined {
                            try? successorData.write(to: path)
                        }
                    }
                )
                failures.append("stale edit replacement unexpectedly succeeded")
            } catch ManifestError.staleGeneration {
                // Expected: a successor claimed the public path after quarantine.
            } catch {
                failures.append("stale edit replacement returned wrong error: \(error)")
            }
            expect(FileManager.default.contents(atPath: path.path) == successorData, "stale edit preserves same-id successor bytes")
        } catch {
            failures.append("stale edit fixture failed: \(error)")
        }
    }

    private static func testReplacementSourceCollisionPreservesSuccessor() {
        let fm = FileManager.default
        let original = ServiceManifest(
            id: "com.example.source-race",
            name: "Original",
            command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .pidfile, path: "/tmp/source-race-original.pid")
        )
        let edited = ServiceManifest(
            id: original.id,
            name: "Edited",
            command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .pidfile, path: "/tmp/source-race-edited.pid")
        )
        let successor = ServiceManifest(
            id: original.id,
            name: "External successor",
            command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .pidfile, path: "/tmp/source-race-successor.pid")
        )
        let external = fm.temporaryDirectory
            .appendingPathComponent("services-hub-source-race-successor-\(UUID().uuidString).json")
        let canonicalSource = "\(Paths.pluginsAvailable)/\(ManifestStore.fileStem(original.id)).json"
        let enabled = "\(Paths.pluginsEnabled)/\(ManifestStore.fileStem(original.id)).json"
        defer {
            try? fm.removeItem(at: external)
            try? fm.removeItem(atPath: enabled)
            try? fm.removeItem(atPath: canonicalSource)
            if let entries = try? fm.contentsOfDirectory(atPath: Paths.pluginsAvailable) {
                for entry in entries where entry.hasPrefix("\(ManifestStore.fileStem(original.id)).generation-") {
                    try? fm.removeItem(atPath: "\(Paths.pluginsAvailable)/\(entry)")
                }
            }
        }
        do {
            let successorData = try JSONEncoder().encode(successor)
            try successorData.write(to: external)
            let first = try ManifestStore.writeManifest(original)
            let generation = ManifestGeneration(
                id: original.id,
                sourcePath: first.sourcePath,
                contentHash: first.hash,
                filesystemIdentity: ManifestStore.filesystemIdentity(at: first.sourcePath)!
            )
            do {
                _ = try ManifestStore.replaceManifest(
                    edited,
                    ifMatching: generation,
                    phaseHook: { phase in
                        if phase == .successorSourcePublished {
                            try? fm.createSymbolicLink(atPath: enabled, withDestinationPath: external.path)
                        }
                    }
                )
                failures.append("source-publication collision unexpectedly succeeded")
            } catch {
                // Expected: the external successor won the enabled name.
            }
            expect(fm.contents(atPath: enabled) == successorData, "source collision preserves external successor bytes")
            expect(ManifestStore.filesystemIdentity(at: enabled) != nil, "source collision preserves external successor entry")
        } catch {
            failures.append("source-publication collision fixture failed: \(error)")
        }
    }

    private static func testGenerationBoundEditAndRenameSucceed() {
        let fm = FileManager.default
        let original = ServiceManifest(
            id: "com.example.edit-success",
            name: "Original",
            command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .pidfile, path: "/tmp/original.pid")
        )
        let edited = ServiceManifest(
            id: original.id,
            name: "Edited",
            command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .pidfile, path: "/tmp/edited.pid")
        )
        let renamed = ServiceManifest(
            id: "com.example.edit-renamed",
            name: "Renamed",
            command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .pidfile, path: "/tmp/renamed.pid")
        )
        let originalSource = "\(Paths.pluginsAvailable)/\(ManifestStore.fileStem(original.id)).json"
        let originalEnabled = "\(Paths.pluginsEnabled)/\(ManifestStore.fileStem(original.id)).json"
        let renamedSource = "\(Paths.pluginsAvailable)/\(ManifestStore.fileStem(renamed.id)).json"
        let renamedEnabled = "\(Paths.pluginsEnabled)/\(ManifestStore.fileStem(renamed.id)).json"
        defer {
            for path in [originalEnabled, originalSource, renamedEnabled, renamedSource] {
                try? fm.removeItem(atPath: path)
            }
        }
        do {
            let first = try ManifestStore.writeManifest(original)
            let firstGeneration = ManifestGeneration(
                id: original.id,
                sourcePath: first.sourcePath,
                contentHash: first.hash,
                filesystemIdentity: ManifestStore.filesystemIdentity(at: first.sourcePath)!
            )
            let second = try ManifestStore.replaceManifest(edited, ifMatching: firstGeneration)
            let secondData = fm.contents(atPath: second.sourcePath)!
            expect((try? JSONDecoder().decode(ServiceManifest.self, from: secondData).name) == "Edited", "same-id generation-bound edit publishes edited bytes")
            let secondGeneration = ManifestGeneration(
                id: edited.id,
                sourcePath: second.sourcePath,
                contentHash: second.hash,
                filesystemIdentity: ManifestStore.filesystemIdentity(at: second.sourcePath)!
            )
            let third = try ManifestStore.replaceManifest(renamed, ifMatching: secondGeneration)
            expect(!fm.fileExists(atPath: originalEnabled), "id rename removes predecessor enabled entry")
            expect(!fm.fileExists(atPath: originalSource), "id rename removes predecessor owned source")
            expect(fm.fileExists(atPath: third.sourcePath), "id rename publishes successor enabled entry")
            let residue = (try? fm.contentsOfDirectory(atPath: Paths.pluginsEnabled)) ?? []
            let sourceResidue = (try? fm.contentsOfDirectory(atPath: Paths.pluginsAvailable)) ?? []
            expect(!(residue + sourceResidue).contains(where: { $0.hasPrefix(".services-hub-") }), "successful edits leave no transaction residue")
        } catch {
            failures.append("generation-bound edit success fixture failed: \(error)")
        }
    }

    private static func testExternalPIDFileReadIsNonMutating() {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("services-hub-external-pid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: path) }
        do {
            try "not-a-pid".write(to: path, atomically: true, encoding: .utf8)
            expect(Services.pidFromFile(path.path, removeIfInvalid: false) == nil, "malformed external pidfile is rejected")
            expect(FileManager.default.fileExists(atPath: path.path), "malformed external pidfile remains owned by its external supervisor")
        } catch {
            failures.append("external pidfile fixture failed: \(error)")
        }
    }

    private static func testConditionalDeleteQuarantinesExactEntry() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("services-hub-delete-race-\(UUID().uuidString)", isDirectory: true)
        let path = directory.appendingPathComponent("worker.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let original = ServiceManifest(
                id: "com.example.worker",
                name: "Original",
                command: "/usr/bin/true",
                healthcheck: HealthCheck(type: .pidfile, path: "/tmp/original.pid")
            )
            let successor = ServiceManifest(
                id: original.id,
                name: "Successor",
                command: "/usr/bin/true",
                healthcheck: HealthCheck(type: .pidfile, path: "/tmp/successor.pid")
            )
            let originalData = try JSONEncoder().encode(original)
            let successorData = try JSONEncoder().encode(successor)
            try originalData.write(to: path)
            let generation = ManifestGeneration(
                id: original.id,
                sourcePath: path.path,
                contentHash: ManifestStore.sha256(originalData),
                filesystemIdentity: ManifestStore.filesystemIdentity(at: path.path)!
            )
            let deleted = ManifestStore.deleteManifest(
                ifMatching: generation,
                phaseHook: { phase in
                    if phase == .enabledEntryQuarantined {
                        try? successorData.write(to: path)
                    }
                }
            )
            expect(deleted, "quarantined exact predecessor can be deleted")
            expect(FileManager.default.contents(atPath: path.path) == successorData, "successor inserted at original path is preserved")
        } catch {
            failures.append("quarantine deletion fixture failed: \(error)")
        }
    }

    private static func testPIDOutputKeepsEveryCandidate() {
        expect(Services.parsePIDLines(Data("17\n9\n17\n".utf8)) == [9, 17], "all unique PID candidates are retained and sorted")
        expect(Services.parsePIDLines(Data("17\ninvalid\n".utf8)) == nil, "malformed helper output fails closed")
    }

    private static func testBoundedHelperDeadlineAndOutputCap() {
        let start = Date()
        let timedOut = Services.boundedHelperOutput(
            executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["2"],
            timeout: 0.1,
            maxBytes: 1_024
        )
        expect(timedOut == nil, "hung helper times out")
        expect(Date().timeIntervalSince(start) < 1.0, "helper timeout remains bounded")
        // lsof's "nothing listens" is exit 1: accepted only when asked, and
        // never confused with a timeout, a signal or another exit code.
        let falseTool = URL(fileURLWithPath: "/usr/bin/false")
        expect(Services.boundedHelperOutput(executable: falseTool, arguments: []) == nil,
               "a non-zero exit is a failure by default")
        expect(Services.boundedHelperOutput(executable: falseTool, arguments: [], acceptedExitCodes: [0, 1]) == Data(),
               "an accepted exit 1 returns its (empty) output")
        expect(Services.boundedHelperOutput(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exit 2"],
                                            acceptedExitCodes: [0, 1]) == nil, "an exit code outside the accepted set fails")
        expect(Services.boundedHelperOutput(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["2"],
                                            timeout: 0.1, acceptedExitCodes: [0, 1]) == nil,
               "accepting exit 1 never turns a timeout into an answer")
        expect(BoundedProcessRunner.exitedCleanly(0, accepted: [0]) && BoundedProcessRunner.exitedCleanly(1 << 8, accepted: [0, 1])
               && !BoundedProcessRunner.exitedCleanly(1 << 8, accepted: [0]) && !BoundedProcessRunner.exitedCleanly(9, accepted: [0, 1]),
               "raw wait statuses: exit codes are matched, signals never pass")
        let inheritedPipeStart = Date()
        let descendantPIDFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("services-hub-helper-descendant-\(UUID().uuidString).pid")
        defer {
            if let raw = try? String(contentsOf: descendantPIDFile, encoding: .utf8),
               let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 {
                kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: descendantPIDFile)
        }
        let inheritedPipe = Services.boundedHelperOutput(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "sleep 2 & echo $! > '\(descendantPIDFile.path)'"],
            timeout: 0.1,
            maxBytes: 1_024
        )
        expect(inheritedPipe == nil, "descendant-held output pipe times out fail-closed")
        expect(Date().timeIntervalSince(inheritedPipeStart) < 1.0, "descendant-held pipe cannot exceed helper deadline")
        if let raw = try? String(contentsOf: descendantPIDFile, encoding: .utf8),
           let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 {
            errno = 0
            expect(kill(pid, 0) == -1 && errno == ESRCH, "helper descendant is gone before bounded output returns")
        } else {
            failures.append("helper descendant pid was not captured")
        }

        let detachedPIDFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("services-hub-helper-detached-\(UUID().uuidString).pid")
        defer {
            if let raw = try? String(contentsOf: detachedPIDFile, encoding: .utf8),
               let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 {
                kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: detachedPIDFile)
        }
        let detachedOutput = Services.boundedHelperOutput(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [
                "-c",
                "sleep 2 </dev/null >/dev/null 2>&1 & echo $! > '\(detachedPIDFile.path)'"
            ],
            timeout: 0.5,
            maxBytes: 1_024
        )
        expect(detachedOutput == nil, "a helper with a surviving detached-output descendant fails closed")
        if let raw = try? String(contentsOf: detachedPIDFile, encoding: .utf8),
           let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 {
            errno = 0
            expect(kill(pid, 0) == -1 && errno == ESRCH, "detached-output helper descendant is gone before return")
        } else {
            failures.append("detached-output helper descendant pid was not captured")
        }

        var helperPID: pid_t = 0
        var peakBufferedBytes = 0
        let oversized = Services.boundedHelperOutput(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; while :; do printf 1234567890; done"],
            timeout: 0.5,
            maxBytes: 1_024,
            onLaunch: { helperPID = $0 },
            onBufferedBytes: { peakBufferedBytes = max(peakBufferedBytes, $0) }
        )
        expect(oversized == nil, "oversized helper output fails closed")
        expect(peakBufferedBytes <= 1_024, "helper never buffers beyond the configured byte ceiling")
        errno = 0
        expect(helperPID > 0 && kill(helperPID, 0) == -1 && errno == ESRCH, "helper is reaped before bounded output returns")
    }

    /// #20: the helper wait sleeps until the helper writes or exits. Counted,
    /// not timed: the old fixed 2 ms poll woke ~150 times for a 300 ms helper.
    private static func testHelperWaitIsEventDriven() {
        var waits = 0
        let start = Date()
        let quiet = BoundedProcessRunner.output(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["0.3"],
                                                timeout: 2, onWait: { waits += 1 })
        let elapsed = Date().timeIntervalSince(start)
        expect(quiet == Data(), "a silent helper that exits 0 still answers (got \(String(describing: quiet)))")
        expect(waits <= 6, "a 300 ms helper costs a few waits, not one every 2 ms (\(waits) waits)")
        expect(elapsed >= 0.29 && elapsed < 1, "it is answered when it exits, not at the deadline (\(elapsed) s)")

        var streamWaits = 0
        let streamed = BoundedProcessRunner.output(executable: URL(fileURLWithPath: "/bin/sh"),
                                                   arguments: ["-c", "printf a; sleep 0.1; printf b; sleep 0.1; printf c"],
                                                   timeout: 2, onWait: { streamWaits += 1 })
        expect(streamed == Data("abc".utf8), "output written across pauses is read in full (got \(String(describing: streamed)))")
        expect(streamWaits <= 12, "each write or exit wakes the wait; nothing polls (\(streamWaits) waits)")

        var hungWaits = 0
        let hungStart = Date()
        let hung = BoundedProcessRunner.output(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["2"],
                                               timeout: 0.3, onWait: { hungWaits += 1 })
        expect(hung == nil, "a helper past its deadline still fails closed")
        expect(Date().timeIntervalSince(hungStart) < 1, "and the deadline still bounds the wait")
        expect(hungWaits <= 4, "a silent hung helper sleeps to its deadline instead of spinning (\(hungWaits) waits)")
    }

    /// #20: helper launches (posix_spawn + wait4 in the idle sample) per
    /// probe of an item whose state does not change.
    private static func testProbeLaunchesOnlyNeededHelpers() {
        func launches(_ manifest: ServiceManifest) -> Int {
            let before = BoundedProcessRunner.launchCount
            _ = Services.observation(manifest)
            return BoundedProcessRunner.launchCount - before
        }
        let pidfile = ServiceManifest(id: "org.example.idle-pidfile", name: "Idle pidfile", command: "/usr/bin/true",
                                      healthcheck: HealthCheck(type: .pidfile))
        expect(launches(pidfile) == 0, "a pid-file check launches nothing")

        let absent = "services-hub-absent-\(UUID().uuidString)"
        var pgrep = ServiceManifest(id: "org.example.idle-pgrep", name: "Idle pgrep", command: "/usr/bin/true",
                                    healthcheck: HealthCheck(type: .pgrep, patterns: [absent + "-a", absent + "-b", absent + "-c"]))
        let allOf = launches(pgrep)
        expect(allOf == 1, "require_all stops at the first missing pattern: one pgrep, not three (got \(allOf))")
        pgrep.healthcheck.requireAll = false
        let anyOf = launches(pgrep)
        expect(anyOf == 3, "any-of with no match still asks every pattern (got \(anyOf))")

        guard let closedPort = reserveClosedPort() else {
            failures.append("closed-port fixture could not reserve a port")
            return
        }
        // Read-only label that is never loaded; nothing here can start or stop it.
        guard let job = try? JSONDecoder().decode(ServiceManifest.self, from: Data(#"""
        {"id":"org.example.idle-job","name":"Idle job","launchd":{"label":"org.example.fixture-never-loaded"},
         "healthcheck":{"type":"tcp","host":"127.0.0.1","port":\#(closedPort),"timeout_seconds":1}}
        """#.utf8)) else {
            failures.append("launchd tcp fixture failed to decode")
            return
        }
        let closed = launches(job)
        expect(closed == 1, "a closed port costs one lsof; launchctl is not asked when nothing listens (got \(closed))")
        expect(!Services.observation(job).running, "and the item is still reported not running")
    }

    private static func testProcessIdentityIncludesStartTime() {
        let executable = ProcessInfo.processInfo.arguments[0]
        let manifest = ServiceManifest(
            id: "com.example.identity",
            name: "Identity",
            command: executable,
            healthcheck: HealthCheck(type: .pidfile, path: "/tmp/identity.pid")
        )
        guard let identity = Services.processIdentity(for: getpid()) else {
            failures.append("current process identity was unavailable")
            return
        }
        expect(Services.identityMatchesManifest(identity, manifest: manifest), "kernel process identity matches the manifest executable")
        let reused = Services.ProcessIdentity(
            pid: identity.pid,
            executablePath: identity.executablePath,
            startSeconds: identity.startSeconds,
            startMicroseconds: identity.startMicroseconds + 1
        )
        expect(!Services.isCurrentProcess(reused), "changed start identity rejects a reused PID")
    }

    private static func testOwnedSymlinkAndSourceAreQuarantinedTogether() {
        let fm = FileManager.default
        let sourceDirectory = URL(fileURLWithPath: Paths.pluginsAvailable, isDirectory: true)
        let enabledDirectory = URL(fileURLWithPath: Paths.pluginsEnabled, isDirectory: true)
        let source = sourceDirectory.appendingPathComponent("owned.json")
        let enabled = enabledDirectory.appendingPathComponent("owned.json")
        defer {
            try? fm.removeItem(at: enabled)
            try? fm.removeItem(at: source)
        }
        do {
            try fm.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
            try fm.createDirectory(at: enabledDirectory, withIntermediateDirectories: true)
            let manifest = ServiceManifest(
                id: "com.example.owned",
                name: "Owned",
                command: "/usr/bin/true",
                healthcheck: HealthCheck(type: .pidfile, path: "/tmp/owned.pid")
            )
            let data = try JSONEncoder().encode(manifest)
            try data.write(to: source)
            try fm.createSymbolicLink(at: enabled, withDestinationURL: source)
            let generation = ManifestGeneration(
                id: manifest.id,
                sourcePath: enabled.path,
                contentHash: ManifestStore.sha256(data),
                filesystemIdentity: ManifestStore.filesystemIdentity(at: enabled.path)!
            )
            expect(
                ManifestStore.deleteManifest(ifMatching: generation),
                "exact owned enabled/source pair deletes through quarantine"
            )
            expect(!fm.fileExists(atPath: enabled.path), "enabled symlink is removed")
            expect(!fm.fileExists(atPath: source.path), "owned available source is removed")
        } catch {
            failures.append("owned symlink deletion fixture failed: \(error)")
        }
    }
}
