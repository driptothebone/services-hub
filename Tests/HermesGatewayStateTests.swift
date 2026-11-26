import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Hermes agent rows from the gateway state file (#27): the state-file
/// policy, its cache and the legacy pgrep mapping. Builds with
/// HermesGatewayState.swift alone; writes fixture files in its own temporary
/// folder only and never reads the real ~/.hermes.
@main
struct HermesGatewayStateTests {
    private static var failures: [String] = []
    private static var count = 0
    private static var root = ""
    private static let alive = getpid()
    /// No process has this pid (pid_max is far below it on macOS and Linux).
    private static let dead = Int(Int32.max)
    private static let nine = ["default", "alpha", "delta", "epsilon", "zeta", "eta", "theta", "gamma", "iota"]

    static func main() {
        var template = Array((NSTemporaryDirectory() + "/hermes-gateway-state-tests.XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else { fputs("FAIL: no temporary folder\n", stderr); exit(1) }
        root = String(cString: made)

        testLegacyPatternsMapToProfiles()
        testLegacyLaunchdLabelsMapToProfiles()
        testProfileAndHomeRules()
        testParse()
        testNineRowsRunFromOneRead()
        testProfileNotServedIsOff()
        testParkedIsNotRunning()
        testDeadPidIsOff()
        testGatewayNotRunningOrNotAGateway()
        testMissingAndBrokenFilesAreOffWithoutThrowing()
        testStandaloneProfileGateway()
        testStandaloneDefaultGateway()
        testNoSuchProfile()
        testLaunchdLabelNeedsTheProfileFolder()
        testCustomHermesHome()
        testOneLookPerRound()
        testDiagnosticsNoteChangesOnce()

        cleanUp(root)
        if failures.isEmpty {
            print("HermesGatewayStateTests: PASS (\(count) checks)")
        } else {
            failures.forEach { fputs("FAIL: \($0)\n", stderr) }
            exit(1)
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        count += 1
        if !condition() { failures.append(message) }
    }

    // MARK: - Fixtures

    /// A Hermes home in which `profiles` exist (`profiles/<name>` folders,
    /// as `hermes profile create` makes them): by default the eight agents.
    private static func freshHome(_ name: String, profiles: [String] = nine.filter { $0 != "default" }) -> String {
        let home = "\(root)/\(name)/.hermes"
        try? FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        for profile in profiles {
            try? FileManager.default.createDirectory(atPath: "\(home)/profiles/\(profile)", withIntermediateDirectories: true)
        }
        return home
    }

    /// Writes like Hermes does: a temporary file renamed over the old one.
    private static func write(_ text: String, to path: String) {
        let folder = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let temporary = path + ".tmp-\(UUID().uuidString)"
        guard FileManager.default.createFile(atPath: temporary, contents: Data(text.utf8)),
              rename(temporary, path) == 0 else {
            failures.append("fixture: could not write \(path)")
            return
        }
    }

    private static func state(pid: Int = Int(alive), gatewayState: String = "running", kind: String = "hermes-gateway",
                              served: [String]? = nine, parked: [String: String] = [:]) -> String {
        var object: [String: Any] = [
            "pid": pid, "kind": kind, "gateway_state": gatewayState, "parked_profiles": parked,
            "argv": ["hermes", "gateway", "run"], "start_time": 77696085, "platforms": ["telegram": ["state": "connected"]],
            "updated_at": "2026-11-18T12:15:47.141448+00:00", "active_work": NSNull(),
        ]
        if let served { object["served_profiles"] = served }
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func status(_ profile: String, home: String, round: HermesGatewayRound) -> HermesProfileStatus {
        round.status(HermesProfileCheck(profile: profile, hermesHome: home), userHome: root, defaultHome: "\(root)/unused")
    }

    private static func cleanUp(_ path: String) {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            _ = unlink(path)
            return
        }
        for entry in entries {
            let child = "\(path)/\(entry)"
            var info = stat()
            if lstat(child, &info) == 0, (UInt32(info.st_mode) & 0o170000) == 0o040000 {
                cleanUp(child)
            } else {
                _ = unlink(child)
            }
        }
        _ = rmdir(path)
    }

    // MARK: - Legacy manifests

    private static func testLegacyPatternsMapToProfiles() {
        let legacy = HermesProfileCheck.legacyProfile(pgrepPatterns:)
        expect(legacy(["--profile gamma gateway run"]) == "gamma", "--profile gamma gateway run is the gamma profile")
        expect(legacy(["--profile eta gateway run"]) == "eta", "any valid profile name maps")
        expect(legacy(["--profile my_agent-2 gateway run"]) == "my_agent-2", "underscores, hyphens and digits are profile characters")
        expect(legacy(["hermes_cli.main gateway run"]) == "default", "the bare module pattern is the default profile")
        expect(legacy(["--profile default gateway run"]) == "default", "an explicit default profile maps too")
        expect(legacy(nil) == nil && legacy([]) == nil, "no pattern is no Hermes profile")
        expect(legacy(["--profile gamma gateway run", "x"]) == nil, "two patterns stay a pgrep check")
        expect(legacy(["--profile gamma gateway run", "--profile gamma gateway run"]) == nil, "exactly one pattern, not one distinct pattern")
        expect(legacy(["--profile Gamma gateway run"]) == nil, "an upper-case name is not a Hermes profile id")
        expect(legacy(["--profile gamma gateway run --replace"]) == nil, "extra words stay a pgrep check")
        expect(legacy([" --profile gamma gateway run"]) == nil && legacy(["--profile  gamma gateway run"]) == nil,
               "only the installed spelling maps")
        expect(legacy(["--profile gateway run"]) == nil && legacy(["--profile  gateway run"]) == nil, "no profile name, no mapping")
        expect(legacy(["--profile ../x gateway run"]) == nil && legacy(["--profile a/b gateway run"]) == nil,
               "a name that is not one path component never maps")
        expect(legacy(["hermes_cli.main gateway run$"]) == nil && legacy(["--profile gamma gateway"]) == nil,
               "other patterns stay pgrep checks")
        expect(legacy(["--profile alpha gateway run"]) == "alpha", "a second named profile maps from the same pgrep pattern shape")
    }

    /// Hermes' LaunchAgent labels (`hermes_cli/gateway_launchd.py`
    /// `get_launchd_label`): `ai.hermes.gateway` or `ai.hermes.gateway-<profile>`.
    private static func testLegacyLaunchdLabelsMapToProfiles() {
        let legacy = HermesProfileCheck.legacyProfile(launchdLabel:)
        expect(legacy("ai.hermes.gateway-beta") == "beta", "ai.hermes.gateway-beta is the beta profile")
        expect(legacy("ai.hermes.gateway-my_agent-2") == "my_agent-2", "any valid profile name maps")
        expect(legacy("ai.hermes.gateway") == "default", "the bare label is the default profile")
        expect(legacy("ai.hermes.gateway-default") == "default", "an explicit default label maps too")
        expect(legacy(nil) == nil && legacy("") == nil, "no label is no Hermes profile")
        expect(legacy("ai.hermes.gateway-") == nil && legacy("ai.hermes.gateway--gamma") == nil, "no valid profile name, no mapping")
        expect(legacy("ai.hermes.gateway-Beta") == nil && legacy("ai.hermes.gateway-bëta") == nil,
               "a name that is not a Hermes profile id stays a launchd check")
        expect(legacy("ai.hermes.gateway-a/b") == nil && legacy("ai.hermes.gateway-a.b") == nil
               && legacy("ai.hermes.gateway-" + String(repeating: "a", count: 65)) == nil,
               "a name that is not one profile id never maps")
        expect(legacy("ai.hermes.gateway.beta") == nil && legacy("ai.hermes.gatewaybeta") == nil
               && legacy("com.example.ai.hermes.gateway-beta") == nil && legacy("AI.hermes.gateway-beta") == nil,
               "only Hermes' exact label spelling maps")
        expect(legacy("ai.hermes.gateway-beta ") == nil && legacy("ai.hermes.gateway-beta\n") == nil
               && legacy(" ai.hermes.gateway") == nil, "no surrounding whitespace")
        expect(legacy("ai.hermes.dashboard") == nil && legacy("com.example.worker") == nil, "other labels stay launchd checks")
    }

    private static func testProfileAndHomeRules() {
        expect(HermesProfileCheck.isValidProfile("a") && HermesProfileCheck.isValidProfile(String(repeating: "a", count: 64)),
               "1 to 64 characters")
        expect(!HermesProfileCheck.isValidProfile("") && !HermesProfileCheck.isValidProfile(String(repeating: "a", count: 65)),
               "empty or 65 characters is not a profile")
        expect(!HermesProfileCheck.isValidProfile("-gamma") && !HermesProfileCheck.isValidProfile("_gamma"), "must start with a letter or digit")
        expect(!HermesProfileCheck.isValidProfile("ga.ma") && !HermesProfileCheck.isValidProfile("gïmma"), "no dots or non-ASCII")
        let check = { (home: String?) in HermesProfileCheck(profile: "gamma", hermesHome: home).homeDirectory(userHome: "/u", defaultHome: "/u/.hermes") }
        expect(check(nil) == "/u/.hermes", "no hermes_home is the default home")
        expect(check("~") == "/u" && check("~/other/.hermes") == "/u/other/.hermes", "~ is the user's home")
        expect(check("/srv/hermes") == "/srv/hermes", "an absolute home is used as is")
        expect(check("relative/.hermes") == nil && check("") == nil && check("~gamma/.hermes") == nil
               && check("/a\nb") == nil, "relative, empty, ~user and control characters are invalid")
    }

    private static func testParse() {
        let parsed = HermesGatewayState.parse(Data(state(parked: ["beta": "config error"]).utf8))
        expect(parsed?.kind == "hermes-gateway" && parsed?.gatewayState == "running" && parsed?.pid == Int(alive),
               "the record's kind, state and pid are read")
        expect(parsed?.servedProfiles == nine && parsed?.parkedProfiles == ["beta"], "served and parked profiles are read")
        expect(HermesGatewayState.parse(Data(#"{"kind":"hermes-gateway","parked_profiles":{"a":{"why":1},"b":null}}"#.utf8))?
                .parkedProfiles == ["a", "b"], "a parked reason of any type still parks")
        expect(HermesGatewayState.parse(Data(state(served: nil).utf8))?.servedProfiles == nil, "no served_profiles is nil")
        expect(HermesGatewayState.parse(Data(#"{"pid":true}"#.utf8)) == nil, "a boolean pid is malformed, not pid 1")
        expect(HermesGatewayState.parse(Data(#"{"pid":1.5}"#.utf8)) == nil, "a fractional pid is malformed")
        expect(HermesGatewayState.parse(Data(#"{"served_profiles":"gamma"}"#.utf8)) == nil, "served_profiles must be a list")
        expect(HermesGatewayState.parse(Data(#"["gamma"]"#.utf8)) == nil && HermesGatewayState.parse(Data("{".utf8)) == nil
               && HermesGatewayState.parse(Data()) == nil, "not a JSON object is malformed")
    }

    // MARK: - Per-agent state

    private static func testNineRowsRunFromOneRead() {
        let home = freshHome("nine")
        write(state(), to: "\(home)/gateway_state.json")
        // A served profile's own file says stopped: ignored.
        write(state(gatewayState: "stopped", served: []), to: "\(home)/profiles/gamma/gateway_state.json")
        let cache = HermesGatewayStateCache()
        let first = HermesGatewayRound(cache: cache)
        expect(nine.allSatisfy { status($0, home: home, round: first) == .running }, "all nine served profiles are running")
        expect(cache.reads == 1, "nine rows read the state file once (got \(cache.reads))")
        let second = HermesGatewayRound(cache: cache)
        expect(nine.allSatisfy { status($0, home: home, round: second) == .running } && cache.reads == 1,
               "an unchanged file is not read again in the next round (got \(cache.reads))")
        write(state(served: nine.filter { $0 != "theta" }), to: "\(home)/gateway_state.json")
        let third = HermesGatewayRound(cache: cache)
        expect(status("theta", home: home, round: third) == .notServed && status("gamma", home: home, round: third) == .running,
               "a replaced file is read again: theta is no longer served")
        expect(cache.reads == 2, "the replacement costs one read (got \(cache.reads))")
    }

    private static func testProfileNotServedIsOff() {
        let home = freshHome("not-served")
        write(state(served: ["default", "gamma"]), to: "\(home)/gateway_state.json")
        let round = HermesGatewayRound(cache: HermesGatewayStateCache())
        let zeta = status("zeta", home: home, round: round)
        expect(zeta == .notServed && !zeta.isRunning, "a profile the gateway does not serve is not running")
        expect(status("gamma", home: home, round: round) == .running, "while a served one is")
    }

    private static func testParkedIsNotRunning() {
        let home = freshHome("parked")
        write(state(served: ["default", "gamma", "epsilon"], parked: ["epsilon": "adapter failed"]), to: "\(home)/gateway_state.json")
        let round = HermesGatewayRound(cache: HermesGatewayStateCache())
        let epsilon = status("epsilon", home: home, round: round)
        expect(epsilon == .parked && !epsilon.isRunning && epsilon.reason == "parked", "a parked profile is not running, reason parked")
        // Its own stale file cannot override the gateway that parked it.
        write(state(served: []), to: "\(home)/profiles/delta/gateway_state.json")
        write(state(served: ["default"], parked: ["delta": "x"]), to: "\(home)/gateway_state.json")
        expect(status("delta", home: home, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .parked,
               "parked by the shared gateway wins over the profile's own file")
    }

    private static func testDeadPidIsOff() {
        let home = freshHome("dead")
        write(state(pid: dead), to: "\(home)/gateway_state.json")
        let round = HermesGatewayRound(cache: HermesGatewayStateCache())
        expect(nine.allSatisfy { status($0, home: home, round: round) == .gatewayGone }, "a dead gateway pid is not running")
        for pid in [0, -1, Int(Int32.max) + 1] {
            write(state(pid: pid), to: "\(home)/gateway_state.json")
            expect(status("gamma", home: home, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .gatewayGone,
                   "pid \(pid) is never alive")
        }
        // The kernel is asked, not a process list: the seam sees each pid.
        var asked: [pid_t] = []
        write(state(), to: "\(home)/gateway_state.json")
        let seam = HermesGatewayRound(cache: HermesGatewayStateCache(), isAlive: { asked.append($0); return false })
        expect(status("gamma", home: home, round: seam) == .gatewayGone && asked == [alive], "liveness is asked for the file's pid")
    }

    private static func testGatewayNotRunningOrNotAGateway() {
        let home = freshHome("states")
        for value in ["stopped", "starting", "draining", "RUNNING"] {
            write(state(gatewayState: value), to: "\(home)/gateway_state.json")
            expect(status("gamma", home: home, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .gatewayNotRunning,
                   "gateway_state \(value) is not running")
        }
        write(state(kind: "hermes-dashboard"), to: "\(home)/gateway_state.json")
        expect(status("gamma", home: home, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .stateMalformed,
               "a record of another kind is not a gateway")
        write(#"{"gateway_state":"running","pid":\#(alive),"served_profiles":["gamma"]}"#, to: "\(home)/gateway_state.json")
        expect(status("gamma", home: home, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .stateMalformed,
               "a record without kind is not a gateway")
    }

    private static func testMissingAndBrokenFilesAreOffWithoutThrowing() {
        let missing = freshHome("missing")
        let round = HermesGatewayRound(cache: HermesGatewayStateCache())
        expect(status("gamma", home: missing, round: round) == .stateMissing, "no state file is not running")
        expect(status("default", home: "\(root)/no-such-folder/.hermes", round: round) == .stateMissing, "no Hermes home is not running")

        let broken = freshHome("broken")
        let file = "\(broken)/gateway_state.json"
        for text in ["{\"kind\": \"hermes-gateway\", ", "", "null", "\u{FEFF}garbage"] {
            write(text, to: file)
            expect(status("gamma", home: broken, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .stateMalformed,
                   "malformed content \(text.debugDescription) is not running")
        }
        write(String(repeating: " ", count: HermesGatewayState.maximumBytes) + state(), to: file)
        expect(status("gamma", home: broken, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .stateUnreadable,
               "a file over 1 MiB is not read")
        _ = unlink(file)
        mkdir(file, 0o700)
        expect(status("gamma", home: broken, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .stateUnreadable,
               "a folder at the path is unreadable")
        _ = rmdir(file)
        expect(mkfifo(file, 0o600) == 0, "fixture: a FIFO at the path")
        let started = Date()
        expect(status("gamma", home: broken, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .stateUnreadable
               && Date().timeIntervalSince(started) < 2, "a FIFO is refused without blocking")
        _ = unlink(file)
        write(state(), to: file)
        expect(chmod(file, 0o000) == 0, "fixture: an unreadable file")
        let denied = status("gamma", home: broken, round: HermesGatewayRound(cache: HermesGatewayStateCache()))
        // root can read a 0000 file; anyone else cannot.
        expect(geteuid() == 0 ? denied == .running : denied == .stateUnreadable, "a file we cannot open is unreadable (got \(denied))")
        _ = chmod(file, 0o600)
    }

    // MARK: - Gateways that run for one profile alone

    private static func testStandaloneProfileGateway() {
        let home = freshHome("standalone")
        // The shared gateway (pid `other`) serves default and gamma; zeta runs
        // its own gateway (its own process, writing in its own profile
        // folder, no served list).
        let other = Int(alive) == 1 ? 2 : 1
        write(state(pid: other, served: ["default", "gamma"]), to: "\(home)/gateway_state.json")
        write(state(pid: Int(alive), served: []), to: "\(home)/profiles/zeta/gateway_state.json")
        let cache = HermesGatewayStateCache()
        let isAlive: (pid_t) -> Bool = { $0 == alive || $0 == pid_t(other) }
        let round = HermesGatewayRound(cache: cache, isAlive: isAlive)
        expect(status("zeta", home: home, round: round) == .running, "a profile's own live gateway runs it")
        expect(cache.reads == 2, "the profile's own file is read only for the profile the shared gateway does not serve")
        write(state(pid: other, gatewayState: "stopped", served: []), to: "\(home)/profiles/iota/gateway_state.json")
        expect(status("iota", home: home, round: round) == .notServed, "a stopped own gateway keeps the shared answer")
        write(state(pid: Int(alive), served: ["iota"]), to: "\(home)/profiles/theta/gateway_state.json")
        expect(status("theta", home: home, round: round) == .notServed, "an own file that serves other profiles does not run this one")
        // The shared gateway's own pid in a profile's file is that gateway, which does not serve it.
        write(state(pid: other, served: []), to: "\(home)/profiles/epsilon/gateway_state.json")
        expect(status("epsilon", home: home, round: round) == .notServed, "the shared gateway's pid in a profile file does not count")
        write(state(pid: dead, served: []), to: "\(home)/profiles/alpha/gateway_state.json")
        expect(status("alpha", home: home, round: round) == .notServed, "a dead own gateway is not running")
    }

    private static func testStandaloneDefaultGateway() {
        let home = freshHome("standalone-default")
        write(state(served: nil), to: "\(home)/gateway_state.json")
        let round = HermesGatewayRound(cache: HermesGatewayStateCache())
        expect(status("default", home: home, round: round) == .running, "a gateway that lists no profiles runs the default profile")
        expect(status("gamma", home: home, round: round) == .notServed, "and no other")
        write(state(served: []), to: "\(home)/gateway_state.json")
        expect(status("default", home: home, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .running,
               "an empty served list is the same")
        write(state(served: ["gamma"]), to: "\(home)/gateway_state.json")
        expect(status("default", home: home, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .notServed,
               "a gateway that serves others but not default does not run default")
        // The default profile's own file is the shared one: profiles/default is not Hermes' layout.
        let other = Int(alive) == 1 ? 2 : 1
        write(state(pid: other, served: []), to: "\(home)/profiles/default/gateway_state.json")
        let seam = HermesGatewayRound(cache: HermesGatewayStateCache(), isAlive: { $0 == alive || $0 == pid_t(other) })
        expect(status("default", home: home, round: seam) == .notServed, "default never reads a profiles/default file")
    }

    /// A row whose profile was deleted (no `profiles/<name>` folder), while a
    /// live gateway serves others: Off, and the reason says so.
    private static func testNoSuchProfile() {
        let home = freshHome("no-such-profile", profiles: ["eta"])
        write(state(served: ["default", "gamma"], parked: ["epsilon": "adapter failed"]), to: "\(home)/gateway_state.json")
        let round = HermesGatewayRound(cache: HermesGatewayStateCache())
        let zeta = status("zeta", home: home, round: round)
        expect(zeta == .noSuchProfile && !zeta.isRunning && zeta.reason == "no such Hermes profile",
               "a profile with no folder is Off: no such Hermes profile (got \(zeta))")
        expect(status("eta", home: home, round: round) == .notServed, "an existing profile that is not served stays not served")
        expect(status("epsilon", home: home, round: round) == .parked, "parked wins, folder or not")
        expect(status("gamma", home: home, round: round) == .running, "a served profile needs no folder of its own")
        write(state(gatewayState: "stopped", served: []), to: "\(home)/profiles/iota/gateway_state.json")
        expect(status("iota", home: home, round: round) == .notServed, "a profile folder with a stale own file exists")
        write("x", to: "\(home)/profiles/theta")
        expect(status("theta", home: home, round: round) == .noSuchProfile, "a file where the folder should be is no profile")

        // Looked at once per round: a profile made during a round shows up in the next one.
        let made = HermesGatewayRound(cache: HermesGatewayStateCache())
        expect(status("delta", home: home, round: made) == .noSuchProfile, "delta does not exist yet")
        try? FileManager.default.createDirectory(atPath: "\(home)/profiles/delta", withIntermediateDirectories: true)
        expect(status("delta", home: home, round: made) == .noSuchProfile, "the round keeps the look it took")
        expect(status("delta", home: home, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .notServed,
               "the next round sees the new profile")

        // Only a live gateway that does not serve the profile is refined.
        let stopped = freshHome("no-such-profile-stopped", profiles: [])
        write(state(gatewayState: "stopped"), to: "\(stopped)/gateway_state.json")
        expect(status("zeta", home: stopped, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .gatewayNotRunning,
               "a stopped gateway keeps its own reason")
        let none = freshHome("no-such-profile-missing", profiles: [])
        expect(status("zeta", home: none, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .stateMissing,
               "a missing state file keeps its own reason")
        write(state(served: ["gamma"]), to: "\(none)/gateway_state.json")
        expect(status("default", home: none, round: HermesGatewayRound(cache: HermesGatewayStateCache())) == .notServed,
               "the default profile lives in the home itself, never in profiles/default")

        // Not proof: a profiles folder we may not look into.
        let locked = freshHome("no-such-profile-locked", profiles: [])
        write(state(served: ["gamma"]), to: "\(locked)/gateway_state.json")
        try? FileManager.default.createDirectory(atPath: "\(locked)/profiles", withIntermediateDirectories: true)
        expect(chmod("\(locked)/profiles", 0o000) == 0, "fixture: an unreadable profiles folder")
        let hidden = status("zeta", home: locked, round: HermesGatewayRound(cache: HermesGatewayStateCache()))
        _ = chmod("\(locked)/profiles", 0o700)
        // root may look in a 0000 folder; anyone else cannot.
        expect(geteuid() == 0 ? hidden == .noSuchProfile : hidden == .notServed,
               "a folder we cannot look into is not called missing (got \(hidden))")
    }

    /// Fix round 2: a Hermes launchd label is a profile only while that
    /// profile's folder is there. Stock Hermes labels a custom HERMES_HOME
    /// outside `profiles/` `ai.hermes.gateway-<8 hex>`; it has no folder.
    private static func testLaunchdLabelNeedsTheProfileFolder() {
        var asked: [String] = []
        func profile(_ label: String?, _ answer: HermesProfileFolder) -> String? {
            HermesProfileCheck.launchdProfile(label: label, home: "/h/.hermes") { asked.append($0); return answer }
        }
        expect(profile("ai.hermes.gateway-beta", .present) == "beta" && asked == ["/h/.hermes/profiles/beta"],
               "a label whose profile folder exists is that profile (asked \(asked))")
        asked = []
        expect(profile("ai.hermes.gateway-f16ec4c4", .absent) == nil && asked == ["/h/.hermes/profiles/f16ec4c4"],
               "a stock custom-home hash label with no folder stays a launchd check")
        expect(profile("ai.hermes.gateway-beta", .absent) == nil, "a profile label whose folder is gone stays a launchd check")
        expect(profile("ai.hermes.gateway-beta", .unknown) == nil, "a folder we cannot look at is not proof: launchd check")
        expect(profile("ai.hermes.gateway-default", .absent) == nil, "an explicit -default label needs profiles/default too")
        asked = []
        expect(profile("ai.hermes.gateway", .absent) == "default" && asked.isEmpty,
               "the bare label is the default profile without any folder look")
        expect(profile("com.example.worker", .present) == nil && profile("ai.hermes.gateway-Beta", .present) == nil
               && profile(nil, .present) == nil && asked.isEmpty, "any other label is never a profile and stats nothing")

        // The one stat both rules use.
        let home = freshHome("folder-states", profiles: ["gamma"])
        write("x", to: "\(home)/profiles/theta")
        expect(HermesProfileFolder.at("\(home)/profiles/gamma") == .present, "a folder is present")
        expect(HermesProfileFolder.at("\(home)/profiles/zeta") == .absent, "nothing there is absent")
        expect(HermesProfileFolder.at("\(home)/profiles/theta") == .absent, "a file is not a profile folder")
        expect(HermesProfileFolder.at("\(home)/profiles/theta/x") == .absent, "below a file (ENOTDIR) is absent")
        try? FileManager.default.createDirectory(atPath: "\(home)/locked", withIntermediateDirectories: true)
        expect(chmod("\(home)/locked", 0o000) == 0, "fixture: an unreadable folder")
        let hidden = HermesProfileFolder.at("\(home)/locked/profiles/gamma")
        _ = chmod("\(home)/locked", 0o700)
        expect(geteuid() == 0 ? hidden == .absent : hidden == .unknown, "below a folder we cannot search is unknown (got \(hidden))")

        // The round looks once and both rules share that look.
        let round = HermesGatewayRound(cache: HermesGatewayStateCache())
        let made = "\(home)/profiles/delta"
        expect(round.folder(made) == .absent, "delta does not exist yet")
        try? FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        expect(round.folder(made) == .absent && HermesGatewayRound(cache: HermesGatewayStateCache()).folder(made) == .present,
               "a round keeps its look; the next round sees the new folder")
    }

    private static func testCustomHermesHome() {
        let custom = "\(root)/custom-user/elsewhere"
        try? FileManager.default.createDirectory(atPath: custom, withIntermediateDirectories: true)
        write(state(), to: "\(custom)/gateway_state.json")
        let defaultHome = freshHome("default-home")
        write(state(served: []), to: "\(defaultHome)/gateway_state.json")
        let round = HermesGatewayRound(cache: HermesGatewayStateCache())
        let check = { (profile: String, home: String?) in
            round.status(HermesProfileCheck(profile: profile, hermesHome: home), userHome: "\(root)/custom-user", defaultHome: defaultHome)
        }
        expect(check("gamma", "~/elsewhere") == .running, "hermes_home ~/elsewhere is read")
        expect(check("gamma", nil) == .notServed, "no hermes_home reads the default home")
        expect(check("gamma", "elsewhere") == .invalidCheck && check("Gamma", nil) == .invalidCheck,
               "an invalid home or profile is an invalid check, never a read")
    }

    // MARK: - Rounds, cache and diagnostics

    private static func testOneLookPerRound() {
        let home = freshHome("round")
        let file = "\(home)/gateway_state.json"
        write(state(), to: file)
        let cache = HermesGatewayStateCache()
        let round = HermesGatewayRound(cache: cache)
        expect(status("gamma", home: home, round: round) == .running, "gamma is running")
        write(state(gatewayState: "stopped"), to: file)
        expect(status("delta", home: home, round: round) == .running && cache.reads == 1,
               "a round keeps the one look it took, for every row")
        expect(status("delta", home: home, round: HermesGatewayRound(cache: cache)) == .gatewayNotRunning && cache.reads == 2,
               "the next round sees the change")
    }

    private static func testDiagnosticsNoteChangesOnce() {
        let home = freshHome("notes")
        let file = "\(home)/gateway_state.json"
        var lines: [String] = []
        let cache = HermesGatewayStateCache(log: { lines.append($0) })
        for _ in 0..<3 { _ = status("default", home: home, round: HermesGatewayRound(cache: cache)) }
        expect(lines.count == 1 && lines[0].contains("missing") && lines[0].contains(file),
               "a missing file is noted once, not per probe (got \(lines))")
        write("{", to: file)
        for _ in 0..<2 { _ = status("default", home: home, round: HermesGatewayRound(cache: cache)) }
        expect(lines.count == 2 && lines[1].contains("malformed"), "then malformed, once")
        write(state(served: []), to: file)
        _ = status("default", home: home, round: HermesGatewayRound(cache: cache))
        expect(lines.count == 3 && lines[2].contains("readable"), "and readable again, once")
        let fine = freshHome("notes-fine")
        write(state(), to: "\(fine)/gateway_state.json")
        _ = status("default", home: fine, round: HermesGatewayRound(cache: cache))
        expect(lines.count == 3, "a file that is fine from the start is not noted")
    }
}
