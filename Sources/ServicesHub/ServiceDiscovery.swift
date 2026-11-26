import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A deliberately narrow, read-only inventory. It never reads environment values or
/// process arguments, and it only invokes fixed system tools with fixed argv.
enum DiscoveryClassification: String, Codable, CaseIterable {
    case manageable
    case potentiallyImportable = "potentially_importable"
    case observationOnly = "observation_only"
    case protectedSystem = "protected_system"

    var displayName: String {
        switch self {
        case .manageable: return "Manageable"
        case .potentiallyImportable: return "Potentially importable"
        case .observationOnly: return "Observation only"
        case .protectedSystem: return "Protected / system"
        }
    }
}

/// How the scan sheet and CLI group what they found. Ports first: a web
/// dashboard or local server is what the owner recognises at a glance.
enum DiscoveryGroup: String, Codable, CaseIterable {
    case web
    case bots
    case other

    var displayName: String {
        switch self {
        case .web: return "Web dashboards & servers"
        case .bots: return "Bots & gateways"
        case .other: return "Other"
        }
    }
}

/// One listening socket: protocol, local bind address and port.
struct DiscoveredEndpoint: Codable, Hashable {
    let proto: String
    let address: String
    let port: Int

    /// `127.0.0.1:8080`, `[::1]:5173`, `*:7000`.
    var label: String {
        address.contains(":") ? "[\(address)]:\(port)" : "\(address):\(port)"
    }

    var isLoopback: Bool { ["127.0.0.1", "::1", "localhost"].contains(address) }

    /// Bound to every address of this Mac: it owns its port on all of them (#32).
    var isWildcard: Bool { ["*", "0.0.0.0", "::"].contains(address) }

    /// What the rows show: `127.0.0.2:8080`, `[::1]:5173`; a wildcard bind
    /// (all addresses) shows the port alone, `:8080` (#32).
    var displayLabel: String { isWildcard ? ":\(port)" : label }
}

struct DiscoveredService: Codable, Identifiable, Hashable {
    /// Stable key across rescans (a PID is not): `launchd-<label>` for a job,
    /// `port-<port>-<process>` / `udp-<port>-<process>` for a plain listener.
    /// A TCP listener bound to one address carries it (#32):
    /// `port-<port>-<address>-<process>`, `port-8080-127-0-0-2-python3`.
    /// Always a conservative public token (`^[a-z][a-z0-9-]{0,31}$`).
    let id: String
    /// Suggested display name: the app's name, else the launchd label, else
    /// the executable basename. The user's rename is applied by the app.
    let name: String
    let source: String
    let classification: DiscoveryClassification
    let reason: String
    var group: DiscoveryGroup = .other
    /// Apple/system: hidden unless the user turns on "Show system".
    var system: Bool = false
    var endpoints: [DiscoveredEndpoint] = []
    var pid: Int? = nil
    /// Executable basename only, never a path or argv.
    var process: String? = nil
    /// The enclosing `.app` bundle's name, when the executable lives in one.
    var app: String? = nil
    var launchdLabel: String? = nil
    /// The automatic view's section (#28, `SectionRules`).
    var section: ServiceSection = .jobs
    /// Set when a TCP port answered `GET /` with a web page: the address the
    /// row's Open link uses (`http://127.0.0.1:<port>/` or the bound address).
    var pageURL: String? = nil

    init(id: String, name: String, source: String, classification: DiscoveryClassification, reason: String,
         group: DiscoveryGroup = .other, system: Bool = false, endpoints: [DiscoveredEndpoint] = [],
         pid: Int? = nil, process: String? = nil, app: String? = nil, launchdLabel: String? = nil,
         section: ServiceSection? = nil, pageURL: String? = nil) {
        self.id = id
        self.name = name
        self.source = source
        self.classification = classification
        self.reason = reason
        self.group = group
        self.system = system
        self.endpoints = endpoints
        self.pid = pid
        self.process = process
        self.app = app
        self.launchdLabel = launchdLabel
        self.pageURL = pageURL
        self.section = section ?? SectionRules.section(system: system, servesPage: pageURL != nil,
                                                       names: [name, process, app, launchdLabel],
                                                       hasPorts: !endpoints.isEmpty)
    }

