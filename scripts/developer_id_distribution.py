#!/usr/bin/env python3
"""Explicit, fail-closed distribution signing; the local build route is unchanged."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys

from bounded_build import Refused, guard, inventory, no_links, require

ROOT = Path(__file__).resolve().parents[1]
WIDGET = Path('Contents/PlugIns/ServicesHubWidget.appex')
HELPERS = (Path('Contents/Helpers/ServicesHubDiscoveryBridge'), Path('Contents/Helpers/services-hub'))


def run(*args):
    result = subprocess.run([str(arg) for arg in args], capture_output=True)
    require(result.returncode == 0, f'{args[0]} failed ({result.returncode}): '
            + result.stderr.decode(errors='replace'))
    return result


def bundles(app):
    return (app / WIDGET, app)


def components(app):
    return (*[app / helper for helper in HELPERS], *bundles(app))


def layout(app):
    require(app.is_dir() and app.suffix == '.app', 'explicit input must be an app bundle')
    inventory(app)  # Refuse links, special files and hardlinks before invoking signing tools.
    plists = []
    expected_executables = {app / helper for helper in HELPERS}
    for bundle, identifier in zip(bundles(app), ('com.local.servicesapp.widget', 'com.local.servicesapp')):
        with (bundle / 'Contents/Info.plist').open('rb') as stream:
            info = plistlib.load(stream)
        require(info.get('CFBundleIdentifier') == identifier, 'unexpected bundle identifier')
        executable = info.get('CFBundleExecutable', '')
        require(isinstance(executable, str) and re.fullmatch(r'[A-Za-z0-9_-]+', executable),
                'invalid bundle executable')
        binary = bundle / 'Contents/MacOS' / executable
        require(binary.is_file() and binary.stat().st_mode & 0o111, f'missing executable: {binary}')
        expected_executables.add(binary)
        plists.append(info)
    for helper in HELPERS:
        path = app / helper
        require(path.is_file() and path.stat().st_mode & 0o111, f'missing helper: {helper}')
    magic = {bytes.fromhex(value) for value in ('feedface', 'cefaedfe', 'feedfacf', 'cffaedfe',
                                               'cafebabe', 'bebafeca', 'cafebabf', 'bfbafeca')}
    for path in app.rglob('*'):
        if path.is_dir():
            require(path.suffix not in ('.app', '.appex', '.framework', '.xpc') or path == app / WIDGET,
                    f'unrecognized nested code bundle: {path}')
        elif path not in expected_executables:
            with path.open('rb') as stream:
                header = stream.read(4)
            require(not path.stat().st_mode & 0o111 and header not in magic,
                    f'unrecognized executable: {path}')
    version = plists[1].get('CFBundleShortVersionString', '')
    require(isinstance(version, str) and re.fullmatch(r'[0-9]+(?:\.[0-9]+){1,3}', version), 'invalid version')
    require(plists[0].get('CFBundleShortVersionString') == version
            and plists[0].get('CFBundleVersion') == plists[1].get('CFBundleVersion'),
            'app/widget versions disagree')
    return version


def signer(identity, team):
    require(re.fullmatch(r'[0-9A-Fa-f]{40}', identity), 'identity must be an explicit 40-hex certificate SHA-1')
    require(re.fullmatch(r'[A-Z0-9]{10}', team), 'team must be an explicit 10-character Apple team ID')
    listing = run('security', 'find-identity', '-v', '-p', 'codesigning').stdout.decode()
    names = re.findall(r'\b' + re.escape(identity) + r'\s+"([^"]+)"', listing, re.IGNORECASE)
    require(len(names) == 1, 'explicit identity unavailable or ambiguous in current keychain search list')
    name = names[0]
    require(re.fullmatch(r'Developer ID Application: .+ \(' + re.escape(team) + r'\)', name),
            'identity is not Developer ID Application for the explicit team')
    return name


def entitlements(path):
    raw = run('codesign', '--display', '--entitlements', ':-', path).stdout
    value = plistlib.loads(raw) if raw.strip() else {}
    require(isinstance(value, dict), 'entitlements must be a plist dictionary')
    unsafe = ('com.apple.security.get-task-allow', 'com.apple.security.cs.allow-jit',
              'com.apple.security.cs.allow-unsigned-executable-memory',
              'com.apple.security.cs.disable-library-validation')
    require(not any(value.get(key) for key in unsafe), 'unapproved runtime/debug entitlement')
    return value


def verify(path, authority, team, identity, evidence, runtime=True):
    requirement = ('=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
                   f'and certificate leaf[subject.OU] = "{team}"')
    run('codesign', '--verify', '--all-architectures', '--strict', '--verbose=2',
        '--test-requirement', requirement, path)
    # Display defaults to the native slice; explicitly inspect both shipping slices.
    for arch in ('arm64', 'x86_64') if runtime else (None,):
        selection = ['--architecture', arch] if arch else []
        result = run('codesign', '--display', '--verbose=4', *selection, path)
        text = (result.stdout + result.stderr).decode(errors='replace')
        require('Authority=' + authority in text.splitlines(), f'wrong signing authority: {path} ({arch})')
        require('TeamIdentifier=' + team in text.splitlines(), f'wrong signing team: {path} ({arch})')
        timestamps = re.findall(r'^Timestamp=(.*)$', text, re.M)
        require(len(timestamps) == 1 and timestamps[0].strip().lower() not in ('', 'none', 'not set'),
                f'secure timestamp missing: {path} ({arch})')
        if runtime:
            require(re.search(r'flags=0x[0-9a-fA-F]+\([^\n)]*\bruntime\b', text), f'hardened runtime missing: {path} ({arch})')
        prefix = evidence / (path.name + f'-{arch or "image"}-cert-')
        # codesign only accepts the prefix attached with '='; a separate argument is read as a path.
        run('codesign', '--display', *selection, f'--extract-certificates={prefix}', path)
        certificate = Path(str(prefix) + '0').read_bytes()
        require(hashlib.sha1(certificate).hexdigest().upper() == identity.upper(),
                f'certificate fingerprint mismatch: {path} ({arch})')


def notarize(artifact, profile, output, label):
    result = subprocess.run(['xcrun', 'notarytool', 'submit', str(artifact), '--keychain-profile', profile,
                             '--wait', '--output-format', 'json'], capture_output=True)
    (output / f'{label}-notary.json').write_bytes(result.stdout)
    (output / f'{label}-notary.stderr.txt').write_bytes(result.stderr)
    try:
        response = json.loads(result.stdout)
    except (ValueError, UnicodeError) as error:
        raise Refused('notarytool did not return valid JSON; raw response retained') from error
    require(isinstance(response, dict), 'notarytool JSON must be an object')
    request_id = response.get('id')
    valid_id = isinstance(request_id, str) and re.fullmatch(
        r'[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}', request_id)
    if result.returncode != 0 or response.get('status') != 'Accepted' or not valid_id:
        if valid_id:
            log = subprocess.run(['xcrun', 'notarytool', 'log', request_id, '--keychain-profile', profile],
                                 capture_output=True)
            (output / f'{label}-notary-log.json').write_bytes(log.stdout)
            (output / f'{label}-notary-log.stderr.txt').write_bytes(log.stderr)
            if log.returncode:
                print('warning: notary log retrieval failed; raw diagnostics retained', file=sys.stderr)
        raise Refused(f'notarytool rejected/failed: exit={result.returncode}, status={response.get("status")!r}')


def staple(artifact):
    run('xcrun', 'stapler', 'staple', artifact)
    run('xcrun', 'stapler', 'validate', artifact)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', required=True, type=Path)
    parser.add_argument('--output-dir', required=True, type=Path, help='NEW directory, outside source/managed/installed paths')
    parser.add_argument('--identity', required=True, help='exact Developer ID Application certificate SHA-1 (40 hex)')
    parser.add_argument('--team', required=True)
    parser.add_argument('--submit', action='store_true', help='explicitly authorize Apple upload and stapling')
    parser.add_argument('--profile', help='existing notarytool keychain-profile; required only with --submit')
    parser.add_argument('--dmg', action='store_true', help='also package/sign a versioned DMG')
    args = parser.parse_args()
    require(not args.submit or args.profile and args.profile.strip(), '--submit requires an explicit --profile')
    require(args.submit or args.profile is None, '--profile is only used with explicit --submit')
    no_links(args.app.absolute())
    no_links(args.output_dir.absolute())
    source = args.app.resolve(strict=True)
    output = args.output_dir.resolve()
    require(not output.exists(), 'output directory must not already exist')
    require(output.parent.is_dir(), 'output parent must already exist')
    require(source not in output.parents and output not in source.parents, 'input/output overlap refused')
    protected = {'applications', '.tic-tools-builds', '.bounded-output', 'dist', '.xcbuild'}
    require(not protected.intersection(part.casefold() for part in output.parts)
            and not any(parent.suffix.casefold() == '.app' for parent in output.parents)
            and ROOT not in output.parents,
            'output must be outside installed, source and managed artifact directories')
    require(not any((parent / '.git').exists() or (parent / '.git').is_symlink()
                    for parent in output.parents), 'output must be outside every source checkout')
    version = layout(source)
    authority = signer(args.identity, args.team)
    size = sum(path.stat().st_size for path in source.rglob('*') if path.is_file())
    guard(output.parent, reserve_gib=math.ceil(size * (6 if args.dmg else 3) / 2**30 + 0.25))
    output.mkdir(mode=0o700)  # Exclusive; retain failed candidates for diagnosis, never overwrite/clean.
    app = output / 'Services Hub.app'
    run('ditto', source, app)
    require(inventory(source) == inventory(app), 'staging copy differs from input')
    require(layout(app) == version, 'staged version differs from input')
    evidence = output / 'signature-checks'
    evidence.mkdir()
    widget_entitlements = entitlements(app / WIDGET)
    saved_entitlements = evidence / 'widget-entitlements.plist'
    saved_entitlements.write_bytes(plistlib.dumps(widget_entitlements))
    for path in components(app):
        extra = ['--entitlements', saved_entitlements] if path == app / WIDGET and widget_entitlements else []
        run('codesign', '--sign', args.identity, '--force', '--timestamp', '--options', 'runtime', *extra, path)
    for path in components(app):
        verify(path, authority, args.team, args.identity, evidence)
    require(entitlements(app / WIDGET) == widget_entitlements, 'widget entitlements changed')
    run('codesign', '--verify', '--deep', '--strict', app)
    run('python3', ROOT / 'scripts/scan_release_privacy.py', '--strict', app)
    if args.submit:
        archive = output / f'Services Hub-{version}.zip'
        run('ditto', '-c', '-k', '--keepParent', app, archive)
        notarize(archive, args.profile, output, 'app')
        staple(app)
        run('spctl', '--assess', '--type', 'execute', '--verbose=2', app)
    dmg = None
    if args.dmg:
        payload = output / 'dmg-payload'
        payload.mkdir()
        run('ditto', app, payload / app.name)
        require(inventory(app) == inventory(payload / app.name), 'DMG payload copy differs from signed app')
        for name in ('LICENSE', 'THIRD_PARTY_NOTICES'):
            shutil.copy2(ROOT / name, payload / name)
        state = 'Notarized and stapled' if args.submit else 'NOT notarized; signing-only preparation'
        (payload / 'INSTALL.txt').write_text(f'Services Hub {version}\n{state}.\nDrag the app to Applications.\n'
                                             'Existing local signing grants do not transfer to this distribution identity.\n')
        (payload / 'Applications').symlink_to('/Applications')
        dmg = output / f'Services Hub-{version}.dmg'
        run('hdiutil', 'create', '-volname', f'Services Hub {version}', '-srcfolder', payload, '-format', 'UDZO', dmg)
        run('hdiutil', 'verify', dmg)
        run('codesign', '--sign', args.identity, '--force', '--timestamp', dmg)
        verify(dmg, authority, args.team, args.identity, evidence, runtime=False)
        if args.submit:
            notarize(dmg, args.profile, output, 'dmg')
            staple(dmg)
            run('spctl', '--assess', '--type', 'open', '--context', 'context:primary-signature', '--verbose=2', dmg)
    state = 'NOTARIZED AND STAPLED' if args.submit else 'SIGNED ONLY — NOT SUBMITTED, NOT NOTARIZED'
    (output / 'SUCCESS.txt').write_text(f'{state}\nApp: {app.name}\nDMG: {dmg.name if dmg else "not requested"}\n'
                                       f'Team: {args.team}\nIdentity: {args.identity}\n')
    print(f'{state}: {output}')


if __name__ == '__main__':
    try:
        main()
    except (Refused, OSError, ValueError, TypeError) as error:
        print(f'error: {error}', file=sys.stderr)
        sys.exit(1)
