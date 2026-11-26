"""Canonical entrypoint contract tests using tiny fake compiler outputs, not app builds."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class CanonicalStorageTests(unittest.TestCase):
    def test_reconciled_project_keeps_identity_and_embeds_discovery(self):
        project = (ROOT/'Services Hub.xcodeproj/project.pbxproj').read_text()
        self.assertIn('PRODUCT_BUNDLE_IDENTIFIER = "com.local.servicesapp";', project)
        self.assertIn('PRODUCT_BUNDLE_IDENTIFIER = "com.local.servicesapp.widget";', project)
        self.assertNotIn('com.driptothebone.serviceshub', project)
        self.assertIn('CODE_SIGN_IDENTITY = "VoiceHub Local Code Signing";', project)
        self.assertIn('name = "Embed Dashboard Discovery Bridge";', project)
        self.assertIn('path = "ServiceDiscoverySheet.swift";', project)

    def test_public_allowlist_covers_native_sources_and_discovery_contract(self):
        allowed = {line.strip() for line in (ROOT/'scripts/release-allowlist.txt').read_text().splitlines()
                   if line.strip() and not line.lstrip().startswith('#')}
        for folder in ('Sources', 'Tests'):
            for path in (ROOT/folder).rglob('*.swift'):
                self.assertIn(path.relative_to(ROOT).as_posix(), allowed)
        for name in ('LICENSE', 'INSTALL.txt', 'THIRD_PARTY_NOTICES',
                     'docs/DASHBOARD-INTEGRATION.md', 'scripts/verify-release.sh',
                     'scripts/verify-dmg.sh'):
            self.assertIn(name, allowed)
        for name in ('AGENTS.md', 'CLAUDE.md', 'SESSION.md', 'docs/threat-model.md',
                     'scripts/export-public-source.sh', 'scripts/source-export-allowlist.txt'):
            self.assertNotIn(name, allowed)
        self.assertFalse((ROOT/'scripts/export-public-source.sh').exists())

    def test_release_strips_private_debug_maps_and_gates_bundle_bytes(self):
        project = (ROOT/'Services Hub.xcodeproj/project.pbxproj').read_text()
        # Shared Release configuration: inherited by app, widget and both tools.
        release = project.split('24B8682A8358D98863379A46 = {', 1)[1].split('name = Release;', 1)[0]
        for setting in ('DEPLOYMENT_POSTPROCESSING = YES;', 'STRIP_INSTALLED_PRODUCT = YES;',
                        'COPY_PHASE_STRIP = NO;', 'STRIP_STYLE = "non-global";'):
            self.assertIn(setting, release)
        verify = (ROOT/'scripts/verify-release.sh').read_text()
        gate = 'python3 scripts/scan_release_privacy.py --strict "$APP_PATH"'
        self.assertIn(gate, verify)
        self.assertLess(verify.index(gate), verify.index("printf 'Verified app:"))

    def test_configuration_preserves_local_signed_baseline(self):
        config=json.loads((ROOT/'scripts/bounded-build.json').read_text())
        self.assertEqual(config['name'],'services-hub-local-signed-app')
        self.assertEqual(config['command'],['bash','build.sh'])
        self.assertEqual(config['verify'][0],['codesign','--verify','--deep','--strict','{artifact}'])
        self.assertNotIn('verify-release.sh',json.dumps(config))

    def test_builder_output_override_without_signing_change(self):
        with tempfile.TemporaryDirectory() as directory:
            temp=Path(directory)
            (temp/'scripts').mkdir()
            shutil.copy2(ROOT/'build.sh',temp/'build.sh')
            shutil.copy2(ROOT/'scripts/bounded_build.py',temp/'scripts/bounded_build.py')
            binpath=temp/'bin'
            binpath.mkdir()
            compiler=binpath/'xcodebuild'
            compiler.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > compiler-args.txt\nmkdir -p .xcbuild/Release/ServicesHub.app\nprintf fixture > .xcbuild/Release/ServicesHub.app/fixture\n')
            signer=binpath/'codesign'
            signer.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > signer-args.txt\n')
            compiler.chmod(0o755)
            signer.chmod(0o755)
            out=temp/'.bounded-output'
            env=dict(os.environ,PATH=str(binpath)+':'+os.environ['PATH'],SERVICES_HUB_OUTPUT_ROOT=str(out))
            result=subprocess.run(['bash','build.sh'],cwd=temp,env=env,capture_output=True,text=True)
            self.assertEqual(result.returncode,0,result.stdout+result.stderr)
            self.assertEqual((out/'Services Hub.app/fixture').read_text(),'fixture')
            args=(temp/'compiler-args.txt').read_text()
            self.assertNotIn('CODE_SIGN_IDENTITY',args)
            self.assertNotIn('DEVELOPMENT_TEAM',args)
            self.assertIn('SYMROOT='+str(temp.resolve()/'.xcbuild'),args)
            self.assertIn(str(out/'Services Hub.app'),(temp/'signer-args.txt').read_text())
            self.assertFalse((temp/'dist').exists())


if __name__=='__main__':
    unittest.main()