    // Additive fields stay optional on read: an older v1 payload still decodes.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        source = try c.decode(String.self, forKey: .source)
        classification = try c.decode(DiscoveryClassification.self, forKey: .classification)
        reason = try c.decode(String.self, forKey: .reason)
        group = try c.decodeIfPresent(DiscoveryGroup.self, forKey: .group) ?? .other
        system = try c.decodeIfPresent(Bool.self, forKey: .system) ?? false
        endpoints = try c.decodeIfPresent([DiscoveredEndpoint].self, forKey: .endpoints) ?? []
        pid = try c.decodeIfPresent(Int.self, forKey: .pid)
        process = try c.decodeIfPresent(String.self, forKey: .process)
        app = try c.decodeIfPresent(String.self, forKey: .app)
        launchdLabel = try c.decodeIfPresent(String.self, forKey: .launchdLabel)
        pageURL = try c.decodeIfPresent(String.self, forKey: .pageURL)
        section = try c.decodeIfPresent(ServiceSection.self, forKey: .section)
            ?? SectionRules.section(system: system, servesPage: pageURL != nil,
                                    names: [name, process, app, launchdLabel], hasPorts: !endpoints.isEmpty)
    }

    var ports: [Int] { Array(Set(endpoints.map(\.port))).sorted() }
    var tcpEndpoints: [DiscoveredEndpoint] { endpoints.filter { $0.proto == "tcp" } }
    /// The port a monitored item health-checks: the lowest TCP port.
    var primaryTCP: DiscoveredEndpoint? { tcpEndpoints.min { $0.port < $1.port } }
}

struct DiscoveryToolOutput: Equatable {
    let stdout: String
    let succeeded: Bool
}

protocol DiscoveryCommandRunning {
    func run(executable: String, arguments: [String], timeout: TimeInterval, maximumOutputBytes: Int) -> DiscoveryToolOutput
}

// The macOS helpers (posix_spawn, kqueue, proc_pidpath). The Linux CLI (#28
// phase 3) builds the rest of this file with SwiftPM and brings its own runner.
#if canImport(Darwin)
/// Process runner used only after an explicit scan request. The completion, time and
/// output caps ensure inaccessible or noisy system tools fail closed as empty sources.
final class BoundedDiscoveryCommandRunner: DiscoveryCommandRunning {
    func run(executable: String, arguments: [String], timeout: TimeInterval, maximumOutputBytes: Int) -> DiscoveryToolOutput {
        guard let data = BoundedProcessRunner.output(
            executable: URL(fileURLWithPath: executable), arguments: arguments,
            timeout: timeout, maxBytes: maximumOutputBytes
        ) else { return DiscoveryToolOutput(stdout: "", succeeded: false) }
        return DiscoveryToolOutput(stdout: String(decoding: data, as: UTF8.self), succeeded: true)
    }
}

/// Shared by discovery and lifecycle PID discovery. A single capped pipe reader,
/// process-group deadline and reap path prevents divergent subprocess safety rules.
enum BoundedProcessRunner {
    /// True when `status` (a raw `waitpid` status) is a normal exit with one
    /// of `accepted` codes; a signal or any other code is a failure.
    static func exitedCleanly(_ status: Int32, accepted: Set<Int32>) -> Bool {
        (status & 0x7f) == 0 && accepted.contains((status >> 8) & 0xff)
    }

    /// `acceptedExitCodes` lets a tool whose "nothing found" answer is a
    /// non-zero exit (lsof exits 1 when no process matches) be told apart
    /// from a helper that failed or ran past its deadline (nil).
    static func output(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval = 0.5,
        maxBytes: Int = 64 * 1_024,
        acceptedExitCodes: Set<Int32> = [0],
        onLaunch: ((pid_t) -> Void)? = nil,
        onBufferedBytes: ((Int) -> Void)? = nil,
        onWait: (() -> Void)? = nil
    ) -> Data? {
        guard maxBytes >= 0 else { return nil }
        var descriptors: [Int32] = [0, 0]
        guard pipe(&descriptors) == 0 else { return nil }
        let readFD = descriptors[0]
        let writeFD = descriptors[1]
        let nullFD = open("/dev/null", O_WRONLY)
        guard nullFD >= 0, fcntl(readFD, F_SETFL, O_NONBLOCK) != -1 else {
            close(readFD)
            close(writeFD)
            if nullFD >= 0 { close(nullFD) }
            return nil
        }

        var actions: posix_spawn_file_actions_t? = nil
        var attributes: posix_spawnattr_t? = nil
        guard posix_spawn_file_actions_init(&actions) == 0,
              posix_spawnattr_init(&attributes) == 0 else {
            if actions != nil { posix_spawn_file_actions_destroy(&actions) }
            if attributes != nil { posix_spawnattr_destroy(&attributes) }
            close(readFD)
            close(writeFD)
            close(nullFD)
            return nil
        }
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }

        guard posix_spawn_file_actions_adddup2(&actions, writeFD, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, nullFD, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, readFD) == 0,
              posix_spawn_file_actions_addclose(&actions, writeFD) == 0,
              posix_spawn_file_actions_addclose(&actions, nullFD) == 0,
              posix_spawnattr_setflags(
                &attributes,
                Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
              ) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else {
            close(readFD)
            close(writeFD)
            close(nullFD)
            return nil
        }

        let executablePath = executable.path
        var argv = ([executablePath] + arguments).map { strdup($0) }
        argv.append(nil)
        defer {
            for case let pointer? in argv { free(pointer) }
        }

