#!/bin/bash
# Build + sign "Services Hub.app" from the Xcode project into dist/.
#
# Ships from Xcode now (Services Hub.xcodeproj). Signing is configured IN the
# project: manual signing with the "VoiceHub Local Code Signing" identity and
# bundle id com.local.servicesapp, so the bundle's Designated Requirement is
# stable across rebuilds and TCC grants survive. Do NOT switch to ad-hoc signing.
#
# Equivalent in the GUI: open "Services Hub.xcodeproj" → Product ▸ Archive / Run.
set -e
python3 "$(dirname "$0")/scripts/bounded_build.py" guard --repo "$(dirname "$0")"
cd "$(dirname "$0")"

APP="Services Hub"
PROJECT="$APP.xcodeproj"
BUILD_DIR="$(pwd)/.xcbuild"
OUTPUT_ROOT="${SERVICES_HUB_OUTPUT_ROOT:-dist}"

echo "Building (Release) from $PROJECT ..."
xcodebuild -project "$PROJECT" -scheme "$APP" -configuration Release \
  SYMROOT="$BUILD_DIR" build

echo "Staging $OUTPUT_ROOT/$APP.app ..."
rm -rf "$OUTPUT_ROOT/$APP.app"
mkdir -p "$OUTPUT_ROOT"
cp -R "$BUILD_DIR/Release/ServicesHub.app" "$OUTPUT_ROOT/$APP.app"   # exec stays ServicesHub; wrapper named "Services Hub.app"

# --deep --strict so the embedded widget .appex signature is validated too
# (a plain top-level verify would pass even with a broken nested extension).
codesign --verify --deep --strict --verbose=2 "$OUTPUT_ROOT/$APP.app"
echo "Built + signed: $OUTPUT_ROOT/$APP.app"
echo ""
echo "Install:  cp -R \"$OUTPUT_ROOT/$APP.app\" \"/Applications/my apps/\""
echo "DMG:      ./make-dmg.sh"