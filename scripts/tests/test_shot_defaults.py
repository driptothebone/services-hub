import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class ShotDefaultsWiringTests(unittest.TestCase):
    def test_shot_tools_never_create_or_clean_persistent_suites(self):
        for name in ('theme-shots', 'window-shots'):
            source = (ROOT / 'tools' / name / 'main.swift').read_text()
            with self.subTest(tool=name):
                self.assertNotIn('UserDefaults(suiteName:', source)
                self.assertNotIn('removePersistentDomain', source)
                self.assertIn('ShotDefaults()', source)

    def test_render_scripts_link_memory_defaults(self):
        for name in ('theme', 'window'):
            source = (ROOT / 'scripts' / f'render-{name}-shots.sh').read_text()
            self.assertIn('tools/ShotDefaults.swift', source)
