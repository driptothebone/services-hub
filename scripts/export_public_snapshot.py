#!/usr/bin/env python3
"""Export exact reviewed files from a commit, never working bytes or history.

Adapted from the tic-tools Voice Hub frozen-commit exporter. Only Python's
standard library and Git are required. The allowlist belongs to the same commit.
"""
import argparse
import os
from pathlib import Path, PurePosixPath
import subprocess
import sys

ALLOWLIST = 'scripts/release-allowlist.txt'


def git(repo, *args):
    # Ambient Git overrides must not redirect discovery or object reads.
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    return subprocess.check_output(['git', '-C', str(repo), *args],
                                   env=env, stderr=subprocess.DEVNULL)


def reviewed_paths(text):
    paths = [line.strip() for line in text.splitlines()
             if line.strip() and not line.lstrip().startswith('#')]
    if not paths or len(paths) != len(set(paths)):
        raise ValueError('allowlist must be nonempty and contain no duplicates')
    for name in paths:
        path = PurePosixPath(name)
        if (path.is_absolute() or path.as_posix() != name or
                any(p in ('..', '.', '') or p.lower() == '.git' for p in name.split('/')) or
                any(c in name for c in '\\*?[]\x00\r\n')):
            raise ValueError('allowlist contains an unsafe or nonliteral path')
    return paths


def export(repo, destination, commit='HEAD'):
    repo = repo.resolve()
    destination = destination.resolve()
    if destination == repo or repo in destination.parents:
        raise ValueError('destination is inside a Git repository or worktree')
    # Covers other worktrees, their .git files, nested metadata and bare repos.
    for ancestor in (destination, *destination.parents):
        if os.path.lexists(ancestor / '.git'):
            raise ValueError('destination is inside a Git repository or worktree')
        if ancestor.is_dir():
            try:
                git(ancestor, 'rev-parse', '--absolute-git-dir')
            except subprocess.CalledProcessError:
                pass
            else:
                raise ValueError('destination is inside a Git repository or worktree')
    if destination.exists():
        raise ValueError('destination must not already exist')
    sha = git(repo, 'rev-parse', '--verify', '--end-of-options', commit + '^{commit}').decode().strip()
    paths = reviewed_paths(git(repo, 'show', sha + ':' + ALLOWLIST).decode('utf-8'))
    entries = {}
    for record in git(repo, 'ls-tree', '-rz', sha).split(b'\0'):
        if record:
            metadata, name = record.split(b'\t', 1)
            entries[name.decode('utf-8')] = metadata.decode('ascii').split()
    # Preflight every entry before creating anything. Directories are not grants:
    # new tracked files require an explicit reviewed allowlist change.
    for name in paths:
        if name not in entries:
            raise ValueError('allowlist file missing from commit')
        mode, kind, _ = entries[name]
        if kind != 'blob' or mode not in ('100644', '100755'):
            raise ValueError('only regular files are exportable (no symlinks or submodules)')
    destination.mkdir(parents=True, exist_ok=False)
    for name in paths:
        mode, _, oid = entries[name]
        target = destination / name
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open('xb') as stream:
            stream.write(git(repo, 'cat-file', 'blob', oid))
        target.chmod(0o755 if mode == '100755' else 0o644)
    actual = {p.relative_to(destination).as_posix() for p in destination.rglob('*') if p.is_file()}
    if actual != set(paths):
        raise ValueError('export path set does not match allowlist')
    return len(paths)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path, help='new directory outside every Git repository')
    parser.add_argument('--repo', type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument('--commit', default='HEAD')
    args = parser.parse_args()
    try:
        count = export(args.repo, args.destination, args.commit)
    except (OSError, ValueError, subprocess.CalledProcessError):
        # Do not print arbitrary Git errors, filenames or contents from private input.
        print('Export refused: check committed allowlist, regular files and new non-Git destination.', file=sys.stderr)
        return 2
    print('Exported %d committed files; no Git history or provenance copied.' % count)
    return 0


if __name__ == '__main__':
    sys.exit(main())
