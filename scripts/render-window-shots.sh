#!/bin/bash
# Render the dashboard in a real (never shown) NSWindow, title bar included,
# for Retro and Standard, next to a Visualizer-style reference frame; plus the
# menu-bar icon sheet when the source has the icon renderer. Fixture state only.
#
# Set SERVICES_HUB_RENDER_LOCALE=fr (or en) for a per-process language override.
# Usage: scripts/render-window-shots.sh <output-dir> [prefix] [source-root]
set -euo pipefail
cd "$(dirname "$0")/.."
HARNESS="$(pwd)/tools/window-shots/main.swift"
OUT="${1:?usage: render-window-shots.sh <output-dir> [prefix] [source-root]}"
PREFIX="${2:-after}"
ROOT="${3:-$(pwd)}"

TMPDIR="$(cd "${TMPDIR:-/tmp}" && pwd -P)"; export TMPDIR
SCRATCH="$(mktemp -d "$TMPDIR/services-hub-window-shots.XXXXXXXX")"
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
SOURCES+=("$ROOT"/Sources/TicToolsTheme/*.swift)
FLAGS=()
grep -q "static func makeWindow" "$ROOT/Sources/ServicesHub/MainWindow.swift" && FLAGS+=(-D WINDOW_FACTORY)
[ -f "$ROOT/Sources/ServicesHub/MenuBarIcon.swift" ] && FLAGS+=(-D MENU_BAR_ICON)

xcrun swiftc -module-name ServicesHub ${FLAGS[@]+"${FLAGS[@]}"} \
  "${SOURCES[@]}" "$(pwd)/tools/ShotDefaults.swift" "$HARNESS" \
  -framework Network -framework Security -framework SwiftUI -framework WidgetKit -framework ServiceManagement \
  -o "$BUNDLE/MacOS/window-shots" 2>&1 | grep -v "warning:" || true
[ -x "$BUNDLE/MacOS/window-shots" ] || { echo "error: harness did not build" >&2; exit 1; }
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/home" "$BUNDLE/MacOS/window-shots" "$OUT" "$PREFIX" \
  "$ROOT/Sources/TicToolsTheme/Resources/PressStart2P-Regular.ttf" ${LOCALE_ARGS[@]+"${LOCALE_ARGS[@]}"}
