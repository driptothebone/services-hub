import Foundation
import Darwin

/// #20: a status round answers pgrep checks from one in-process snapshot of
/// our own user's processes where it can, and launches /usr/bin/pgrep only
/// for a pattern the snapshot cannot answer. What counts as running must not
/// change, so every own-user process the snapshot keeps is compared with the
/// real `pgrep -U <uid> -f --`, and a pattern on a root process must still be
/// found through pgrep. Command lines of other processes are compared in
/// memory only and never printed: they can hold tokens.
@main
struct ProcessSnapshotTests {
    private static var failures: [String] = []
    private static var checks = 0
    private static let childFlag = "--sh20-parity-child"

    static func main() {
        if CommandLine.arguments.count > 1, CommandLine.arguments[1] == childFlag {
            // A fixture: sleep up to 60 s, and leave as soon as the test
            // that spawned it is gone.
            let parent = getppid()
            let deadline = Date().addingTimeInterval(60)
            while getppid() == parent && Date() < deadline { usleep(100_000) }
            exit(0)
        }
        testProcArgs2Parsing()
        testMatchingRules()
        testRoundDecision()
        testCallsOutsideARoundLaunchPgrep()
        testAncestryWalk()
        testMixedUserAncestorChain()
        testAncestorsAreExcluded()
        testAncestorExclusionOnLiveProcesses()
        testParityWithPgrep()
        testFallbackFindsOtherUsersProcesses()
        testOwnUserWholeTableParity()
        if failures.isEmpty {
            print("ProcessSnapshotTests: PASS (\(checks) checks)")
        } else {
            failures.forEach { fputs("FAIL: \($0)\n", stderr) }
            exit(1)
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !condition() { failures.append(message) }
    }

    private static func text(_ line: [CChar]?) -> String? {
        line.map { String(decoding: $0.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self) }
    }

    private static func bytes(_ line: [CChar]) -> [UInt8] {
        line.dropLast().map { UInt8(bitPattern: $0) }
    }

    /// A `KERN_PROCARGS2` buffer as the kernel lays it out.
    private static func procArgs(argc: Int32, path: String, padding: Int, _ strings: [String], environment: [String] = []) -> [UInt8] {
        var bytes = withUnsafeBytes(of: argc) { Array($0) }
        bytes += Array(path.utf8) + [0] + Array(repeating: 0, count: padding)
        for string in strings + environment { bytes += Array(string.utf8) + [0] }
        return bytes
    }

    // MARK: - Pure parsing (byte fixtures)

    private static func testProcArgs2Parsing() {
        let parse = { (bytes: [UInt8]) in text(ProcessSnapshot.commandLine(fromProcArgs2: bytes)) }
        let skip = { (bytes: [UInt8]) -> ProcessSnapshot.Skip? in
            if case .skipped(let reason, _) = ProcessSnapshot.parseProcArgs2(bytes) { return reason }
            return nil
        }
        let raw = { (bytes: [UInt8]) -> String? in
            if case .skipped(_, let raw) = ProcessSnapshot.parseProcArgs2(bytes) { return text(raw) }
            return nil
        }
        expect(parse(procArgs(argc: 3, path: "/bin/sleep", padding: 2, ["sleep", "30", "--x"], environment: ["HOME=/h"])) == "sleep 30 --x",
               "argv is joined by single spaces; the executable path, its padding and the environment are left out")
        expect(parse(procArgs(argc: 2, path: "/usr/bin/python3", padding: 0, ["python3", "app.py"])) == "python3 app.py",
               "no padding after the executable path")
        expect(parse(procArgs(argc: 1, path: "/a", padding: 7, ["daemon"])) == "daemon", "long padding is skipped")
        expect(parse(procArgs(argc: 2, path: "/bin/node", padding: 1, ["node", "--profile demo gateway run"], environment: ["A=b"]))
               == "node --profile demo gateway run", "arguments containing spaces are kept whole")
        expect(parse(procArgs(argc: 3, path: "/x", padding: 1, ["/opt/a b/hermes", "--flag=~!@#$%^&*()_+{}|:\"<>?`-=[]\\;',./", "z"]))
               == "/opt/a b/hermes --flag=~!@#$%^&*()_+{}|:\"<>?`-=[]\\;',./ z", "every printable ASCII byte is kept")

        // Left to pgrep: the cases where its string may differ from ours.
        let empty = procArgs(argc: 3, path: "/bin/sh", padding: 1, ["sh", "", "x"])
        expect(parse(empty) == nil && skip(empty) == .emptyArgument && raw(empty) == "sh  x",
               "an empty argument (a NUL run, as setproctitle leaves) is left to pgrep")
        let retitled = procArgs(argc: 3, path: "/usr/bin/node", padding: 1, ["gateway: idle", "", ""])
        expect(skip(retitled) == .emptyArgument, "a rewritten argument area with trailing NULs is left to pgrep")
        let short = procArgs(argc: 4, path: "/bin/x", padding: 1, ["x", "y"])
        expect(parse(short) == nil && skip(short) == .missingArguments && raw(short) == "x y",
               "argc larger than the arguments present is left to pgrep")
        var truncated = procArgs(argc: 2, path: "/bin/x", padding: 1, ["x"])
        truncated += Array("unterminated".utf8)
        expect(skip(truncated) == .missingArguments, "an argument cut off at the buffer end is not an argument")
        expect(skip(procArgs(argc: 0, path: "/bin/x", padding: 1, [], environment: ["A=b"])) == .noArguments, "argc 0: left to pgrep")
        expect(skip(procArgs(argc: -1, path: "/bin/x", padding: 1, ["x"])) == .noArguments, "negative argc: left to pgrep")
        expect(skip([1, 0]) == .noArguments && skip([]) == .noArguments, "a buffer shorter than argc: left to pgrep")
        expect(skip(withUnsafeBytes(of: Int32(1)) { Array($0) } + Array("/bin/x".utf8)) == .noArguments, "unterminated executable path")
        expect(skip(procArgs(argc: 1, path: "/bin/x", padding: 3, [])) == .noArguments, "only padding after the path")
        for (name, argument) in [("newline", "a\nb"), ("tab", "a\tb"), ("UTF-8", "café"), ("DEL", "a\u{7F}"), ("escape", "\u{1B}[0m")] {
            let line = procArgs(argc: 2, path: "/bin/x", padding: 1, ["x", argument])
            expect(parse(line) == nil && skip(line) == .notPrintableASCII, "a \(name) byte is left to pgrep")
        }
        var invalid = procArgs(argc: 2, path: "/bin/x", padding: 1, ["x"])
        invalid += [0x66, 0xFF, 0xC3, 0x00]
        expect(skip(invalid) == .notPrintableASCII, "invalid UTF-8 is left to pgrep")
        if case .skipped(_, let rawBytes) = ProcessSnapshot.parseProcArgs2(invalid) {
            expect(rawBytes.map(bytes) == Array("x f".utf8) + [0xFF, 0xC3], "the raw join keeps the bytes as they are (diagnostics)")
        }
    }

    // MARK: - Matching rules on a fixed snapshot

    private static func entry(_ pid: pid_t, _ line: String) -> ProcessSnapshot.Entry {
        ProcessSnapshot.Entry(pid: pid, matchString: Array(line.utf8).map { CChar(bitPattern: $0) } + [0])
    }

    private static func testMatchingRules() {
        let me = getpid()
        let snapshot = ProcessSnapshot(entries: [
            entry(0, "kernel_task"),
            entry(me, "/path/to/services-hub gateway run"),
            entry(101, "/opt/bin/hermes --profile demo gateway run"),
            entry(102, "/opt/bin/hermes --profile other gateway run"),
            entry(103, "python3 -m http.server 8000"),
        ])
        expect(snapshot.pids(matching: "gateway run") == [101, 102], "a plain word matches anywhere, never our own pid")
        expect(snapshot.pids(matching: "--profile demo gateway run") == [101], "a pattern starting with -- is a pattern")
        expect(snapshot.pids(matching: "--profile (demo|other) gateway") == [101, 102], "extended regex alternation")
        expect(snapshot.pids(matching: "http\\.server [0-9]{4}") == [103], "extended regex escapes and bounds")
        expect(snapshot.pids(matching: "^python3 .*8000$") == [103], "anchored ^...$ is the whole match string")
        expect(snapshot.pids(matching: "^http") == [], "^ anchors at the start of the command line")
        expect(snapshot.pids(matching: "kernel_task") == [], "pid 0 never matches")
        expect(snapshot.pids(matching: "services-hub", excluding: []) == [me], "what is excluded comes from the snapshot's excluded set, nothing else")
        expect(snapshot.pids(matching: "absent-\(UUID().uuidString)") == [], "a pattern that matches nothing: an empty answer")
        for invalid in ["gateway(", "[run", "a{2,1}"] {
            expect(ProcessPattern(invalid) == nil, "\(invalid) does not compile")
            expect(snapshot.pids(matching: invalid) == nil, "an invalid regex (\(invalid)): no snapshot answer, pgrep decides")
        }
        expect(ProcessPattern("gateway run")?.match(Array("gateway run".utf8).map { CChar(bitPattern: $0) }) == .noMatch,
               "a string without its NUL never matches")
    }

    // MARK: - The round's decision and its pgrep launches (injected)

    /// A pgrep stand-in that counts its launches.
    private final class FakePgrep {
        var launches: [String] = []
        let answer: (String) -> [pid_t]
        init(_ answer: @escaping (String) -> [pid_t] = { _ in [] }) { self.answer = answer }
        func run(_ pattern: String) -> [pid_t] { launches.append(pattern); return answer(pattern) }
    }

    private static func testRoundDecision() {
        // The pure rule.
        var asked = 0
        let ask = { (answer: Bool) -> () -> Bool in { asked += 1; return answer } }
        expect(ProcessSnapshot.patternAlive(snapshotMatches: [7], isAlive: { _ in true }, pgrep: ask(false)) && asked == 0,
               "a live snapshot match is alive without asking pgrep")
        expect(!ProcessSnapshot.patternAlive(snapshotMatches: [], isAlive: { _ in true }, pgrep: ask(false)) && asked == 1,
               "no snapshot match asks pgrep, whose answer stands")
        expect(ProcessSnapshot.patternAlive(snapshotMatches: [], isAlive: { _ in true }, pgrep: ask(true)) && asked == 2,
               "pgrep can still find what the snapshot cannot see (another user's process)")
        expect(ProcessSnapshot.patternAlive(snapshotMatches: nil, isAlive: { _ in true }, pgrep: ask(true)) && asked == 3,
               "no snapshot answer (invalid regex, regexec error) asks pgrep")
        expect(!ProcessSnapshot.patternAlive(snapshotMatches: [7], isAlive: { _ in false }, pgrep: ask(false)) && asked == 4,
               "a snapshot match that has exited since asks pgrep")

        // Nine gateway checks that all match our own processes: one reading, no pgrep.
        let gateways = (1...9).map { "--profile p\($0) gateway run" }
        let table = gateways.enumerated().map { entry(pid_t(4000 + $0.offset), "/opt/bin/hermes \($0.element)") }
        var reads = 0
        let fake = FakePgrep()
        let round = ProcessSnapshotRound(capture: { reads += 1; return ProcessSnapshot(entries: table) },
                                         pgrep: fake.run, isAlive: { _ in true })
        expect(reads == 0, "a round reads nothing until a pgrep check asks")
        expect(gateways.allSatisfy(round.patternAlive), "all nine gateway patterns are alive")
        expect(reads == 1, "nine patterns share one reading (got \(reads))")
        expect(fake.launches.isEmpty && round.pgrepLaunches == 0, "nine matched patterns launch no pgrep (got \(fake.launches.count))")

        // The same round with one pattern the snapshot does not match.
        let missing = "--profile p10 gateway run"
        let mixed = FakePgrep()
        let mixedRound = ProcessSnapshotRound(capture: { ProcessSnapshot(entries: table) }, pgrep: mixed.run, isAlive: { _ in true })
        let answers = (gateways + [missing]).map(mixedRound.patternAlive)
        expect(answers == Array(repeating: true, count: 9) + [false], "the unmatched pattern is Stopped when pgrep finds nothing")
        expect(mixed.launches == [missing] && mixedRound.pgrepLaunches == 1, "one unmatched pattern launches exactly one pgrep (got \(mixed.launches.count))")
        _ = mixedRound.patternAlive(missing)
        expect(mixed.launches.count == 1, "asking the same pattern again in the round launches nothing more")

        // pgrep's answer stands where the snapshot has none.
        let other = FakePgrep { _ in [88] }
        let otherRound = ProcessSnapshotRound(capture: { ProcessSnapshot(entries: table) }, pgrep: other.run, isAlive: { _ in true })
        expect(otherRound.patternAlive("^/usr/sbin/systemstats"), "a pattern only pgrep can see is alive through the fallback")
        expect(otherRound.patternAlive("gateway("), "an invalid regex gets pgrep's answer (here a fake one)")
        expect(other.launches == ["^/usr/sbin/systemstats", "gateway("], "each launched pgrep once")
        let dead = FakePgrep()
        let deadRound = ProcessSnapshotRound(capture: { ProcessSnapshot(entries: table) }, pgrep: dead.run, isAlive: { _ in false })
        expect(!deadRound.patternAlive(gateways[0]) && dead.launches == [gateways[0]], "a match that has exited asks pgrep")

        // Through the production observation: five items x three patterns.
        let launches = BoundedProcessRunner.launchCount
        let shared = FakePgrep()
        var sharedReads = 0
        let observed = ProcessSnapshotRound(capture: { sharedReads += 1; return ProcessSnapshot(entries: table) },
                                            pgrep: shared.run, isAlive: { _ in true })
        let manifests = (0..<5).map { index in
            ServiceManifest(id: "org.example.snapshot-\(index)", name: "Snapshot \(index)", command: "/usr/bin/true",
                            healthcheck: HealthCheck(type: .pgrep, patterns: [gateways[index], "gateway run", "^/opt/bin/hermes"]))
        }
        expect(manifests.allSatisfy { Services.observation($0, processes: observed).running }, "five matched items are Running")
        expect(sharedReads == 1 && shared.launches.isEmpty, "they read once and launch no pgrep (reads \(sharedReads), launches \(shared.launches.count))")
        expect(BoundedProcessRunner.launchCount == launches, "and no helper at all")
    }

    /// Start/stop/ownership paths and every probe outside a status round
    /// keep the pre-#20 behaviour: one pgrep per pattern asked, no snapshot.
    private static func testCallsOutsideARoundLaunchPgrep() {
        let fresh = ServiceManifest(id: "org.example.snapshot-fresh", name: "Fresh", command: "/usr/bin/true",
                                    healthcheck: HealthCheck(type: .pgrep, patterns: ["absent-\(UUID().uuidString)"]))
        let snapshots = ProcessSnapshot.captureCount
        let launches = BoundedProcessRunner.launchCount
        expect(!Services.isManifestRunning(fresh), "an absent pattern is not running")
        _ = Services.healthResponds(fresh)
        _ = Services.healthProbe(fresh)
        _ = Services.observation(fresh)
        expect(ProcessSnapshot.captureCount == snapshots, "no call outside a round reads a snapshot")
        expect(BoundedProcessRunner.launchCount - launches == 4,
               "each launches pgrep, as before #20 (got \(BoundedProcessRunner.launchCount - launches))")
    }

    // MARK: - Our ancestors never match (pgrep without -a drops itself and its ancestors)

    private static func testAncestryWalk() {
        let walk = { (pid: pid_t, parents: [pid_t: pid_t]) in ProcessSnapshot.ancestry(of: pid, parent: { parents[$0] }) }
        let chain: [pid_t: pid_t] = [10: 5, 5: 2, 2: 1, 1: 0]
        expect(walk(10, chain) == [10, 5, 2, 1], "the walk is the pid, its parent, and so on up to pid 1")
        expect(walk(2, chain) == [2, 1], "starting higher up the same chain")
        expect(walk(10, [10: 5]) == [10, 5], "it ends where a parent can no longer be read")
        expect(walk(7, [7: 8, 8: 7]) == [7, 8], "a loop ends the walk")
        expect(walk(3, [3: 3]) == [3], "a process that is its own parent ends the walk")
        expect(walk(0, [:]) == [], "pid 0 is no ancestor")
        expect(walk(10, [10: 0]) == [10], "a parent pid 0 ends the walk")
    }

    /// Review pass 2: the chain app (ours) → launcher (root) → shell (ours)
    /// → terminal (ours) → launchd. A same-user parent accessor (what
    /// `Services.parentPID`'s PROC_PIDTBSDINFO gives) stops at the launcher,
    /// so the shell above it could match; the snapshot's ppid source answers
    /// across users, as pgrep's table does.
    private static func testMixedUserAncestorChain() {
        let me = geteuid()
        let app: pid_t = 900, launcher: pid_t = 800, shell: pid_t = 700, terminal: pid_t = 600, unrelated: pid_t = 500
        let ppid: [pid_t: pid_t] = [app: launcher, launcher: shell, shell: terminal, terminal: 1, 1: 0, unrelated: terminal]
        let owner: [pid_t: uid_t] = [app: me, launcher: 0, shell: me, terminal: me, 1: 0, unrelated: me]
        let sameUserOnly = { (pid: pid_t) -> pid_t? in owner[pid] == me ? ppid[pid] : nil }
        let anyUser = { (pid: pid_t) -> pid_t? in ppid[pid] }
        expect(ProcessSnapshot.ancestry(of: app, parent: sameUserOnly) == [app, launcher],
               "control: a same-user accessor stops at the root launcher")
        let chain = ProcessSnapshot.ancestry(of: app, parent: anyUser)
        expect(chain == [app, launcher, shell, terminal, 1], "a ppid source that answers across users walks past it (\(chain))")

        let token = "sh20-bridge-\(UUID().uuidString)"
        let table = [entry(shell, "-zsh \(token) shell"), entry(terminal, "/Apps/Terminal \(token) terminal"),
                     entry(unrelated, "/opt/bin/worker \(token) unrelated")]
        let snapshot = ProcessSnapshot(entries: table, excluded: Set(chain))
        expect(snapshot.pids(matching: "\(token) shell") == [], "the same-user ancestor above the root launcher never matches")
        expect(snapshot.pids(matching: "\(token) terminal") == [], "nor does the one above it")
        expect(snapshot.pids(matching: "\(token) unrelated") == [unrelated], "an unrelated same-user process still matches")
        expect(snapshot.pids(matching: token) == [unrelated], "a pattern all three match reports only the unrelated one")
        let shortChain = ProcessSnapshot(entries: table, excluded: Set(ProcessSnapshot.ancestry(of: app, parent: sameUserOnly)))
        expect(shortChain.pids(matching: "\(token) shell") == [shell], "control: with the short chain the shell would count")
        let fake = FakePgrep()
        let round = ProcessSnapshotRound(capture: { snapshot }, pgrep: fake.run, isAlive: { _ in true })
        expect(!round.patternAlive("\(token) shell") && fake.launches == ["\(token) shell"],
               "a pattern matching only an ancestor is not answered by the snapshot: pgrep (which drops it too) decides")

        // The live kernel: our own parent, and launchd (root) answer.
        expect(ProcessSnapshot.kernelParentPID(getpid()) == getppid(), "kernelParentPID reads our parent")
        expect(ProcessSnapshot.kernelParentPID(1) == 0, "and root's launchd, across users")
        expect(ProcessSnapshot.kernelParentPID(-1) == nil && ProcessSnapshot.kernelParentPID(0) == nil, "no parent for pid 0 or below")
        let live = ProcessSnapshot.ancestry(of: getpid(), parent: ProcessSnapshot.kernelParentPID)
        expect(live.last == 1, "our real chain reaches launchd (\(live.count) processes)")
        let crossing = live.contains { pid in userID(pid).map { $0 != me } ?? false && pid != 1 }
        let short = ProcessSnapshot.ancestry(of: getpid(), parent: Services.parentPID)
        print("ProcessSnapshotTests: live ancestor chain \(live.count) processes, crosses another user below launchd: \(crossing); "
              + "Services.parentPID walk \(short.count)")
    }

    /// The matching rule on a fixed snapshot: a match on an ancestor alone is
    /// no match, an unrelated process that matches is still found.
    private static func testAncestorsAreExcluded() {
        let me = getpid()
        let token = "sh20-ancestor-\(UUID().uuidString)"
        let snapshot = ProcessSnapshot(entries: [
            entry(me, "/path/to/services-hub"),
            entry(201, "/Applications/Terminal wrapper-\(token) gateway run"),
            entry(202, "login shell-\(token)"),
            entry(301, "/opt/bin/worker-\(token) gateway run"),
            entry(302, "unrelated"),
        ], excluded: [me, 201, 202])
        expect(snapshot.pids(matching: "wrapper-\(token)") == [], "a pattern matching only an ancestor finds nothing")
        expect(snapshot.pids(matching: "shell-\(token)") == [], "nor does one matching only the ancestor's parent")
        expect(snapshot.pids(matching: "worker-\(token)") == [301], "an unrelated process that matches is found")
        expect(snapshot.pids(matching: "gateway run") == [301], "with an ancestor matching too, only the unrelated process is reported")
        expect(snapshot.pids(matching: "gateway run", excluding: [me]) == [201, 301], "the same table without the ancestors does report the ancestor")
        expect(ProcessSnapshot(entries: [entry(201, "wrapper")]).pids(matching: "wrapper") == [201],
               "a snapshot made with no ancestor list excludes only our own pid")
    }

    /// `\` before every ERE special character: a pattern matching exactly `string`.
    private static func exactPattern(_ string: String) -> String {
        "^" + string.map { "\\^$.|?*+()[]{}".contains($0) ? "\\\($0)" : String($0) }.joined() + "$"
    }

    /// Live, same-user processes: the observation reports a live ancestor-only
    /// match as not running and an unrelated child as running; and a table
    /// read by the kernel for a child of this test lists this test (its
    /// parent) among the ancestors and leaves out a sibling's match.
    private static func testAncestorExclusionOnLiveProcesses() {
        let token = "sh20-live-\(UUID().uuidString)"
        guard let ancestor = spawnChild(["wrapper", token]) else {
            failures.append("ancestor fixture did not start")
            return
        }
        defer { stop(ancestor) }
        guard let child = spawnChild(["worker", token]) else {
            failures.append("child fixture did not start")
            return
        }
        defer { stop(child) }
        let me = getpid()

        // Production observation on a table naming a live owned ancestor.
        let table = [entry(ancestor.processIdentifier, "wrapper \(token) serve"), entry(child.processIdentifier, "worker \(token) serve")]
        let running = { (pattern: String, excluded: Set<pid_t>) -> Bool in
            let manifest = ServiceManifest(id: "org.example.ancestor", name: "Ancestor", command: "/usr/bin/true",
                                           healthcheck: HealthCheck(type: .pgrep, patterns: [pattern]))
            let round = ProcessSnapshotRound(capture: { ProcessSnapshot(entries: table, excluded: excluded) }, pgrep: { _ in [] })
            return Services.observation(manifest, processes: round).running
        }
        let ancestors: Set<pid_t> = [me, ancestor.processIdentifier]
        expect(!running("wrapper \(token)", ancestors), "a live same-user ancestor-only match is not running")
        expect(running("worker \(token)", ancestors), "a live unrelated child that matches is running")
        expect(running("serve", ancestors), "a pattern both match is running through the child")
        expect(running("wrapper \(token)", [me]), "without the ancestor exclusion the same live process would count")

        // The kernel's own table, with a sibling of the app being "the app".
        guard let sibling = spawnChild([token, "sibling"]) else {
            failures.append("sibling fixture did not start")
            return
        }
        defer { stop(sibling) }
        // Wait until the kernel shows all three fixtures' own argv (after exec).
        let ready = Date().addingTimeInterval(5)
        while (ProcessSnapshot.capture().pids(matching: token, excluding: []) ?? []).count < 3 && Date() < ready { usleep(20_000) }
        let snapshot = ProcessSnapshot.capture(appPID: sibling.processIdentifier)
        expect(snapshot.excluded.contains(sibling.processIdentifier), "the app itself is excluded")
        expect(snapshot.excluded.contains(me), "its parent (this test) is an ancestor")
        expect(snapshot.excluded.contains(getppid()), "and its grandparent too")
        expect(snapshot.excluded.contains(1), "and the chain reaches launchd, whatever users lie between")
        expect(!snapshot.excluded.contains(child.processIdentifier), "a sibling is not an ancestor")
        let runner = CommandLine.arguments.joined(separator: " ")
        let ancestorOnly = exactPattern(runner)
        let runnerKept = snapshot.entries.contains { $0.pid == me }
        if runnerKept {
            expect(snapshot.pids(matching: ancestorOnly, excluding: [])?.contains(me) == true, "the ancestor-only pattern matches this test when nothing is excluded")
            expect(snapshot.pids(matching: ancestorOnly)?.contains(me) == false, "but not once its pid is the app's ancestor")
        } else {
            print("ProcessSnapshotTests: the runner's own command line is not printable ASCII; ancestor-only live check left to pgrep")
        }
        expect(snapshot.pids(matching: "worker \(token)") == [child.processIdentifier], "an unrelated live child is found")
        expect(snapshot.pids(matching: token) == [ancestor.processIdentifier, child.processIdentifier].sorted(),
               "everything else carrying the token is found, and the app itself (the sibling) is not")

        // pgrep itself, spawned by this test, drops this test as its ancestor.
        guard let data = pgrep(["-f", "--", ancestorOnly]), let theirs = Services.parsePIDLines(data) else {
            failures.append("pgrep did not answer for the ancestor pattern")
            return
        }
        expect(!theirs.contains(me), "pgrep excludes its ancestor, this test (\(theirs))")
        expect((ProcessSnapshot.capture().pids(matching: ancestorOnly) ?? []).allSatisfy(theirs.contains),
               "everything the snapshot reports for the ancestor-only pattern, pgrep reports too")
    }

    // MARK: - Parity with /usr/bin/pgrep

    private static func pgrep(_ arguments: [String], maxBytes: Int = 1 << 20) -> Data? {
        // Exit 1 is "no match"; 2 is pgrep's answer to an invalid regex.
        BoundedProcessRunner.output(executable: URL(fileURLWithPath: Paths.pgrep), arguments: arguments,
                                    timeout: 10, maxBytes: maxBytes, acceptedExitCodes: [0, 1, 2])
    }

    private static func spawnChild(_ arguments: [String]) -> Process? {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.arguments = [childFlag] + arguments
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { return nil }
        return child
    }

    private static func stop(_ child: Process) {
        if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        child.waitUntilExit()
    }

    private static func testParityWithPgrep() {
        let token = "sh20-parity-\(UUID().uuidString)"
        guard let child = spawnChild(["--profile", "demo", "gateway", "run", token, "a+b(c)"]) else {
            failures.append("parity child did not start")
            return
        }
        defer { stop(child) }
        // Not printable ASCII: the snapshot leaves it to pgrep.
        let wideToken = "sh20-wide-\(UUID().uuidString)"
        guard let wide = spawnChild([wideToken, "café"]) else {
            failures.append("non-ASCII child did not start")
            return
        }
        defer { stop(wide) }
        let pid = child.processIdentifier
        // Wait until the kernel shows the child's own argv (after exec).
        let ready = Date().addingTimeInterval(5)
        while (ProcessSnapshot.capture().pids(matching: token) ?? []).isEmpty && Date() < ready { usleep(20_000) }

        let cases: [(name: String, pattern: String, matchesChild: Bool)] = [
            ("plain word", token, true),
            ("regex metacharacters", "gateway +run +\(token) a\\+b\\(c\\)", true),
            ("starting with --profile", "--profile demo gateway run \(token)", true),
            ("anchored ^...$", "^.* \(childFlag) --profile demo gateway run \(token) a\\+b\\(c\\)$", true),
            ("matching nothing", "\(token)-absent", false),
            ("invalid regex", "\(token)(", false),
            ("invalid bracket", "[\(token)", false),
        ]
        for test in cases {
            let ours = ProcessSnapshot.capture().pids(matching: test.pattern)
            guard let data = pgrep(["-f", "--", test.pattern]), let theirs = Services.parsePIDLines(data) else {
                failures.append("pgrep did not answer for \(test.name)")
                continue
            }
            let reference = theirs.filter { $0 != getpid() }
            expect(reference == (test.matchesChild ? [pid] : []), "\(test.name): pgrep itself \(test.matchesChild ? "finds only the child" : "finds nothing") (\(reference))")
            if ProcessPattern(test.pattern) == nil {
                expect(ours == nil, "\(test.name): the snapshot gives no answer, pgrep decides")
            } else {
                expect(ours == reference, "\(test.name): snapshot \(ours ?? []) equals pgrep -f -- \(reference)")
            }
            let round = ProcessSnapshotRound()
            expect(round.patternAlive(test.pattern) == test.matchesChild, "\(test.name): the round's answer is pgrep's")
            expect(round.pgrepLaunches == (test.matchesChild ? 0 : 1), "\(test.name): pgrep launched only without a snapshot match")
        }

        // The non-ASCII child: not in the snapshot, found through pgrep, in
        // whatever locale this runs (`.` is one byte in C, `é` in UTF-8).
        let snapshot = ProcessSnapshot.capture()
        expect(!snapshot.entries.contains { $0.pid == wide.processIdentifier }, "a non-ASCII command line is not a snapshot entry")
        for pattern in ["\(wideToken) caf", "\(wideToken) caf.$", "\(wideToken) caf..$"] {
            guard let data = pgrep(["-f", "--", pattern]), let theirs = Services.parsePIDLines(data) else {
                failures.append("pgrep did not answer for \(pattern)")
                continue
            }
            let round = ProcessSnapshotRound()
            expect(round.patternAlive(pattern) == theirs.contains(wide.processIdentifier) && round.pgrepLaunches == 1,
                   "non-ASCII child: the round asks pgrep and takes its answer (\(pattern))")
        }
        expect(theirsFinds("\(wideToken) caf"), "pgrep finds the non-ASCII child")

        // The app's view: running while the child lives, stopped as soon as
        // it is gone, because each round reads the table again.
        let manifest = ServiceManifest(id: "org.example.parity", name: "Parity", command: "/usr/bin/true",
                                       healthcheck: HealthCheck(type: .pgrep, patterns: ["--profile demo gateway run \(token)", "a\\+b\\(c\\)"]))
        let live = ProcessSnapshotRound()
        expect(Services.observation(manifest, processes: live).running && live.pgrepLaunches == 0,
               "a live child matching every pattern is running, with no pgrep launched")
        stop(child)
        let after = ProcessSnapshotRound()
        expect(!Services.observation(manifest, processes: after).running, "after it exits, the next round shows Stopped")
        expect(!Services.isManifestRunning(manifest), "and so does the stop path's own pgrep")
    }

    private static func theirsFinds(_ pattern: String) -> Bool {
        guard let data = pgrep(["-f", "--", pattern]), let theirs = Services.parsePIDLines(data) else { return false }
        return !theirs.isEmpty
    }

    /// A pattern that only a root (or other user's) process matches: the
    /// snapshot cannot see it, so the round launches pgrep once and its
    /// answer is exactly the pre-#20 path's (`pidsMatchingCommand`). That
    /// path keeps only pids where `kill(pid, 0)` succeeds, which is EPERM for
    /// another user's process, so on main such a check already shows Stopped
    /// although pgrep lists the process; the round keeps that unchanged.
    private static func testFallbackFindsOtherUsersProcesses() {
        let candidates = ["^/usr/sbin/systemstats", "^/usr/libexec/logd", "^/usr/sbin/syslogd", "^/usr/sbin/notifyd",
                          "^/usr/libexec/UserEventAgent \\(System\\)", "^/usr/sbin/cfprefsd daemon"]
        let me = geteuid()
        for pattern in candidates {
            guard let data = pgrep(["-f", "--", pattern]), let pids = Services.parsePIDLines(data), !pids.isEmpty,
                  pids.allSatisfy({ (pid: pid_t) -> Bool in userID(pid).map { $0 != me } ?? false }) else { continue }
            let snapshot = ProcessSnapshot.capture()
            expect(snapshot.pids(matching: pattern) == [], "\(pattern): our own-user snapshot cannot see it")
            let round = ProcessSnapshotRound()
            let today = !Services.pidsMatchingCommand(pattern).isEmpty
            expect(round.patternAlive(pattern) == today, "\(pattern): the round's answer is the pre-#20 pgrep path's (\(today))")
            expect(round.pgrepLaunches == 1, "\(pattern): with exactly one pgrep launch")
            let manifest = ServiceManifest(id: "org.example.root-daemon", name: "Root daemon", command: "/usr/bin/true",
                                           healthcheck: HealthCheck(type: .pgrep, patterns: [pattern]))
            expect(Services.observation(manifest, processes: ProcessSnapshotRound()).running == Services.observation(manifest).running,
                   "\(pattern): the item shows what it shows without a round")
            let signalable = pids.filter { kill($0, 0) == 0 }.count
            print("ProcessSnapshotTests: other-user fallback checked with \(pattern): pgrep lists \(pids.count), "
                  + "kill(pid, 0) succeeds for \(signalable), so both paths show \(today ? "Running" : "Stopped")")
            return
        }
        print("ProcessSnapshotTests: SKIP other-user fallback: pgrep finds no root/other-user process for any of \(candidates.count) candidate patterns")
    }

    /// Every stable own-user process the snapshot keeps (not the runner or
    /// its ancestors) must be matched by `pgrep -U <uid> -f --` with its own
    /// exact (escaped `^...$`) command line, and everything the snapshot
    /// matches with that pattern pgrep must match too: then a snapshot match
    /// can never be a false Running. Stable: the same pid and string in the
    /// readings before and after. The processes the snapshot leaves to pgrep
    /// are counted by reason, with how many of them pgrep shows a different
    /// string for, so a Mac run shows which rule caught each disagreement.
    /// Only counts are printed, never command lines.
    private static func testOwnUserWholeTableParity() {
        let uid = geteuid()
        let started = Date()
        var skipped: [pid_t: (reason: ProcessSnapshot.Skip, raw: [CChar]?)] = [:]
        let before = ProcessSnapshot.capture(skipped: { skipped[$0] = ($1, $2) })
        guard let listing = pgrep(["-l", "-f", "-U", "\(uid)", "--", "."], maxBytes: 64 << 20) else {
            failures.append("pgrep -lf -U did not answer")
            return
        }
        let ancestors = before.excluded
        var asked: [(entry: ProcessSnapshot.Entry, pattern: String, theirs: Set<pid_t>)] = []
        var uncompilable = 0, unanswered = 0, otherRealUser = 0, gone = 0
        for entry in before.entries where !ancestors.contains(entry.pid) {
            guard let realUser = realUserID(entry.pid) else { gone += 1; continue }
            // `-U` selects by real uid, the snapshot by effective uid: a
            // setuid-style process of ours is outside what -U can confirm.
            guard realUser == uid else { otherRealUser += 1; continue }
            let pattern = exactPattern(String(decoding: bytes(entry.matchString), as: UTF8.self))
            guard ProcessPattern(pattern) != nil else { uncompilable += 1; continue }
            guard let data = pgrep(["-U", "\(uid)", "-f", "--", pattern]), let theirs = Services.parsePIDLines(data) else {
                unanswered += 1
                continue
            }
            asked.append((entry, pattern, Set(theirs)))
        }
        let after = ProcessSnapshot.capture()
        func table(_ snapshot: ProcessSnapshot) -> [pid_t: [CChar]] {
            Dictionary(snapshot.entries.map { ($0.pid, $0.matchString) }, uniquingKeysWith: { first, _ in first })
        }
        let first = table(before), second = table(after)
        let stable = Set(first.keys.filter { second[$0] == first[$0] })
        let known = Set(first.keys).union(skipped.keys).union(second.keys)
        let listed = parseLongListing(listing, known: known)

        var compared = 0, unstable = 0, differ = 0, pgrepOnly = 0, pgrepOnlyUnexplained = 0
        var categories: [String: Int] = [:]
        for item in asked {
            guard stable.contains(item.entry.pid) else { unstable += 1; continue }
            compared += 1
            let ours = Set((before.pids(matching: item.pattern) ?? []).filter(stable.contains))
            let theirs = item.theirs
            if !theirs.contains(item.entry.pid) || !ours.isSubset(of: theirs) {
                differ += 1
                categories[classify(ours: bytes(item.entry.matchString), theirs: listed[item.entry.pid]), default: 0] += 1
            }
            // pgrep may match more: a process left to pgrep with the same string.
            for extra in theirs.subtracting(ours) {
                pgrepOnly += 1
                if skipped[extra] == nil && first[extra] != nil && stable.contains(extra) { pgrepOnlyUnexplained += 1 }
            }
        }
        expect(compared > 0, "own-user parity compared some processes (\(compared))")
        expect(uncompilable == 0 && unanswered == 0, "every own-user pattern compiled and pgrep answered (\(uncompilable) uncompilable, \(unanswered) unanswered)")
        expect(differ == 0, "every stable own-user snapshot entry is matched by pgrep -U \(uid) -f with its own pattern: \(differ) of \(compared) differ \(categories.sorted { $0.key < $1.key })")
        expect(pgrepOnlyUnexplained == 0, "pgrep matches no stable snapshot entry the snapshot itself does not: \(pgrepOnlyUnexplained)")
        expect(ancestors.contains(getpid()) && ancestors.contains(getppid()), "the runner and its parent are left out as ancestors")
        expect(listed.keys.allSatisfy { !ancestors.contains($0) }, "pgrep -U lists none of the runner and its ancestors")

        // Which own-user processes the snapshot leaves to pgrep, and why.
        var byReason: [ProcessSnapshot.Skip: Int] = [:]
        var differentInPgrep: [ProcessSnapshot.Skip: Int] = [:]
        for (pid, skip) in skipped where !ancestors.contains(pid) {
            byReason[skip.reason, default: 0] += 1
            guard let theirs = listed[pid] else { continue }
            if skip.raw.map(bytes) != theirs { differentInPgrep[skip.reason, default: 0] += 1 }
        }
        let reasons = ProcessSnapshot.Skip.allCases.map { "\($0) \(byReason[$0] ?? 0) (\(differentInPgrep[$0] ?? 0) shown differently by pgrep)" }
        print("ProcessSnapshotTests: own-user parity compared \(compared) stable processes, \(differ) differ, "
              + "\(unstable + gone) unstable or gone, \(ancestors.count) ancestors left out, \(otherRealUser) with another real uid, "
              + "\(pgrepOnly) extra pgrep matches (same string, not a stable snapshot entry); "
              + String(format: "%.1f s", Date().timeIntervalSince(started)))
        print("ProcessSnapshotTests: own-user processes left to pgrep: " + reasons.joined(separator: ", "))
    }

    /// How pgrep's string for a differing process relates to ours; never the strings.
    private static func classify(ours: [UInt8], theirs: [UInt8]?) -> String {
        guard let theirs else { return "not listed by pgrep" }
        if theirs == ours { return "same string, different match" }
        if ours.starts(with: theirs) { return "pgrep's is a prefix of ours" }
        if theirs.starts(with: ours) { return "ours is a prefix of pgrep's" }
        let collapse = { (line: [UInt8]) in line.split(separator: 0x20).map(Array.init) }
        if collapse(ours) == collapse(theirs) { return "differs in spaces only" }
        if !theirs.contains(0x20), let first = collapse(ours).first,
           first.split(separator: 0x2F).last.map({ Array($0).starts(with: theirs) }) ?? false {
            return "pgrep matched the name only"
        }
        return "other"
    }

    /// Records are `pid text\n`; a text with a newline continues on the next
    /// line, so a line starts a record only when it begins with a known pid.
    private static func parseLongListing(_ data: Data, known: Set<pid_t>) -> [pid_t: [UInt8]] {
        var records: [pid_t: [UInt8]] = [:]
        var current: pid_t?
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false).map(Array.init)
        if lines.last == [] { lines.removeLast() }
        for line in lines {
            if let space = line.firstIndex(of: 0x20),
               let pid = pid_t(String(decoding: line[..<space], as: UTF8.self)), known.contains(pid), records[pid] == nil {
                records[pid] = Array(line[(space + 1)...])
                current = pid
            } else if let pid = current {
                records[pid]! += [0x0A] + line
            }
        }
        return records
    }

    private static func shortInfo(_ pid: pid_t) -> proc_bsdshortinfo? {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    /// Effective uid, for any user's process.
    private static func userID(_ pid: pid_t) -> uid_t? { shortInfo(pid)?.pbsi_uid }

    private static func realUserID(_ pid: pid_t) -> uid_t? { shortInfo(pid)?.pbsi_ruid }
}
