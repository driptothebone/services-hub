// Linux only (#40): on macOS this file compiles to nothing, so plain
// `swift build` / `swift test` there build just the shared core.
#if os(Linux)
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The Linux scan (#28 phase 3): what this user has listening, and the
/// systemd user units that are running. Same rows, keys, ordering, sections
/// and dashboard check as the macOS scanner (`ServiceDiscoveryScanner`), from
/// Linux sources:
///
/// * `/proc/net/tcp{,6}` (LISTEN) and `/proc/net/udp{,6}` (bound, not
///   connected, below the ephemeral range), only sockets owned by this user;
/// * `/proc/<pid>/fd` of this user's own processes to find the socket owner,
///   `/proc/<pid>/comm` (and argv[0]'s basename when comm is cut at 15
///   characters) for its name, `/proc/<pid>/exe` for its path, and
///   `/proc/<pid>/cgroup` for its systemd user unit;
/// * `systemctl --user list-units --type=service --state=running` (fixed argv)
///   for units that hold no port.
///
/// Like macOS it never reads environment values or other arguments, and it
/// sees only this user's processes (another user's `/proc/<pid>/fd` is closed
/// to it anyway).
struct LinuxServiceScanner {
    var procRoot = "/proc"
    var uid: UInt32 = getuid()
    var runner: DiscoveryCommandRunning = LinuxCommandRunner()
    var systemctl = LinuxServiceScanner.systemctlPath()
    var timeout: TimeInterval = 2
    /// Per-port deadline of the dashboard check; nil sends no request (fixtures).
    var pageProbeTimeout: TimeInterval? = nil
    var pageProbe: (WebPageTarget, TimeInterval) -> Bool = WebPageProbe.servesPage

    static func live() -> LinuxServiceScanner {
        var scanner = LinuxServiceScanner()
        scanner.pageProbeTimeout = WebPageProbe.timeout
        return scanner
    }

    static func systemctlPath() -> String {
        FileManager.default.isExecutableFile(atPath: "/usr/bin/systemctl") ? "/usr/bin/systemctl" : "/bin/systemctl"
    }

    // MARK: - Scan

    func scan() -> [DiscoveredService] {
        var sockets: [UInt64: DiscoveredEndpoint] = [:]
        for (file, proto) in [("tcp", "tcp"), ("tcp6", "tcp"), ("udp", "udp"), ("udp6", "udp")] {
            guard let text = try? String(contentsOfFile: "\(procRoot)/net/\(file)", encoding: .utf8) else { continue }
            for socket in Self.parseNetTable(text, proto: proto, uid: uid) where sockets[socket.inode] == nil {
                sockets[socket.inode] = socket.endpoint
            }
        }
        let owners = socketOwners(Set(sockets.keys))
        let units = runningUnits()
        let inspector = LiveDiscoveryProcessInspector(procRoot: procRoot)

        var rows: [DiscoveredService] = []
        var attributed = Set<String>()
        for (pid, inodes) in owners.sorted(by: { $0.key < $1.key }) {
            var endpoints: [DiscoveredEndpoint] = []
            for inode in inodes.sorted() {
                if let endpoint = sockets[inode], !endpoints.contains(endpoint) { endpoints.append(endpoint) }
            }
            guard !endpoints.isEmpty else { continue }
            let unit = cgroupUnit(pid)
            if let unit { attributed.insert(unit.name) }
            if let row = listenerRow(pid: pid, endpoints: endpoints, unit: unit, path: inspector.executablePath(pid)) {
                rows.append(row)
            }
        }
        for unit in units where !attributed.contains(unit) {
            if let row = unitRow(unit) { rows.append(row) }
        }
        let ordered = ServiceDiscoveryScanner.ordered(ServiceDiscoveryScanner.merged(rows))
            .prefix(ServiceDiscoveryScanner.maximumResults).map { $0 }
        let pages = pageProbeTimeout.map {
            WebPageProbe.pages(ServiceDiscoveryScanner.pageTargets(ordered), timeout: $0, probe: pageProbe)
        } ?? [:]
        return ServiceDiscoveryScanner.sectioned(ordered, pages: pages)
    }

    // MARK: - /proc/net

    struct NetSocket: Equatable {
        let endpoint: DiscoveredEndpoint
        let inode: UInt64
    }

    /// Rows of `/proc/net/{tcp,tcp6,udp,udp6}`: TCP in LISTEN (`0A`), UDP bound
    /// and unconnected (`07`, remote port 0) below the ephemeral range; owned
    /// by `uid`.
    static func parseNetTable(_ text: String, proto: String, uid: UInt32) -> [NetSocket] {
        text.split(separator: "\n").dropFirst().compactMap { line in
            let fields = line.split(separator: " ")
            guard fields.count >= 10, let owner = UInt32(fields[7]), owner == uid,
                  let inode = UInt64(fields[9]), inode > 0,
                  let local = endpoint(String(fields[1]), proto: proto) else { return nil }
            switch proto {
            case "tcp":
                guard fields[3] == "0A" else { return nil }
            default:
                guard fields[3] == "07", fields[2].hasSuffix(":0000"),
                      local.port < ServiceDiscoveryScanner.ephemeralPortFloor else { return nil }
            }
            return NetSocket(endpoint: local, inode: inode)
        }
    }

    /// `0100007F:1F90` → 127.0.0.1:8080. Each 32-bit word is printed in host
    /// order, so its bytes in memory are the address bytes in network order.
    /// The IPv4 wildcard reads `*`, as lsof prints it on macOS. The IPv6
    /// wildcard keeps its family and reads `::` (shown as a wildcard all the
    /// same): the page check asks `::1` for it, never `127.0.0.1`, and an IPv4
    /// listener on the same port cannot vouch for it.
    static func endpoint(_ field: String, proto: String) -> DiscoveredEndpoint? {
        let parts = field.split(separator: ":")
        guard parts.count == 2, let port = Int(parts[1], radix: 16), (1...65_535).contains(port) else { return nil }
        let hex = Array(parts[0].utf8)
        guard hex.count == 8 || hex.count == 32 else { return nil }
        var bytes: [UInt8] = []
        for word in stride(from: 0, to: hex.count, by: 8) {
            guard let value = UInt32(String(decoding: hex[word..<word + 8], as: UTF8.self), radix: 16) else { return nil }
            withUnsafeBytes(of: value) { bytes.append(contentsOf: $0) }
        }
        if bytes.allSatisfy({ $0 == 0 }) {
            return DiscoveredEndpoint(proto: proto, address: bytes.count == 4 ? "*" : "::", port: port)
        }
        var buffer = [CChar](repeating: 0, count: 64)
        let family = bytes.count == 4 ? AF_INET : AF_INET6
        guard bytes.withUnsafeBytes({ inet_ntop(family, $0.baseAddress, &buffer, socklen_t(buffer.count)) }) != nil else { return nil }
        var address = String(cString: buffer)
        // `::ffff:127.0.0.1` (an IPv4 client on a dual-stack socket's table).
        if address.hasPrefix("::ffff:"), address.contains(".") { address = String(address.dropFirst(7)) }
        return DiscoveredEndpoint(proto: proto, address: address, port: port)
    }

    // MARK: - /proc/<pid>

    /// pid → the inodes among `wanted` it holds, for this user's processes only.
    func socketOwners(_ wanted: Set<UInt64>) -> [Int32: [UInt64]] {
        guard !wanted.isEmpty, let names = try? FileManager.default.contentsOfDirectory(atPath: procRoot) else { return [:] }
        var owners: [Int32: [UInt64]] = [:]
        var found = Set<UInt64>()
        for name in names {
            guard let pid = Int32(name), pid > 0, ownedByUser("\(procRoot)/\(name)") else { continue }
            let fdDirectory = "\(procRoot)/\(name)/fd"
            guard let fds = try? FileManager.default.contentsOfDirectory(atPath: fdDirectory) else { continue }
            for fd in fds {
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: "\(fdDirectory)/\(fd)"),
                      let inode = Self.socketInode(target), wanted.contains(inode), !found.contains(inode) else { continue }
                found.insert(inode)
                owners[pid, default: []].append(inode)
            }
            if found.count == wanted.count { break }
        }
        return owners
    }

    /// `socket:[12345]` → 12345.
    static func socketInode(_ link: String) -> UInt64? {
        guard link.hasPrefix("socket:["), link.hasSuffix("]") else { return nil }
        return UInt64(link.dropFirst("socket:[".count).dropLast())
    }

    private func ownedByUser(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && info.st_uid == uid
    }

    /// The process name: `comm`, or argv[0]'s basename when `comm` is the
    /// kernel's 15-character cut of it. No other argument is read.
    func processName(_ pid: Int32) -> String? {
        guard let comm = try? String(contentsOfFile: "\(procRoot)/\(pid)/comm", encoding: .utf8) else { return nil }
        let name = comm.trimmingCharacters(in: .newlines)
        guard name.count >= 15, let argv = FileManager.default.contents(atPath: "\(procRoot)/\(pid)/cmdline") else { return name }
        return Self.fullName(comm: name, cmdline: argv)
    }

    static func fullName(comm: String, cmdline: Data) -> String {
        let first = cmdline.prefix(4_096).split(separator: 0, maxSplits: 1, omittingEmptySubsequences: false).first ?? Data()
        let base = (String(decoding: first, as: UTF8.self) as NSString).lastPathComponent
        return base.hasPrefix(comm) ? base : comm
    }

    struct Unit: Equatable {
        /// `example-gateway.service`
        let name: String
        /// In the desktop session's own slice (GNOME, PipeWire, D-Bus…).
        let sessionSlice: Bool
    }

    func cgroupUnit(_ pid: Int32) -> Unit? {
        guard let text = try? String(contentsOfFile: "\(procRoot)/\(pid)/cgroup", encoding: .utf8) else { return nil }
        return Self.unit(cgroup: text)
    }

    /// The systemd user unit a process belongs to, from its cgroup path:
    /// `0::/user.slice/user-1000.slice/user@1000.service/app.slice/x.service`
    /// → `x.service`. A process outside the user manager (a login shell's
    /// `session-2.scope`) or in a scope has none.
    static func unit(cgroup: String) -> Unit? {
        for line in cgroup.split(separator: "\n") where line.hasPrefix("0::") {
            let parts = line.dropFirst(3).split(separator: "/").map(String.init)
            guard let manager = parts.firstIndex(where: { $0.hasPrefix("user@") && $0.hasSuffix(".service") }) else { return nil }
            let below = parts[(manager + 1)...]
            guard let unit = below.last(where: { $0.hasSuffix(".service") }) else { return nil }
            return Unit(name: unit, sessionSlice: below.first == "session.slice")
        }
        return nil
    }

    // MARK: - systemd

    /// Running user services, by unit name. A failed or slow `systemctl` (no
    /// user manager, no session bus) yields none rather than an error.
    func runningUnits() -> [String] {
        let output = runner.run(executable: systemctl,
                                arguments: ["--user", "list-units", "--type=service", "--state=running",
                                            "--no-legend", "--plain", "--no-pager"],
                                timeout: timeout, maximumOutputBytes: ServiceDiscoveryScanner.maximumOutputBytes)
        guard output.succeeded else { return [] }
        return Self.parseUnits(output.stdout)
    }

    /// First column of `list-units --plain --no-legend`; `.service` only.
    static func parseUnits(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(separator: "\n").compactMap { line in
            guard let name = line.split(separator: " ").first.map(String.init), name.hasSuffix(".service"),
                  ServiceDiscoveryScanner.sanitizeLabel(name) != nil, seen.insert(name).inserted else { return nil }
            return name
        }
    }

    // MARK: - Rows

    /// Desktop-session plumbing (GNOME, GVFS, PipeWire, D-Bus, portals, snap
    /// helpers): Linux's counterpart of macOS's Apple/system rows, hidden by
    /// default the same way.
    static let systemUnitPrefixes = ["dbus", "dconf", "gvfs-", "gnome-", "org.gnome.", "org.freedesktop.", "xdg-",
                                     "evolution-", "pipewire", "wireplumber", "filter-chain", "gcr-", "snap.",
                                     "tracker-", "at-spi", "ibus", "pulseaudio", "obex", "speech-dispatcher"]

    static func isSystem(unit: Unit?, path: String?) -> Bool {
        if let unit {
            if unit.sessionSlice { return true }
            if systemUnitPrefixes.contains(where: unit.name.hasPrefix) { return true }
        }
        if let path, path.hasPrefix("/usr/libexec/") || path.hasPrefix("/usr/lib/systemd/") { return true }
        return false
    }

    /// `example-gateway.service` → `example-gateway`.
    static func unitBase(_ name: String) -> String {
        name.hasSuffix(".service") ? String(name.dropLast(".service".count)) : name
    }

    func listenerRow(pid: Int32, endpoints: [DiscoveredEndpoint], unit: Unit?, path: String?) -> DiscoveredService? {
        guard let process = processName(pid).flatMap(ServiceDiscoveryScanner.sanitize)
                ?? path.flatMap({ ServiceDiscoveryScanner.sanitize(($0 as NSString).lastPathComponent) })
        else { return nil }
        let label = unit.flatMap { ServiceDiscoveryScanner.sanitizeLabel($0.name) }
        let system = Self.isSystem(unit: unit, path: path)
        let sorted = endpoints.sorted { ($0.proto, $0.port, $0.address) < ($1.proto, $1.port, $1.address) }
        let hasTCP = sorted.contains { $0.proto == "tcp" }
        let name = label.map(Self.unitBase) ?? process
        let key: String
        if let label {
            key = ServiceDiscoveryScanner.key("job", Self.unitBase(label))
        } else {
            // The macOS rule (#32): a TCP listener bound to one address carries it.
            key = ServiceDiscoveryScanner.listenerKey(first: sorted.first { $0.proto == "tcp" } ?? sorted[0], process: process)
        }
        return DiscoveredService(
            id: key, name: name, source: hasTCP ? "Listening port" : "UDP port",
            classification: system ? .protectedSystem : .observationOnly,
            reason: system ? "Desktop session service; shown only with Show system."
                           : "Observed listener on a paired machine. Read-only.",
            group: ServiceDiscoveryScanner.group(haystack: [name, process, label], hasTCP: hasTCP), system: system,
            endpoints: sorted, pid: Int(pid), process: process, launchdLabel: label)
    }

    func unitRow(_ unit: String) -> DiscoveredService? {
        guard let label = ServiceDiscoveryScanner.sanitizeLabel(unit) else { return nil }
        let system = Self.isSystem(unit: Unit(name: label, sessionSlice: false), path: nil)
        return DiscoveredService(
            id: ServiceDiscoveryScanner.key("job", Self.unitBase(label)), name: Self.unitBase(label),
            source: "systemd user unit",
            classification: system ? .protectedSystem : .observationOnly,
            reason: system ? "Desktop session service; shown only with Show system."
                           : "A running systemd user unit on a paired machine. Read-only.",
            group: ServiceDiscoveryScanner.group(haystack: [label], hasTCP: false), system: system,
            launchdLabel: label)
    }
}

