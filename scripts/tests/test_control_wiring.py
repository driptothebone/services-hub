"""CLI target and read/mutation boundary wiring. Runtime tests live in Swift."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ControlWiringTests(unittest.TestCase):
    def group(self, pattern, text):
        match = re.search(pattern, text, re.S)
        self.assertIsNotNone(match)
        assert match is not None
        return match.group(1)

    def test_cli_target_has_only_client_sources(self):
        project = (ROOT / "Services Hub.xcodeproj/project.pbxproj").read_text()
        phase = self.group(r"C11C00000000000000000029 = \{.*?files = \((.*?)\)", project)
        refs = []
        for build_id in re.findall(r"[A-F0-9]{24}", phase):
            ref = self.group(build_id + r" = \{ isa = PBXBuildFile; fileRef = ([A-F0-9]+)", project)
            entry = self.group(ref + r" = \{(.*?)\};", project)
            refs.append(self.group(r'path = "?(.*?)"?;', entry))
        # #31: CLILink.swift (Foundation-only link rule shared with the app) is
        # the one addition; the runtime, app state and handler never link in.
        self.assertEqual(set(refs), {"ControlProtocol.swift", "ControlSocket.swift", "Paths.swift", "WidgetSharedStore.swift", "CLILink.swift",
                                     "Sources/ServicesHubCLI/main.swift"})
        self.assertIn('name = "Embed Read-only CLI"', project)

    def test_cli_link_and_settings_keys_match_the_app(self):
        # #31: the link rule names the app's real bundle id, and the
        # spelt-out appearance keys are the theme kit's and the icon's.
        project = (ROOT / "Services Hub.xcodeproj/project.pbxproj").read_text()
        link = (ROOT / "Sources/ServicesHub/CLILink.swift").read_text()
        bundle_id = self.group(r'static let bundleIdentifier = "([^"]+)"', link)
        self.assertIn(f'PRODUCT_BUNDLE_IDENTIFIER = "{bundle_id}";', project)
        self.assertEqual(bundle_id, "com.local.servicesapp")
        self.assertNotIn("import AppKit", link)
        self.assertNotIn("import SwiftUI", link)
        state = (ROOT / "Sources/ServicesHub/ServicesAppState.swift").read_text()
        theme = (ROOT / "Sources/TicToolsTheme/VisualTheme.swift").read_text()
        icon = (ROOT / "Sources/ServicesHub/MenuBarIcon.swift").read_text()
        pairs = {
            "themeKey": self.group(r'enum VisualTheme\b.*?static let defaultsKey = "([^"]+)"', theme),
            "accentKey": self.group(r'enum AccentChoice\b.*?static let defaultsKey = "([^"]+)"', theme),
            "crtSweepKey": self.group(r'static let sweepDefaultsKey = "([^"]+)"', theme),
            "colouredMenuBarIconKey": self.group(r'static let colouredDefaultsKey = "([^"]+)"', icon),
        }
        for name, key in pairs.items():
            self.assertIn(f'static let {name} = "{key}"', state, name)
        # The app delegate links at launch and wires quit; the handler gates trust.
        delegate = (ROOT / "Sources/ServicesHub/ServicesAppDelegate.swift").read_text()
        self.assertIn("CLILink.forThisApp()", delegate)
        self.assertIn("link.ensureAtLaunch()", delegate)
        self.assertIn("appState.quitApp = { NSApp.terminate(nil) }", delegate)
        adapter = (ROOT / "Sources/ServicesHub/ServicesHubCommandHandler.swift").read_text()
        mutation = adapter.split("    private func mutationReply", 1)[1]
        gate = mutation.index("if request.lacksYes {")
        self.assertLess(gate, mutation.index("reloadManaged()"), "--yes is checked before anything is looked up")
        self.assertLess(gate, mutation.index('case "control":'), "--yes is checked before control is granted")
        # `lacksYes` covers trust/untrust/secret and `control <id> on` (#31).
        protocol = (ROOT / "Sources/ServicesHub/ControlProtocol.swift").read_text()
        self.assertIn('(Self.needsYes.contains(command) || (command == "control" && allowControl == true)) && confirm != true', protocol)
        self.assertNotIn('"--confirm"]', protocol, "--confirm is gone")
        self.assertIn("trustManaged(row.generation)", mutation)
        self.assertIn("untrustManaged(row.generation)", mutation)

    def test_secret_value_stays_on_stdin_and_out_of_every_output(self):
        # #31: `secret set` reads its value from stdin only, after the --yes
        # refusal, and the value is never logged, printed or put in a reply.
        main = (ROOT / "Sources/ServicesHubCLI/main.swift").read_text()
        call = main.rindex("request.secretValue = try secretValueFromStdin()")
        self.assertGreater(call, main.index("request.localReply()"), "the --yes refusal comes before stdin is read")
        self.assertEqual(main.count("secretValueFromStdin()"), 2, "one definition, one call")
        self.assertNotRegex(main, r"CommandLine\.arguments[^\n]*secret", "the value is never read from argv")
        self.assertNotRegex(main, r"(print|write|Data)\([^\n]*secretValue")
        handler = (ROOT / "Sources/ServicesHub/ServicesHubCommandHandler.swift").read_text()
        self.assertEqual(handler.count("secretValue"), 1, "the handler hands the value on in one call, nothing else")
        mutation = handler.split("    private func mutationReply", 1)[1]
        gate = mutation.index("if request.lacksYes {")
        self.assertLess(gate, mutation.index('case "secret":'), "--yes is checked before a secret is touched")
        state = (ROOT / "Sources/ServicesHub/ServicesAppState.swift").read_text()
        body = state.split("func secretForAgent", 1)[1].split("// MARK: - Curation", 1)[0]
        self.assertNotRegex(body, r"logDiagnostic|print\(|NSLog|String\(describing|\\\(value")
        protocol = (ROOT / "Sources/ServicesHub/ControlProtocol.swift").read_text()
        self.assertIn("The value never appears in argv", protocol)

    def test_adapter_separates_snapshot_reads_from_explicit_mutations(self):
        adapter = (ROOT / "Sources/ServicesHub/ServicesHubCommandHandler.swift").read_text()
        self.assertIn("@MainActor\nextension ServicesAppState", adapter)
        self.assertIn("state.fault != nil", adapter)
        snapshot = adapter.split("    private func mutationReply", 1)[0]
        self.assertNotRegex(snapshot, r"Services\.|toggleManaged|refreshStatus\(|reloadManaged\(|UserDefaults|Keychain|state\.manifest|state\.sourcePath|state\.name\b|commandPreview")
        # 1.3: the display name crosses only through its credential filter.
        self.assertIn("name: state.exportedName", snapshot)
        self.assertIn("ControlSafety.safeLabel(name) ? name : nil", (ROOT / "Sources/ServicesHub/ServicesAppState.swift").read_text())
        self.assertIn("try request.validate()", snapshot)
        self.assertIn("ControlRequest.mutations.contains(request.command)", snapshot)
        self.assertNotRegex(adapter, r"Services\.(start|stop)|Keychain|UserDefaults")
        self.assertIn("requestManaged(row.generation", adapter)
        remove = adapter.split('case "remove":', 1)[1].split('case "control":', 1)[0]
        self.assertNotRegex(remove, r"stopService|requestManaged|toggleManaged|stopManifest")
        state = (ROOT / "Sources/ServicesHub/ServicesAppState.swift").read_text()
        # observedAt comes only from a real probe of this exact generation and
        # goes with it (#20 keeps it outside the published rows).
        self.assertIn("probeRecords[status.generation] = ProbeRecord(observedAt: status.observedAt", state)
        self.assertIn("probeRecords = probeRecords.filter { live.contains($0.key) }", state)
        self.assertIn("observedAt: lastObservedAt(state.generation)", snapshot)

    def test_new_files_are_exported(self):
        allowlist = (ROOT / "scripts/release-allowlist.txt").read_text().splitlines()
        for relative in ["Sources/ServicesHub/ControlProtocol.swift", "Sources/ServicesHub/ControlSocket.swift", "Sources/ServicesHub/ControlSocketServer.swift", "Sources/ServicesHub/ControlSnapshot.swift", "Sources/ServicesHub/ControlMainActorBridge.swift", "Sources/ServicesHub/ServicesHubCommandHandler.swift", "Sources/ServicesHubCLI/main.swift", "Tests/ControlProtocolTests.swift", "Tests/ControlSocketTests.swift", "Tests/ControlMainActorTests.swift", "Tests/test_control_cli.py", "docs/CLI.md", "scripts/tests/test_control_wiring.py",
                         "Sources/ServicesHub/CLILink.swift", "Tests/CLILinkTests.swift", "scripts/tests/test_cli_parity.py"]:
            self.assertIn(relative, allowlist)
            self.assertTrue((ROOT / relative).is_file())
