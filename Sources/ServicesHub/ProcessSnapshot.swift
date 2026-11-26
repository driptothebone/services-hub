// pgrep health checks in a status probe round (#20): one in-process reading
// of OUR OWN user's processes answers every pattern it can, and only a
// pattern it cannot answer launches /usr/bin/pgrep, exactly as before.
//
// Why only our own processes: xnu hands `KERN_PROCARGS2` (a process's
// arguments) to an unprivileged caller for processes of the same user only.
// /usr/bin/pgrep reads every process's arguments through sysmond (it holds
// the `com.apple.sysmond.client` entitlement), so a reading made here can
// never see what pgrep sees for root's or another user's processes.
//
// The rule that keeps the answer the same as pgrep's:
// - a pattern that matches a process in the snapshot is alive: pgrep matches
//   the same arguments joined the same way (adv_cmds pkill.c), so it would
//   have found that process too;
// - a pattern that matches nothing in the snapshot, does not compile, or
//   fails to match with an error asks /usr/bin/pgrep (`-f --`, the same call
//   as before #20), which also sees other users' processes.
// So a missing snapshot entry can only cost a pgrep launch, never a false
// Stopped. A snapshot entry is only made where pgrep's string cannot differ
// from ours (see `parseProcArgs2`), so it cannot cause a false Running.
//
// As pgrep without `-a` does, the app itself and its ancestors (its parent,
// that parent's parent, ... by the kernel's ppid links, whatever user owns
// them) never match. Start, stop and ownership paths never use a round: they
// keep launching pgrep per pattern.
import Foundation
import Darwin

/// One reading of our own user's processes: what `pgrep -f` matches, per
/// process, for the processes where our reading and pgrep's must agree.
struct ProcessSnapshot {
    struct Entry {
        let pid: pid_t
        /// NUL-terminated printable ASCII: argv joined by single spaces.
        let matchString: [CChar]
    }

    let entries: [Entry]
    /// The pids pgrep never reports: the app and its ancestor chain, as the
    /// kernel's ppid links stood when the table was read.
    let excluded: Set<pid_t>

    /// `excluded` defaults to our own pid alone; a reading from the kernel
    /// (`capture`) adds the ancestors.
    init(entries: [Entry], excluded: Set<pid_t> = [getpid()]) {
        self.entries = entries
        self.excluded = excluded
    }

    /// `pgrep -f -- pattern` restricted to this snapshot: matching pids,
    /// ascending, never pid 0 or the snapshot's `excluded` pids (the app and
    /// its ancestors) unless `excluding` names others. nil when the snapshot
    /// cannot answer: the pattern does not compile, or matching a process
    /// failed with an error rather than a plain no-match. The caller then
    /// asks pgrep, so both cases end exactly as they did before #20.
    func pids(matching pattern: String, excluding override: Set<pid_t>? = nil) -> [pid_t]? {
        let excluded = override ?? self.excluded
        return MatchLocale.with { () -> [pid_t]? in
            guard let regex = ProcessPattern(pattern) else { return nil }
            var matched: [pid_t] = []
            for entry in entries where entry.pid > 0 && !excluded.contains(entry.pid) {
                switch regex.match(entry.matchString) {
                case .match: matched.append(entry.pid)
                case .noMatch: continue
                case .error: return nil
                }
            }
            return matched.sorted()
        }
    }

    /// The round's answer for one pattern. `snapshotMatches` is
    /// `pids(matching:)`; a match counts only while its process is alive.
    /// Anything short of a live match asks `pgrep`, the pre-#20 call.
    static func patternAlive(snapshotMatches: [pid_t]?, isAlive: (pid_t) -> Bool, pgrep: () -> Bool) -> Bool {
        if let matches = snapshotMatches, matches.contains(where: isAlive) { return true }
        return pgrep()
    }

    /// `pid` and its ancestors, nearest first: `pid`, then its parent, then
    /// that parent's parent. It ends where `parent` has no answer (the
    /// process is gone), at pid 0, or on a pid already seen (a loop).
    /// Apple's pgrep walks the same ppid chain to drop its ancestors, over a
    /// table that holds every user's processes, so `parent` must answer for
    /// other users' processes too (`kernelParentPID`, never the same-user
    /// `Services.parentPID`).
    static func ancestry(of pid: pid_t, parent: (pid_t) -> pid_t?) -> [pid_t] {
        var chain: [pid_t] = []
        var seen = Set<pid_t>()
        var current = pid
        while current > 0, seen.insert(current).inserted {
            chain.append(current)
            guard let next = parent(current) else { break }
            current = next
        }
        return chain
    }

