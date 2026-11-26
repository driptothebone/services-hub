#!/bin/bash
# Fail-closed structure/signature verification; preserves the local signing baseline.
set -euo pipefail

cd "$(dirname "$0")/.."
OUTPUT_ROOT="${SERVICES_HUB_OUTPUT_ROOT:-dist}"
APP_PATH="${1:-$OUTPUT_ROOT/Services Hub.app}"
APP_ID="com.local.servicesapp"
WIDGET_ID="com.local.servicesapp.widget"
VERSION="1.3.19"
BUILD="1.3.19"
WIDGET="$APP_PATH/Contents/PlugIns/ServicesHubWidget.appex"

fail() { printf 'error: %s\n' "$*" >&2; exit 1; }
require_arches() {
  local binary="$1" actual
  actual="$(lipo -archs "$binary")" || fail "cannot read architectures: $binary"
  for arch in arm64 x86_64; do
    [[ " $actual " == *" $arch "* ]] || fail "$binary is missing $arch (has: $actual)"
  done
}

[ -d "$APP_PATH" ] || fail "app bundle not found: $APP_PATH"
[ -d "$WIDGET" ] || fail "embedded widget not found: $WIDGET"
command -v codesign >/dev/null || fail "codesign is required"
command -v lipo >/dev/null || fail "lipo is required"
command -v plutil >/dev/null || fail "plutil is required"

codesign --verify --deep --strict --verbose=2 "$APP_PATH"
BRIDGE="$APP_PATH/Contents/Helpers/ServicesHubDiscoveryBridge"
[ -x "$BRIDGE" ] || fail "discovery bridge missing or not executable"
codesign --verify --strict "$BRIDGE"
require_arches "$BRIDGE"
CLI="$APP_PATH/Contents/Helpers/services-hub"
[ -x "$CLI" ] || fail "read-only CLI missing or not executable"
codesign --verify --strict "$CLI"
require_arches "$CLI"
"$CLI" version --json >/dev/null
[ "$(plutil -extract CFBundleIdentifier raw "$APP_PATH/Contents/Info.plist")" = "$APP_ID" ] || fail "wrong app bundle identifier"
[ "$(plutil -extract CFBundleIdentifier raw "$WIDGET/Contents/Info.plist")" = "$WIDGET_ID" ] || fail "wrong widget bundle identifier"
[ "$(plutil -extract LSMinimumSystemVersion raw "$APP_PATH/Contents/Info.plist")" = "14.0" ] || fail "wrong minimum macOS version"
[ "$(plutil -extract LSMinimumSystemVersion raw "$WIDGET/Contents/Info.plist")" = "14.0" ] || fail "wrong widget minimum macOS version"
[ "$(plutil -extract CFBundleShortVersionString raw "$APP_PATH/Contents/Info.plist")" = "$VERSION" ] || fail "wrong app version"
[ "$(plutil -extract CFBundleVersion raw "$APP_PATH/Contents/Info.plist")" = "$BUILD" ] || fail "wrong app build"
[ "$(plutil -extract CFBundleShortVersionString raw "$WIDGET/Contents/Info.plist")" = "$VERSION" ] || fail "wrong widget version"
[ "$(plutil -extract CFBundleVersion raw "$WIDGET/Contents/Info.plist")" = "$BUILD" ] || fail "wrong widget build"
require_arches "$APP_PATH/Contents/MacOS/ServicesHub"
require_arches "$WIDGET/Contents/MacOS/ServicesHubWidget"
# Source privacy approval does not cover Mach-O debug-map/build-root strings.
# Scan the exact signed bundle too; never weaken strict policy for local builds.
python3 scripts/scan_release_privacy.py --strict "$APP_PATH"
printf 'Verified app: %s\n' "$APP_PATH"
