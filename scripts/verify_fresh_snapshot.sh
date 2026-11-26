#!/bin/bash
# Verify committed public source only; no Xcode, signing, install or publication.
# Usage: bash scripts/verify_fresh_snapshot.sh [--commit REF]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
COMMIT=HEAD
if [ "$#" -gt 0 ]; then
  if [ "$#" -ne 2 ] || [ "$1" != --commit ]; then
    printf 'Usage: bash scripts/verify_fresh_snapshot.sh [--commit REF]\n' >&2
    exit 2
  fi
  COMMIT="$2"
fi
# Reuse the repository's portable 30 GiB warning / 20 GiB stop preflight.
python3 "$ROOT/scripts/bounded_build.py" guard --repo "$ROOT"
export PYTHONDONTWRITEBYTECODE=1
TMP_BASE="${TMPDIR:-${HOME}/.cache}"
mkdir -p "$TMP_BASE"
TMP="$(mktemp -d "$TMP_BASE/services-hub-snapshot.XXXXXXXX")"
trap 'rm -rf "$TMP"' EXIT
SRC="$TMP/source"
python3 "$ROOT/scripts/export_public_snapshot.py" "$SRC" --commit "$COMMIT"
python3 "$SRC/scripts/scan_release_privacy.py" --strict "$SRC"
cd "$SRC"
python3 -m unittest discover -s scripts/tests -v
python3 Tests/test_cooperative_wiring.py
printf 'Fresh-snapshot gate PASSED (temporary export removed on exit).\n'