/// Runs one fixed-argv helper under ONE deadline that covers both its output
/// and its exit: a helper that closes stdout and keeps running, or that exits
/// but leaves the pipe open, is as late as one that stays silent. The helper
/// runs in its own process group; on expiry or when the output cap is passed
/// the group gets SIGTERM, then SIGKILL, and the helper is reaped before this
/// returns. A helper that fails, runs late or writes too much yields
/// `succeeded: false`.
///
/// It spawns with `posix_spawn` and reaps with `waitpid` itself, rather than
/// through `Process`, whose exit notification needs a run loop this blocking
/// call does not give it.
struct LinuxCommandRunner: DiscoveryCommandRunning {
    /// How long a helper gets between SIGTERM and SIGKILL.
    var terminateGrace: TimeInterval = 0.25

    func run(executable: String, arguments: [String], timeout: TimeInterval, maximumOutputBytes: Int) -> DiscoveryToolOutput {
        let failed = DiscoveryToolOutput(stdout: "", succeeded: false)
        guard FileManager.default.isExecutableFile(atPath: executable) else { return failed }

        var environment = ProcessInfo.processInfo.environment
        environment["SYSTEMD_COLORS"] = "0"
        environment["SYSTEMD_PAGER"] = ""
        environment["LC_ALL"] = "C"
        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in argv + envp { free(pointer) } }

        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return failed }
        // Neither end may leak into this helper or any other spawned meanwhile (dup2 below clears it for fd 1).
        _ = fcntl(ends[0], F_SETFD, FD_CLOEXEC); _ = fcntl(ends[1], F_SETFD, FD_CLOEXEC)
        let readEnd = ends[0], writeEnd = ends[1]
        defer { close(readEnd) }

        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        var attributes = posix_spawnattr_t()
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)

        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        close(writeEnd)
        guard spawned == 0, pid > 0 else { return failed }

        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        var status: Int32 = 0
        var reachedEOF = false, reaped = false, overflowed = false
        let deadline = DispatchTime.now() + timeout
        while !(reachedEOF && reaped) && !overflowed && DispatchTime.now() < deadline {
            if reachedEOF {
                usleep(2_000)
            } else {
                var poller = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
                if poll(&poller, 1, 5) > 0 {
                    let count = read(readEnd, &buffer, buffer.count)
                    if count > 0 {
                        if collected.count + count > maximumOutputBytes { overflowed = true } else { collected.append(contentsOf: buffer.prefix(count)) }
                    } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                        reachedEOF = true
                    }
                }
            }
            if !reaped {
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid || (result < 0 && errno != EINTR) { reaped = true }
            }
        }

        let onTime = reachedEOF && reaped && !overflowed
        if !onTime { terminateAndReap(pid, reaped: &reaped, status: &status) }
        // Normal exit with status 0: no signal bits, exit code 0.
        guard onTime, (status & 0x7f) == 0, ((status >> 8) & 0xff) == 0 else { return failed }
        return DiscoveryToolOutput(stdout: String(decoding: collected, as: UTF8.self), succeeded: true)
    }

    /// SIGTERM to the helper's group, a short grace, then SIGKILL; returns
    /// once the helper is reaped (or after a last bounded wait, for a process
    /// stuck in the kernel). Descendants in its group are signalled too.
    private func terminateAndReap(_ pid: pid_t, reaped: inout Bool, status: inout Int32) {
        func wait(upTo seconds: TimeInterval) {
            let until = DispatchTime.now() + seconds
            while !reaped {
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid || (result < 0 && errno != EINTR) { reaped = true; return }
                guard DispatchTime.now() < until else { return }
                usleep(2_000)
            }
        }
        kill(-pid, SIGTERM)
        wait(upTo: terminateGrace)
        // Also covers a group member that outlived a helper that already exited.
        kill(-pid, SIGKILL)
        wait(upTo: 2)
    }
}
#endif