    /// Why a process of ours is left out of the snapshot (pgrep answers for it).
    enum Skip: Equatable, CaseIterable {
        /// The kernel did not return its arguments (it exited, or refused).
        case unreadable
        /// argc is 0 or less, or no argument follows the executable path:
        /// pgrep then matches the name, not a command line.
        case noArguments
        /// Fewer complete arguments than argc says.
        case missingArguments
        /// An empty argument: a run of NULs, as a rewritten (setproctitle)
        /// argument area leaves, where parsers can disagree on spacing.
        case emptyArgument
        /// A byte outside printable ASCII (0x20–0x7E): invalid UTF-8, a
        /// newline, a tab, or any character a reader may convert or reject.
        case notPrintableASCII
        /// A zombie: it has no arguments left to read.
        case zombie
    }

    enum Parse: Equatable {
        /// argv joined by single spaces, NUL-terminated.
        case line([CChar])
        /// Left to pgrep. `raw` is the arguments that were complete, joined
        /// the same way (nil when there were none); tests only.
        case skipped(Skip, raw: [CChar]?)
    }

    /// The `pgrep -f` match string in a `KERN_PROCARGS2` buffer: a native
    /// `int` argc, the executable path, NUL padding, then argc NUL-terminated
    /// arguments (the environment that follows is ignored). Parsed the way
    /// Apple's `ps` parses it, joined by single spaces. The snapshot keeps
    /// only an unambiguous line: exactly argc arguments, none empty, every
    /// byte printable ASCII. Everything else is left to pgrep.
    static func parseProcArgs2(_ buffer: UnsafeRawBufferPointer) -> Parse {
        let countSize = MemoryLayout<Int32>.size
        guard buffer.count > countSize else { return .skipped(.noArguments, raw: nil) }
        let argc = Int(buffer.loadUnaligned(as: Int32.self))
        guard argc > 0 else { return .skipped(.noArguments, raw: nil) }
        var index = countSize
        while index < buffer.count && buffer[index] != 0 { index += 1 } // executable path
        while index < buffer.count && buffer[index] == 0 { index += 1 } // its padding
        var line: [CChar] = []
        var found = 0
        var empty = false
        var printable = true
        while found < argc {
            var end = index
            while end < buffer.count && buffer[end] != 0 { end += 1 }
            guard end < buffer.count else { break } // unterminated: not an argument
            if found > 0 { line.append(0x20) }
            if end == index { empty = true }
            for offset in index..<end {
                let byte = buffer[offset]
                if byte < 0x20 || byte > 0x7E { printable = false }
                line.append(CChar(bitPattern: byte))
            }
            index = end + 1
            found += 1
        }
        guard found > 0 else { return .skipped(.noArguments, raw: nil) }
        line.append(0)
        if found < argc { return .skipped(.missingArguments, raw: line) }
        if empty { return .skipped(.emptyArgument, raw: line) }
        if !printable { return .skipped(.notPrintableASCII, raw: line) }
        return .line(line)
    }

    static func parseProcArgs2(_ bytes: [UInt8]) -> Parse {
        bytes.withUnsafeBytes { parseProcArgs2($0) }
    }

    /// The snapshot's match string, or nil when the process is left to pgrep.
    static func commandLine(fromProcArgs2 bytes: [UInt8]) -> [CChar]? {
        if case .line(let line) = parseProcArgs2(bytes) { return line }
        return nil
    }

    /// Snapshots read from the kernel so far in this process. Tests count the
    /// readings one probe round costs; nothing else reads it.
    static var captureCount: Int { captures.value }
    fileprivate static let captures = Counter()

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        func increment() { lock.lock(); count += 1; lock.unlock() }
    }
}

