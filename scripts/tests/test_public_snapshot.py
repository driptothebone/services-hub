"""Disposable Git fixtures only; never builds or publishes an application."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]


class PublicSnapshotTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.repo = self.base / 'repo'
        self.repo.mkdir()
        self.git('init', '-q')
        self.git('config', 'user.name', 'Example Contributor')
        self.git('config', 'user.email', 'contributor@example.com')
        (self.repo / 'scripts').mkdir()
        (self.repo / 'scripts/release-allowlist.txt').write_text('README.md\n')
        (self.repo / 'README.md').write_text('committed public bytes\n')
        (self.repo / 'CLAUDE.md').write_text('private working notes\n')
        self.commit()
        self.destination = self.base / 'snapshot'

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.repo), *args],
                                       text=True, stderr=subprocess.STDOUT).strip()

    def commit(self):
        self.git('add', '.')
        self.git('-c', 'commit.gpgsign=false', 'commit', '-qm', 'fixture')

    def export(self, *args):
        return subprocess.run([sys.executable, str(SCRIPTS / 'export_public_snapshot.py'),
                               '--repo', str(self.repo), str(self.destination), *args],
                              capture_output=True, text=True)

    def test_allowlisted_committed_bytes_only(self):
        (self.repo / 'README.md').write_text('uncommitted change\n')
        result = self.export()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.destination / 'README.md').read_text(), 'committed public bytes\n')
        self.assertEqual(sorted(p.name for p in self.destination.iterdir()), ['README.md'])

    def test_private_file_excluded(self):
        result = self.export()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.destination / 'CLAUDE.md').exists())
        self.assertFalse((self.destination / '.git').exists())

    def test_destination_inside_repo_refused(self):
        self.destination = self.repo / 'nested' / 'snapshot'
        self.assertEqual(self.export().returncode, 2)
        self.assertFalse(self.destination.exists())

    def test_other_repo_bare_repo_worktree_and_symlink_refused(self):
        other = self.base / 'other'
        subprocess.check_call(['git', 'init', '-q', str(other)])
        bare = self.base / 'bare'
        subprocess.check_call(['git', 'init', '-q', '--bare', str(bare)])
        worktree = self.base / 'linked'
        self.git('worktree', 'add', '--detach', str(worktree))
        alias = self.base / 'alias'
        alias.symlink_to(self.repo, target_is_directory=True)
        for parent in (other, bare, worktree, alias, self.repo / '.git'):
            with self.subTest(parent=parent.name):
                self.destination = parent / 'export'
                self.assertEqual(self.export().returncode, 2)
                self.assertFalse(self.destination.exists())

    def test_selected_commit_supplies_allowlist_and_file_bytes(self):
        old = self.git('rev-parse', 'HEAD')
        (self.repo / 'README.md').write_text('later bytes')
        (self.repo / 'scripts/release-allowlist.txt').write_text('CLAUDE.md\n')
        self.commit()
        result = self.export('--commit', old)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.destination / 'README.md').read_text(), 'committed public bytes\n')
        self.assertFalse((self.destination / 'CLAUDE.md').exists())

    def test_invalid_allowlists_refused_before_writing(self):
        for text in ('', '../escape\n', '/absolute\n', '*.md\n', '.git/config\n',
                     'README.md\nREADME.md\n', 'missing\n', 'scripts\n'):
            with self.subTest(text=text):
                (self.repo / 'scripts/release-allowlist.txt').write_text(text)
                self.commit()
                self.assertEqual(self.export().returncode, 2)
                self.assertFalse(self.destination.exists())

    def test_symlink_file_refused(self):
        (self.repo / 'link').symlink_to('README.md')
        (self.repo / 'scripts/release-allowlist.txt').write_text('link\n')
        self.commit()
        self.assertEqual(self.export().returncode, 2)
        self.assertFalse(self.destination.exists())

    def test_existing_destination_preserved(self):
        self.destination.mkdir()
        (self.destination / 'keep').write_text('untouched')
        self.assertEqual(self.export().returncode, 2)
        self.assertEqual((self.destination / 'keep').read_text(), 'untouched')

    def test_executable_mode_preserved(self):
        (self.repo / 'README.md').chmod(0o755)
        self.git('update-index', '--chmod=+x', 'README.md')
        self.commit()
        self.assertEqual(self.export().returncode, 0)
        self.assertEqual((self.destination / 'README.md').stat().st_mode & 0o777, 0o755)


class PrivacyGateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.root = self.base / 'snapshot'
        self.root.mkdir()
        self.policy = self.base / 'policy.txt'
        self.policy.write_text('# synthetic external policy\nExamplePrivateMarker\n')

    def scan(self):
        return subprocess.run([sys.executable, str(SCRIPTS / 'scan_release_privacy.py'),
                               '--strict', str(self.root)], text=True, capture_output=True,
                              env=dict(os.environ, TIC_PRIVACY_DENYLIST=str(self.policy)))

    def test_external_terms_masked_in_filenames_and_content(self):
        (self.root / 'ExamplePrivateMarker.txt').write_text('EXAMPLEPRIVATEMARKER')
        result = self.scan()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('private_identity_denylist', result.stdout)
        self.assertNotIn('exampleprivatemarker', (result.stdout + result.stderr).lower())
        self.assertEqual(sorted(p.name for p in self.root.iterdir()), ['ExamplePrivateMarker.txt'])

    def test_strict_missing_empty_and_invalid_policy_fail(self):
        self.policy.unlink()
        self.assertEqual(self.scan().returncode, 2)
        self.policy.write_text('# comments only\n')
        self.assertEqual(self.scan().returncode, 2)
        self.policy.write_bytes(b'\xff')
        self.assertEqual(self.scan().returncode, 2)

    def test_clean_tree_and_word_boundaries(self):
        (self.root / 'README.md').write_text('NotExamplePrivateMarkerSuffix contributor@example.com')
        self.assertEqual(self.scan().returncode, 0)

    def test_binary_and_wide_character_content_scanned(self):
        for encoding in ('utf-8', 'utf-16-le', 'utf-16-be', 'utf-32-le', 'utf-32-be'):
            with self.subTest(encoding=encoding):
                (self.root / 'asset.icns').write_bytes('ExamplePrivateMarker'.encode(encoding))
                self.assertEqual(self.scan().returncode, 1)

    def test_credentials_home_paths_and_email_masked(self):
        samples = [('ghp_' + 'A' * 24, 'credential_shape'),
                   ('/' + 'Users/' + 'private-person/project', 'absolute_home_path'),
                   ('person@' + 'private-domain.test', 'personal_email')]
        for value, rule in samples:
            with self.subTest(rule=rule):
                (self.root / 'sample.txt').write_text(value)
                result = self.scan()
                self.assertEqual(result.returncode, 1)
                self.assertIn(rule, result.stdout)
                self.assertNotIn(value, result.stdout + result.stderr)

    def test_reviewed_email_exceptions_are_narrow(self):
        res = self.root / 'Sources/TicToolsTheme/Resources'
        res.mkdir(parents=True)
        (self.root / 'icons.swift').write_text('("icon_16x16@2x.png", 32)\n')
        (res / 'PressStart2P-OFL.txt').write_text('Authors (someone@' + 'zone38.net)\n')
        self.assertEqual(self.scan().returncode, 0, 'scale suffixes and the OFL licence contact pass')
        (res / 'PressStart2P-Regular.ttf').write_bytes(b'tampered someone@' + b'zone38.net')
        self.assertEqual(self.scan().returncode, 1, 'a font that is not the pinned bytes is still scanned')
        (res / 'PressStart2P-Regular.ttf').unlink()
        (self.root / 'other.txt').write_text('someone@' + 'zone38.net\n')
        self.assertEqual(self.scan().returncode, 1, 'a real address elsewhere still fails')

    def test_built_app_licence_and_font_pass_only_with_exact_bytes(self):
        repo = SCRIPTS.parent / 'Sources/TicToolsTheme/Resources'
        res = self.root / 'Contents/Resources'
        res.mkdir(parents=True)
        for name in ('PressStart2P-OFL.txt', 'PressStart2P-Regular.ttf'):
            (res / name).write_bytes((repo / name).read_bytes())
        self.assertEqual(self.scan().returncode, 0, 'the reviewed licence and font inside the app pass')
        (res / 'PressStart2P-OFL.txt').write_bytes((repo / 'PressStart2P-OFL.txt').read_bytes() + b'\nx')
        self.assertEqual(self.scan().returncode, 1, 'a changed licence inside the app is scanned')

    def test_private_generated_and_history_artifacts_fail(self):
        for name in ('CLAUDE.md', 'SESSION.md', 'IDEAS.md', '.git', '.env', '.env.production',
                     'build/output', '.claude/notes', 'artifact.zip'):
            with self.subTest(name=name):
                path = self.root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('sample')
                self.assertEqual(self.scan().returncode, 1)
                path.unlink()

    def test_symlink_and_disguised_archive_fail(self):
        path = self.root / 'link'
        path.symlink_to(self.policy)
        self.assertEqual(self.scan().returncode, 1)
        path.unlink()
        path.write_bytes(b'PK\x03\x04' + b'fixture')
        self.assertEqual(self.scan().returncode, 1)

    def test_policy_inside_export_refused_without_echo(self):
        self.policy = self.root / 'policy.txt'
        self.policy.write_text('ExamplePrivateMarker')
        result = self.scan()
        self.assertEqual(result.returncode, 2)
        self.assertNotIn('ExamplePrivateMarker', result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
