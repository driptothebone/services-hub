import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// #28 phase 1, pure parts: section rules, the dashboard check (byte fixtures
// and real loopback listeners this test owns), the automatic layout and the
// refresh policy on a fake clock. No scan, launchctl, lsof or app is run.

/// Fake repeating timers on a fake clock: counts what was scheduled and fires
/// what is due when the test advances time.
final class FakeTimers: RefreshTimerScheduling {
    final class Handle: RefreshTimerHandle {
        let interval: TimeInterval
        var next: TimeInterval
        let fire: () -> Void
        var cancelled = false
        init(interval: TimeInterval, next: TimeInterval, fire: @escaping () -> Void) {
            self.interval = interval; self.next = next; self.fire = fire
        }
        func cancel() { cancelled = true }
    }
    var now: TimeInterval = 0
    var handles: [Handle] = []
    var fired = 0
    var active: [Handle] { handles.filter { !$0.cancelled } }

    func schedule(every interval: TimeInterval, tolerance: TimeInterval, _ fire: @escaping () -> Void) -> RefreshTimerHandle {
        let handle = Handle(interval: interval, next: now + interval, fire: fire)
        handles.append(handle)
        return handle
    }

    func advance(by seconds: TimeInterval) {
        let end = now + seconds
        while let due = active.filter({ $0.next <= end }).min(by: { $0.next < $1.next }) {
            now = due.next
            due.next += due.interval
            fired += 1
            due.fire()
        }
        now = end
    }
}

/// In-memory defaults: nothing is written to the user's preferences.
final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
}

/// Counts the coordinator's work; a scan stays in flight until finished.
final class WorkLog {
    var scans = 0
    var ticks = 0
    var statusAll = 0
}

/// A loopback listener owned by the test: answers each connection with the
/// next canned reply (nil: accept and stay silent), records the requests.
final class CannedServer {
    let fd: Int32
    let port: Int
    private let lock = NSLock()
    private var _requests: [String] = []
    private var _accepted = 0
    var requests: [String] { lock.lock(); defer { lock.unlock() }; return _requests }
    var accepted: Int { lock.lock(); defer { lock.unlock() }; return _accepted }

    /// `address` and `port` default to the loopback and any free port; a
    /// fixed port on another 127.x address builds a different-bind pair.
    init?(replies: [String?], address bindAddress: String = "127.0.0.1", port requestedPort: Int = 0) {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return nil }
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(requestedPort).bigEndian)
        address.sin_addr.s_addr = inet_addr(bindAddress)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else { close(fd); return nil }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        self.fd = fd
        self.port = Int(UInt16(bigEndian: address.sin_port))
        let thread = Thread { [self] in
            for reply in replies {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                self.lock.lock(); self._accepted += 1; self.lock.unlock()
                var buffer = [UInt8](repeating: 0, count: 2048)
                let count = recv(client, &buffer, buffer.count, 0)
                self.lock.lock(); self._requests.append(String(decoding: buffer.prefix(max(0, count)), as: UTF8.self)); self.lock.unlock()
                if let reply {
                    _ = Array(reply.utf8).withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
                    close(client)
                } else {
                    // Silent: hold the connection past the client's deadline.
                    usleep(1_500_000)
                    close(client)
                }
            }
        }
        thread.start()
    }

    deinit { close(fd) }
}

