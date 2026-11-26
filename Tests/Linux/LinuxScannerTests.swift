// Linux only (#40): on macOS this file compiles to nothing, so plain
// `swift build` / `swift test` there build just the shared core.
#if os(Linux)
import XCTest
#if canImport(Glibc)
import Glibc
#endif
@testable import ServicesHubLinuxKit

/// A fixed runner: `systemctl` (or `lsof`/`launchctl` for the macOS
/// scanner) answer from fixtures; anything else fails.
struct FixtureRunner: DiscoveryCommandRunning {
    var outputs: [String: String]
    func run(executable: String, arguments: [String], timeout: TimeInterval, maximumOutputBytes: Int) -> DiscoveryToolOutput {
        let key = ([(executable as NSString).lastPathComponent] + arguments).joined(separator: " ")
        guard let text = outputs[key] ?? outputs[(executable as NSString).lastPathComponent] else {
            return DiscoveryToolOutput(stdout: "", succeeded: false)
        }
        return DiscoveryToolOutput(stdout: text, succeeded: true)
    }
}

/// The fixture `/proc` (#28 phase 3): `Fixtures/proc` copied into a scratch
/// folder with this user's uid, plus the `fd/` and `exe` links from
/// `processes.json` (links are never committed).
enum ProcFixture {
    struct Process: Decodable {
        let pid: Int
        let comm: String
        let cmdline: [String]
        let exe: String
        let cgroup: String
        let fds: [Int]
    }

    static var fixtures: URL { Bundle.module.url(forResource: "Fixtures", withExtension: nil)! }

    static func text(_ name: String) throws -> String {
        try String(contentsOf: fixtures.appendingPathComponent(name), encoding: .utf8)
    }

    static func make() throws -> String {
        let root = NSTemporaryDirectory() + "shp3.proc." + UUID().uuidString
        let uid = String(getuid())
        let fm = FileManager.default
        try fm.createDirectory(atPath: root + "/net", withIntermediateDirectories: true)
        for table in ["tcp", "tcp6", "udp", "udp6"] {
            try text("proc/net/\(table)").replacingOccurrences(of: "UID", with: uid)
                .write(toFile: "\(root)/net/\(table)", atomically: true, encoding: .utf8)
        }
        let processes = try JSONDecoder().decode([Process].self, from: Data(contentsOf: fixtures.appendingPathComponent("proc/processes.json")))
        for process in processes {
            let dir = "\(root)/\(process.pid)"
            try fm.createDirectory(atPath: dir + "/fd", withIntermediateDirectories: true)
            try (process.comm + "\n").write(toFile: dir + "/comm", atomically: true, encoding: .utf8)
            try Data(process.cmdline.joined(separator: "\0").utf8 + [0]).write(to: URL(fileURLWithPath: dir + "/cmdline"))
            try process.cgroup.replacingOccurrences(of: "UID", with: uid).appending("\n")
                .write(toFile: dir + "/cgroup", atomically: true, encoding: .utf8)
            try "\(process.pid) (\(process.comm)) S 1 \(process.pid) \(process.pid) 0 -1\n".write(toFile: dir + "/stat", atomically: true, encoding: .utf8)
            try fm.createSymbolicLink(atPath: dir + "/exe", withDestinationPath: process.exe)
            for (index, inode) in process.fds.enumerated() {
                try fm.createSymbolicLink(atPath: "\(dir)/fd/\(index + 3)", withDestinationPath: "socket:[\(inode)]")
            }
            try fm.createSymbolicLink(atPath: "\(dir)/fd/0", withDestinationPath: "/dev/null")
        }
        // Not a process: ignored.
        try fm.createDirectory(atPath: root + "/sys", withIntermediateDirectories: true)
        return root
    }

    static func scanner(_ root: String) throws -> LinuxServiceScanner {
        var scanner = LinuxServiceScanner()
        scanner.procRoot = root
        scanner.uid = getuid()
        scanner.runner = FixtureRunner(outputs: ["systemctl": try text("systemctl-list-units.txt")])
        scanner.systemctl = "/usr/bin/systemctl"
        scanner.pageProbeTimeout = 0.1
        scanner.pageProbe = { target, _ in [8080, 5173].contains(target.port) }
        return scanner
    }
}

final class LinuxScannerTests: XCTestCase {
    var root = ""

