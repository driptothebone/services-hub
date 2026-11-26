#!/usr/bin/env python3
"""Fail-closed source-snapshot privacy gate (Python standard library only).

Uses Visualizer's external, case-insensitive word-bounded identity policy and
masked rule/location reporting, plus Voice Hub's source-tree hygiene approach.
This is a source gate, not a bundle/telemetry audit: generic manifest fields,
standard system paths and product names are not private identities. No findings
exceptions are supported. Never emits matched content or external policy terms.
Exit 0 = clean, 1 = findings, 2 = unreadable input or unavailable strict policy.
"""
import argparse
import hashlib
import os
from pathlib import Path
import pwd
import re
import stat
import sys

DEFAULT_DENYLIST = Path(pwd.getpwuid(os.getuid()).pw_dir) / '.config/tic-tools/privacy-denylist.txt'
PRIVATE_NAMES = {'.git', '.claude', '.hermes', '.codex', 'claude.md', 'session.md',
                 'ideas.md', 'flags.md', 'watching.md', 'handoff', 'handoffs', 'audit', 'audits', 'plans'}
GENERATED_NAMES = {'.build', 'build', 'dist', 'deriveddata', '.bounded-output',
                   '.bounded-cache', '__pycache__', '.venv', '.swiftpm', 'node_modules',
                   'xcuserdata', 'worktrees', '.ds_store'}
FORBIDDEN_SUFFIXES = {'.app', '.dmg', '.zip', '.xcarchive', '.tar', '.gz', '.bz2', '.xz',
                      '.whl', '.jar', '.pkg', '.pyc', '.log', '.pem', '.key', '.p12', '.pfx',
                      '.mobileprovision', '.sqlite', '.sqlite3', '.db', '.xcuserstate'}
HOME_PATH = re.compile(r'(?:/(?:Users|home)/[^\s/"\'<>]+|/r[o]ot/|[A-Z]:\\Users\\)', re.I)
CREDENTIAL = re.compile(
    r'\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|'
    r'sk-(?:ant-|live-)?[A-Za-z0-9_-]{16,}|AKIA[0-9A-Z]{16}|AIza[\w-]{35}|'
    r'xox[bpa]-[A-Za-z0-9-]{16,})\b|-----BEGIN (?:[A-Z0-9]+ )?PRIVATE KEY-----|'
    r'\bBearer [A-Za-z0-9_./+=-]{16,}|\b[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}\b'
)
EMAIL = re.compile(r'(?<![\w.+-])[\w.+-]+@[\w.-]+\.[a-z]{2,}(?![\w.-])', re.I)
EXAMPLE_DOMAINS = {'example.com', 'example.org', 'example.net', 'example.invalid', 'example.test'}
# systemd's per-user manager unit (`user@1000.service`) has an email's shape but is not one.
SYSTEMD_USER_UNIT = re.compile(r'^user@(?:\d+|uid)\.service$')
# Reviewed exceptions:
# Apple scale-suffixed asset names ("icon_16x16@2x.png") are file names, not
# addresses; the vendored font's OFL licence must keep its upstream copyright
# contact; the vendored font binary is pinned by exact bytes.
SCALED_ASSET_NAME = re.compile(r'@\d+x\.(?:png|jpe?g|pdf|tiff?|heic)$', re.I)
LICENCE_TEXT = 'Sources/TicToolsTheme/Resources/PressStart2P-OFL.txt'
PINNED_FONT = ('Sources/TicToolsTheme/Resources/PressStart2P-Regular.ttf',
               '7b939b816f8ce185dd8c2c59e85fb05d3dcd5cde0c0b0de4a1651cb5af9c2c2b')
# The built app carries the same two files under Contents/Resources/. There they
# are exempt only when their bytes are exactly the reviewed licence and font.
BUNDLED_EXACT = {
    'Contents/Resources/PressStart2P-OFL.txt': '42f069b690469d0a2e534649f435e92371f5ff179e733f0812dec87c737a0e8f',
    'Contents/Resources/PressStart2P-Regular.ttf': PINNED_FONT[1],
}
MAX_BYTES = 8 * 1024 * 1024


