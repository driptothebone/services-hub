"""#31 parity: every action the app offers a person is a command, or a listed exception.

The list is the "Parity with the app" table in docs/CLI.md. This test reads
every button, menu item, switch and picker label from the app's sources and
fails when one is missing from the table, when a command the table names does
not exist, or when an exception is not one of the closed kinds.
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCES = sorted((ROOT / "Sources/ServicesHub").glob("*.swift")) + [ROOT / "Sources/TicToolsTheme/AppearanceSettingsSection.swift"]
ACTION = re.compile(r"(Button\(|Button \{|RowMenuItem\(|SwitchRow\(|ControlRow\(|addItem\(withTitle:|NSMenuItem\(title:|Toggle\(isOn:"
                    r"|ThemedMenuPicker\(|TicToolsFooterLink\(|TicToolsSettingsButton\(|\.accessibilityLabel\(String\(localized:)")
# A label is a literal right after one of these; `detail:`/`help:` text,
# key equivalents, selectors and SF Symbol names are not labels.
LABEL = re.compile(r'(detail: |help: )?(?:String\(localized: |Button\(|Text\(|title: |withTitle: |ThemedMenuPicker\(|Label\(|TicToolsFooterLink\()'
                   r'"((?:[^"\\]|\\.)*)"')
# Exceptions are a closed set: what macOS reserves for a person, and moving
# around the app's own windows/menus/text fields (no state of its own). There
# is no "open item" kind: an app action without a command fails this test.
KINDS = ("person:", "ui:")


def app_labels():
    labels = {}
    for path in SOURCES:
        lines = path.read_text().splitlines()
        for number, line in enumerate(lines):
            if not ACTION.search(line) or line.strip().startswith("//"):
                continue
            text = line
            # A constructor that continues on the next line: its title is there.
            if line.rstrip().endswith("(") and number + 1 < len(lines) and lines[number + 1].strip().startswith("title:"):
                text += lines[number + 1]
            for prefix, label in LABEL.findall(text):
                if prefix or "\\(" in label:
                    continue
                labels.setdefault(label, f"{path.name}:{number + 1}")
    return labels


def parity_table():
    text = (ROOT / "docs/CLI.md").read_text()
    section = text.split("## Parity with the app\n", 1)[1].split("\n## ", 1)[0]
    rows = [line for line in section.splitlines() if line.startswith("| ") and not line.startswith("| In the app") and not line.startswith("|---")]
    table = []
    for row in rows:
        cells = [cell.strip() for cell in row.strip().strip("|").split(" | ")]
        table.append((cells[0], cells[1]))
    return table


def commands():
    source = (ROOT / "Sources/ServicesHub/ControlProtocol.swift").read_text()
    names = set()
    for name in ("mutations", "commands"):
        block = re.search(r"static let " + name + r" = \[(.*?)\]", source, re.S)
        assert block is not None
        names.update(re.findall(r'"([a-z-]+)"', block.group(1)))
    return names


class CLIParityTests(unittest.TestCase):
    def test_table_is_well_formed(self):
        table = parity_table()
        self.assertGreater(len(table), 30)
        known = commands()
        for app, cli in table:
            with self.subTest(app=app):
                used = re.findall(r"`([^`]+)`", cli)
                if cli.startswith(KINDS):
                    continue
                self.assertNotIn("follow-up", cli.lower(), f"{app}: no action may be left as a follow-up")
                self.assertTrue(used, f"{app}: a command in backticks or an exception kind {KINDS}")
                word = used[0].split()[0]
                self.assertIn(word, known, f"{app}: `{word}` is not a services-hub command")

    def test_every_app_action_is_in_the_table(self):
        listed = set()
        for app, _ in parity_table():
            listed.update(part.strip() for part in app.split(" / "))
        missing = {label: where for label, where in app_labels().items() if label not in listed}
        self.assertEqual(missing, {}, "app actions without a command or a listed exception (docs/CLI.md, Parity with the app)")

    def test_the_table_names_no_ghost_actions(self):
        labels = set(app_labels())
        # Image-only controls and editor fields have no literal label to find.
        manual = {"Toggle (row switch)", "Star", "Secrets (editor field)", "Editor fields"}
        for app, _ in parity_table():
            for part in (p.strip() for p in app.split(" / ")):
                with self.subTest(action=part):
                    self.assertTrue(part in labels or part in manual, f"{part} is not an action in the app's sources")

    def test_no_open_items_and_secrets_are_a_command(self):
        # The editor's "Secrets — NAME=value" field is a real command (stdin
        # value, --yes), not an exception; the doc has no follow-up left.
        doc = (ROOT / "docs/CLI.md").read_text()
        self.assertNotIn("follow-up:", doc)
        self.assertNotIn("named `follow-up", doc)
        table = dict(parity_table())
        row = table["Secrets (editor field)"]
        self.assertTrue(row.startswith("`secret <id> set <NAME> --yes`"), row)
        self.assertIn("`secret <id> remove <NAME> --yes`", row)
        protocol = (ROOT / "Sources/ServicesHub/ControlProtocol.swift").read_text()
        self.assertRegex(protocol, r'static let needsYes = \[[^\]]*"secret"')
        form = (ROOT / "Sources/ServicesHub/ServiceFormView.swift").read_text()
        self.assertIn("Secrets — NAME=value", form, "the editor field this row stands for")
        source = (ROOT / "Sources/ServicesHub/ServiceProcesses.swift").read_text()
        handler = (ROOT / "Sources/ServicesHub/ServicesHubCommandHandler.swift").read_text()
        state = (ROOT / "Sources/ServicesHub/ServicesAppState.swift").read_text()
        # One Keychain path for the editor and the command: ServiceSecrets.
        self.assertIn("ServiceSecrets.set(id: manifest.id, name: name, value: value, keychain: keychain)", state)
        self.assertIn("ServiceSecrets.set(id: manifest.id, name: entry.name, value: entry.value)", state)
        self.assertIn('case "secret":', handler)
        self.assertIn("enum ServiceSecrets", source)

    def test_trust_and_settings_rows(self):
        table = dict(parity_table())
        self.assertTrue(table["Trust"].startswith("`trust <id> --yes`"), "Trust is a command now (#31)")
        settings = (ROOT / "Sources/ServicesHub/ControlProtocol.swift").read_text()
        block = re.search(r"static let settingValues.*?= \[(.*?)\n    \]", settings, re.S)
        assert block is not None
        names = re.findall(r'\("([a-z-]+)",', block.group(1))
        text = " ".join(cli for _, cli in parity_table())
        for name in names:
            self.assertIn(f"settings {name}", text, f"the table maps a Settings control to settings {name}")


if __name__ == "__main__":
    unittest.main()
