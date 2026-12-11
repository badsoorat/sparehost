#!/bin/bash
# Packs Sparehost into one file to install on other Macs: dist.noindex/Sparehost-VERSION.dmg (Sparehost.app, a shortcut to
# Applications, and a short "Read Me"). Offline; installs nothing here.
#   ./package.sh             build first (build.sh, which takes VERSION and SIGN_IDENTITY), then pack
#   ./package.sh --no-build  pack the app already in dist.noindex/
set -euo pipefail
cd "$(dirname "$0")"
HERE="$PWD"
DIST="${DIST:-$HERE/dist.noindex}"
[ "${1:-}" = "--no-build" ] || DIST="$DIST" ./build.sh
APP="$DIST/Sparehost.app"
codesign --verify --deep --strict "$APP"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
DMG="$DIST/Sparehost-$VERSION.dmg"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/sparehost-dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Sparehost.app"
ln -s /Applications "$STAGE/Applications"
cp "$APP/Contents/Resources/Read Me.txt" "$STAGE/Read Me.txt"   # written once, in resources/
rm -f "$DMG" "$DMG.sha256"
hdiutil create -quiet -volname "Sparehost $VERSION" -srcfolder "$STAGE" -format UDZO -imagekey zlib-level=9 "$DMG"
hdiutil verify -quiet "$DMG"
(cd "$DIST" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "Packed (not installed): $DMG  ($(du -h "$DMG" | cut -f1), sha256 $(cut -c1-12 "$DMG.sha256"))"