# Developer ID scope (owner decision 2026-11-02): an individual Developer ID
# certificate must carry the account holder's legal name. Only the CMS signature
# blob (code-signature slot 0x10000, which holds the certificate chain) is
# excluded from scanning. Everything else, including entitlements, requirements
# and the rest of every Mach-O, is still scanned. Anything that does not parse
# exactly as a Mach-O signature is scanned in full (fail closed).
LC_CODE_SIGNATURE = 0x1D
CS_SUPERBLOB = 0xFADE0CC0
CS_CMS_BLOB = 0xFADE0B01
CS_SLOT_CMS = 0x10000


def _cms_ranges_in_slice(data, base, end):
    if end - base < 32:
        return []
    magic = int.from_bytes(data[base:base + 4], "little")
    if magic == 0xFEEDFACF:
        header = 32
    elif magic == 0xFEEDFACE:
        header = 28
    else:
        return []
    ncmds = int.from_bytes(data[base + 16:base + 20], "little")
    offset = base + header
    for _ in range(min(ncmds, 4096)):
        if offset + 16 > end:
            return []
        cmd = int.from_bytes(data[offset:offset + 4], "little")
        size = int.from_bytes(data[offset + 4:offset + 8], "little")
        if size < 8:
            return []
        if cmd == LC_CODE_SIGNATURE:
            start = base + int.from_bytes(data[offset + 8:offset + 12], "little")
            length = int.from_bytes(data[offset + 12:offset + 16], "little")
            if start + 12 > end or start + length > end:
                return []
            if int.from_bytes(data[start:start + 4], "big") != CS_SUPERBLOB:
                return []
            count = int.from_bytes(data[start + 8:start + 12], "big")
            for index in range(min(count, 64)):
                entry = start + 12 + index * 8
                if entry + 8 > start + length:
                    return []
                slot = int.from_bytes(data[entry:entry + 4], "big")
                blob = start + int.from_bytes(data[entry + 4:entry + 8], "big")
                if slot != CS_SLOT_CMS:
                    continue
                if blob + 8 > start + length or int.from_bytes(data[blob:blob + 4], "big") != CS_CMS_BLOB:
                    return []
                blob_length = int.from_bytes(data[blob + 4:blob + 8], "big")
                if blob + blob_length > start + length:
                    return []
                return [(blob, blob + blob_length)]
            return []
        offset += size
    return []


def cms_signature_ranges(data):
    """Byte ranges of Developer ID certificate blobs in a thin or universal Mach-O."""
    if data[:4] in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
        wide = data[3] == 0xBF
        count = int.from_bytes(data[4:8], "big")
        if not 0 < count <= 16:
            return []
        ranges = []
        step = 32 if wide else 20
        for index in range(count):
            entry = 8 + index * step
            if wide:
                start = int.from_bytes(data[entry + 8:entry + 16], "big")
                size = int.from_bytes(data[entry + 16:entry + 24], "big")
            else:
                start = int.from_bytes(data[entry + 8:entry + 12], "big")
                size = int.from_bytes(data[entry + 12:entry + 16], "big")
            if start + size > len(data):
                return []
            ranges += _cms_ranges_in_slice(data, start, start + size)
        return ranges
    return _cms_ranges_in_slice(data, 0, len(data))


def without_cms_signature(data):
    ranges = cms_signature_ranges(data)
    if not ranges:
        return data
    buffer = bytearray(data)
    for start, end in ranges:
        buffer[start:end] = b"\0" * (end - start)
    return bytes(buffer)

def load_terms(policy):
    # Errors never include a filename, line excerpt or decoder exception.
    return [re.compile(r'(?<!\w)' + re.escape(line.strip()) + r'(?!\w)', re.I)
            for line in policy.read_text(encoding='utf-8').splitlines()
            if line.strip() and not line.lstrip().startswith('#')]