/// The pgrep answers of one status probe round. Its snapshot is read on the
/// first pattern that needs it and never outlives the round: a new round
/// reads again. A pattern the snapshot cannot answer launches pgrep once per
/// round. Only the status refresh makes rounds; every other caller launches
/// pgrep as before #20.
final class ProcessSnapshotRound: @unchecked Sendable {
    private let lock = NSLock()
    private let read: () -> ProcessSnapshot
    private let pgrep: (String) -> [pid_t]
    private let isAlive: (pid_t) -> Bool
    private var taken: ProcessSnapshot?
    private var answers: [String: Bool] = [:]
    private var launches = 0
    /// The round's Hermes gateway state files (#27): each looked at once per
    /// round, whatever the number of Hermes rows. Reads no process table.
    let hermes: HermesGatewayRound
    /// A `launchd` check's job query (read-only `launchctl print`), asked
    /// for each launchd row of the round as before; not cached.
    let launchdJobPID: (String) -> pid_t?

    /// All five are test seams. Production reads our user's processes,
    /// launches `/usr/bin/pgrep -f --` (`Services.pidsMatchingCommand`, the
    /// pre-#20 call), checks liveness with `kill(pid, 0)`, reads Hermes
    /// state through the shared `Services.hermesGatewayStates` cache and
    /// asks launchd with `Services.launchdJobPID`.
    init(capture: @escaping () -> ProcessSnapshot = { ProcessSnapshot.capture() },
         pgrep: @escaping (String) -> [pid_t] = { Services.pidsMatchingCommand($0) },
         isAlive: @escaping (pid_t) -> Bool = { $0 > 0 && kill($0, 0) == 0 },
         hermes: HermesGatewayRound = HermesGatewayRound(cache: Services.hermesGatewayStates),
         launchdJobPID: @escaping (String) -> pid_t? = { Services.launchdJobPID($0) }) {
        read = capture
        self.pgrep = pgrep
        self.isAlive = isAlive
        self.hermes = hermes
        self.launchdJobPID = launchdJobPID
    }

    var snapshot: ProcessSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return takeSnapshot()
    }

    /// pgrep launches this round made.
    var pgrepLaunches: Int {
        lock.lock()
        defer { lock.unlock() }
        return launches
    }

    /// Whether `pgrep -f -- pattern` finds a live process other than the app
    /// and its ancestors.
    func patternAlive(_ pattern: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let known = answers[pattern] { return known }
        let matches = takeSnapshot().pids(matching: pattern)
        let alive = ProcessSnapshot.patternAlive(snapshotMatches: matches, isAlive: isAlive) {
            launches += 1
            return !pgrep(pattern).isEmpty
        }
        answers[pattern] = alive
        return alive
    }

    private func takeSnapshot() -> ProcessSnapshot {
        if let taken { return taken }
        let fresh = read()
        taken = fresh
        return fresh
    }
}

/// One compiled pgrep pattern: `regcomp(REG_EXTENDED | REG_NOSUB)`. pgrep
/// compiles without REG_NOSUB, which only drops match offsets that a plain
/// `pgrep -f` never reads, so what matches is the same.
final class ProcessPattern {
    private let regex: UnsafeMutablePointer<regex_t>

    init?(_ pattern: String) {
        let storage = UnsafeMutablePointer<regex_t>.allocate(capacity: 1)
        storage.initialize(to: regex_t())
        guard regcomp(storage, pattern, REG_EXTENDED | REG_NOSUB) == 0 else {
            // A failed regcomp leaves nothing to regfree.
            storage.deinitialize(count: 1)
            storage.deallocate()
            return nil
        }
        regex = storage
    }

    deinit {
        regfree(regex)
        regex.deinitialize(count: 1)
        regex.deallocate()
    }

    enum Outcome { case match, noMatch, error }

    /// `string` must be NUL-terminated; anything else never matches.
    func match(_ string: [CChar]) -> Outcome {
        string.withUnsafeBufferPointer { bytes -> Outcome in
            guard let start = bytes.baseAddress, bytes.last == 0 else { return .noMatch }
            switch regexec(regex, start, 0, nil, 0) {
            case 0: return .match
            case REG_NOMATCH: return .noMatch
            default: return .error
            }
        }
    }
}

/// pgrep calls `setlocale(LC_ALL, "")`, so its regex runs in the locale its
/// environment (ours, inherited) names; this process keeps the C locale.
/// Compiling and matching under the same named locale, on this thread only,
/// keeps a multibyte pattern compiling and matching the same way. Only
/// character classes and collation affect a regex. (`LC_ALL_MASK` is an
/// OR of six macros, which Swift does not import.)
enum MatchLocale {
    private static let environment = newlocale(LC_CTYPE_MASK | LC_COLLATE_MASK, "", nil)

