"""Exercise the distribution entrypoint offline; never invoke Apple/service tools."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
IDENTITY = hashlib.sha1(b'offline certificate').hexdigest().upper()
TEAM = 'ABCDE12345'
AUTHORITY = f'Developer ID Application: Example Publisher ({TEAM})'

# One dispatcher stands in for every external tool, including the privacy scanner.
# Tests run real distribution control flow, filesystem staging and plist validation.
STUB = r'''#!/usr/bin/env python3
import hashlib, json, os, pathlib, plistlib, shutil, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
if name == 'python3' and args and args[0].endswith('developer_id_distribution.py'):
    os.execv(sys.executable, [sys.executable, *args])
with open(os.environ['TOOL_LOG'], 'a') as log:
    log.write(json.dumps([name, *args]) + '\n')
fail = os.environ.get('FAIL_TOOL', '')
if fail and (name + ' ' + ' '.join(args)).find(fail) >= 0 and (not os.environ.get('FAIL_SUFFIX') or args[-1].endswith(os.environ['FAIL_SUFFIX'])):
    print('injected tool failure', file=sys.stderr)
    sys.exit(9)
if name == 'security':
    print('  1) ' + os.environ.get('AVAILABLE_IDENTITY', hashlib.sha1(b'offline certificate').hexdigest().upper()) + ' "' + os.environ['AUTHORITY'] + '"')
elif name == 'codesign':
    if any(a.startswith('--extract-certificates=') for a in args):
        prefix = next(a for a in args if a.startswith('--extract-certificates='))[len('--extract-certificates='):]
        pathlib.Path(prefix + '0').write_bytes(b'wrong certificate' if os.environ.get('WRONG_CERT') else b'offline certificate')
    elif '--entitlements' in args and '--display' in args:
        changed = os.environ.get('CHANGE_ENTITLEMENTS') and pathlib.Path(os.environ['TOOL_LOG']).read_text().count('"--entitlements", ":-"') > 1
        if os.environ.get('UNSAFE_ENTITLEMENT'):
            sys.stdout.buffer.write(plistlib.dumps({os.environ['UNSAFE_ENTITLEMENT']: True}))
        else:
            sys.stdout.buffer.write(plistlib.dumps({'com.apple.security.network.client': not changed}))
    elif '--display' in args:
        print('Authority=' + os.environ.get('ACTUAL_AUTHORITY', os.environ['AUTHORITY']), file=sys.stderr)
        team = os.environ.get('ACTUAL_TEAM', 'ABCDE12345')
        if '--architecture' in args and args[args.index('--architecture') + 1] == 'x86_64':
            team = os.environ.get('ACTUAL_TEAM_X86', team)
        print('TeamIdentifier=' + team, file=sys.stderr)
        if not os.environ.get('NO_RUNTIME'):
            print('CodeDirectory v=20500 size=100 flags=0x10000(runtime)', file=sys.stderr)
        if not os.environ.get('NO_TIMESTAMP'):
            print('Timestamp=' + os.environ.get('TIMESTAMP_VALUE', 'Oct 23, 2026 at 12:00:00'), file=sys.stderr)
elif name == 'ditto':
    if '-c' in args:
        pathlib.Path(args[-1]).write_text('offline zip fixture')
    else:
        shutil.copytree(args[-2], args[-1])
elif name == 'hdiutil' and args[0] == 'create':
    pathlib.Path(args[-1]).write_text('offline dmg fixture')
elif name == 'xcrun' and args[:2] == ['notarytool', 'submit']:
    if os.environ.get('BAD_JSON'):
        print('not json')
    else:
        print(json.dumps({'id': '00000000-0000-0000-0000-000000000001',
                          'status': os.environ.get('DMG_STATUS' if args[2].endswith('.dmg') else 'NOTARY_STATUS', 'Accepted')}))
    sys.exit(int(os.environ.get('NOTARY_EXIT', '0')))
elif name == 'xcrun' and args[:2] == ['notarytool', 'log']:
    print('{"issues": ["offline rejection fixture"]}')
'''


class DistributionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='services-hub-distribution-',
                                                dir=Path(tempfile.gettempdir()).resolve())
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.app = self.root / 'input' / 'Services Hub.app'
        self.widget = self.app / 'Contents/PlugIns/ServicesHubWidget.appex'
        self.bridge = self.app / 'Contents/Helpers/ServicesHubDiscoveryBridge'
        self.cli = self.app / 'Contents/Helpers/services-hub'
        for bundle, identifier, executable in (
            (self.app, 'com.local.servicesapp', 'ServicesHub'),
            (self.widget, 'com.local.servicesapp.widget', 'ServicesHubWidget'),
        ):
            (bundle / 'Contents/MacOS').mkdir(parents=True)
            (bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': identifier, 'CFBundleExecutable': executable,
                'CFBundleShortVersionString': '9.8.7', 'CFBundleVersion': '9.8.7',
            }))
            (bundle / 'Contents/MacOS' / executable).write_text('offline executable fixture')
            (bundle / 'Contents/MacOS' / executable).chmod(0o755)
        for helper in (self.bridge, self.cli):
            helper.parent.mkdir(exist_ok=True)
            helper.write_text('offline executable fixture')
            helper.chmod(0o755)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        for tool in ('security', 'codesign', 'ditto', 'hdiutil', 'xcrun', 'spctl', 'python3'):
            target = self.bin / tool
            # Avoid an env/python3 loop: the stub uses the real interpreter explicitly.
            target.write_text(STUB.replace('#!/usr/bin/env python3', '#!' + sys.executable, 1))
            target.chmod(0o755)
        self.log = self.root / 'tools.jsonl'
        self.output = self.root / 'new-output'
        self.env = dict(os.environ, PATH=str(self.bin) + ':' + os.environ['PATH'],
                        TOOL_LOG=str(self.log), AUTHORITY=AUTHORITY,
                        PYTHONDONTWRITEBYTECODE='1')

    def run_distribution(self, *extra, **env):
        return subprocess.run(['bash', str(ROOT / 'notarize.sh'),
                               '--app', str(self.app), '--output-dir', str(self.output),
                               '--identity', IDENTITY, '--team', TEAM, *extra],
                              env=dict(self.env, **env), capture_output=True, text=True)

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def assert_failed(self, result, message=None):
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        if message:
            self.assertIn(message, result.stderr)
        self.assertFalse((self.output / 'SUCCESS.txt').exists())

    def test_default_stages_inside_out_without_submission_or_input_mutation(self):
        before = {str(p.relative_to(self.app)): p.read_bytes() for p in self.app.rglob('*') if p.is_file()}
        result = self.run_distribution()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.calls()
        signing = [c for c in calls if c[0] == 'codesign' and '--sign' in c]
        self.assertEqual([Path(c[-1]).name for c in signing],
                         ['ServicesHubDiscoveryBridge', 'services-hub', 'ServicesHubWidget.appex', 'Services Hub.app'])
        for call in signing:
            for flag in ('--timestamp', '--options', 'runtime'):
                self.assertIn(flag, call)
            self.assertLess(call.index('--sign'), call.index('--options'))
            self.assertNotIn('--deep', call)
            self.assertTrue(Path(call[-1]).is_relative_to(self.output))
        checks = [c[-1] for c in calls if c[0] == 'codesign' and '--verify' in c and '--deep' not in c]
        self.assertEqual(checks, [c[-1] for c in signing])
        for call in (c for c in calls if c[0] == 'codesign' and '--verify' in c and '--deep' not in c):
            self.assertIn('--test-requirement', call)
            requirement = call[call.index('--test-requirement') + 1]
            self.assertIn('anchor apple generic', requirement)
            self.assertIn('1.2.840.113635.100.6.1.13', requirement)
            self.assertIn(TEAM, requirement)
        self.assertFalse(any(c[0] in ('xcrun', 'spctl') for c in calls))
        self.assertIn('NOT SUBMITTED', (self.output / 'SUCCESS.txt').read_text())
        self.assertEqual(before, {str(p.relative_to(self.app)): p.read_bytes() for p in self.app.rglob('*') if p.is_file()})
        self.assertFalse((ROOT / 'dist').exists())
    def test_widget_entitlements_are_explicitly_preserved_and_checked(self):
        result = self.run_distribution()
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls()
        widget_sign = next(c for c in calls if c[0] == 'codesign' and '--sign' in c and c[-1].endswith('.appex'))
        self.assertIn('--entitlements', widget_sign)
        saved = Path(widget_sign[widget_sign.index('--entitlements') + 1])
        self.assertEqual(plistlib.loads(saved.read_bytes()), {'com.apple.security.network.client': True})
        reads = [c for c in calls if c[0] == 'codesign' and '--display' in c and '--entitlements' in c]
        self.assertEqual(len(reads), 2)

    def test_dangerous_inherited_entitlements_refused_before_signing(self):
        for index, entitlement in enumerate(('com.apple.security.get-task-allow',
                'com.apple.security.cs.allow-jit', 'com.apple.security.cs.allow-unsigned-executable-memory',
                'com.apple.security.cs.disable-library-validation')):
            with self.subTest(entitlement=entitlement):
                self.output = self.root / f'unsafe-entitlement-{index}'
                self.assert_failed(self.run_distribution(UNSAFE_ENTITLEMENT=entitlement), 'unapproved')
        self.assertFalse(any('--sign' in call for call in self.calls()))

    def test_empty_or_placeholder_timestamp_is_not_secure_proof(self):
        for index, timestamp in enumerate(('', 'none', 'not set', '   ')):
            with self.subTest(timestamp=timestamp):
                self.output = self.root / f'empty-timestamp-{index}'
                self.assert_failed(self.run_distribution(TIMESTAMP_VALUE=timestamp), 'timestamp')
        self.assertFalse(any(call[:3] == ['xcrun', 'notarytool', 'submit'] for call in self.calls()))

    def test_actual_leaf_certificate_must_match_explicit_identity(self):
        self.assert_failed(self.run_distribution(WRONG_CERT='1'), 'certificate fingerprint')

    def test_non_native_slice_signer_is_also_checked(self):
        self.assert_failed(self.run_distribution(ACTUAL_TEAM_X86='ZZZZZ12345'), 'wrong signing team')

    def test_missing_helper_fails_before_staging_or_signing(self):
        self.bridge.unlink()
        self.assert_failed(self.run_distribution(), 'missing helper')
        self.assertFalse(self.output.exists())
        self.assertEqual(self.calls(), [])

    def test_requested_identity_must_be_available_developer_id_for_team(self):
        for changed in ({'AVAILABLE_IDENTITY': 'B' * 40},
                        {'AUTHORITY': 'Apple Development: Example (ABCDE12345)'},
                        {'AUTHORITY': 'Developer ID Application: Example (ZZZZZ12345)'}):
            with self.subTest(changed=changed):
                self.assert_failed(self.run_distribution(**changed))
                self.assertFalse(self.output.exists())
        self.assertFalse(any('--sign' in c for c in self.calls()))

    def test_wrong_actual_signer_and_team_and_failed_signing_fail_closed(self):
        for index, changed in enumerate(({'ACTUAL_AUTHORITY': 'Developer ID Application: Wrong (ABCDE12345)'},
                                         {'ACTUAL_TEAM': 'ZZZZZ12345'}, {'FAIL_TOOL': 'codesign --sign'},
                                         {'FAIL_TOOL': 'codesign --verify'})):
            with self.subTest(changed=changed):
                self.output = self.root / f'failed-{index}'
                self.assert_failed(self.run_distribution(**changed))
        self.assertFalse(any(c[:3] == ['xcrun', 'notarytool', 'submit'] for c in self.calls()))

    def test_existing_or_unsafe_output_is_never_overwritten(self):
        self.output.mkdir()
        marker = self.output / 'keep'
        marker.write_text('preserve')
        self.assert_failed(self.run_distribution(), 'already exist')
        self.assertEqual(marker.read_text(), 'preserve')
        self.output = self.app / 'new-output'
        self.assert_failed(self.run_distribution(), 'overlap')
        self.output = self.root / 'dist' / 'new-output'
        self.output.parent.mkdir()
        self.assert_failed(self.run_distribution(), 'outside')
    def test_submit_requires_explicit_profile_before_any_tool_call(self):
        self.assert_failed(self.run_distribution('--submit'), 'profile')
        self.assertEqual(self.calls(), [])
        self.assertFalse(self.output.exists())

    def test_accepted_app_and_dmg_are_stapled_validated_and_assessed(self):
        result = self.run_distribution('--submit', '--profile', 'offline-profile', '--dmg')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.calls()
        submissions = [c for c in calls if c[:3] == ['xcrun', 'notarytool', 'submit']]
        self.assertEqual(len(submissions), 2)
        for call, suffix in zip(submissions, ('.zip', '.dmg')):
            self.assertTrue(call[3].endswith('9.8.7' + suffix))
            self.assertIn('--output-format', call)
            self.assertIn('json', call)
            self.assertIn('--wait', call)
            self.assertEqual(call[call.index('--keychain-profile') + 1], 'offline-profile')
        for action in ('staple', 'validate'):
            targets = [Path(c[-1]).suffix for c in calls if c[:3] == ['xcrun', 'stapler', action]]
            self.assertEqual(targets, ['.app', '.dmg'])
        self.assertEqual(len([c for c in calls if c[0] == 'spctl']), 2)
        dmg_sign = next(c for c in calls if c[0] == 'codesign' and '--sign' in c and c[-1].endswith('.dmg'))
        self.assertIn('--timestamp', dmg_sign)
        self.assertIn('NOTARIZED', (self.output / 'SUCCESS.txt').read_text())
        self.assertNotIn('NOT SUBMITTED', (self.output / 'SUCCESS.txt').read_text())

    def test_dmg_without_submit_does_not_use_notary_profile_or_gatekeeper(self):
        result = self.run_distribution('--dmg')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(any(c[0] in ('xcrun', 'spctl') for c in self.calls()))
        self.assertTrue((self.output / 'Services Hub-9.8.7.dmg').is_file())
        self.assertIn('NOT SUBMITTED', (self.output / 'SUCCESS.txt').read_text())

    def test_invalid_notary_json_and_nonzero_exit_cannot_staple(self):
        for index, changed in enumerate(({'NOTARY_STATUS': 'Invalid'}, {'NOTARY_STATUS': 'In Progress'}, {'NOTARY_EXIT': '9'},
                                         {'BAD_JSON': '1'}, {'FAIL_TOOL': 'xcrun notarytool submit'})):
            with self.subTest(changed=changed):
                self.output = self.root / f'notary-failed-{index}'
                if self.log.exists():
                    self.log.unlink()
                self.assert_failed(self.run_distribution('--submit', '--profile', 'offline-profile', **changed))
                self.assertFalse(any(c[:2] == ['xcrun', 'stapler'] for c in self.calls()))
                if 'NOTARY_STATUS' in changed:
                    self.assertTrue(any(c[:3] == ['xcrun', 'notarytool', 'log'] for c in self.calls()))
                    self.assertTrue((self.output / 'app-notary-log.json').exists())

    def test_stapler_and_assessment_failures_block_success(self):
        for index, failure in enumerate(('xcrun stapler staple', 'xcrun stapler validate', 'spctl --assess')):
            with self.subTest(failure=failure):
                self.output = self.root / f'stapler-failed-{index}'
                if self.log.exists():
                    self.log.unlink()
                self.assert_failed(self.run_distribution('--submit', '--profile', 'offline-profile', '--dmg', FAIL_TOOL=failure))
                self.assertEqual(len([c for c in self.calls() if c[:3] == ['xcrun', 'notarytool', 'submit']]), 1)

    def test_unrecognized_nested_executable_is_refused_before_signing(self):
        unknown = self.app / 'Contents/Helpers/UnexpectedHelper'
        unknown.write_bytes(bytes.fromhex('cffaedfe') + b'unknown Mach-O fixture')
        unknown.chmod(0o755)
        self.assert_failed(self.run_distribution(), 'unrecognized')
        self.assertEqual(self.calls(), [])

    def test_dmg_notary_and_stapler_failures_cannot_write_success(self):
        for index, changed in enumerate(({'DMG_STATUS': 'Invalid'},
                                         {'FAIL_TOOL': 'xcrun stapler staple', 'FAIL_SUFFIX': '.dmg'},
                                         {'FAIL_TOOL': 'xcrun stapler validate', 'FAIL_SUFFIX': '.dmg'},
                                         {'FAIL_TOOL': 'hdiutil create'}, {'FAIL_TOOL': 'hdiutil verify'})):
            with self.subTest(changed=changed):
                self.output = self.root / f'dmg-failed-{index}'
                if self.log.exists():
                    self.log.unlink()
                self.assert_failed(self.run_distribution('--submit', '--profile', 'offline-profile', '--dmg', **changed))
                self.assertTrue(any(c[:3] == ['xcrun', 'stapler', 'validate'] and c[-1].endswith('.app') for c in self.calls()))

    def test_runtime_timestamp_and_entitlement_mismatch_fail_closed(self):
        for index, changed in enumerate(({'NO_RUNTIME': '1'}, {'NO_TIMESTAMP': '1'}, {'CHANGE_ENTITLEMENTS': '1'})):
            with self.subTest(changed=changed):
                self.output = self.root / f'metadata-failed-{index}'
                if self.log.exists():
                    self.log.unlink()
                self.assert_failed(self.run_distribution(**changed))

    def test_case_alias_and_application_ancestry_refused(self):
        for index, folder in enumerate(('applications', '.TIC-TOOLS-BUILDS', 'Unrelated.APP')):
            parent = self.root / f'case-{index}' / folder
            parent.mkdir(parents=True)
            self.output = parent / 'new-output'
            with self.subTest(folder=folder):
                self.assert_failed(self.run_distribution(), 'outside')
        self.assertFalse(any('--sign' in call for call in self.calls()))

    def test_output_under_another_source_checkout_is_refused(self):
        other = self.root / 'other-checkout'
        other.mkdir()
        (other / '.git').write_text('gitdir: fixture-only')
        self.output = other / 'new-output'
        self.assert_failed(self.run_distribution(), 'source')
        self.assertEqual(self.calls(), [])
    def test_distribution_files_are_public_and_local_signing_route_is_unchanged(self):
        allowed = (ROOT / 'scripts/release-allowlist.txt').read_text().splitlines()
        for path in ('scripts/developer_id_distribution.py', 'scripts/tests/test_distribution.py', 'docs/DISTRIBUTION.md'):
            self.assertIn(path, allowed)
        self.assertIn('docs/DISTRIBUTION.md', (ROOT / 'README.md').read_text())
        self.assertNotIn('--password', (ROOT / 'notarize.sh').read_text())
        self.assertNotIn('DEVELOPMENT_TEAM=', (ROOT / 'build.sh').read_text())


if __name__ == '__main__':
    unittest.main()