def scan(root, terms):
    findings = set()
    files = 0

    def report(relative, line, rule):
        location = '[private filename]' if any(p.search(relative) for p in terms) else relative
        findings.add((location, line, rule))

    def inspect_text(text, relative, emails=True):
        for number, line in enumerate(text.splitlines(), 1):
            if any(p.search(line) for p in terms):
                report(relative, number, 'private_identity_denylist')
            if HOME_PATH.search(line):
                report(relative, number, 'absolute_home_path')
            if CREDENTIAL.search(line):
                report(relative, number, 'credential_shape')
            for match in (EMAIL.finditer(line) if emails else ()):
                email = match.group().lower()
                if SCALED_ASSET_NAME.search(email):
                    continue
                if (email.rsplit('@', 1)[1] not in EXAMPLE_DOMAINS and not email.endswith('@users.noreply.github.com')
                        and not SYSTEMD_USER_UNIT.match(email)):
                    report(relative, number, 'personal_email')

    def walk(directory):
        nonlocal files
        # Unlike scanners which skip caches, unreadable paths or symlinks, every
        # encountered artifact either gets scanned or fails the gate.
        for path in sorted(directory.iterdir()):
            relative = path.relative_to(root).as_posix()
            lower = path.name.lower()
            if any(p.search(relative) for p in terms):
                report(relative, 0, 'private_identity_denylist')
            if lower in PRIVATE_NAMES:
                report(relative, 0, 'private_artifact')
            if lower in GENERATED_NAMES or lower.startswith('.xcbuild'):
                report(relative, 0, 'generated_artifact')
            if (path.suffix.lower() in FORBIDDEN_SUFFIXES or lower.endswith('.local.json') or
                    lower == '.env' or (lower.startswith('.env.') and lower != '.env.example')):
                report(relative, 0, 'forbidden_file')
            mode = path.lstat().st_mode
            if stat.S_ISLNK(mode) or not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
                report(relative, 0, 'uninspectable_file')
                continue
            if stat.S_ISDIR(mode):
                walk(path)
                continue
            files += 1
            if path.stat().st_size > MAX_BYTES:
                report(relative, 0, 'oversize_file')
                continue
            data = without_cms_signature(path.read_bytes())
            if data.startswith((b'PK\x03\x04', b'\x1f\x8b', b'BZh', b'\xfd7zXZ')):
                report(relative, 0, 'archive_container')
            # Read all bytes, including binary resources. Also cover common wide
            # character encodings without relying on extensions or a BOM.
            digest = hashlib.sha256(data).hexdigest()
            emails = not (relative == LICENCE_TEXT or
                          (relative == PINNED_FONT[0] and digest == PINNED_FONT[1]) or
                          BUNDLED_EXACT.get(relative) == digest)
            inspect_text(data.decode('utf-8', 'replace'), relative, emails)
            if b'\0' in data:
                for encoding in ('utf-16-le', 'utf-16-be', 'utf-32-le', 'utf-32-be'):
                    inspect_text(data.decode(encoding, 'replace'), relative, emails)
    walk(root)
    return files, sorted(findings)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--strict', action='store_true', help='require readable, nonempty external policy')
    parser.add_argument('--denylist', type=Path, help='external policy (default: TIC_PRIVACY_DENYLIST or user configuration)')
    args = parser.parse_args()
    policy = args.denylist or Path(os.environ.get('TIC_PRIVACY_DENYLIST', str(DEFAULT_DENYLIST)))
    try:
        root = args.root.resolve()
        if args.root.is_symlink() or not root.is_dir():
            raise ValueError()
        if policy.resolve() == root or root in policy.resolve().parents:
            print('Privacy scan refused: policy must remain outside the snapshot.', file=sys.stderr)
            return 2
        try:
            terms = load_terms(policy)
        except (OSError, UnicodeError):
            terms = []
        if not terms:
            print('External privacy denylist unavailable or empty.', file=sys.stderr)
            if args.strict:
                return 2
        files, findings = scan(root, terms)
    except (OSError, ValueError):
        print('Privacy scan could not inspect all input.', file=sys.stderr)
        return 2
    for location, line, rule in findings:
        print('%s:%d: %s (content masked)' % (location, line, rule))
    print('Privacy scan: %d files, %d findings%s.' %
          (files, len(findings), ' (strict)' if args.strict else ' (non-strict)'))
    return 1 if findings else 0


if __name__ == '__main__':
    sys.exit(main())
