import Foundation

/// #27 through the real manifest and status probe: installed Hermes agent
/// manifests (one pgrep pattern per agent) are read as `hermes-profile`
/// checks without rewriting the file, and a status round answers them from
/// the gateway state file with no pgrep, no process snapshot and one read for
/// nine rows. Runs with SERVICES_HUB_HOME_DIRECTORY on a scratch folder: the
/// fixture Hermes home is `<that>/.hermes`, never the real one.
@main
struct HermesProfileHealthTests {
    private static var failures: [String] = []
    private static var count = 0
    private static let agents = ["alpha", "delta", "epsilon", "zeta", "eta", "theta", "gamma", "iota"]
    private static let nine = ["default"] + agents

    static func main() throws {
        precondition(ProcessInfo.processInfo.environment["SERVICES_HUB_HOME_DIRECTORY"] != nil,
                     "run with SERVICES_HUB_HOME_DIRECTORY on a scratch folder")
        precondition(Paths.hermesHome.hasPrefix(Paths.home + "/"), "fixture Hermes home lives in the scratch home")
        // The eight agent profiles exist on this fixture Mac (`profiles/<name>`).
        for agent in agents {
            try FileManager.default.createDirectory(atPath: "\(Paths.hermesHome)/profiles/\(agent)", withIntermediateDirectories: true)
        }
        try testLegacyManifestsReadAsHermesProfiles()
        try testHermesProfileManifests()
        try testInstalledFileIsNotRewritten()
        try testNineRowsOneReadNoPgrep()
        try testNotRunningStatesCarryTheirReason()
        try testOtherPgrepChecksStillUseTheRound()
        try testLegacyManifestShapes()
        try testStockCustomHomeLaunchdLabels()
        try testEditorKeepsBothForms()

        if failures.isEmpty {
            print("HermesProfileHealthTests: PASS (\(count) checks)")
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

    /// An installed agent manifest as 1.3.16 loads it: one pgrep pattern.
    private static func legacy(_ profile: String) -> Data {
        let pattern = profile == "default" ? "hermes_cli.main gateway run" : "--profile \(profile) gateway run"
        return Data(#"{"schema_version":1,"id":"ai.hermes.agent-\#(profile)","name":"\#(profile.capitalized)","category":"Hermes Gateways","command":"/usr/bin/true","mode":"cooperative","healthcheck":{"type":"pgrep","patterns":["\#(pattern)"]}}"#.utf8)
    }

    private static func decode(_ data: Data) throws -> ServiceManifest {
        try JSONDecoder().decode(ServiceManifest.self, from: data)
    }

    /// Writes like Hermes does: a temporary file renamed over the old one.
    private static func writeState(pid: Int = Int(getpid()), gatewayState: String = "running",
                                   served: [String] = nine, parked: [String: String] = [:]) {
        let object: [String: Any] = ["pid": pid, "kind": "hermes-gateway", "gateway_state": gatewayState,
                                     "served_profiles": served, "parked_profiles": parked,
                                     "argv": ["hermes", "gateway", "run"], "start_time": 1]
        writeRaw(try! JSONSerialization.data(withJSONObject: object), to: HermesProfileCheck.sharedStateFile(home: Paths.hermesHome))
    }

    private static func writeRaw(_ data: Data, to path: String) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        let temporary = path + ".tmp-\(UUID().uuidString)"
        guard FileManager.default.createFile(atPath: temporary, contents: data), rename(temporary, path) == 0 else {
            failures.append("fixture: could not write \(path)")
            return
        }
    }

    /// A round whose process snapshot, pgrep and launchd job queries are
    /// counted. `jobPID` is what launchd reports for any job (nil: none).
    private final class CountingRound {
        var captures = 0
        var pgreps: [String] = []
        var jobQueries: [String] = []
        var jobPID: pid_t?
        let cache = HermesGatewayStateCache()
        lazy var round = ProcessSnapshotRound(
            capture: { [unowned self] in self.captures += 1; return ProcessSnapshot(entries: []) },
            pgrep: { [unowned self] in self.pgreps.append($0); return [] },
            isAlive: { _ in false },
            hermes: HermesGatewayRound(cache: cache),
            launchdJobPID: { [unowned self] in self.jobQueries.append($0); return self.jobPID })
    }

    // MARK: - Reading manifests

    private static func testLegacyManifestsReadAsHermesProfiles() throws {
        for profile in nine {
            let manifest = try decode(legacy(profile))
            expect(manifest.healthcheck.type == .pgrep, "\(profile): the decoded check is still the file's pgrep check")
            expect(manifest.hermesProfileCheck == HermesProfileCheck(profile: profile),
                   "\(profile): the installed pattern is read as hermes-profile \(profile)")
            expect(manifest.subtitle == "hermes · \(profile)" && manifest.kind == .daemon, "\(profile): the row says hermes · \(profile)")
        }
        let two = try decode(Data(#"{"id":"x.two","name":"Two","command":"/usr/bin/true","healthcheck":{"type":"pgrep","patterns":["--profile gamma gateway run","worker"]}}"#.utf8))
        expect(two.hermesProfileCheck == nil && two.subtitle.hasPrefix("pgrep · "), "two patterns stay a pgrep check")
        let other = try decode(Data(#"{"id":"x.other","name":"Other","command":"/usr/bin/true","healthcheck":{"type":"pgrep","patterns":["--profile gamma gateway run --replace"]}}"#.utf8))
        expect(other.hermesProfileCheck == nil, "another spelling stays a pgrep check")
    }

    private static func testHermesProfileManifests() throws {
        let source = Data(#"{"id":"x.gamma","name":"Gamma","command":"/usr/bin/true","healthcheck":{"type":"hermes-profile","profile":"gamma","hermes_home":"~/elsewhere/.hermes"}}"#.utf8)
        let manifest = try decode(source)
        expect(manifest.healthcheck.type == .hermesProfile
               && manifest.hermesProfileCheck == HermesProfileCheck(profile: "gamma", hermesHome: "~/elsewhere/.hermes"),
               "a hermes-profile check names its profile and home")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest)) as! [String: Any]
        let check = json["healthcheck"] as? [String: Any]
        expect(check?["type"] as? String == "hermes-profile" && check?["profile"] as? String == "gamma"
               && check?["hermes_home"] as? String == "~/elsewhere/.hermes", "it encodes back unchanged")
        expect(HealthProbeSchedule.interval(for: manifest) == HealthProbeSchedule.helperDefaultInterval, "probed every 5 s by default")
        for (name, check) in [("no profile", #"{"type":"hermes-profile"}"#),
                              ("invalid profile", #"{"type":"hermes-profile","profile":"Gamma"}"#),
                              ("path in profile", #"{"type":"hermes-profile","profile":"../gamma"}"#),
                              ("relative home", #"{"type":"hermes-profile","profile":"gamma","hermes_home":"elsewhere"}"#)] {
            let bad = Data(#"{"id":"x.bad","name":"Bad","command":"/usr/bin/true","healthcheck":\#(check)}"#.utf8)
            expect((try? decode(bad)) == nil, "\(name) is refused at decode")
        }
    }

    /// The owner's file keeps its bytes, so its trust hash and fingerprint stay.
    private static func testInstalledFileIsNotRewritten() throws {
        ManifestStore.ensureScaffold()
        let path = "\(Paths.pluginsEnabled)/hermes-gamma.json"
        let bytes = legacy("gamma")
        writeRaw(bytes, to: path)
        writeState()
        let loaded = ManifestStore.loadEnabled().first { $0.manifest.id == "ai.hermes.agent-gamma" }
        expect(loaded?.manifest.hermesProfileCheck?.profile == "gamma", "the enabled legacy manifest loads as the gamma profile")
        expect(loaded?.contentHash == ManifestStore.sha256(bytes), "its trust hash is the file's bytes")
        if let manifest = loaded?.manifest {
            expect(Services.isManifestRunning(manifest), "it reads Running from the state file")
            let encoded = String(decoding: try JSONEncoder().encode(manifest), as: UTF8.self)
            expect(encoded.contains("\"pgrep\"") && !encoded.contains("hermes-profile") && !encoded.contains("\"profile\""),
                   "re-encoding (fingerprint, editor) keeps the pgrep check")
        }
        expect(FileManager.default.contents(atPath: path) == bytes, "the manifest file is byte-identical after load and probe")
        _ = unlink(path)
    }

    // MARK: - Status rounds

    private static func testNineRowsOneReadNoPgrep() throws {
        writeState()
        let manifests = try nine.map { try decode(legacy($0)) }
        let snapshots = ProcessSnapshot.captureCount
        let launches = BoundedProcessRunner.launchCount
        let counting = CountingRound()
        let observed = manifests.map { Services.observation($0, processes: counting.round) }
        expect(observed.allSatisfy(\.running), "all nine agents read Running while the gateway serves them")
        expect(counting.cache.reads == 1, "nine rows read the state file once (got \(counting.cache.reads))")
        expect(counting.captures == 0 && counting.pgreps.isEmpty, "no process snapshot and no pgrep for these rows")
        expect(ProcessSnapshot.captureCount == snapshots && BoundedProcessRunner.launchCount == launches, "no helper process at all")
        let next = ProcessSnapshotRound(capture: { ProcessSnapshot(entries: []) }, pgrep: { _ in [] },
                                        hermes: HermesGatewayRound(cache: counting.cache))
        expect(manifests.allSatisfy { Services.observation($0, processes: next).running } && counting.cache.reads == 1,
               "an unchanged file is not read again in the next round")
        // Outside a round (start/stop waits): the shared cache, still no helper.
        expect(manifests.allSatisfy(Services.isManifestRunning) && BoundedProcessRunner.launchCount == launches,
               "probes outside a round launch nothing either")
    }

    private static func testNotRunningStatesCarryTheirReason() throws {
        let gamma = try decode(legacy("gamma"))
        func probe() -> Services.Observation { Services.observation(gamma, processes: CountingRound().round) }

        writeState(served: ["default", "alpha"])
        var seen = probe()
        expect(!seen.running && seen.probeFailure == .hermesProfile("profile not served by the Hermes gateway"),
               "a profile the gateway does not serve is Off (got \(String(describing: seen.probeFailure)))")

        writeState(parked: ["gamma": "adapter failed"])
        seen = probe()
        expect(!seen.running && seen.probeFailure?.reason == "parked", "a parked profile is not running, reason parked")
        let line = HealthProbeHold.diagnostic(id: "ai.hermes.agent-gamma", failure: seen.probeFailure, listener: seen.listener,
                                              wasRunning: true, previousMisses: 0,
                                              decision: HealthProbeHold.decide(probeRunning: false, listener: seen.listener,
                                                                               wasRunning: true, misses: 0))
        expect(line?.contains("parked") == true, "the diagnostics line names the reason (got \(line ?? "nil"))")

        writeState(pid: Int(Int32.max))
        seen = probe()
        expect(!seen.running && seen.probeFailure?.reason == "Hermes gateway process is gone", "a dead gateway pid is Off")

        writeState(gatewayState: "stopped")
        expect(probe().probeFailure?.reason == "Hermes gateway not running", "a stopped gateway is Off")

        writeRaw(Data("{\"kind\":".utf8), to: HermesProfileCheck.sharedStateFile(home: Paths.hermesHome))
        seen = probe()
        expect(!seen.running && seen.probeFailure?.reason == "Hermes gateway state file malformed", "a malformed file is Off")

        _ = unlink(HermesProfileCheck.sharedStateFile(home: Paths.hermesHome))
        seen = probe()
        expect(!seen.running && seen.probeFailure?.reason == "no Hermes gateway state file", "a missing file is Off")
        writeState()
    }

    private static func testOtherPgrepChecksStillUseTheRound() throws {
        let plain = ServiceManifest(id: "x.plain", name: "Plain", command: "/usr/bin/true",
                                    healthcheck: HealthCheck(type: .pgrep, patterns: ["absent-\(UUID().uuidString)"]))
        let counting = CountingRound()
        expect(!Services.observation(plain, processes: counting.round).running, "an absent pattern is not running")
        expect(counting.captures == 1 && counting.pgreps.count == 1 && counting.cache.reads == 0,
               "a plain pgrep check still reads the snapshot and asks pgrep, and no Hermes file")
        // Its miss carries its reason too: the diagnostics line names it.
        let again = CountingRound() // kept alive: its closures hold it unowned
        let seen = Services.observation(plain, processes: again.round)
        expect(seen.probeFailure == .notFound && seen.listener == .notApplicable,
               "a failed pgrep check reports no matching process (got \(String(describing: seen.probeFailure)))")
        let line = HealthProbeHold.diagnostic(id: "x.plain", failure: seen.probeFailure, listener: seen.listener,
                                              wasRunning: true, previousMisses: 0,
                                              decision: HealthProbeHold.decide(probeRunning: false, listener: seen.listener,
                                                                               wasRunning: true, misses: 0))
        expect(line?.contains("no matching process or job") == true && line?.contains("probe passed") == false,
               "the diagnostics line says no matching process or job, not probe passed (got \(line ?? "nil"))")
    }

    // MARK: - Legacy manifest shapes

    /// Covers a single pgrep pattern with `require_all`, the default pattern,
    /// a scan-imported launchd job now served by the shared gateway, and a row
    /// whose profile no longer exists.
    private static func testLegacyManifestShapes() throws {
        // The profile folder exists, but its standalone launchd job is gone.
        try FileManager.default.createDirectory(atPath: "\(Paths.hermesHome)/profiles/beta", withIntermediateDirectories: true)
        let alpha = try decode(Data(#"{"schema_version":1,"id":"ai.hermes.gateway-alpha","name":"Alpha","category":"Hermes Gateways","command":"/usr/bin/true","mode":"cooperative","healthcheck":{"type":"pgrep","patterns":["--profile alpha gateway run"],"require_all":true}}"#.utf8))
        let bare = try decode(Data(#"{"schema_version":1,"id":"ai.hermes.gateway","name":"Default","category":"Hermes Gateways","command":"/usr/bin/true","mode":"cooperative","healthcheck":{"type":"pgrep","patterns":["hermes_cli.main gateway run"]}}"#.utf8))
        let beta = try decode(Data(#"{"schema_version":1,"id":"scan.job-ai-hermes-gateway-beta","name":"Beta","category":"Bots & gateways","launchd":{"label":"ai.hermes.gateway-beta"},"mode":"cooperative","healthcheck":{"type":"launchd"}}"#.utf8))
        expect(alpha.healthcheck.requireAll == true && alpha.hermesProfileCheck == HermesProfileCheck(profile: "alpha"),
               "Alpha's one pattern with require_all is the alpha profile")
        expect(bare.hermesProfileCheck == HermesProfileCheck(profile: "default"), "ai.hermes.gateway's pattern is the default profile")
        expect(beta.healthcheck.type == .launchd && beta.hermesProfileCheck == HermesProfileCheck(profile: "beta"),
               "Beta's launchd label ai.hermes.gateway-beta is the beta profile")
        expect(beta.subtitle == "hermes · beta" && beta.kind == .daemon, "Beta's row says hermes · beta")
        let betaJSON = String(decoding: try JSONEncoder().encode(beta), as: UTF8.self)
        expect(betaJSON.contains("\"launchd\"") && betaJSON.contains("ai.hermes.gateway-beta")
               && !betaJSON.contains("hermes-profile") && !betaJSON.contains("\"profile\""),
               "re-encoding keeps Beta's launchd check and job (got \(betaJSON))")
        let alphaJSON = String(decoding: try JSONEncoder().encode(alpha), as: UTF8.self)
        expect(alphaJSON.contains("\"require_all\":true") && alphaJSON.contains("\"pgrep\""), "re-encoding keeps Alpha's pgrep check")
        let other = try decode(Data(#"{"id":"x.worker","name":"Worker","launchd":{"label":"com.example.worker"},"healthcheck":{"type":"launchd"}}"#.utf8))
        let dashboard = try decode(Data(#"{"id":"x.dash","name":"Dash","launchd":{"label":"ai.hermes.dashboard"},"healthcheck":{"type":"launchd"}}"#.utf8))
        expect(other.hermesProfileCheck == nil && other.subtitle == "launchd · com.example.worker"
               && dashboard.hermesProfileCheck == nil, "any other launchd label stays a launchd check")

        // The shared gateway serves Beta: all three are Running, from one read, with no helper.
        try FileManager.default.createDirectory(atPath: "\(Paths.hermesHome)/profiles/beta", withIntermediateDirectories: true)
        writeState(served: ["default", "alpha", "beta"])
        let launches = BoundedProcessRunner.launchCount
        let counting = CountingRound()
        let rows = [alpha, bare, beta].map { Services.observation($0, processes: counting.round) }
        expect(rows.allSatisfy { $0.running && $0.probeFailure == nil }, "Alpha, Default and Beta read Running")
        expect(counting.cache.reads == 1 && counting.captures == 0 && counting.pgreps.isEmpty
               && BoundedProcessRunner.launchCount == launches, "one file read, no pgrep, no launchctl")
        expect(counting.jobQueries.isEmpty, "Beta's row asks launchd nothing (got \(counting.jobQueries))")

        // Beta no longer served: Off with the gateway's reason, never a launchctl answer.
        writeState(served: ["default", "alpha"])
        let off = Services.observation(beta, processes: CountingRound().round)
        expect(!off.running && off.probeFailure?.reason == "profile not served by the Hermes gateway"
               && BoundedProcessRunner.launchCount == launches, "an unserved Beta is Off, reason not served")

        // The manifest remains enabled after its profile folder is removed.
        let zeta = try decode(legacy("zeta"))
        _ = rmdir("\(Paths.hermesHome)/profiles/zeta")
        let gone = Services.observation(zeta, processes: CountingRound().round)
        expect(!gone.running && gone.probeFailure?.reason == "no such Hermes profile",
               "a deleted profile's row is Off: no such Hermes profile (got \(String(describing: gone.probeFailure)))")
        try FileManager.default.createDirectory(atPath: "\(Paths.hermesHome)/profiles/zeta", withIntermediateDirectories: true)
        writeState()
    }

    // MARK: - Stock Hermes launchd labels

    /// A scan-imported row of a Hermes gateway LaunchAgent, as 1.3.16 writes it.
    private static func launchdRow(_ label: String) throws -> ServiceManifest {
        try decode(Data(#"{"schema_version":1,"id":"scan.job-\#(label.replacingOccurrences(of: ".", with: "-"))","name":"Gateway","category":"Bots & gateways","launchd":{"label":"\#(label)"},"mode":"cooperative","healthcheck":{"type":"launchd"}}"#.utf8))
    }

    private static func launchdDiagnostic(_ id: String, _ seen: Services.Observation) -> String? {
        HealthProbeHold.diagnostic(id: id, failure: seen.probeFailure, listener: seen.listener,
                                   wasRunning: true, previousMisses: 0,
                                   decision: HealthProbeHold.decide(probeRunning: false, listener: seen.listener,
                                                                    wasRunning: true, misses: 0))
    }

    /// Stock Hermes (`_profile_suffix`, `get_launchd_label`) labels a custom
    /// `HERMES_HOME` outside `profiles/` `ai.hermes.gateway-<8 hex of its
    /// path>`: same spelling as a profile's label. No `profiles/<hash>`
    /// folder exists, so the row stays the launchd check it was before #27.
    private static func testStockCustomHomeLaunchdLabels() throws {
        writeState(served: ["default", "alpha", "beta"]) // a healthy, unrelated default gateway
        let label = "ai.hermes.gateway-f16ec4c4"
        let custom = try launchdRow(label)
        expect(!FileManager.default.fileExists(atPath: "\(Paths.hermesHome)/profiles/f16ec4c4"), "fixture: no f16ec4c4 profile folder")
        expect(custom.hermesProfileCheck == nil && custom.subtitle == "launchd · \(label)" && custom.kind == .daemon,
               "a custom-home job's row stays a launchd row (got \(custom.subtitle))")

        let live = CountingRound() // kept alive: its closures hold it unowned
        live.jobPID = 4242
        let up = Services.observation(custom, processes: live.round)
        expect(up.running && up.probeFailure == nil, "a live custom-home job reads Running (got \(String(describing: up.probeFailure)))")
        expect(live.jobQueries == [label], "its job is queried exactly once (got \(live.jobQueries))")
        expect(live.cache.reads == 0 && live.captures == 0 && live.pgreps.isEmpty, "and no Hermes file, snapshot or pgrep")

        let absent = CountingRound()
        let down = Services.observation(custom, processes: absent.round)
        expect(!down.running && down.probeFailure == .notFound && absent.jobQueries == [label],
               "with its job gone it is Off from launchd (got \(String(describing: down.probeFailure)))")
        let line = launchdDiagnostic(custom.id, down)
        expect(line?.contains("no matching process or job") == true && line?.contains("no such Hermes profile") == false,
               "its diagnostics line has launchd's reason, never no such Hermes profile (got \(line ?? "nil"))")

        // Beta: profile folder there, job gone -> read from the gateway state.
        let betaLabel = "ai.hermes.gateway-beta"
        let betaFolder = "\(Paths.hermesHome)/profiles/beta"
        try FileManager.default.createDirectory(atPath: betaFolder, withIntermediateDirectories: true)
        let beta = try launchdRow(betaLabel)
        let served = CountingRound()
        let betaUp = Services.observation(beta, processes: served.round)
        expect(betaUp.running && served.jobQueries.isEmpty && served.cache.reads == 1,
               "Beta with its folder reads Running from the state file, 0 job queries (got \(served.jobQueries))")
        expect(beta.subtitle == "hermes · beta", "and its row says hermes · beta")

        // The same label once the folder is gone: a plain launchd check again.
        expect(rmdir(betaFolder) == 0, "fixture: remove Beta's folder")
        expect(beta.hermesProfileCheck == nil && beta.subtitle == "launchd · \(betaLabel)",
               "without its folder Beta's row is a launchd row (got \(beta.subtitle))")
        let plain = CountingRound()
        plain.jobPID = 4243
        let plainUp = Services.observation(beta, processes: plain.round)
        expect(plainUp.running && plain.jobQueries == [betaLabel] && plain.cache.reads == 0,
               "it reads Running from its live job, one job query (got \(plain.jobQueries))")
        let plainGone = CountingRound()
        let plainDown = Services.observation(beta, processes: plainGone.round)
        expect(!plainDown.running && plainDown.probeFailure == .notFound && plainGone.jobQueries == [betaLabel],
               "and Off from launchd with no job (got \(String(describing: plainDown.probeFailure)))")
        try FileManager.default.createDirectory(atPath: betaFolder, withIntermediateDirectories: true)

        // The bare label is the default home's job: the default profile, folder or not.
        let bare = try launchdRow("ai.hermes.gateway")
        expect(bare.hermesProfileCheck == HermesProfileCheck(profile: "default") && bare.subtitle == "hermes · default",
               "ai.hermes.gateway is the default profile")
        let bareRound = CountingRound()
        expect(Services.observation(bare, processes: bareRound.round).running && bareRound.jobQueries.isEmpty,
               "and reads Running from the state file with no job query")
        writeState()
    }

    // MARK: - Editor

    private static func testEditorKeepsBothForms() throws {
        let hermes = try decode(Data(#"{"id":"x.gamma","name":"Gamma","command":"/usr/bin/true","healthcheck":{"type":"hermes-profile","profile":"gamma","hermes_home":"/srv/hermes"}}"#.utf8))
        let generation = ManifestGeneration(id: hermes.id, sourcePath: "/unused/x.gamma.json", contentHash: "fixture", filesystemIdentity: "fixture")
        let edit = ServiceFormModel(editing: hermes, generation: generation)
        expect(edit.offersHermesProfile && edit.healthType == .hermesProfile && edit.hermesProfile == "gamma" && edit.isValid,
               "a hermes-profile manifest opens in the editor")
        edit.name = "Renamed"
        let built = edit.build().healthcheck
        expect(built.type == .hermesProfile && built.profile == "gamma" && built.hermesHome == "/srv/hermes",
               "an unrelated edit keeps profile and hermes_home")
        edit.hermesProfile = "Not A Profile"
        expect(!edit.isValid, "an invalid profile name cannot be saved")

        let legacyManifest = try decode(legacy("delta"))
        let legacyEdit = ServiceFormModel(editing: legacyManifest, generation: ManifestGeneration(
            id: legacyManifest.id, sourcePath: "/unused/delta.json", contentHash: "fixture", filesystemIdentity: "fixture"))
        expect(!legacyEdit.offersHermesProfile && legacyEdit.healthType == .pgrep, "a legacy manifest still edits as pgrep")
        legacyEdit.name = "Delta 2"
        expect(legacyEdit.build().healthcheck.patterns == ["--profile delta gateway run"]
               && legacyEdit.build().hermesProfileCheck?.profile == "delta", "and saving it keeps the pattern, still read as delta")
        expect(!ServiceFormModel().offersHermesProfile, "a new item is not offered the Hermes check")

        let beta = try decode(Data(#"{"schema_version":1,"id":"scan.job-ai-hermes-gateway-beta","name":"Beta","category":"Bots & gateways","launchd":{"label":"ai.hermes.gateway-beta"},"mode":"cooperative","healthcheck":{"type":"launchd"}}"#.utf8))
        let betaEdit = ServiceFormModel(editing: beta, generation: ManifestGeneration(
            id: beta.id, sourcePath: "/unused/beta.json", contentHash: "fixture", filesystemIdentity: "fixture"))
        expect(!betaEdit.offersHermesProfile && betaEdit.healthType == .launchd, "Beta's scan import still edits as launchd")
        betaEdit.name = "Beta 2"
        let betaBuilt = betaEdit.build()
        expect(betaBuilt.healthcheck.type == .launchd && betaBuilt.launchd?.label == "ai.hermes.gateway-beta"
               && betaBuilt.hermesProfileCheck?.profile == "beta", "and saving it keeps the launchd job, still read as beta")
    }
}