    override func setUpWithError() throws { root = try ProcFixture.make() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: root) }

    func testProcNetAddressesDecodeLikeLsof() {
        XCTAssertEqual(LinuxServiceScanner.endpoint("0100007F:1F91", proto: "tcp"), DiscoveredEndpoint(proto: "tcp", address: "127.0.0.1", port: 8081))
        XCTAssertEqual(LinuxServiceScanner.endpoint("00000000:1F90", proto: "tcp")?.address, "*")
        // The IPv6 wildcard keeps its family (finding 3) and still reads as a wildcard.
        let any6 = LinuxServiceScanner.endpoint("00000000000000000000000000000000:1F90", proto: "tcp")
        XCTAssertEqual(any6, DiscoveredEndpoint(proto: "tcp", address: "::", port: 8080))
        XCTAssertEqual(any6?.isWildcard, true)
        XCTAssertEqual(any6?.displayLabel, ":8080")
        XCTAssertEqual(LinuxServiceScanner.endpoint("00000000:1F90", proto: "tcp")?.displayLabel, ":8080")
        XCTAssertEqual(LinuxServiceScanner.endpoint("00000000000000000000000000000000:14E9", proto: "udp")?.address, "::")
        XCTAssertEqual(LinuxServiceScanner.endpoint("00000000000000000000000001000000:1435", proto: "tcp"), DiscoveredEndpoint(proto: "tcp", address: "::1", port: 5173))
        XCTAssertEqual(LinuxServiceScanner.endpoint("0000000000000000FFFF00000A01A8C0:1F40", proto: "tcp")?.address, "192.168.1.10")
        XCTAssertEqual(LinuxServiceScanner.endpoint("B80D0120000000000000000001000000:0050", proto: "tcp")?.address, "2001:db8::1")
        XCTAssertNil(LinuxServiceScanner.endpoint("0100007F:0000", proto: "tcp"))
        XCTAssertNil(LinuxServiceScanner.endpoint("0100007:1F90", proto: "tcp"))
        XCTAssertNil(LinuxServiceScanner.endpoint("ZZ00007F:1F90", proto: "tcp"))
    }

    func testNetTablesKeepOnlyThisUsersListeners() throws {
        let uid = getuid()
        let tcp = LinuxServiceScanner.parseNetTable(try ProcFixture.text("proc/net/tcp").replacingOccurrences(of: "UID", with: String(uid)), proto: "tcp", uid: uid)
        // Established (1007) and root's sshd (1008) are not listed.
        XCTAssertEqual(tcp.map(\.inode), [1001, 1003, 1006])
        let udp = LinuxServiceScanner.parseNetTable(try ProcFixture.text("proc/net/udp").replacingOccurrences(of: "UID", with: String(uid)), proto: "udp", uid: uid)
        // Ephemeral 50000 (1009) and connected (1010) are client traffic.
        XCTAssertEqual(udp.map(\.inode), [1005])
        XCTAssertEqual(LinuxServiceScanner.parseNetTable(try ProcFixture.text("proc/net/tcp").replacingOccurrences(of: "UID", with: "4242"), proto: "tcp", uid: uid), [])
    }

    func testCgroupNamesTheUserUnit() {
        XCTAssertEqual(LinuxServiceScanner.unit(cgroup: "0::/user.slice/user-1000.slice/user@1000.service/app.slice/example-gateway.service\n"),
                       .init(name: "example-gateway.service", sessionSlice: false))
        XCTAssertEqual(LinuxServiceScanner.unit(cgroup: "0::/user.slice/user-1000.slice/user@1000.service/session.slice/dbus.service"),
                       .init(name: "dbus.service", sessionSlice: true))
        XCTAssertNil(LinuxServiceScanner.unit(cgroup: "0::/user.slice/user-1000.slice/session-2.scope"))
        XCTAssertNil(LinuxServiceScanner.unit(cgroup: "0::/user.slice/user-1000.slice/user@1000.service/app.slice/app-gnome-x-123.scope"))
        XCTAssertNil(LinuxServiceScanner.unit(cgroup: "0::/system.slice/ssh.service"))
    }

    func testFullNameReadsOnlyArgvZeroWhenCommIsCut() {
        XCTAssertEqual(LinuxServiceScanner.fullName(comm: "telegram-bot-ap", cmdline: Data("/opt/tg/telegram-bot-api\0--token=x\0".utf8)), "telegram-bot-api")
        // argv[0] that is not the same program keeps comm (never another argument).
        XCTAssertEqual(LinuxServiceScanner.fullName(comm: "telegram-bot-ap", cmdline: Data("bash\0telegram-bot-api-secret\0".utf8)), "telegram-bot-ap")
        XCTAssertEqual(LinuxServiceScanner.fullName(comm: "x", cmdline: Data()), "x")
    }

    func testStatParentSkipsCommandWithParentheses() {
        XCTAssertEqual(LiveDiscoveryProcessInspector.parentPID(stat: "42 (a) b) c) S 7 42 42 0"), 7)
        XCTAssertNil(LiveDiscoveryProcessInspector.parentPID(stat: "garbage"))
    }

    func testUnitListKeepsServicesOnly() throws {
        XCTAssertEqual(LinuxServiceScanner.parseUnits(try ProcFixture.text("systemctl-list-units.txt")),
                       ["backup-sync.service", "dashboards.service", "gateway-relay.service", "pipewire.service",
                        "tg-bot.service", "org.gnome.SettingsDaemon.Power.service"])
    }

    func testFixtureScanRowsSectionsAndKeys() throws {
        let rows = try ProcFixture.scanner(root).scan()
        let byKey = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        XCTAssertEqual(Set(byKey.keys), ["port-8080-python3", "job-tg-bot", "job-dashboards", "job-pipewire", "port-5432-127-0-0-1-postgres",
                                         "port-8000-192-168-1-10-uvicorn", "job-backup-sync", "job-gateway-relay", "job-org-gnome-settingsdae-ac65cd"])

        let python = try XCTUnwrap(byKey["port-8080-python3"])
        // The IPv4 and the IPv6 wildcard are two listeners, kept apart.
        XCTAssertEqual(python.endpoints, [DiscoveredEndpoint(proto: "tcp", address: "*", port: 8080),
                                          DiscoveredEndpoint(proto: "tcp", address: "::", port: 8080)])
        XCTAssertEqual(python.section, .dashboards)
        XCTAssertEqual(python.pageURL, "http://127.0.0.1:8080/")
        XCTAssertEqual(python.pid, 101)
        XCTAssertNil(python.launchdLabel)

        let bot = try XCTUnwrap(byKey["job-tg-bot"])
        XCTAssertEqual(bot.name, "tg-bot")
        XCTAssertEqual(bot.process, "telegram-bot-api")
        XCTAssertEqual(bot.launchdLabel, "tg-bot.service")
        XCTAssertEqual(bot.section, .gateways)

        let node = try XCTUnwrap(byKey["job-dashboards"])
        XCTAssertEqual(node.section, .dashboards)
        XCTAssertEqual(node.pageURL, "http://[::1]:5173/")

        XCTAssertEqual(byKey["job-pipewire"]?.system, true)
        XCTAssertEqual(byKey["job-pipewire"]?.section, .system)
        XCTAssertEqual(byKey["job-pipewire"]?.endpoints, [DiscoveredEndpoint(proto: "udp", address: "*", port: 5353)])
        XCTAssertEqual(byKey["job-org-gnome-settingsdae-ac65cd"]?.section, .system)
        XCTAssertEqual(byKey["port-5432-127-0-0-1-postgres"]?.section, .servers)
        XCTAssertEqual(byKey["port-5432-127-0-0-1-postgres"]?.endpoints.count, 1)
        XCTAssertEqual(byKey["port-8000-192-168-1-10-uvicorn"]?.endpoints, [DiscoveredEndpoint(proto: "tcp", address: "192.168.1.10", port: 8000)])
        XCTAssertEqual(byKey["job-backup-sync"]?.section, .jobs)
        XCTAssertEqual(byKey["job-backup-sync"]?.source, "systemd user unit")
        XCTAssertEqual(byKey["job-gateway-relay"]?.section, .gateways)

        // User rows first, system rows last (the reply cap drops system first).
        XCTAssertEqual(rows.suffix(2).map(\.system), [true, true])
        XCTAssertFalse(rows.prefix(7).contains(where: \.system))
    }

    func testNothingFromArgumentsOrEnvironmentLeaves() throws {
        let rows = try ProcFixture.scanner(root).scan()
        let encoded = String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
        for secret in ["--token", "--http-port", "http.server", "/srv/db", "venv"] {
            XCTAssertFalse(encoded.contains(secret), secret)
        }
    }

    func testFailedSystemctlStillListsPorts() throws {
        var scanner = try ProcFixture.scanner(root)
        scanner.runner = FixtureRunner(outputs: [:])
        let keys = Set(scanner.scan().map(\.id))
        XCTAssertTrue(keys.contains("job-tg-bot"))
        XCTAssertFalse(keys.contains("job-backup-sync"))
    }

    func testNoProbeWithoutTimeout() throws {
        var scanner = try ProcFixture.scanner(root)
        var asked = 0
        scanner.pageProbeTimeout = nil
        scanner.pageProbe = { _, _ in asked += 1; return true }
        XCTAssertFalse(scanner.scan().contains { $0.section == .dashboards })
        XCTAssertEqual(asked, 0)
    }

    func testRealCommandRunnerCapsAndTimesOut() {
        let runner = LinuxCommandRunner()
        XCTAssertEqual(runner.run(executable: "/bin/echo", arguments: ["hello"], timeout: 2, maximumOutputBytes: 100),
                       DiscoveryToolOutput(stdout: "hello\n", succeeded: true))
        XCTAssertFalse(runner.run(executable: "/bin/echo", arguments: ["hello"], timeout: 2, maximumOutputBytes: 3).succeeded)
        let started = Date()
        XCTAssertFalse(runner.run(executable: "/bin/sleep", arguments: ["5"], timeout: 0.3, maximumOutputBytes: 100).succeeded)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertFalse(runner.run(executable: "/bin/false", arguments: [], timeout: 2, maximumOutputBytes: 100).succeeded)
        XCTAssertFalse(runner.run(executable: "/nonexistent/tool", arguments: [], timeout: 2, maximumOutputBytes: 100).succeeded)
    }
}