@main
struct AutomaticSectionsTests {
    static var checks = 0
    static var failures: [String] = []
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !condition() { failures.append(message); print("FAIL: \(message)") }
    }

    static let html = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: 30\r\n\r\n<!doctype html><title>x</title>"
    static let json = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"ok\":true}"

    static func classification() {
        // Byte fixtures: what counts as a web page.
        func page(_ reply: String, host: String = "127.0.0.1") -> Bool { WebPageProbe.isPage(Array(reply.utf8), host: host) }
        expect(page(html), "HTML 200 is a page")
        expect(page("HTTP/1.0 200 OK\r\nServer: x\r\n\r\n  <HTML><body>"), "untyped 200 with an HTML body is a page")
        expect(page("HTTP/1.1 200 OK\r\nContent-Type: application/xhtml+xml\r\n\r\n"), "XHTML is a page")
        expect(!page(json), "JSON API is not a page")
        expect(!page("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nhello"), "plain text is not a page")
        expect(!page("HTTP/1.1 200 OK\r\n\r\n{\"a\":1}"), "untyped JSON body is not a page")
        expect(!page("HTTP/1.1 404 Not Found\r\nContent-Type: text/html\r\n\r\n<html>"), "an HTML error is not a dashboard")
        expect(!page("HTTP/1.1 500 Internal\r\nContent-Type: text/html\r\n\r\n"), "a server error is not a dashboard")
        expect(page("HTTP/1.1 302 Found\r\nLocation: /login\r\n\r\n"), "a redirect to a local path is a web UI (not followed)")
        expect(page("HTTP/1.1 307 Temporary\r\nLocation: http://127.0.0.1:9000/ui\r\n\r\n"), "a redirect to the loopback stays on host")
        expect(page("HTTP/1.1 301 Moved\r\nLocation: http://localhost/x\r\n\r\n"), "localhost stays on host")
        expect(page("HTTP/1.1 302 Found\r\nLocation: http://[::1]:8080/\r\n\r\n", host: "::1"), "[::1] stays on host")
        expect(page("HTTP/1.1 302 Found\r\nLocation: login\r\n\r\n"), "a bare relative path stays on host")
        expect(!page("HTTP/1.1 302 Found\r\nLocation: https://accounts.example.com/\r\n\r\n"), "a redirect off-host is not a page")
        expect(!page("HTTP/1.1 302 Found\r\nLocation: //evil.example/\r\n\r\n"), "a scheme-relative redirect is off-host")
        expect(!page("HTTP/1.1 302 Found\r\nLocation: javascript:alert(1)\r\n\r\n"), "a non-http redirect is not a page")
        expect(!page("HTTP/1.1 302 Found\r\n\r\n"), "a redirect without Location is not a page")
        expect(!page("SSH-2.0-OpenSSH_9.6\r\n"), "a non-HTTP banner is not a page")
        expect(!page(""), "no reply is not a page")
        expect(!page("HTTP/1.1 abc OK\r\n\r\n"), "a malformed status line is not a page")

        // Section table (rule order: system, page, gateway names, ports, jobs).
        let rows: [(String, ServiceSection, ServiceSection)] = [
            ("HTML 200 on a port", SectionRules.section(system: false, servesPage: true, names: ["node"], hasPorts: true), .dashboards),
            ("JSON API port", SectionRules.section(system: false, servesPage: false, names: ["uvicorn"], hasPorts: true), .servers),
            ("non-HTTP port", SectionRules.section(system: false, servesPage: false, names: ["postgres"], hasPorts: true), .servers),
            ("UDP-only listener", SectionRules.section(system: false, servesPage: false, names: ["mdns-tool"], hasPorts: true), .servers),
            ("launchd job without a port", SectionRules.section(system: false, servesPage: false, names: ["org.example.backup"], hasPorts: false), .jobs),
            ("Apple job", SectionRules.section(system: true, servesPage: false, names: ["com.apple.botd"], hasPorts: false), .system),
            ("Apple port answering HTML", SectionRules.section(system: true, servesPage: true, names: ["ControlCenter"], hasPorts: true), .system),
            ("gateway label", SectionRules.section(system: false, servesPage: false, names: ["ai.hermes.gateway"], hasPorts: false), .gateways),
            ("telegram process with a port", SectionRules.section(system: false, servesPage: false, names: [nil, "telegram-bot-api"], hasPorts: true), .gateways),
            ("bot in the app name", SectionRules.section(system: false, servesPage: false, names: ["x", nil, "ToolsBot"], hasPorts: true), .gateways),
            ("relay", SectionRules.section(system: false, servesPage: false, names: ["org.example.Relay-Server"], hasPorts: true), .gateways),
            ("a gateway that serves a page is a dashboard", SectionRules.section(system: false, servesPage: true, names: ["gateway"], hasPorts: true), .dashboards),
        ]
        for (name, got, want) in rows { expect(got == want, "section: \(name) → \(want.rawValue) (got \(got.rawValue))") }
        expect(SectionRules.gatewayWords == ["gateway", "bot", "telegram", "relay"], "documented gateway words")

        // Where a port is asked: loopback for wildcard/loopback binds, the
        // bound address otherwise, never a host name or scoped address.
        expect(WebPageProbe.target(address: "*", port: 80)?.host == "127.0.0.1", "* → 127.0.0.1")
        expect(WebPageProbe.target(address: "0.0.0.0", port: 80)?.host == "127.0.0.1", "0.0.0.0 → 127.0.0.1")
        expect(WebPageProbe.target(address: "localhost", port: 80)?.host == "127.0.0.1", "localhost → 127.0.0.1")
        expect(WebPageProbe.target(address: "::", port: 80)?.host == "::1", ":: → ::1")
        expect(WebPageProbe.target(address: "192.168.1.5", port: 80)?.host == "192.168.1.5", "a specific bind is asked on that address")
        expect(WebPageProbe.target(address: "fe80::1%lo0", port: 80) == nil, "scoped addresses are not probed")
        expect(WebPageProbe.target(address: "example.com", port: 80) == nil, "host names are not probed")
        expect(WebPageProbe.target(address: "*", port: 0) == nil, "port 0 is not probed")
        expect(WebPageTarget(host: "::1", port: 5173).url == "http://[::1]:5173/", "IPv6 open address")
        expect(WebPageTarget(host: "127.0.0.1", port: 8080).url == "http://127.0.0.1:8080/", "IPv4 open address")
    }

    static func liveProbe() {
        // HTML, JSON, banner, silent: one connection each, on our own listeners.
        guard let htmlServer = CannedServer(replies: [html]), let jsonServer = CannedServer(replies: [json]),
              let banner = CannedServer(replies: ["SSH-2.0-OpenSSH_9.6\r\n"]), let silent = CannedServer(replies: [nil]) else {
            expect(false, "loopback fixtures could not listen"); return
        }
        let timeout: TimeInterval = 0.5
        expect(WebPageProbe.servesPage(WebPageTarget(host: "127.0.0.1", port: htmlServer.port), timeout: timeout), "live HTML port is a page")
        expect(!WebPageProbe.servesPage(WebPageTarget(host: "127.0.0.1", port: jsonServer.port), timeout: timeout), "live JSON port is not a page")
        expect(!WebPageProbe.servesPage(WebPageTarget(host: "127.0.0.1", port: banner.port), timeout: timeout), "live non-HTTP port is not a page")
        let start = Date()
        expect(!WebPageProbe.servesPage(WebPageTarget(host: "127.0.0.1", port: silent.port), timeout: timeout), "a silent port is not a page")
        let waited = Date().timeIntervalSince(start)
        expect(waited < timeout + 0.3, "a silent port costs at most the deadline (took \(waited))")
        let request = htmlServer.requests.first ?? ""
        expect(request.hasPrefix("GET / HTTP/1.0\r\n") && request.contains("Host: 127.0.0.1:\(htmlServer.port)\r\n")
               && request.contains("Connection: close"), "one plain GET / with the loopback Host")
        expect(!request.contains("Cookie") && !request.contains("Authorization"), "no credentials are sent")

        // A closed port: refused at once.
        var closedPort = 0
        if let gone = CannedServer(replies: []) { closedPort = gone.port }
        usleep(50_000)
        let refusedStart = Date()
        expect(!WebPageProbe.servesPage(WebPageTarget(host: "127.0.0.1", port: closedPort), timeout: timeout), "a closed port is not a page")
        expect(Date().timeIntervalSince(refusedStart) < 0.3, "a refused port answers at once")

        // At most one request per port per scan, ports in parallel.
        guard let a = CannedServer(replies: [html, html]), let b = CannedServer(replies: [json, json]),
              let c = CannedServer(replies: [nil, nil]) else { expect(false, "fixtures"); return }
        let targets = [WebPageTarget(host: "127.0.0.1", port: a.port), WebPageTarget(host: "::1", port: a.port),
                       WebPageTarget(host: "127.0.0.1", port: b.port), WebPageTarget(host: "127.0.0.1", port: c.port),
                       WebPageTarget(host: "127.0.0.1", port: a.port)]
        let parallelStart = Date()
        let pages = WebPageProbe.pages(targets, timeout: timeout)
        let parallel = Date().timeIntervalSince(parallelStart)
        usleep(100_000)
        expect(pages == [a.port: "http://127.0.0.1:\(a.port)/"], "only the HTML port is a page, on the first-listed address")
        expect(a.accepted == 1 && b.accepted == 1 && c.accepted == 1, "each port was asked exactly once (\(a.accepted), \(b.accepted), \(c.accepted))")
        expect(parallel < 2 * timeout, "ports are asked in parallel (took \(parallel))")

        var asked: [WebPageTarget] = []
        let lock = NSLock()
        let many = (1...100).map { WebPageTarget(host: "127.0.0.1", port: 20_000 + $0) }
        _ = WebPageProbe.pages(many, timeout: 0.01) { target, _ in lock.lock(); asked.append(target); lock.unlock(); return false }
        expect(asked.count == WebPageProbe.maximumPorts, "a scan sends at most \(WebPageProbe.maximumPorts) requests (sent \(asked.count))")
        expect(WebPageProbe.pages([], timeout: 0.01) { _, _ in true }.isEmpty, "no ports, no requests")
    }

    /// A dashboard answer belongs to the endpoint that was asked, not to every
    /// listener that shares its port (review pass 1, finding 1).
    static func endpointIdentity() {
        typealias Endpoints = [(address: String, port: Int)]
        func url(_ endpoints: Endpoints, _ pages: [Int: String]) -> String? { WebPageProbe.pageURL(endpoints: endpoints, pages: pages) }

        // Byte-level controls: only the asked address claims the page.
        let loopback = [8080: "http://127.0.0.1:8080/"]
        expect(url([("127.0.0.1", 8080)], loopback) == "http://127.0.0.1:8080/", "control: the loopback listener that was asked is the dashboard")
        expect(url([("*", 8080)], loopback) == "http://127.0.0.1:8080/" && url([("0.0.0.0", 8080)], loopback) == "http://127.0.0.1:8080/",
               "control: a wildcard listener is reached on the loopback, so it is the dashboard")
        expect(url([("127.0.0.2", 8080)], loopback) == nil, "a same-port listener on another address was not asked")
        expect(url([("192.168.1.5", 8080)], loopback) == nil, "a LAN-address listener on the same port was not asked")
        expect(url([("::1", 8080)], loopback) == nil && url([("::", 8080)], loopback) == nil, "an IPv6 listener on the same port was not asked")
        expect(url([("127.0.0.1", 9090)], loopback) == nil, "another port is not a dashboard")
        expect(url([("127.0.0.1", 9090), ("127.0.0.1", 8080)], loopback) == "http://127.0.0.1:8080/", "a row with two ports takes the one that was asked")
        expect(url([("127.0.0.2", 8080), ("127.0.0.1", 8080)], loopback) == "http://127.0.0.1:8080/", "a row that owns the asked endpoint keeps it")
        let specific = [8080: "http://192.168.1.5:8080/"]
        expect(url([("192.168.1.5", 8080)], specific) == "http://192.168.1.5:8080/", "a specific bind that was asked opens there")
        expect(url([("*", 8080)], specific) == nil && url([("127.0.0.1", 8080)], specific) == nil, "other binds on that port do not borrow the answer")
        let v6 = [5173: "http://[::1]:5173/"]
        expect(url([("::1", 5173)], v6) == "http://[::1]:5173/" && url([("::", 5173)], v6) == "http://[::1]:5173/", "IPv6 loopback and wildcard share the ::1 answer")
        expect(url([("127.0.0.1", 5173)], v6) == nil, "an IPv4 listener does not borrow an IPv6 answer")
        expect(url([], loopback) == nil && url([("127.0.0.1", 8080)], [:]) == nil, "no endpoints or no answers: no page")

        // Live replay on this test's own listeners: HTML on 127.0.0.1:P and an
        // API on 127.0.0.2:P (the second needs the whole 127/8 on the loopback;
        // where it cannot bind, this part is skipped).
        guard let pageServer = CannedServer(replies: [html, html, html]) else { expect(false, "loopback fixture could not listen"); return }
        let p = pageServer.port
        if let api = CannedServer(replies: [json, json, json], address: "127.0.0.2", port: p) {
            let ordered = [WebPageTarget(host: "127.0.0.1", port: p), WebPageTarget(host: "127.0.0.2", port: p)]
            let pages = WebPageProbe.pages(ordered, timeout: 0.5) // the app lists the loopback first
            usleep(100_000)
            expect(pages == [p: "http://127.0.0.1:\(p)/"], "HTML on .1 and API on .2: one answer, for .1")
            expect(pageServer.accepted == 1 && api.accepted == 0, "the port is asked once, on .1 only (asked \(pageServer.accepted)/\(api.accepted))")
            expect(url([("127.0.0.1", p)], pages) == "http://127.0.0.1:\(p)/", "the HTML listener is the dashboard and opens itself")
            expect(url([("127.0.0.2", p)], pages) == nil, "the API listener on the same port is neither a dashboard nor opened at .1")
        }
        // The API-only negative control stays a server, and an API asked
        // first hides nothing it was not asked about.
        if let api = CannedServer(replies: [json, json]), let page = CannedServer(replies: [html, html], address: "127.0.0.2", port: api.port) {
            let ordered = [WebPageTarget(host: "127.0.0.1", port: api.port), WebPageTarget(host: "127.0.0.2", port: api.port)]
            let pages = WebPageProbe.pages(ordered, timeout: 0.5)
            usleep(100_000)
            expect(pages.isEmpty && api.accepted == 1 && page.accepted == 0, "API on .1 asked first: no dashboard, still one request per port")
            expect(url([("127.0.0.1", api.port)], pages) == nil && url([("127.0.0.2", api.port)], pages) == nil, "neither listener is called a dashboard")
        }
    }

    static func layout() {
        let favorites: Set<String> = ["scan:port-7777-visualizer", "item:org.example.bot"]
        let items = [
            AutomaticItemInput(id: "org.example.bot", name: "Bot", names: ["Bot", "org.example.telegram"], port: nil, match: nil),
            AutomaticItemInput(id: "org.example.api", name: "API", names: ["API"], port: 8000, match: nil),
            AutomaticItemInput(id: "org.example.cron", name: "Cron", names: ["Cron"], port: nil, match: nil),
            AutomaticItemInput(id: "scan.port-3000-node", name: "Web UI", hidden: false, names: ["Web UI"], port: 3000,
                               match: (.dashboards, "http://127.0.0.1:3000/")),
            AutomaticItemInput(id: "org.example.hidden", name: "Hidden", hidden: true, names: ["Hidden"], port: 9),
        ]
        let scans = [
            AutomaticScanInput(key: "port-7777-visualizer", name: "Visualizer", section: .dashboards, firstPort: 7777, pageURL: "http://127.0.0.1:7777/"),
            AutomaticScanInput(key: "port-3000-node", name: "node", section: .dashboards, firstPort: 3000, pageURL: "http://127.0.0.1:3000/", inList: true),
            AutomaticScanInput(key: "port-8081-telegram-bot-api", name: "telegram-bot-api", section: .gateways, firstPort: 8081),
            AutomaticScanInput(key: "job-com-apple-x", name: "com.apple.x", section: .system),
            AutomaticScanInput(key: "port-5432-postgres", name: "postgres", section: .servers, hidden: true, firstPort: 5432),
        ]
        let entries = AutomaticLayout.entries(items: items, scans: scans, favorites: favorites)
        expect(!entries.contains { $0.ref == .scan("port-3000-node") }, "a scan row already in the list is shown once, as the item")
        let web = entries.first { $0.ref == .item("scan.port-3000-node") }
        expect(web?.section == .dashboards && web?.pageURL == "http://127.0.0.1:3000/", "an item takes its scan row's section and Open address")
        expect(entries.first { $0.ref == .item("org.example.api") }?.section == .servers, "an unmatched item with a port is a server")
        expect(entries.first { $0.ref == .item("org.example.cron") }?.section == .jobs, "an unmatched item without a port is a background job")
        expect(entries.first { $0.ref == .item("org.example.bot") }?.section == .gateways, "an item's own names follow the gateway rule")

        let groups = AutomaticLayout.groups(entries, showHidden: false)
        expect(groups.map { $0.section?.rawValue ?? "favorites" } == ["favorites", "dashboards", "gateways", "servers", "jobs", "system"],
               "Favorites on top, then the sections in order (got \(groups.map { $0.section?.rawValue ?? "favorites" }))")
        expect(groups[0].entries.map(\.name) == ["Bot", "Visualizer"], "favorites from the list and the scan, by name")
        expect(!groups.dropFirst().contains { $0.entries.contains(where: \.favorite) }, "a favorite is shown once, in Favorites")
        expect(!groups.flatMap(\.entries).contains(where: \.hidden), "hidden rows are left out by default")
        let all = AutomaticLayout.groups(entries, showHidden: true)
        expect(all.flatMap(\.entries).filter(\.hidden).count == 2, "Show hidden brings them back")
        expect(groups.last?.section == .system && groups.last?.entries.count == 1, "System is kept (the view collapses it)")
        expect(AutomaticLayout.groups([], showHidden: true).isEmpty, "nothing found: no groups")
        let twins = AutomaticLayout.sorted([
            AutomaticEntry(ref: .scan("b"), name: "x", section: .servers, firstPort: 9),
            AutomaticEntry(ref: .scan("a"), name: "x", section: .servers, firstPort: 9),
            AutomaticEntry(ref: .scan("c"), name: "x", section: .servers, firstPort: 1),
        ])
        expect(twins.map(\.ref) == [.scan("c"), .scan("a"), .scan("b")], "equal names sort by port then identity (stable across scans)")
    }

    static func coordinator(timers: FakeTimers, log: WorkLog, statusEnabled: Bool = true) -> RefreshCoordinator {
        RefreshCoordinator(timers: timers, now: { Date(timeIntervalSince1970: timers.now) },
                           statusInterval: 2, statusTolerance: 0.5, statusEnabled: statusEnabled,
                           startScan: { log.scans += 1 }, statusTick: { log.ticks += 1 }, statusAll: { log.statusAll += 1 })
    }

    static func refreshPolicy() {
        // Idle: closed, auto-refresh off → no timer, no scan, no probe for a day.
        do {
            let timers = FakeTimers(), log = WorkLog()
            let c = coordinator(timers: timers, log: log)
            c.setAutoRefresh(.off)
            timers.advance(by: 24 * 60 * 60)
            expect(timers.handles.isEmpty && timers.fired == 0, "idle: no timer is ever scheduled")
            expect(log.scans == 0 && log.ticks == 0 && log.statusAll == 0, "idle: no scan or status probe in 24 h")
            expect(!c.watching, "idle: due-only status passes are refused")
        }
        // Open: one status pass and one background scan; the tick only while open.
        do {
            let timers = FakeTimers(), log = WorkLog()
            let c = coordinator(timers: timers, log: log)
            c.opened(.popover)
            expect(log.statusAll == 1 && log.scans == 1 && c.scanInFlight, "open: one status pass and one scan, started not awaited")
            c.opened(.window)
            expect(log.scans == 1, "a second surface while a scan runs starts no second scan")
            timers.advance(by: 10)
            expect(log.ticks == 5, "the status tick runs every 2 s while open (got \(log.ticks))")
            c.scanFinished(at: Date(timeIntervalSince1970: timers.now))
            c.closed(.popover)
            expect(c.statusTimerScheduled, "still open in the window")
            c.closed(.window)
            expect(!c.statusTimerScheduled && timers.active.isEmpty, "closing everything cancels the tick")
            let ticks = log.ticks
            timers.advance(by: 60 * 60)
            expect(log.ticks == ticks && log.scans == 1, "closed: nothing runs for an hour")
            c.opened(.popover)
            expect(log.scans == 2 && log.statusAll == 3, "reopening an hour later scans again")
            c.scanFinished(at: Date(timeIntervalSince1970: timers.now))
            c.closed(.popover)
            timers.advance(by: 5)
            c.opened(.popover)
            expect(log.scans == 2 && log.statusAll == 4, "reopening within 10 s reuses the last scan (status still checked)")
            c.refreshNow()
            expect(log.scans == 3, "Refresh always scans")
            c.refreshNow()
            expect(log.scans == 3, "but never two at once")
            c.closed(.popover)
        }
        // Refresh automatically: scans at the interval even while closed.
        do {
            let timers = FakeTimers(), log = WorkLog()
            let c = coordinator(timers: timers, log: log)
            c.setAutoRefresh(.every5m)
            expect(timers.active.count == 1 && timers.active[0].interval == 300, "auto-refresh: one 5 min timer")
            for _ in 0..<3 {
                timers.advance(by: 300)
                c.scanFinished(at: Date(timeIntervalSince1970: timers.now))
            }
            expect(log.scans == 3 && log.statusAll == 3 && log.ticks == 0, "three scans in 15 min while closed, no 2 s tick")
            c.setAutoRefresh(.every6h)
            expect(timers.active.count == 1 && timers.active[0].interval == 6 * 3600, "changing the interval replaces the timer")
            c.setAutoRefresh(.off)
            expect(timers.active.isEmpty, "off cancels it")
            timers.advance(by: 24 * 3600)
            expect(log.scans == 3, "and nothing runs afterwards")
            expect(AutoRefresh.allCases.map(\.rawValue) == ["off", "5m", "15m", "1h", "6h"], "auto-refresh values")
            expect(AutoRefresh.allCases.compactMap(\.interval) == [300, 900, 3600, 21600], "auto-refresh intervals")
        }
        // Fixture owners without status probes never schedule the tick.
        do {
            let timers = FakeTimers(), log = WorkLog()
            let c = coordinator(timers: timers, log: log, statusEnabled: false)
            c.opened(.window)
            expect(timers.handles.isEmpty && log.scans == 1, "no status tick without probes; the scan still runs")
        }
        // Defaults: a missing or foreign stored value reads as off.
        let defaults = MemoryDefaults()
        expect(AutoRefresh.load(from: defaults) == .off, "auto-refresh is off by default")
        defaults.set("2m", forKey: AutoRefresh.defaultsKey)
        expect(AutoRefresh.load(from: defaults) == .off, "an unknown stored value reads as off")
        defaults.set("1h", forKey: AutoRefresh.defaultsKey)
        expect(AutoRefresh.load(from: defaults) == .every1h, "a stored interval is kept")
    }

    static func main() {
        classification()
        liveProbe()
        endpointIdentity()
        layout()
        refreshPolicy()
        if !failures.isEmpty {
            print("AutomaticSectionsTests: FAIL (\(failures.count) of \(checks))")
            exit(1)
        }
        print("AutomaticSectionsTests: PASS (\(checks) checks)")
    }
}
