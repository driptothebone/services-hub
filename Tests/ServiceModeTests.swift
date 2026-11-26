import Foundation

/// Contract tests for lifecycle ownership (`ServiceMode`): explicit `mode` wins,
/// legacy supervisor manifests (autostart/restart present) resolve supervised,
/// bare manifests resolve cooperative, and unknown policy/schema values are rejected
/// instead of falling back silently.
@main
struct ServiceModeTests {
    private static var failures: [String] = []

    static func main() {
        testLegacyRestartManifestIsSupervised()
        testLegacyAutostartManifestIsSupervised()
        testBareManifestIsCooperative()
        testExplicitModeBeatsLegacyInference()
        testUnknownModeStringIsRejected()
        testUnsupportedPolicyValues()
        testUppercaseModeStringDecodes()
        testFormBuiltSupervisedManifestEncodesModeAndRestart()
        testCooperativeManifestEncodesNoLifecycleFields()
        testLaunchdManifestDecodesWithoutCommand()
        testLaunchdForcesCooperativeEvenIfMarkedSupervised()
        testLaunchdManifestEncodesWithoutCommandKey()
        testExecManifestStillRequiresCommand()
        testSwitchManifestDecodesWithoutCommand()
        testSwitchForcesCooperativeEvenIfMarkedSupervised()
        testSwitchManifestEncodesWithoutCommandKey()
        testSwitchPlusLaunchdIsRejected()

        if failures.isEmpty {
            print("ServiceModeTests: PASS (17 tests)")
        } else {
            failures.forEach { fputs("FAIL: \($0)\n", stderr) }
            exit(1)
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { failures.append(message) }
    }

    private static func decode(_ json: String) -> ServiceManifest? {
        try? JSONDecoder().decode(ServiceManifest.self, from: Data(json.utf8))
    }

    private static func manifestJSON(extra: String) -> String {
        """
        {
          "id": "com.example.mode-test", "name": "Mode Test",
          "command": "/usr/bin/true"\(extra.isEmpty ? "" : ",")
          \(extra)
          ,"healthcheck": { "type": "pidfile", "path": "/tmp/mode-test.pid" }
        }
        """
    }

    private static let launchdJSON = """
    {
      "id": "com.example.launchd-test", "name": "Launchd Test",
      "launchd": { "label": "ai.example.job" },
      "healthcheck": { "type": "pgrep", "patterns": ["example-job run"] }
    }
    """

    private static func testLaunchdManifestDecodesWithoutCommand() {
        let m = decode(launchdJSON)
        expect(m != nil, "launchd manifest decodes with no command key")
        expect(m?.launchd?.label == "ai.example.job", "launchd label decodes")
        expect(m?.resolvedMode == .cooperative, "launchd manifest resolves cooperative")
    }

    private static func testLaunchdForcesCooperativeEvenIfMarkedSupervised() {
        let json = launchdJSON.replacingOccurrences(
            of: "\"launchd\":",
            with: "\"mode\": \"supervised\", \"autostart\": true, \"launchd\":"
        )
        let m = decode(json)
        expect(m?.resolvedMode == .cooperative,
               "launchd manifest is cooperative even with mode/autostart set")
    }

    private static func testLaunchdManifestEncodesWithoutCommandKey() {
        guard let m = decode(launchdJSON), let data = try? JSONEncoder().encode(m),
              let text = String(data: data, encoding: .utf8) else {
            failures.append("launchd manifest re-encodes")
            return
        }
        // Omitting "command" makes older builds (no launchd support) fail decode
        // instead of mis-running the manifest as an exec service.
        expect(!text.contains("\"command\""), "launchd manifest encodes without a command key")
        expect(text.contains("\"launchd\""), "launchd manifest encodes the launchd block")
    }

    private static let switchJSON = """
    {
      "id": "com.example.switch-test", "name": "Switch Test",
      "switch": { "state_file": "~/Library/Application Support/Example/state.json" },
      "healthcheck": { "type": "tcp", "host": "127.0.0.1", "port": 8788 }
    }
    """

    private static func testSwitchManifestDecodesWithoutCommand() {
        let m = decode(switchJSON)
        expect(m != nil, "switch manifest decodes with no command key")
        expect(m?.switchControl?.stateFile.hasSuffix("state.json") == true, "switch state_file decodes")
        expect(m?.resolvedMode == .cooperative, "switch manifest resolves cooperative")
    }

    private static func testSwitchForcesCooperativeEvenIfMarkedSupervised() {
        let json = switchJSON.replacingOccurrences(
            of: "\"switch\":",
            with: "\"mode\": \"supervised\", \"autostart\": true, \"switch\":"
        )
        expect(decode(json)?.resolvedMode == .cooperative,
               "switch manifest is cooperative even with mode/autostart set")
    }

    private static func testSwitchManifestEncodesWithoutCommandKey() {
        guard let m = decode(switchJSON), let data = try? JSONEncoder().encode(m),
              let text = String(data: data, encoding: .utf8) else {
            failures.append("switch manifest re-encodes")
            return
        }
        expect(!text.contains("\"command\""), "switch manifest encodes without a command key")
        expect(text.contains("\"switch\""), "switch manifest encodes the switch block")
    }

    private static func testSwitchPlusLaunchdIsRejected() {
        let json = switchJSON.replacingOccurrences(
            of: "\"switch\":",
            with: "\"launchd\": { \"label\": \"ai.example.job\" }, \"switch\":"
        )
        expect(decode(json) == nil, "a manifest can't be both launchd-backed and a switch")
    }

    private static func testExecManifestStillRequiresCommand() {
        let json = """
        {
          "id": "com.example.no-command", "name": "No Command",
          "healthcheck": { "type": "pidfile", "path": "/tmp/x.pid" }
        }
        """
        expect(decode(json) == nil, "exec manifest without command still fails decode")
    }

    private static func testLegacyRestartManifestIsSupervised() {
        let m = decode(manifestJSON(extra: "\"restart\": \"on-failure\""))
        expect(m?.resolvedMode == .supervised, "legacy manifest with restart resolves supervised")
    }

    private static func testLegacyAutostartManifestIsSupervised() {
        let m = decode(manifestJSON(extra: "\"autostart\": true"))
        expect(m?.resolvedMode == .supervised, "legacy manifest with autostart resolves supervised")
    }

    private static func testBareManifestIsCooperative() {
        let m = decode(manifestJSON(extra: ""))
        expect(m?.resolvedMode == .cooperative, "bare manifest resolves cooperative")
    }

    private static func testExplicitModeBeatsLegacyInference() {
        let coop = decode(manifestJSON(extra: "\"mode\": \"cooperative\", \"restart\": \"always\""))
        expect(coop?.resolvedMode == .cooperative, "explicit cooperative beats legacy restart field")
        let sup = decode(manifestJSON(extra: "\"mode\": \"supervised\""))
        expect(sup?.resolvedMode == .supervised, "explicit supervised needs no legacy fields")
    }

    private static func testUnknownModeStringIsRejected() {
        let bare = decode(manifestJSON(extra: "\"mode\": \"banana\""))
        expect(bare == nil, "unknown mode string rejects the manifest")
        let legacy = decode(manifestJSON(extra: "\"mode\": \"banana\", \"restart\": \"no\""))
        expect(legacy == nil, "unknown mode cannot fall back to supervised")
    }

    private static func testUnsupportedPolicyValues() {
        for (field, extra) in [
            ("schema_version", "\"schema_version\": 2"),
            ("restart", "\"restart\": \"sometimes\""),
            ("stop.strategy", "\"stop\": {\"strategy\": \"port-kill\"}"),
            ("stop.fallback", "\"stop\": {\"fallback\": \"anything\"}"),
            ("stop.timeout_seconds", "\"stop\": {\"timeout_seconds\": -1}")
        ] {
            do {
                _ = try JSONDecoder().decode(ServiceManifest.self, from: Data(manifestJSON(extra: extra).utf8))
                failures.append("unsupported \(field) accepted")
            } catch {
                expect(error.localizedDescription.contains(field), "clear error names invalid \(field)")
            }
        }
        for (field, value) in [("interval_seconds", "-1"), ("timeout_seconds", "0"), ("start_period_seconds", "-1"), ("match", "\"exact\"")] {
            let json = manifestJSON(extra: "").replacingOccurrences(of: "\"type\": \"pidfile\"", with: "\"type\": \"pidfile\", \"\(field)\": \(value)")
            do {
                _ = try JSONDecoder().decode(ServiceManifest.self, from: Data(json.utf8))
                failures.append("unsupported healthcheck.\(field) accepted")
            } catch {
                expect(error.localizedDescription.contains(field), "clear health policy error")
            }
        }
    }

    private static func testUppercaseModeStringDecodes() {
        let m = decode(manifestJSON(extra: "\"mode\": \"SUPERVISED\""))
        expect(m?.resolvedMode == .supervised, "mode string is case-insensitive")
    }

    private static func testFormBuiltSupervisedManifestEncodesModeAndRestart() {
        let m = ServiceManifest(
            id: "com.example.mode-test", name: "Mode Test",
            command: "/usr/bin/true",
            mode: .supervised, autostart: true, restart: "always",
            healthcheck: HealthCheck(type: .pidfile, path: "/tmp/mode-test.pid")
        )
        guard let data = try? JSONEncoder().encode(m),
              let text = String(data: data, encoding: .utf8) else {
            failures.append("supervised manifest encodes")
            return
        }
        expect(text.contains("\"mode\":\"supervised\""), "supervised manifest writes explicit mode")
        expect(text.contains("\"restart\":\"always\""), "supervised manifest keeps restart policy")
        expect(decode(text)?.resolvedMode == .supervised, "supervised manifest round-trips")
    }

    private static func testCooperativeManifestEncodesNoLifecycleFields() {
        let m = ServiceManifest(
            id: "com.example.mode-test", name: "Mode Test",
            command: "/usr/bin/true",
            mode: .cooperative,
            healthcheck: HealthCheck(type: .pidfile, path: "/tmp/mode-test.pid")
        )
        guard let data = try? JSONEncoder().encode(m),
              let text = String(data: data, encoding: .utf8) else {
            failures.append("cooperative manifest encodes")
            return
        }
        expect(text.contains("\"mode\":\"cooperative\""), "cooperative manifest writes explicit mode")
        expect(!text.contains("\"restart\""), "cooperative manifest omits restart")
        expect(!text.contains("\"autostart\""), "cooperative manifest omits autostart")
        expect(decode(text)?.resolvedMode == .cooperative, "cooperative manifest round-trips")
    }
}
