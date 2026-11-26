#!/bin/bash
# Fail-closed verification of the final drag-to-Applications disk image.
set -euo pipefail

cd "$(dirname "$0")/.."
OUTPUT_ROOT="${SERVICES_HUB_OUTPUT_ROOT:-dist}"
DMG="${1:-$OUTPUT_ROOT/Services Hub.dmg}"
APP="Services Hub.app"

fail() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ -f "$DMG" ] || fail "disk image not found: $DMG"
command -v hdiutil >/dev/null || fail "hdiutil is required"

mount_point="$(mktemp -d "${TMPDIR:-/tmp}/services-hub-verify.XXXXXX")"
copy_root="$(mktemp -d "${TMPDIR:-/tmp}/services-hub-copy.XXXXXX")"
attached=0
cleanup() {
  if [ "$attached" -eq 1 ]; then hdiutil detach "$mount_point" -quiet || true; fi
  rmdir "$mount_point" 2>/dev/null || true
  rm -rf "$copy_root"
}
trap cleanup EXIT

hdiutil attach -nobrowse -readonly -mountpoint "$mount_point" "$DMG" >/dev/null
attached=1
[ -d "$mount_point/$APP" ] || fail "DMG is missing $APP"
[ -L "$mount_point/Applications" ] || fail "DMG is missing Applications symlink"
[ "$(readlink "$mount_point/Applications")" = "/Applications" ] || fail "Applications symlink has wrong target"
for file in INSTALL.txt LICENSE THIRD_PARTY_NOTICES; do
  [ -f "$mount_point/$file" ] || fail "DMG is missing $file"
done
grep -Fq 'NOT notarized' "$mount_point/INSTALL.txt" || fail "INSTALL.txt must state notarization status"
grep -Fq 'Privacy & Security → Open Anyway' "$mount_point/INSTALL.txt" || fail "INSTALL.txt must give Gatekeeper guidance"
ditto "$mount_point/$APP" "$copy_root/$APP"
./scripts/verify-release.sh "$copy_root/$APP"
printf 'Verified DMG: %s\n' "$DMG"
