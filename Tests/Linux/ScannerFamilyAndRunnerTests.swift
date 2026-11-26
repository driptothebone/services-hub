// Linux only (#40): on macOS this file compiles to nothing, so plain
// `swift build` / `swift test` there build just the shared core.
#if os(Linux)
import XCTest
#if canImport(Glibc)
import Glibc
#endif
@testable import ServicesHubLinuxKit

/// A small synthetic `/proc` (#28 phase 3, review pass 1): hand-written
/// listeners instead of the shared fixture, so each test says exactly which
/// sockets exist.
enum SyntheticProc {
    struct Listener {
        let pid: Int
        let comm: String
        /// `tcp` rows carry an 8-digit address, `tcp6` rows a 32-digit one.
        let hexAddress: String
        let port: Int
    }

    static let any4 = "00000000"
    static let any6 = "00000000000000000000000000000000"

    static func make(_ listeners: [Listener]) throws -> String {
        let root = NSTemporaryDirectory() + "shp3.synproc." + UUID().uuidString
        let fm = FileManager.default
        try fm.createDirectory(atPath: root + "/net", withIntermediateDirectories: true)
        let header = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
        var tcp = header, tcp6 = header
        for (index, listener) in listeners.enumerated() {
            let inode = 5_000 + index
            let remote = listener.hexAddress.count == 8 ? "00000000:0000" : "00000000000000000000000000000000:0000"
            let line = "   \(index): \(listener.hexAddress):\(String(format: "%04X", listener.port)) \(remote) 0A 00000000:00000000 00:00000000 00000000 "
                + "\(getuid()) 0 \(inode) 1 0000000000000000 100 0 0 10 0\n"
            if listener.hexAddress.count == 8 { tcp += line } else { tcp6 += line }
            let dir = "\(root)/\(listener.pid)"
            try fm.createDirectory(atPath: dir + "/fd", withIntermediateDirectories: true)
            try (listener.comm + "\n").write(toFile: dir + "/comm", atomically: true, encoding: .utf8)
            try Data((listener.comm + "\0").utf8).write(to: URL(fileURLWithPath: dir + "/cmdline"))
            try "0::/user.slice/user-\(getuid()).slice/session-2.scope\n".write(toFile: dir + "/cgroup", atomically: true, encoding: .utf8)
            try "\(listener.pid) (\(listener.comm)) S 1 \(listener.pid) \(listener.pid) 0 -1\n".write(toFile: dir + "/stat", atomically: true, encoding: .utf8)
            try? fm.removeItem(atPath: dir + "/exe")
            try fm.createSymbolicLink(atPath: dir + "/exe", withDestinationPath: "/usr/bin/" + listener.comm)
            try fm.createSymbolicLink(atPath: "\(dir)/fd/\(3 + index)", withDestinationPath: "socket:[\(inode)]")
        }
        try tcp.write(toFile: root + "/net/tcp", atomically: true, encoding: .utf8)
        try tcp6.write(toFile: root + "/net/tcp6", atomically: true, encoding: .utf8)
        try header.write(toFile: root + "/net/udp", atomically: true, encoding: .utf8)
        try header.write(toFile: root + "/net/udp6", atomically: true, encoding: .utf8)
        return root
    }

    /// A scanner over `listeners`; `serves` decides, per asked host, whether
    /// the page check sees a page. Every request is recorded in `asked`.
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var hosts: [String] = []
        var asked: [String] { lock.lock(); defer { lock.unlock() }; return hosts.sorted() }
        func note(_ target: WebPageTarget) { lock.lock(); hosts.append("\(target.host):\(target.port)"); lock.unlock() }
    }

    static func scan(_ listeners: [Listener], serves: @escaping @Sendable (WebPageTarget) -> Bool) throws -> (rows: [DiscoveredService], asked: [String]) {
        let root = try make(listeners)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = Recorder()
        var scanner = LinuxServiceScanner()
        scanner.procRoot = root
        scanner.uid = getuid()
        scanner.runner = FixtureRunner(outputs: [:])
        scanner.pageProbeTimeout = 0.1
        scanner.pageProbe = { target, _ in recorder.note(target); return serves(target) }
        return (scanner.scan(), recorder.asked)
    }
}

/// Review pass 1, finding 3: the IPv6 wildcard keeps its family from /proc
/// through the page check to the remote Open link.
final class IPv6WildcardFamilyTests: XCTestCase {
    let v4Viewer = PairedMachine(id: "v4", name: "v4", address: "100.100.1.2", port: 7788, addedAt: "x")
    let v6Viewer = PairedMachine(id: "v6", name: "v6", address: "fd7a:115c:a1e0::1", port: 7788, addedAt: "x")