    static func with<T>(_ body: () -> T) -> T {
        guard let locale = environment else { return body() }
        let previous = uselocale(locale)
        defer { uselocale(previous) }
        return body()
    }
}

// MARK: - Reading the process table (Darwin)

extension ProcessSnapshot {
    /// Our own user's processes, read in this process: one
    /// `KERN_PROC_UID` listing (processes whose effective uid is ours, the
    /// same uid test `KERN_PROCARGS2` applies), then `KERN_PROCARGS2` per
    /// process. Zombies, system processes and every process `parseProcArgs2`
    /// leaves out are not entries; `skipped` hears about each (tests only).
    /// The app's ancestor chain (`appPID` and its parents, by
    /// `kernelParentPID`, across users) is read with it and excluded from
    /// matches; `appPID` is only ever another pid in tests. A listing that
    /// fails gives an empty snapshot: every pattern then asks pgrep.
    static func capture(appPID: pid_t = getpid(), uid: uid_t = geteuid(),
                        skipped: ((pid_t, Skip, [CChar]?) -> Void)? = nil) -> ProcessSnapshot {
        captures.increment()
        let capacity = argumentBufferSize
        let arguments = UnsafeMutableRawBufferPointer.allocate(byteCount: capacity, alignment: MemoryLayout<Int32>.alignment)
        defer { arguments.deallocate() }
        let processes = processes(ofUser: uid)
        var entries: [Entry] = []
        entries.reserveCapacity(processes.count)
        for process in processes {
            let pid: pid_t = process.kp_proc.p_pid
            guard pid > 0, (process.kp_proc.p_flag & P_SYSTEM) == 0 else { continue }
            if Int32(process.kp_proc.p_stat) == SZOMB {
                skipped?(pid, .zombie, nil)
                continue
            }
            switch argumentLine(pid, buffer: arguments) {
            case .line(let line): entries.append(Entry(pid: pid, matchString: line))
            case .skipped(let reason, let raw): skipped?(pid, reason, raw)
            }
        }
        return ProcessSnapshot(entries: entries, excluded: Set(ancestry(of: appPID, parent: kernelParentPID)))
    }

    /// The parent pid the kernel lists for `pid` (`kinfo_proc.kp_eproc.e_ppid`
    /// from `KERN_PROC_PID`), for any user's process; nil once it is gone.
    /// `Services.parentPID` (`PROC_PIDTBSDINFO`) answers only for our own
    /// user's processes, so it would end the walk at a root `login`.
    static func kernelParentPID(_ pid: pid_t) -> pid_t? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0,
              size >= MemoryLayout<kinfo_proc>.size, info.kp_proc.p_pid == pid else { return nil }
        return info.kp_eproc.e_ppid
    }

    /// `kern.argmax`, the largest buffer `KERN_PROCARGS2` accepts and the
    /// most any process's arguments can take; 1 MiB when it can't be read.
    private static let argumentBufferSize: Int = {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let status = sysctl(&mib, UInt32(mib.count), &value, &size, nil, 0)
        return status == 0 && value > 0 ? Int(value) : 1 << 20
    }()

    /// Every process whose effective uid is `uid`; the table can grow
    /// between sizing and reading, so retry with more room on ENOMEM.
    private static func processes(ofUser uid: uid_t) -> [kinfo_proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: uid)]
        let stride = MemoryLayout<kinfo_proc>.stride
        for attempt in 0..<4 {
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
            var table: [kinfo_proc] = Array(repeating: kinfo_proc(), count: size / stride + (16 << attempt))
            size = table.count * stride
            let status: Int32 = table.withUnsafeMutableBytes { raw in
                sysctl(&mib, UInt32(mib.count), raw.baseAddress, &size, nil, 0)
            }
            if status == 0 { return Array(table.prefix(size / stride)) }
            guard errno == ENOMEM else { return [] }
        }
        return []
    }

    private static func argumentLine(_ pid: pid_t, buffer: UnsafeMutableRawBufferPointer) -> Parse {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buffer.count
        guard sysctl(&mib, UInt32(mib.count), buffer.baseAddress, &size, nil, 0) == 0,
              size > 0, size <= buffer.count else { return .skipped(.unreadable, raw: nil) }
        return parseProcArgs2(UnsafeRawBufferPointer(rebasing: buffer[0..<size]))
    }
}
