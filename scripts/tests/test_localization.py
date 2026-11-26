"""Localizable.strings contract: complete French, no duplicate keys or format drift."""
import collections
import json
from pathlib import Path
import re
import plistlib
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
RESOURCES = ROOT / "Sources/ServicesHub/Localizations"
ENTRY = re.compile(r'"((?:\\.|[^"\\])*)"\s*=\s*"((?:\\.|[^"\\])*)"\s*;')
FORMAT = re.compile(r'%(?:\d+\$)?[-+ #0]*(?:\d+|\*)?(?:\.\d+)?(?:hh|ll|h|l|z|t|j)?[@diuoxXfFeEgGcCsSp]')


def load_strings(path):
    text = path.read_text()
    pairs = [(json.loads('"' + k + '"'), json.loads('"' + v + '"'))
             for k, v in ENTRY.findall(text)]
    if len(pairs) != len(dict(pairs)):
        raise AssertionError(f"Duplicate localization key in {path}")
    remainder = ENTRY.sub('', re.sub(r'/\*.*?\*/', '', text, flags=re.S))
    if remainder.strip():
        raise AssertionError(f"Unparsed strings content in {path}: {remainder}")
    return dict(pairs)


def placeholders(value):
    return collections.Counter(FORMAT.findall(value.replace('%%', '')))


class LocalizationTests(unittest.TestCase):
    def test_both_targets_embed_the_same_english_and_french_tables(self):
        project = json.loads(subprocess.check_output([
            'plutil', '-convert', 'json', '-o', '-',
            str(ROOT / 'Services Hub.xcodeproj/project.pbxproj')]))
        objects = project['objects']
        settings = objects[project['rootObject']]
        self.assertEqual(settings['developmentRegion'], 'en')
        self.assertTrue({'en', 'fr'}.issubset(settings['knownRegions']))
        for target_name in ('Services Hub', 'ServicesHubWidget'):
            target = next(o for o in objects.values()
                          if o.get('isa') == 'PBXNativeTarget' and o['name'] == target_name)
            resources = [objects[phase] for phase in target['buildPhases']
                         if objects[phase]['isa'] == 'PBXResourcesBuildPhase']
            variants = [objects[objects[build]['fileRef']]
                        for phase in resources for build in phase['files']
                        if objects[objects[build]['fileRef']]['isa'] == 'PBXVariantGroup']
            table = next(o for o in variants if o['name'] == 'Localizable.strings')
            self.assertEqual({objects[c]['path'] for c in table['children']},
                             {'en.lproj/Localizable.strings', 'fr.lproj/Localizable.strings'})
        for info_path in ('Info-Services.plist', 'Sources/ServicesHubWidget/Info.plist'):
            info = plistlib.loads((ROOT / info_path).read_bytes())
            self.assertEqual(info['CFBundleDevelopmentRegion'], 'en')
            self.assertEqual(info['CFBundleLocalizations'], ['en', 'fr'])
        allowlist = (ROOT / 'scripts/release-allowlist.txt').read_text().splitlines()
        for language in ('en', 'fr'):
            self.assertIn(f'Sources/ServicesHub/Localizations/{language}.lproj/Localizable.strings', allowlist)

    def test_agent_copy_and_cli_remain_unlocalized(self):
        for path in ('Sources/ServicesHub/AgentInstruction.swift', 'Sources/ServicesHubCLI/main.swift',
                     'Sources/ServicesHub/CooperativeServiceState.swift',
                     'Sources/ServicesHub/ServicesHubCommandHandler.swift'):
            source = (ROOT / path).read_text()
            self.assertNotIn('String(localized:', source, path)
            self.assertNotIn('NSLocalizedString(', source, path)
        ui = (ROOT / 'Sources/ServicesHub/MainWindow.swift').read_text()
        self.assertIn('Text(text)', ui)  # Agent instruction displayed verbatim.
        self.assertIn('AgentInstruction.text(cliPath: cliPath)', ui)

    def test_french_table_is_complete(self):
        self.assertTrue((RESOURCES / 'en.lproj/Localizable.strings').is_file(), 'English fallback table missing')
        self.assertTrue((RESOURCES / 'fr.lproj/Localizable.strings').is_file(), 'French table missing')
        en = load_strings(RESOURCES / 'en.lproj/Localizable.strings')
        fr = load_strings(RESOURCES / 'fr.lproj/Localizable.strings')
        self.assertGreater(len(en), 0)
        self.assertEqual(en.keys(), fr.keys())
        for key in en:
            with self.subTest(key=key):
                self.assertEqual(key, en[key])
                self.assertTrue(fr[key].strip())
                self.assertEqual(placeholders(en[key]), placeholders(fr[key]))
        for path in RESOURCES.glob('*.lproj/*.strings'):
            subprocess.run(['plutil', '-lint', str(path)], check=True, capture_output=True)


if __name__ == '__main__':
    unittest.main()