        var pid: pid_t = 0
        let spawnResult = executablePath.withCString { path in
            argv.withUnsafeMutableBufferPointer { buffer in
                posix_spawn(&pid, path, &actions, &attributes, buffer.baseAddress!, environ)
            }
        }
        close(writeFD)
        close(nullFD)
        guard spawnResult == 0, pid > 0 else {
            close(readFD)
            return nil
        }
        launches.increment()
        onLaunch?(pid)

        // Sleep until the helper can make progress (output, EOF, exit) or
        // the deadline, never on a fixed short period (#20).
        let events = HelperEvents(readFD: readFD, pid: pid)
        let deadline = Date().addingTimeInterval(timeout)
        var data = Data()
        var rejected = false
        var reachedEOF = false
        var directReaped = false
        var waitStatus: Int32 = 0
        var buffer = [UInt8](repeating: 0, count: 4_096)

        while !rejected && !(reachedEOF && directReaped) {
            if Date() >= deadline {
                rejected = true
                break
            }
            var progressed = false
            if !reachedEOF {
                let remaining = maxBytes - data.count
                let request = min(buffer.count, max(remaining + 1, 1))
                let count = read(readFD, &buffer, request)
                if count > 0 {
                    progressed = true
                    if count > remaining {
                        rejected = true
                    } else {
                        data.append(contentsOf: buffer.prefix(count))
                        onBufferedBytes?(data.count)
                    }
                } else if count == 0 {
                    progressed = true
                    reachedEOF = true
                    // A pipe at EOF stays readable: stop waking on it.
                    events.stopWatchingPipe()
                } else if errno != EAGAIN && errno != EWOULDBLOCK {
                    rejected = true
                }
            }
            if !directReaped {
                let waited = waitpid(pid, &waitStatus, WNOHANG)
                if waited == pid {
                    progressed = true
                    directReaped = true
                } else if waited == -1 {
                    rejected = true
                }
            }
            if !progressed && !rejected {
                onWait?()
                events.wait(until: deadline)
            }
        }