    func testIPv6OnlyDashboardIsFoundOnTheIPv6Loopback() throws {
        let (rows, asked) = try SyntheticProc.scan([.init(pid: 301, comm: "web6", hexAddress: SyntheticProc.any6, port: 8080)]) { $0.host == "::1" }
        XCTAssertEqual(asked, ["::1:8080"], "an IPv6 wildcard is asked on ::1, never on 127.0.0.1")
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.endpoints, [DiscoveredEndpoint(proto: "tcp", address: "::", port: 8080)])
        XCTAssertEqual(row.section, .dashboards)
        XCTAssertEqual(row.pageURL, "http://[::1]:8080/")
        // Open from the other machine: over IPv6 only.
        XCTAssertEqual(RemoteMachines.openURL(row, machine: v6Viewer), "http://[fd7a:115c:a1e0::1]:8080/")
        XCTAssertNil(RemoteMachines.openURL(row, machine: v4Viewer), "no IPv4 reachability from an IPv6-only wildcard")
    }

    func testIPv6OnlyApiIsNotMistakenForAnIPv4Page() throws {
        // Something answers HTML on 127.0.0.1:8080, but this listener is IPv6 only: it was never asked there.
        let (rows, asked) = try SyntheticProc.scan([.init(pid: 301, comm: "api6", hexAddress: SyntheticProc.any6, port: 8080)]) { $0.host == "127.0.0.1" }
        XCTAssertEqual(asked, ["::1:8080"])
        let row = try XCTUnwrap(rows.first)
        XCTAssertNotEqual(row.section, .dashboards)
        XCTAssertNil(row.pageURL)
    }

    func testDistinctIPv4AndIPv6ListenersOnOnePortDoNotShareAProof() throws {
        let listeners: [SyntheticProc.Listener] = [.init(pid: 301, comm: "html4", hexAddress: SyntheticProc.any4, port: 8080),
                                                   .init(pid: 302, comm: "api6", hexAddress: SyntheticProc.any6, port: 8080)]
        let (rows, asked) = try SyntheticProc.scan(listeners) { $0.host == "127.0.0.1" }
        XCTAssertEqual(asked, ["127.0.0.1:8080"], "one request per port, IPv4 wildcard first")
        let html = try XCTUnwrap(rows.first { $0.process == "html4" })
        let api = try XCTUnwrap(rows.first { $0.process == "api6" })
        XCTAssertEqual(html.section, .dashboards)
        XCTAssertEqual(html.pageURL, "http://127.0.0.1:8080/")
        XCTAssertNotEqual(api.section, .dashboards, "the IPv6 API must not borrow the IPv4 listener's HTML")
        XCTAssertNil(api.pageURL)
        XCTAssertEqual(RemoteMachines.openURL(html, machine: v4Viewer), "http://100.100.1.2:8080/")
        XCTAssertNil(RemoteMachines.openURL(html, machine: v6Viewer))
        XCTAssertNil(RemoteMachines.openURL(api, machine: v6Viewer))
        XCTAssertNil(RemoteMachines.openURL(api, machine: v4Viewer))
    }

    func testOneProcessWithBothWildcardsKeepsBothEndpointsAndTheIPv4Page() throws {
        let listeners: [SyntheticProc.Listener] = [.init(pid: 301, comm: "both", hexAddress: SyntheticProc.any4, port: 8080),
                                                   .init(pid: 301, comm: "both", hexAddress: SyntheticProc.any6, port: 8080)]
        // One pid, two sockets (the fixture gives each socket its own fd entry).
        let root = try SyntheticProc.make(listeners)
        defer { try? FileManager.default.removeItem(atPath: root) }
        var scanner = LinuxServiceScanner()
        scanner.procRoot = root
        scanner.uid = getuid()
        scanner.runner = FixtureRunner(outputs: [:])
        scanner.pageProbeTimeout = 0.1
        scanner.pageProbe = { target, _ in target.host == "127.0.0.1" }
        let row = try XCTUnwrap(scanner.scan().first)
        XCTAssertEqual(row.endpoints.map(\.address), ["*", "::"])
        XCTAssertEqual(row.endpoints.map(\.displayLabel), [":8080", ":8080"], "wildcard presentation is unchanged")
        XCTAssertEqual(row.pageURL, "http://127.0.0.1:8080/")
        XCTAssertEqual(RemoteMachines.openURL(row, machine: v4Viewer), "http://100.100.1.2:8080/")
        XCTAssertNil(RemoteMachines.openURL(row, machine: v6Viewer), "verified over IPv4 only")
    }
}

