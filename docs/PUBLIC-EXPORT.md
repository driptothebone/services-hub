# Contributor workflow: public source snapshots

Keep one private development repository. Public source is a **history-free copy**
of explicitly reviewed files, never a clone of private history. `.gitignore`
excludes build output, caches, local state and secrets from Git altogether;
private notes stay versioned but are absent from `scripts/release-allowlist.txt`.
The allowlist grants **exact files only**, not directories or future descendants.

From the repository root, review and commit changes (including the allowlist),
then run:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts/tests -v
bash scripts/verify_fresh_snapshot.sh                 # HEAD; also accepts --commit REF
# Optional retained copy, into a NEW directory outside every Git repository:
python3 scripts/export_public_snapshot.py "$PUBLIC_EXPORT_DIR" --commit HEAD
python3 "$PUBLIC_EXPORT_DIR/scripts/scan_release_privacy.py" \
  --strict "$PUBLIC_EXPORT_DIR"
```

Both files and allowlist come from the selected commit; staged, dirty and
untracked bytes are never exported. Symlinks, submodules, nonliteral entries,
missing files and destinations inside Git repositories/worktrees are refused.
No Git metadata, commit SHA file or extra manifest is copied. An exporter success
alone is **not** privacy approval: run the strict scan on every retained copy.

The strict gate requires the owner's external, nonempty UTF-8 newline-delimited
private-word list at `~/.config/tic-tools/privacy-denylist.txt` (OS account home,
independent of profile-specific `HOME`), or `TIC_PRIVACY_DENYLIST`. Blank lines and
`#` comments are ignored. Never print, copy, commit or export that list. The
scanner reports rule/location only and masks filenames containing denied terms.
It screens case-insensitive whole terms, concrete home paths, credential shapes,
personal emails, private/generated artifacts and binary/wide-character bytes;
archives, symlinks, oversized or unreadable input fail closed. This source gate
is not proof of arbitrary encoded-secret absence. `verify-release.sh` also applies
this strict policy to the actual signed app bundle: source approval alone cannot
catch absolute build paths in Mach-O debug maps. Release targets strip those symbols
before signing. Build caches and dSYMs remain private and must not be distributed.

The fresh gate checks disk space, exports into `TMPDIR` (or `$HOME/.cache`),
runs the exported scanner in strict mode, then runs Python tests and cooperative
wiring checks **inside the export**. The Python suite includes a scratch SwiftPM
build and test; the gate does not build the Xcode app, sign, install, launch the app
or publish. Temporary exports are removed even on failure.
A passing gate is local evidence, not permission to push or publish; licensing
and native build/distribution readiness remain separate release decisions.

## Public files

The allowlist covers source, tests, the Xcode project, resources, build tooling,
user documentation and sample manifests. Internal instructions, draft release notes
and private planning files are not exported. Review every path before adding it.