/// Classification parity (#28 phase 3): the same program, ports and job seen
/// through macOS's lsof/launchctl and through Linux's /proc/systemd lands in
/// the same row: key, name, section, group, endpoints and Open address.
final class ClassificationParityTests: XCTestCase {
    struct NoInspector: DiscoveryProcessInspecting {
        func executablePath(_ pid: Int32) -> String? { nil }
        func parentPID(_ pid: Int32) -> Int32? { nil }
    }

    func testMacAndLinuxScansAgree() throws {
        let root = try ProcFixture.make()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let linux = try ProcFixture.scanner(root).scan()

        let lsof = """
        p101
        cpython3
        f3
        PTCP
        n*:8080
        f4
        PTCP
        n*:8080
        p102
        ctelegram-bot-api
        f3
        PTCP
        n127.0.0.1:8081
        p103
        cnode
        f3
        PTCP
        n[::1]:5173
        p105
        cpostgres
        f5
        PTCP
        n127.0.0.1:5432
        p107
        cuvicorn
        f3
        PTCP
        n192.168.1.10:8000
        """
        let launchctl = "PID\tStatus\tLabel\n102\t0\ttg-bot\n103\t0\tdashboards\n-\t0\tbackup-sync\n-\t0\tgateway-relay\n"
        var mac = ServiceDiscoveryScanner(
            runner: FixtureRunner(outputs: ["lsof -nP +c 0 -iTCP -sTCP:LISTEN -FpcPn": lsof, "launchctl list": launchctl]),
            launchAgentNames: { [] }, inspector: NoInspector())
        mac.pageProbeTimeout = 0.1
        mac.pageProbe = { target, _ in [8080, 5173].contains(target.port) }
        let macRows = mac.scan()

        struct Facts: Equatable {
            let id: String, name: String, section: ServiceSection, group: DiscoveryGroup, system: Bool
            let endpoints: [DiscoveredEndpoint], pageURL: String?
        }
        func facts(_ rows: [DiscoveredService]) -> [String: Facts] {
            Dictionary(uniqueKeysWithValues: rows.filter { !$0.system }.map {
                ($0.id, Facts(id: $0.id, name: $0.name, section: $0.section, group: $0.group, system: $0.system,
                              endpoints: $0.endpoints, pageURL: $0.pageURL))
            })
        }
        // One deliberate difference: lsof prints `*` for the IPv4 and the IPv6
        // wildcard alike, /proc keeps them apart (`*` and `::`). Everything
        // else, wildcard presentation included, must agree.
        func collapsingWildcards(_ all: [String: Facts]) -> [String: Facts] {
            all.mapValues { fact in
                var seen = Set<DiscoveredEndpoint>()
                let endpoints = fact.endpoints.map { $0.address == "::" ? DiscoveredEndpoint(proto: $0.proto, address: "*", port: $0.port) : $0 }
                    .filter { seen.insert($0).inserted }
                return Facts(id: fact.id, name: fact.name, section: fact.section, group: fact.group, system: fact.system,
                             endpoints: endpoints, pageURL: fact.pageURL)
            }
        }
        XCTAssertEqual(collapsingWildcards(facts(linux)), facts(macRows))
        XCTAssertEqual(facts(linux).count, 7)
        // Same order of the user rows too.
        XCTAssertEqual(linux.filter { !$0.system }.map(\.id), macRows.filter { !$0.system }.map(\.id))
    }
}
#endif