/// Review pass 1, finding 4: one deadline for exit AND output, and an owned
/// helper is terminated and reaped when it passes.
final class LinuxCommandRunnerDeadlineTests: XCTestCase {
    var dir = ""
    override func setUpWithError() throws { dir = try scratchDirectory() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: dir) }

    /// `/bin/sh -c <script>` with `$1` = a pid file in the scratch folder.
    func shell(_ script: String, timeout: TimeInterval, cap: Int = 1_000, grace: TimeInterval = 0.25) -> (output: DiscoveryToolOutput, seconds: TimeInterval, pid: pid_t?) {
        let pidFile = dir + "/pid." + UUID().uuidString
        var runner = LinuxCommandRunner()
        runner.terminateGrace = grace
        let started = Date()
        let output = runner.run(executable: "/bin/sh", arguments: ["-c", script, "sh", pidFile], timeout: timeout, maximumOutputBytes: cap)
        let seconds = Date().timeIntervalSince(started)
        let pid = (try? String(contentsOfFile: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return (output, seconds, pid)
    }

    /// Gone and reaped: signal 0 finds no process (a zombie would still be found).
    func assertReaped(_ pid: pid_t?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        guard let pid else { return XCTFail("the helper never wrote its pid \(message)", file: file, line: line) }
        errno = 0
        XCTAssertEqual(kill(pid, 0), -1, "pid \(pid) is still there \(message)", file: file, line: line)
        XCTAssertEqual(errno, ESRCH, "pid \(pid) was not reaped \(message)", file: file, line: line)
    }

    func testHelperThatClosesStdoutThenLingersFailsAtTheDeadline() {
        // The reviewer's case: stdout closes at once, the helper lives 1.2 s, the deadline is 0.15 s.
        let result = shell("echo $$ > \"$1\"; exec 1>&-; exec sleep 1.2", timeout: 0.15)
        XCTAssertFalse(result.output.succeeded)
        XCTAssertLessThan(result.seconds, 0.9, "returned after \(result.seconds) s: the deadline stopped at stdout EOF")
        assertReaped(result.pid, "after an early stdout close")
    }

    func testHelperThatNeverExitsIsTerminatedAndReaped() {
        let result = shell("echo $$ > \"$1\"; exec sleep 30", timeout: 0.2)
        XCTAssertFalse(result.output.succeeded)
        XCTAssertLessThan(result.seconds, 2)
        assertReaped(result.pid)
    }

    func testHelperThatIgnoresTerminateIsKilled() {
        // An ignored SIGTERM survives exec: only SIGKILL ends this one.
        let result = shell("trap '' TERM; echo $$ > \"$1\"; exec 1>&-; exec sleep 30", timeout: 0.2, grace: 0.1)
        XCTAssertFalse(result.output.succeeded)
        XCTAssertLessThan(result.seconds, 3)
        assertReaped(result.pid, "after SIGKILL")
    }

    func testHelperThatFloodsOutputIsKilledAtTheCap() {
        let result = shell("echo $$ > \"$1\"; exec yes", timeout: 5, cap: 100)
        XCTAssertFalse(result.output.succeeded)
        XCTAssertLessThan(result.seconds, 3, "the cap ends it long before the deadline")
        assertReaped(result.pid, "after output overflow")
    }

    func testHelperThatLeavesTheOutputPipeOpenIsBoundedToo() {
        // The helper exits at once, a background child keeps stdout open past the deadline.
        let result = shell("(sleep 3 &) ; echo partial; exit 0", timeout: 0.3)
        XCTAssertFalse(result.output.succeeded)
        XCTAssertLessThan(result.seconds, 2)
    }

    // Controls: ordinary success is untouched.
    func testOrdinarySuccessReturnsItsOutput() {
        let result = shell("echo hello", timeout: 2)
        XCTAssertEqual(result.output, DiscoveryToolOutput(stdout: "hello\n", succeeded: true))
        XCTAssertLessThan(result.seconds, 1.5)
    }

    func testSlowButInTimeSuccessStillSucceeds() {
        let result = shell("sleep 0.3; echo late", timeout: 3)
        XCTAssertEqual(result.output, DiscoveryToolOutput(stdout: "late\n", succeeded: true))
    }

    func testEarlyStdoutCloseThatExitsInTimeIsAnEmptySuccess() {
        let result = shell("exec 1>&-; sleep 0.2", timeout: 3)
        XCTAssertEqual(result.output, DiscoveryToolOutput(stdout: "", succeeded: true))
        XCTAssertLessThan(result.seconds, 2)
    }

    func testFailureExitStillFails() {
        XCTAssertFalse(shell("echo nope; exit 3", timeout: 2).output.succeeded)
    }
}
#endif
