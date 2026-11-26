#!/bin/bash
# Render the app's real views (dashboard, Settings, popover, form, discovery
# sheet) headlessly with synthetic fixture rows, in Retro CRT and Standard.
# Never launches the app, starts a service or reads the owner's manifests.
#
# Set SERVICES_HUB_RENDER_LOCALE=fr (or en) for a per-process language override.
# Usage: scripts/render-theme-shots.sh <output-dir> [prefix] [source-root]
#   source-root defaults to this checkout (pass an exported base tree to
#   render "before" shots; it is built without -D THEMED when it has no kit).
set -euo pipefail
cd "$(dirname "$0")/.."
HARNESS="$(pwd)/tools/theme-shots/main.swift"
OUT="${1:?usage: render-theme-shots.sh <output-dir> [prefix] [source-root]}"
PREFIX="${2:-after}"
ROOT="${3:-$(pwd)}"

TMPDIR="$(cd "${TMPDIR:-/tmp}" && pwd -P)"; export TMPDIR
SCRATCH="$(mktemp -d "$TMPDIR/services-hub-theme-shots.XXXXXXXX")"
trap 'rm -rf "$SCRATCH"' EXIT

# Standard bundle resources also work for standalone harnesses. Optional locale
# affects this process only; never writes the owner's AppleLanguages preference.
BUNDLE="$SCRATCH/RenderFixture.app/Contents"
mkdir -p "$BUNDLE/MacOS" "$BUNDLE/Resources"
if [ -d "$ROOT/Sources/ServicesHub/Localizations" ]; then
  cp -R "$ROOT/Sources/ServicesHub/Localizations/"*.lproj "$BUNDLE/Resources/"
fi
cp "$ROOT/Info-Services.plist" "$BUNDLE/Info.plist"
# No Xcode substitution in this fixture: show "unavailable", not a build token.
plutil -remove CFBundleShortVersionString "$BUNDLE/Info.plist"
LOCALE_ARGS=()
if [ -n "${SERVICES_HUB_RENDER_LOCALE:-}" ]; then
  LOCALE_ARGS=(-AppleLanguages "($SERVICES_HUB_RENDER_LOCALE)" -AppleLocale "$SERVICES_HUB_RENDER_LOCALE")
fi

SOURCES=()
for file in "$ROOT"/Sources/ServicesHub/*.swift; do
  case "$(basename "$file")" in main.swift|ServicesHubDiscoveryBridge.swift) ;; *) SOURCES+=("$file") ;; esac
done
FLAGS=()
FONT="-"
if [ -f "$ROOT/Sources/TicToolsTheme/TicToolsTheme.swift" ]; then
  SOURCES+=("$ROOT"/Sources/TicToolsTheme/*.swift)
  FLAGS+=(-D THEMED)
  FONT="$ROOT/Sources/TicToolsTheme/Resources/PressStart2P-Regular.ttf"
fi
# 1.3 scan/curation fixtures (older trees render the 1.2 fixtures).
[ -f "$ROOT/Sources/ServicesHub/ServiceCuration.swift" ] && FLAGS+=(-D CURATION)

xcrun swiftc -module-name ServicesHub ${FLAGS[@]+"${FLAGS[@]}"} \
  "${SOURCES[@]}" "$(pwd)/tools/ShotDefaults.swift" "$HARNESS" \
  -framework Network -framework Security -framework SwiftUI -framework WidgetKit -framework ServiceManagement \
  -o "$BUNDLE/MacOS/theme-shots" 2>&1 | grep -v "warning:" || true
[ -x "$BUNDLE/MacOS/theme-shots" ] || { echo "error: harness did not build" >&2; exit 1; }
# Isolated home: the app state scaffolds an empty services folder here only.
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/home" "$BUNDLE/MacOS/theme-shots" "$OUT" "$PREFIX" "$FONT" ${LOCALE_ARGS[@]+"${LOCALE_ARGS[@]}"}