        if !rejected,
           reachedEOF,
           directReaped,
           exitedCleanly(waitStatus, accepted: acceptedExitCodes),
           !helperGroupIsGone(pid) {
            rejected = true
        }
        if rejected || !exitedCleanly(waitStatus, accepted: acceptedExitCodes) {
            terminateHelperGroup(pid, directReaped: &directReaped, waitStatus: &waitStatus)
        }
        close(readFD)
        guard !rejected,
              reachedEOF,
              directReaped,
              exitedCleanly(waitStatus, accepted: acceptedExitCodes),
              helperGroupIsGone(pid)
        else { return nil }
        return data
    }

    private static func terminateHelperGroup(
        _ group: pid_t,
        directReaped: inout Bool,
        waitStatus: inout Int32
    ) {
        _ = kill(-group, SIGTERM)
        let termDeadline = Date().addingTimeInterval(0.1)
        while Date() < termDeadline {
            if !directReaped {
                let waited = waitpid(group, &waitStatus, WNOHANG)
                if waited == group || (waited == -1 && errno == ECHILD) { directReaped = true }
            }
            if helperGroupIsGone(group) && directReaped { return }
            Thread.sleep(forTimeInterval: 0.002)
        }

        _ = kill(-group, SIGKILL)
        if !directReaped {
            while waitpid(group, &waitStatus, 0) == -1 && errno == EINTR {}
            directReaped = true
        }
        let killDeadline = Date().addingTimeInterval(0.5)
        while !helperGroupIsGone(group) && Date() < killDeadline {
            Thread.sleep(forTimeInterval: 0.002)
        }
    }

    private static func helperGroupIsGone(_ group: pid_t) -> Bool {
        errno = 0
        return kill(-group, 0) == -1 && errno == ESRCH
    }

    /// Helpers launched so far in this process. Tests count the spawns one
    /// status probe costs; nothing else reads it.
    static var launchCount: Int { launches.value }
    private static let launches = LaunchCounter()

    private final class LaunchCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        func increment() { lock.lock(); count += 1; lock.unlock() }
    }

    /// One kqueue for one helper: its output pipe (readable or EOF) and its
    /// exit. `wait(until:)` sleeps until one of them fires or the deadline,
    /// so a helper that runs 300 ms costs a few wakeups instead of the ~150
    /// a fixed 2 ms poll took. If a filter cannot be attached, or the exit
    /// event was already delivered, waits are capped at `fallbackWait`: a
    /// lost event can delay the reap a little, never hang it past the deadline.
    private final class HelperEvents {
        static let fallbackWait: TimeInterval = 0.02
        /// `released`: dropped at EOF. `unwatched`: never attached. `stuck`:
        /// at EOF but the filter could not be removed, so it would fire at once.
        private enum PipeWatch { case watched, released, unwatched, stuck }
        private let queue: Int32
        private let readFD: Int32
        private var pipe = PipeWatch.unwatched
        private var exitWatched = false

        /// In Swift `kevent` is both the C struct and the C function, so a
        /// plain `kevent(...)` call resolves to the struct initialiser. A
        /// function-typed binding is the unambiguous way to call it.
        private static let sysKevent: @convention(c) (Int32, UnsafePointer<kevent>?, Int32, UnsafeMutablePointer<kevent>?, Int32, UnsafePointer<timespec>?) -> Int32 = kevent
        private static func event(ident: UInt = 0, filter: Int16 = 0, flags: UInt16 = 0, fflags: UInt32 = 0) -> kevent {
            kevent(ident: ident, filter: filter, flags: flags, fflags: fflags, data: 0, udata: nil)
        }

        init(readFD: Int32, pid: pid_t) {
            self.readFD = readFD
            queue = kqueue()
            guard queue >= 0 else { return }
            if change(UInt(readFD), filter: EVFILT_READ, flags: EV_ADD) { pipe = .watched }
            // Registered right after the spawn: an exit after this point
            // fires the event; an exit before it left a zombie that the
            // caller's next `waitpid(WNOHANG)` reaps before any wait.
            exitWatched = change(UInt(pid), filter: EVFILT_PROC, flags: EV_ADD | EV_ONESHOT, fflags: UInt32(NOTE_EXIT))
        }

        deinit { if queue >= 0 { close(queue) } }

        func stopWatchingPipe() {
            guard pipe == .watched else { return }
            pipe = change(UInt(readFD), filter: EVFILT_READ, flags: EV_DELETE) ? .released : .stuck
        }

        func wait(until deadline: Date) {
            var remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return }
            // Without the exit event nothing may wake us once the helper is
            // reapable; with an unwatched pipe, unread output could stall it.
            if queue < 0 || !exitWatched || pipe == .unwatched {
                remaining = min(remaining, Self.fallbackWait)
            }
            guard queue >= 0, pipe != .stuck else { Thread.sleep(forTimeInterval: min(remaining, Self.fallbackWait)); return }
            let seconds = remaining.rounded(.down)
            var timeout = timespec(tv_sec: Int(seconds), tv_nsec: Int((remaining - seconds) * 1_000_000_000))
            // `[kevent](...)` in expression position also resolves to the
            // function; a type annotation names the struct unambiguously.
            var fired: [kevent] = Array(repeating: Self.event(), count: 2)
            let count = Self.sysKevent(queue, nil, 0, &fired, Int32(fired.count), &timeout)
            guard count >= 0 else {
                // EINTR: the caller loops and re-checks. Any other error
                // must not turn into a spin.
                if errno != EINTR { Thread.sleep(forTimeInterval: min(remaining, Self.fallbackWait)) }
                return
            }
            // One-shot: the exit event is delivered once. If the helper is
            // not reapable yet, later waits nap instead of sleeping on.
            if fired.prefix(Int(count)).contains(where: { $0.filter == Int16(EVFILT_PROC) }) { exitWatched = false }
        }

        private func change(_ ident: UInt, filter: Int32, flags: Int32, fflags: UInt32 = 0) -> Bool {
            var event = Self.event(ident: ident, filter: Int16(filter), flags: UInt16(flags), fflags: fflags)
            return Self.sysKevent(queue, &event, 1, nil, 0, nil) == 0
        }
    }
}
#endif

/// Read-only process facts for attribution: the executable path (reduced to a
/// basename and an app name before it leaves the scanner) and the parent PID.
protocol DiscoveryProcessInspecting {
    func executablePath(_ pid: Int32) -> String?
    func parentPID(_ pid: Int32) -> Int32?
}

#if canImport(Darwin)
struct LiveDiscoveryProcessInspector: DiscoveryProcessInspecting {
    func executablePath(_ pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        // PROC_PIDPATHINFO_MAXSIZE (4 * MAXPATHLEN) is not imported into Swift.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    func parentPID(_ pid: Int32) -> Int32? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(info.pbi_ppid)
    }
}
#else
/// Linux (#28 phase 3): the same two facts from `/proc`. The kernel refuses
/// `/proc/<pid>/exe` for another user's process, like `proc_pidpath` on macOS.
struct LiveDiscoveryProcessInspector: DiscoveryProcessInspecting {
    var procRoot = "/proc"

    func executablePath(_ pid: Int32) -> String? {
        guard pid > 0, let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "\(procRoot)/\(pid)/exe"),
              path.hasPrefix("/") else { return nil }
        // A replaced binary reads `/usr/bin/x (deleted)`.
        return path.hasSuffix(" (deleted)") ? String(path.dropLast(" (deleted)".count)) : path
    }

    func parentPID(_ pid: Int32) -> Int32? {
        guard pid > 0, let stat = try? String(contentsOfFile: "\(procRoot)/\(pid)/stat", encoding: .utf8) else { return nil }
        return Self.parentPID(stat: stat)
    }

    /// `pid (comm) state ppid …`: the command may hold spaces and `)`, so
    /// fields are counted after the LAST `)`.
    static func parentPID(stat: String) -> Int32? {
        guard let close = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        guard fields.count >= 2, let ppid = Int32(fields[1]), ppid >= 0 else { return nil }
        return ppid
    }
}
#endif

