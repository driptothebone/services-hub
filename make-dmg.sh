#!/bin/bash
# Package a verified app with the documents needed for offline installation.
set -euo pipefail
python3 "$(dirname "$0")/scripts/bounded_build.py" guard --repo "$(dirname "$0")"
cd "$(dirname "$0")"

APP="Services Hub"
OUTPUT_ROOT="${SERVICES_HUB_OUTPUT_ROOT:-dist}"
APP_PATH="$OUTPUT_ROOT/$APP.app"
DMG="$OUTPUT_ROOT/$APP.dmg"

fail() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ -d "$APP_PATH" ] || fail "missing $APP_PATH; run ./build.sh first"
for file in INSTALL.txt LICENSE THIRD_PARTY_NOTICES; do
  [ -f "$file" ] || fail "missing $file"
done
command -v hdiutil >/dev/null || fail "hdiutil is required"
./scripts/verify-release.sh "$APP_PATH"
staging="$(mktemp -d "${TMPDIR:-/tmp}/services-hub-dmg.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
cp -R "$APP_PATH" "$staging/$APP.app"
ln -s /Applications "$staging/Applications"
cp INSTALL.txt LICENSE THIRD_PARTY_NOTICES "$staging/"
rm -f "$DMG"
hdiutil create -volname "$APP" -srcfolder "$staging" -ov -format UDZO "$DMG" >/dev/null
./scripts/verify-dmg.sh "$DMG"
printf 'Built: %s\n' "$DMG"
