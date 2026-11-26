"""Suite chrome and shipping icon regression contracts."""
import hashlib
from pathlib import Path
import plistlib
import struct
import unittest

ROOT = Path(__file__).resolve().parents[2]


class SuiteUITests(unittest.TestCase):
    def test_reference_geometry_and_active_settings_gear(self):
        view = (ROOT / "Sources/ServicesHub/MainWindow.swift").read_text()
        delegate = (ROOT / "Sources/ServicesHub/ServicesAppDelegate.swift").read_text()
        self.assertIn("width: 520, height: 500", view)
        self.assertIn("width: 520, height: 400", view)
        self.assertIn(".frame(width: 166, alignment: .top)", view)
        # The suite's shared wide gear is lit while in Settings.
        self.assertIn("TicToolsSettingsButton(selected: appState.dashboardShowsSettings", view)
        self.assertIn("appState.dashboardShowsSettings.toggle()", view)
        self.assertNotIn('Label("Settings"', view)
        self.assertIn(".fixedSize(horizontal: false, vertical: true)", view)

    def test_crt_buttons_have_an_opaque_app_local_floor(self):
        popover = (ROOT / "Sources/ServicesHub/ServicesPopover.swift").read_text()
        self.assertIn("struct OpaqueCRTButtonBacking: ViewModifier", popover)
        self.assertIn("if theme.isRetro { CRTPalette.floor }", popover)
        footer = popover.split("private var footer", 1)[1]
        # The footer is the suite's grey text link, not a box.
        self.assertIn('TicToolsFooterLink(String(localized: "Dashboard")', footer)
        for path in (ROOT / "Sources/ServicesHub").glob("*.swift"):
            text = path.read_text()
            for chunk in text.split(".buttonStyle(.themed")[1:]:
                self.assertIn(".opaqueCRTButton()", chunk.splitlines()[1], path.name)

    def test_window_harness_covers_each_settings_page_at_both_sizes(self):
        harness = (ROOT / "tools/window-shots/main.swift").read_text()
        self.assertIn("for page in SettingsPage.allCases", harness)
        self.assertIn('"window-settings-\\(page.rawValue)-\\(label)-\\(look)"', harness)
        self.assertIn("window.contentView!.bounds.size == size", harness)

    def test_bundle_uses_approved_icon_in_every_slot(self):
        info = plistlib.loads((ROOT / "Info-Services.plist").read_bytes())
        self.assertEqual(info["CFBundleIconFile"], "ServicesHubCRT")
        icon = ROOT / "Resources" / (info["CFBundleIconFile"] + ".icns")
        data = icon.read_bytes()
        # Filename changes to invalidate the legacy green/blue icon resource;
        # the approved yellow artwork itself remains byte-identical.
        self.assertEqual(hashlib.sha256(data).hexdigest(),
                         "24da46fa16de027ea4f2846259a9fb8c2de4203d210e6a963fa27b457f988749")
        magic, length = struct.unpack(">4sI", data[:8])
        self.assertEqual((magic, length), (b"icns", len(data)))
        slots = []
        offset = 8
        while offset < len(data):
            kind, size = struct.unpack(">4sI", data[offset:offset + 8])
            self.assertGreater(size, 8)
            self.assertLessEqual(offset + size, len(data))
            self.assertTrue(data[offset + 8:offset + size].startswith(b"\x89PNG\r\n\x1a\n"))
            slots.append(kind.decode())
            offset += size
        self.assertEqual(slots, ["icp4", "icp5", "ic11", "ic12", "ic07", "ic13", "ic08", "ic14", "ic09", "ic10"])
        project = (ROOT / "Services Hub.xcodeproj/project.pbxproj").read_text()
        self.assertIn('path = "ServicesHubCRT.icns";', project)
        self.assertFalse((ROOT / "Resources/ServicesHub.icns").exists())
        login = (ROOT / "Sources/ServicesHub/LoginItem.swift").read_text()
        self.assertIn("SMAppService.mainApp.register()", login)
        self.assertNotIn("SMAppService.loginItem", login)

    def test_reopen_is_independent_of_visibility(self):
        delegate = (ROOT / "Sources/ServicesHub/ServicesAppDelegate.swift").read_text()
        reopen = delegate.split("func applicationShouldHandleReopen", 1)[1].split("    private func observeState", 1)[0]
        self.assertIn("openMainWindow()", reopen)
        self.assertNotIn("presence.", reopen)
        presence = (ROOT / "Sources/ServicesHub/AppPresence.swift").read_text()
        self.assertNotIn("if !showInDock && !showInMenuBar", presence)
        self.assertNotIn("if !value && !showIn", presence)