struct ServiceDiscoveryScanner {
    static let schemaVersion = 1
    static let product = "services-hub"
    static let maximumResults = 400
    static let commandTimeout: TimeInterval = 2
    static let maximumOutputBytes = 256 * 1024
    /// UDP sockets bound in the ephemeral range are client traffic (QUIC, DNS),
    /// not services; only lower UDP ports are listed.
    static let ephemeralPortFloor = 49_152

    let runner: DiscoveryCommandRunning
    let launchAgentNames: () -> [String]
    let inspector: DiscoveryProcessInspecting
    /// Per-helper deadline. The CLI path shortens it so three helpers plus the
    /// main-actor hop fit the control socket's three-second connection budget.
    var timeout: TimeInterval = ServiceDiscoveryScanner.commandTimeout
    /// Per-port deadline of the dashboard check (`WebPageProbe`); nil sends no
    /// request at all (fixture scanners). `live()` turns it on.
    var pageProbeTimeout: TimeInterval? = nil
    var pageProbe: (WebPageTarget, TimeInterval) -> Bool = WebPageProbe.servesPage

    init(runner: DiscoveryCommandRunning, launchAgentNames: @escaping () -> [String],
         inspector: DiscoveryProcessInspecting = LiveDiscoveryProcessInspector()) {
        self.runner = runner
        self.launchAgentNames = launchAgentNames
        self.inspector = inspector
    }

    #if canImport(Darwin)
    static func live() -> ServiceDiscoveryScanner {
        var scanner = ServiceDiscoveryScanner(
            runner: BoundedDiscoveryCommandRunner(),
            launchAgentNames: {
                let directory = ("~/Library/LaunchAgents" as NSString).expandingTildeInPath
                return (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
            }
        )
        scanner.pageProbeTimeout = WebPageProbe.timeout
        return scanner
    }
    #endif

    /// Listening ports first (TCP, then non-ephemeral UDP), attributed to their
    /// process, app and launchd job; then user launchd jobs that hold no port.
    /// Every row is kept, system ones flagged: the UI hides them by default.
    func scan() -> [DiscoveredService] {
        // GUI apps run as per-launch `application.<bundle>.<n>.<n>` jobs: not
        // services, and the label changes every launch. Their listeners are
        // still found below and named after the app.
        let jobs = launchdJobs().filter { !$0.label.hasPrefix("application.") }
        var jobByPID: [Int32: String] = [:]
        for job in jobs { if let pid = job.pid { jobByPID[pid] = job.label } }

        var sockets: [Int32: (command: String, endpoints: [DiscoveredEndpoint])] = [:]
        for proto in ["tcp", "udp"] {
            let arguments = proto == "tcp"
                ? ["-nP", "+c", "0", "-iTCP", "-sTCP:LISTEN", "-FpcPn"]
                : ["-nP", "+c", "0", "-iUDP", "-FpcPn"]
            let output = runner.run(executable: "/usr/sbin/lsof", arguments: arguments,
                                    timeout: timeout, maximumOutputBytes: Self.maximumOutputBytes)
            guard output.succeeded else { continue }
            for record in Self.parseLsof(output.stdout, proto: proto) {
                var entry = sockets[record.pid] ?? (record.command, [])
                for endpoint in record.endpoints where !entry.endpoints.contains(endpoint) {
                    entry.endpoints.append(endpoint)
                }
                sockets[record.pid] = entry
            }
        }

        var results: [DiscoveredService] = []
        var attributedLabels = Set<String>()
        for (pid, entry) in sockets.sorted(by: { $0.key < $1.key }) where !entry.endpoints.isEmpty {
            let label = attributedJob(pid, jobs: jobByPID)
            if let label { attributedLabels.insert(label) }
            if let row = listenerRow(pid: pid, command: entry.command, endpoints: entry.endpoints, label: label) {
                results.append(row)
            }
        }
        for job in jobs where !attributedLabels.contains(job.label) {
            if let row = jobRow(job) { results.append(row) }
        }
        let rows = Self.ordered(Self.merged(results)).prefix(Self.maximumResults).map { $0 }
        // One GET / per user TCP port, in parallel; Apple/system rows are not asked.
        let pages = pageProbeTimeout.map { WebPageProbe.pages(Self.pageTargets(rows), timeout: $0, probe: pageProbe) } ?? [:]
        return Self.sectioned(rows, pages: pages)
    }

    /// Every non-system row's TCP ports, loopback binds before wildcard,
    /// IPv6 and specific ones, so `WebPageProbe.pages` asks each port once,
    /// on the loopback whenever it is reachable there.
    static func pageTargets(_ rows: [DiscoveredService]) -> [WebPageTarget] {
        func rank(_ address: String) -> Int {
            switch address {
            case "127.0.0.1", "localhost": return 0
            case "*", "0.0.0.0": return 1
            case "::1": return 2
            case "::": return 3
            default: return 4
            }
        }
        return rows.filter { !$0.system }
            .flatMap(\.tcpEndpoints)
            .sorted { ($0.port, rank($0.address), $0.address) < ($1.port, rank($1.address), $1.address) }
            .compactMap { WebPageProbe.target(address: $0.address, port: $0.port) }
    }

    /// Applies `SectionRules` with the probe's answers (port → the page address
    /// that was actually asked). A row is a dashboard only through an endpoint
    /// whose own probe address is that very address: another listener on the
    /// same port but a different bind was not asked, so it is neither
    /// classified nor opened from this answer.
    static func sectioned(_ rows: [DiscoveredService], pages: [Int: String]) -> [DiscoveredService] {
        rows.map { row in
            var row = row
            row.pageURL = row.system ? nil
                : WebPageProbe.pageURL(endpoints: row.tcpEndpoints.map { ($0.address, $0.port) }, pages: pages)
            row.section = SectionRules.section(system: row.system, servesPage: row.pageURL != nil,
                                               names: [row.name, row.process, row.app, row.launchdLabel],
                                               hasPorts: !row.endpoints.isEmpty)
            return row
        }
    }

    // MARK: - Sources

    struct LaunchdJob: Equatable { let label: String; let pid: Int32? }

    /// `launchctl list` (PID, status, label) plus agent plist NAMES that are not
    /// loaded. Neither plist contents nor launch arguments are read.
    private func launchdJobs() -> [LaunchdJob] {
        var jobs: [LaunchdJob] = []
        var seen = Set<String>()
        let output = runner.run(executable: "/bin/launchctl", arguments: ["list"],
                                timeout: timeout, maximumOutputBytes: Self.maximumOutputBytes)
        if output.succeeded {
            for job in Self.parseLaunchctlList(output.stdout) where seen.insert(job.label).inserted {
                jobs.append(job)
            }
        }
        for name in launchAgentNames().sorted() where name.hasSuffix(".plist") {
            let label = String(name.dropLast(".plist".count))
            if seen.insert(label).inserted { jobs.append(LaunchdJob(label: label, pid: nil)) }
        }
        return jobs
    }

    static func parseLaunchctlList(_ text: String) -> [LaunchdJob] {
        text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 3, fields[0] != "PID" else { return nil }
            let label = String(fields[2]).trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty else { return nil }
            let pid = Int32(fields[0]).flatMap { $0 > 1 ? $0 : nil }
            return LaunchdJob(label: label, pid: pid)
        }
    }

    struct LsofRecord: Equatable { let pid: Int32; let command: String; let endpoints: [DiscoveredEndpoint] }

    /// lsof `-F pcPn` records: `p` starts a process, `c` its command name, then
    /// one `f`/`P`/`n` set per socket. Connected UDP (`->`) and ephemeral UDP
    /// ports are client traffic and dropped.
    static func parseLsof(_ text: String, proto: String) -> [LsofRecord] {
        var records: [LsofRecord] = []
        var pid: Int32?
        var command = ""
        var endpoints: [DiscoveredEndpoint] = []
        func flush() {
            if let pid { records.append(LsofRecord(pid: pid, command: command, endpoints: endpoints)) }
            endpoints = []
            command = ""
        }
        for line in text.split(separator: "\n") {
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            switch tag {
            case "p":
                flush()
                pid = Int32(value).flatMap { $0 > 0 ? $0 : nil }
            case "c":
                command = value
            case "n":
                guard !value.contains("->"), let endpoint = endpoint(value, proto: proto),
                      proto == "tcp" || endpoint.port < ephemeralPortFloor,
                      !endpoints.contains(endpoint) else { continue }
                endpoints.append(endpoint)
            default:
                continue
            }
        }
        flush()
        return records
    }

    /// `*:8080`, `127.0.0.1:8080`, `[::1]:5173`, `[fe80::1%lo0]:631`.
    static func endpoint(_ name: String, proto: String) -> DiscoveredEndpoint? {
        guard let colon = name.lastIndex(of: ":"),
              let port = Int(name[name.index(after: colon)...]), (1...65_535).contains(port) else { return nil }
        var address = String(name[..<colon])
        if address.hasPrefix("[") && address.hasSuffix("]") { address = String(address.dropFirst().dropLast()) }
        guard !address.isEmpty, address.count <= 64,
              address.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "0123456789abcdefABCDEF:.*%").contains($0)
                  || CharacterSet.alphanumerics.contains($0) }) else { return nil }
        return DiscoveredEndpoint(proto: proto, address: address, port: port)
    }

    // MARK: - Attribution

    /// The launchd job owning `pid`: the job's own pid or a bounded walk up the
    /// parent chain (a job's server child is still that job's listener).
    private func attributedJob(_ pid: Int32, jobs: [Int32: String]) -> String? {
        var current: Int32? = pid
        for _ in 0..<32 {
            guard let c = current, c > 1 else { return nil }
            if let label = jobs[c] { return label }
            current = inspector.parentPID(c)
        }
        return nil
    }

    private func listenerRow(pid: Int32, command: String, endpoints: [DiscoveredEndpoint], label: String?) -> DiscoveredService? {
        let path = inspector.executablePath(pid)
        // lsof's command name first: an interpreter re-exec'd into a framework
        // stub (`Python.app/Contents/MacOS/Python`) still reads `python3.12`.
        guard let process = Self.sanitize(command) ?? path.flatMap({ Self.sanitize(($0 as NSString).lastPathComponent) })
        else { return nil }
        let app = path.flatMap(Self.appName)
        let safeLabel = label.flatMap(Self.sanitizeLabel)
        let system = Self.isSystem(path: path, label: safeLabel, name: process)
        let sorted = endpoints.sorted { ($0.proto, $0.port, $0.address) < ($1.proto, $1.port, $1.address) }
        let hasTCP = sorted.contains { $0.proto == "tcp" }
        let name = app ?? safeLabel.map(Self.friendlyLabel) ?? process
        let group = Self.group(haystack: [name, process, app, safeLabel], hasTCP: hasTCP)
        let key: String
        if let safeLabel {
            key = Self.key("job", safeLabel)
        } else {
            key = Self.listenerKey(first: sorted.first { $0.proto == "tcp" } ?? sorted[0], process: process)
        }
        return DiscoveredService(
            id: key, name: name, source: hasTCP ? "Listening port" : "UDP port",
            classification: system ? .protectedSystem : .observationOnly,
            reason: system ? "Apple/system process; shown only with Show system."
                           : "Observed listener. Add it to watch it read-only; control is a separate opt-in.",
            group: group, system: system, endpoints: sorted, pid: Int(pid), process: process, app: app,
            launchdLabel: safeLabel)
    }

    private func jobRow(_ job: LaunchdJob) -> DiscoveredService? {
        guard let label = Self.sanitizeLabel(job.label) else { return nil }
        let path = job.pid.flatMap(inspector.executablePath)
        let process = path.flatMap { Self.sanitize(($0 as NSString).lastPathComponent) }
        let app = path.flatMap(Self.appName)
        let system = Self.isSystem(path: path, label: label, name: label)
        return DiscoveredService(
            id: Self.key("job", label), name: Self.friendlyLabel(label),
            source: job.pid == nil ? "launchd job (not running)" : "launchd job",
            classification: system ? .protectedSystem : .potentiallyImportable,
            reason: system ? "Apple/system job; shown only with Show system."
                           : "A user launchd job. Add it to watch it read-only; control goes through launchd only after opt-in.",
            group: Self.group(haystack: [label, process, app], hasTCP: false), system: system,
            pid: job.pid.map(Int.init), process: process, app: app, launchdLabel: label)
    }

    // MARK: - Classification

    /// Apple/system: an executable under the OS's own trees, or an Apple label.
    static func isSystem(path: String?, label: String?, name: String) -> Bool {
        if let label, label.hasPrefix("com.apple.") { return true }
        if let path {
            let systemRoots = ["/System/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/sbin/", "/bin/",
                               "/Library/Apple/", "/private/var/db/", "/Applications/Safari.app/"]
            return systemRoots.contains { path.hasPrefix($0) }
        }
        return classification(for: name) == .protectedSystem
    }

    /// Fallback when no executable path is readable: the name alone.
    static func classification(for name: String, forced: DiscoveryClassification? = nil) -> DiscoveryClassification {
        let normalized = name.lowercased()
        let protected = normalized.hasPrefix("com.apple.")
            || normalized.contains("apple")
            || normalized.contains("system")
        return protected ? .protectedSystem : (forced ?? .potentiallyImportable)
    }

    static func group(haystack: [String?], hasTCP: Bool) -> DiscoveryGroup {
        let text = haystack.compactMap { $0?.lowercased() }.joined(separator: " ")
        if ["hermes", "telegram", "gateway", "bot"].contains(where: text.contains) { return .bots }
        return hasTCP ? .web : .other
    }

    /// `Visualizer` for `…/Visualizer.app/Contents/MacOS/Visualizer`: only an
    /// app's own main executable names the app. A tool that merely lives inside
    /// a bundle (Xcode's python) or an interpreter stub (`Python.app`) does not.
    static func appName(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 4 else { return nil }
        let bundle = parts[parts.count - 4]
        guard bundle.hasSuffix(".app"), parts[parts.count - 3] == "Contents", parts[parts.count - 2] == "MacOS" else { return nil }
        let name = String(bundle.dropLast(".app".count))
        guard !["python", "python3", "ruby", "node", "java"].contains(name.lowercased()) else { return nil }
        return sanitize(name)
    }

    /// `homebrew.mxcl.postgresql` → `postgresql (Homebrew)`; other labels as-is.
    static func friendlyLabel(_ label: String) -> String {
        if label.hasPrefix("homebrew.mxcl."), label.count > "homebrew.mxcl.".count {
            return "\(label.dropFirst("homebrew.mxcl.".count)) (Homebrew)"
        }
        return label
    }

    /// A stable public token: `^[a-z][a-z0-9-]{0,31}$`. Long names keep a
    /// readable prefix plus a short digest so two truncations cannot collide.
    static func key(_ prefix: String, _ name: String) -> String {
        var slug = String(name.lowercased().map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? $0 : "-" })
        while slug.contains("--") { slug = slug.replacingOccurrences(of: "--", with: "-") }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let room = 31 - prefix.count
        if slug.count > room {
            var hash: UInt32 = 2_166_136_261
            for byte in name.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
            let digest = String(format: "%06x", hash & 0xFFFFFF)
            slug = String(slug.prefix(max(0, room - 7))).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                + "-" + digest
        }
        return slug.isEmpty ? prefix : "\(prefix)-\(slug)"
    }

    /// The key of a listener without a launchd job, from its first endpoint
    /// (TCP first). Two programs on the same TCP port but different addresses
    /// of this Mac get different keys (#32); a wildcard bind owns the port on
    /// every address and keeps the port-only key. `:` is spelt `x` so IPv6
    /// addresses stay distinct (`::1` → `xx1`).
    static func listenerKey(first: DiscoveredEndpoint, process: String) -> String {
        guard first.proto == "tcp" else { return key("udp-\(first.port)", process) }
        if first.isWildcard { return key("port-\(first.port)", process) }
        return key("port-\(first.port)", first.address.replacingOccurrences(of: ":", with: "x") + " " + process)
    }

    /// The port-only key a TCP listener bound to one address had before #32
    /// (`port-8080-python3`); nil when its key did not change. Curation saved
    /// under it is migrated on read (`CurationStore.migrateLegacyScanKeys`).
    static func legacyListenerKey(_ row: DiscoveredService) -> String? {
        guard row.launchdLabel == nil, let process = row.process,
              let first = row.endpoints.first(where: { $0.proto == "tcp" }),
              row.id == listenerKey(first: first, process: process) else { return nil }
        let legacy = key("port-\(first.port)", process)
        return legacy == row.id ? nil : legacy
    }

    /// One row per key, endpoints combined. Also the Linux scanner's (#28 phase 3).
    static func merged(_ values: [DiscoveredService]) -> [DiscoveredService] {
        var out: [DiscoveredService] = []
        var index: [String: Int] = [:]
        for value in values {
            if let existing = index[value.id] {
                for endpoint in value.endpoints where !out[existing].endpoints.contains(endpoint) {
                    out[existing].endpoints.append(endpoint)
                }
            } else {
                index[value.id] = out.count
                out.append(value)
            }
        }
        return out
    }

    /// User rows before system rows (the result cap must never be spent on
    /// hundreds of Apple jobs), then web, bots, other; ports before portless.
    static func ordered(_ values: [DiscoveredService]) -> [DiscoveredService] {
        let groupRank: [DiscoveryGroup: Int] = [.web: 0, .bots: 1, .other: 2]
        return values.sorted { a, b in
            if a.system != b.system { return !a.system }
            if a.group != b.group { return groupRank[a.group]! < groupRank[b.group]! }
            let ap = a.ports.first ?? Int.max, bp = b.ports.first ?? Int.max
            if ap != bp { return ap < bp }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    // MARK: - Sanitising

    /// Reduces executable paths to a basename and omits any secret-shaped or empty label.
    /// The resulting string is the only process-derived name permitted in the response.
    static func sanitize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.range(of: #"(?i)(token|password|secret|api[_-]?key)\s*[:=]"#, options: .regularExpression) == nil,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let basename = (trimmed as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !basename.isEmpty,
              basename != ".",
              basename != "..",
              !basename.hasPrefix("~") else { return nil }
        return String(basename.prefix(120))
    }

    /// Launchd labels are reverse-DNS names: no slash, no control characters,
    /// nothing secret-shaped, bounded.
    static func sanitizeLabel(_ raw: String) -> String? {
        guard !raw.contains("/"), raw.count <= 120, let clean = sanitize(raw), clean == raw else { return nil }
        return clean
    }
}

struct DashboardDiscoveryRequest: Codable {
    let schemaVersion: Int
    let product: String
    let request: String
}

struct DashboardDiscoveryResponse: Codable {
    let schemaVersion: Int
    let product: String
    let results: [DiscoveredService]
    let error: String?

    /// The bridge caps a response at 128 KiB. Results are ordered user rows
    /// first and system rows last, so trimming from the end drops system noise.
    static func fitted(_ results: [DiscoveredService], limit: Int = 120 * 1024) -> [DiscoveredService] {
        var kept = results
        let encoder = JSONEncoder()
        while !kept.isEmpty, let data = try? encoder.encode(kept), data.count > limit {
            kept.removeLast(max(1, kept.count / 10))
        }
        return kept
    }
}
