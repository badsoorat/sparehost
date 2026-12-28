#!/bin/bash
# Builds Sparehost.app from this repo. Nothing is installed or switched: the app lands in ./dist.noindex (or $DIST);
# the .noindex ending keeps build copies out of Spotlight and the Apps list.
# package.sh packs it into a DMG; release.sh does both for a release.
#   ./build.sh                                  Sparehost 1.0.0, signed with "Sparehost Code Signing" if you have it
#   VERSION=1.0.1 ./build.sh                    another version (its build number follows from it)
#   SIGN_IDENTITY=- ./build.sh                  signed ad hoc (anyone can build; such a copy can't take updates)
# Needs: an Apple silicon Mac and Swift (Xcode's Command Line Tools are enough). The first build fetches Sparkle, the
# updater, once (scripts/fetch-sparkle.sh checks it). Build files go to ~/Library/Caches/sparehost-build.
# Sparehost began as terminal-mac 0.2.0-6 by Govijr (MIT); see NOTICE.md.
set -euo pipefail
cd "$(dirname "$0")"
HERE="$PWD"
DIST="${DIST:-$HERE/dist.noindex}"
mkdir -p "$DIST"
[ "$(uname -m)" = arm64 ] || { echo "Sparehost needs Apple silicon." >&2; exit 1; }

SHORT=0.2.0    # terminal-mac's version this copy began from. Keep it: the guest helper compares CFBundleVersion
BUILD=6        # with its shared copy inside the VM, and our helper is the release's own 0.2.0 (6).
SPAREHOST="${VERSION:-1.0.0}"     # the app's own version (release.sh passes VERSION). 1.0.0 = the first public one.
[[ "$SPAREHOST" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)(\.([0-9]+))?$ ]] || { echo "VERSION must look like 1.2.3 (or 1.2.3.4 for a fix), not $SPAREHOST." >&2; exit 1; }
# The build number, which is what the updater (Sparkle) compares: 1.2.3 → 10203, so a higher version is always newer.
# A fix release 1.2.3.4 → 10203.4: Sparkle compares it part by part, so it is newer than 1.2.3 and older than 1.2.4.
APP_BUILD="${BUILD_NUMBER:-$(( 10#${BASH_REMATCH[1]} * 10000 + 10#${BASH_REMATCH[2]} * 100 + 10#${BASH_REMATCH[3]} ))${BASH_REMATCH[5]:+.$(( 10#${BASH_REMATCH[5]} ))}}"
SIGN_IDENTITY="${SIGN_IDENTITY:-Sparehost Code Signing}"   # scripts/create-signing-identity.sh makes it; "-" = ad hoc
CLIP_BUILD=10   # Sparehost Companion's build: raise it when ClipboardSync or SparehostCompanion change, so the copy inside
               # the VM updates itself from the shared folder. 5 = the first public one; 7 = 1.0.2 (Keep it awake,
               # Keep it unlocked, blank passwords, the clipboard's direct line); 8 = 1.1.4.1 (Mute microphone); 9 = 1.1.5 (Camera).
               # GuestSwitches.neededBuild must match.
WORK="${WORK:-$HOME/Library/Caches/sparehost-build}"

# 1. The guest helper: the release's own, kept byte for byte in ./guest-helper. The virtual Mac's Screen Recording
#    and Accessibility yes belong to its signature, so a helper we signed ourselves would be asked for them again.
GUEST="$HERE/guest-helper/TerminalMacGuest.app"
GUEST_CDHASH=9b3b79e7826a26cc44fa230cccb34e7318a246ae
cdhash() { codesign -dvvv "$1" 2>&1 | awk -F= '/^CDHash=/ {print $2}'; }
codesign --verify --strict "$GUEST"
[ "$(cdhash "$GUEST")" = "$GUEST_CDHASH" ] || { echo "guest-helper/ is no longer the release's own helper (CDHash changed); stopping." >&2; exit 1; }
for key in CFBundleShortVersionString:"$SHORT" CFBundleVersion:"$BUILD"; do
  have=$(/usr/libexec/PlistBuddy -c "Print :${key%%:*}" "$GUEST/Contents/Info.plist")
  [ "$have" = "${key#*:}" ] || { echo "The guest helper is ${key%%:*} $have, not ${key#*:}." >&2; exit 1; }
done

# 2. Build, with the same settings as terminal-mac's own build script, its build files outside this folder.
#    Sparkle (the updater) is fetched at one pinned version and checked first; Package.swift links it from there.
mkdir -p "$WORK"
SPARKLE="$(WORK="$WORK" bash scripts/fetch-sparkle.sh)"
export SPARKLE_FRAMEWORKS="$SPARKLE"
export CLANG_MODULE_CACHE_PATH="$WORK/ModuleCache" SWIFTPM_MODULECACHE_OVERRIDE="$WORK/ModuleCache"
opts=(--package-path "$HERE" --scratch-path "$WORK/build" --disable-sandbox
      --cache-path "$WORK/cache" --config-path "$WORK/configuration" --security-path "$WORK/security"
      -c release)
swift build "${opts[@]}"
BIN="$(swift build "${opts[@]}" --show-bin-path)/terminal-mac"
SOURCE_HASH=$(find Package.swift Sources resources skills windows-companion linux-companion -type f -print0 | sort -z | xargs -0 shasum -a 256 | shasum -a 256 | cut -c1-12)

# 3. The app: our host program as `sparehost`, the release's guest helper, terminal-mac's own skill, and an icon file
#    (so Finder, Launchpad and the DMG show the icon too, not only the Dock while it runs), drawn on this Mac.
NEW="$DIST/Sparehost.app.new"
rm -rf "$NEW"
mkdir -p "$NEW/Contents/MacOS" "$NEW/Contents/Resources/guest-tools" "$NEW/Contents/Resources/skills"
# Drop the debug map before signing: it holds the builder's own folder paths (their user name), which must not ship.
strip_paths() {
  strip -S -x "$1"
  if LC_ALL=C grep -aqF "$HOME" "$1"; then echo "${1##*/} still holds this Mac's home folder path: stopping." >&2; exit 1; fi
}
cp "$BIN" "$NEW/Contents/MacOS/sparehost"
# The macOS 26 look (Liquid Glass). SwiftPM links with -reproducible, and the linker then writes "made with the macOS
# 14 kit" into the program: the same number as the oldest macOS it runs on, whatever kit built it. macOS reads that
# number and draws the app in the old look. So write the macOS the app is tested on, 26; it still runs on macOS 14.
vtool -set-build-version macos 14.0 26.0 -replace -output "$NEW/Contents/MacOS/sparehost.v" "$NEW/Contents/MacOS/sparehost"
mv "$NEW/Contents/MacOS/sparehost.v" "$NEW/Contents/MacOS/sparehost"
vtool -show-build "$NEW/Contents/MacOS/sparehost" | grep -q "sdk 26.0$" || { echo "Sparehost isn't marked for the macOS 26 look; stopping." >&2; exit 1; }
vtool -show-build "$NEW/Contents/MacOS/sparehost" | grep -q "minos 14.0$" || { echo "Sparehost no longer runs on macOS 14; stopping." >&2; exit 1; }
strip_paths "$NEW/Contents/MacOS/sparehost"
ditto "$GUEST" "$NEW/Contents/Resources/guest-tools/TerminalMacGuest.app"
# Sparehost Companion: the VM's half of Sync clipboard and Make Sparehost passwordless, our own small app beside the
# release's helper (which stays untouched). No window, no Dock icon, no permissions; signed ad hoc like Sparehost.
# it runs on macOS 12 and later inside the virtual Mac, so it is built on its own from companion/
# (the same code: its Sources are links to Sources/), for macOS 12; Sparehost itself stays macOS 14.
CLIP_OPTS=(--package-path "$HERE/companion" --scratch-path "$WORK/companion-build" --disable-sandbox
           --cache-path "$WORK/cache" --config-path "$WORK/configuration" --security-path "$WORK/security" -c release)
swift build "${CLIP_OPTS[@]}"
CLIP_BIN="$(swift build "${CLIP_OPTS[@]}" --show-bin-path)/sparehost-companion"
vtool -show-build "$CLIP_BIN" | grep -q "minos 12.0$" || { echo "Sparehost Companion was not built for macOS 12; stopping." >&2; exit 1; }
CLIP="$NEW/Contents/Resources/guest-tools/Sparehost Companion.app"
mkdir -p "$CLIP/Contents/MacOS"
cp "$CLIP_BIN" "$CLIP/Contents/MacOS/sparehost-companion"
strip_paths "$CLIP/Contents/MacOS/sparehost-companion"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string io.github.badsoorat.sparehost.companion" \
  -c "Add :CFBundleName string Sparehost Companion" -c "Add :CFBundleDisplayName string Sparehost Companion" \
  -c "Add :CFBundleExecutable string sparehost-companion" -c "Add :CFBundlePackageType string APPL" \
  -c "Add :CFBundleShortVersionString string $SPAREHOST" -c "Add :CFBundleVersion string $CLIP_BUILD" \
  -c "Add :LSUIElement bool true" -c "Add :LSMinimumSystemVersion string 12.0" \
  "$CLIP/Contents/Info.plist" >/dev/null
# 1.1.5 (build 9), Camera: OBS's remote control on the virtual Mac's own 127.0.0.1, and the camera list it reads to see
# whether an app uses OBS Virtual Camera (it never opens a camera; the text is there so macOS never stops it for asking).
/usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity dict" -c "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true" \
  -c "Add :NSCameraUsageDescription string Sparehost Companion checks whether an app in this virtual Mac uses its camera. It never records." \
  "$CLIP/Contents/Info.plist" >/dev/null
codesign --force --sign - --timestamp=none --options runtime --identifier io.github.badsoorat.sparehost.companion "$CLIP"
cp -R skills/sparehost "$NEW/Contents/Resources/skills/"
# 1.5.0: Sparehost's helpers for an Ubuntu machine (Python, run inside it from a folder shared read-only).
mkdir -p "$NEW/Contents/Resources/linux-companion"
cp linux-companion/*.py "$NEW/Contents/Resources/linux-companion/"
# The licences of what ships inside the app: Sparehost and terminal-mac's (this repo's LICENSE), and Sparkle's.
mkdir -p "$NEW/Contents/Resources/Licenses"
cp LICENSE "$NEW/Contents/Resources/Licenses/Sparehost and terminal-mac.txt"
cp "$SPARKLE/LICENSE" "$NEW/Contents/Resources/Licenses/Sparkle.txt"
echo "The Android robot is reproduced or modified from work created and shared by Google and used according to terms described in the Creative Commons 3.0 Attribution License (https://creativecommons.org/licenses/by/3.0/)." > "$NEW/Contents/Resources/Licenses/Android robot.txt"
# Help > Sparehost Help opens this; package.sh puts the same text next to the app in the disk image.
sed "s/__VERSION__/$SPAREHOST/" "resources/Read Me.txt" > "$NEW/Contents/Resources/Read Me.txt"
# The few short lines shown once after an update (release-notes/VERSION-short.md); the full notes are on the release page.
if [ -f "release-notes/$SPAREHOST-short.md" ]; then cp "release-notes/$SPAREHOST-short.md" "$NEW/Contents/Resources/Whats New.txt"; fi
# The icon: drawn by scripts/make-icon.swift into resources/icon/ (macOS 26's own tile outline, so
# macOS shows it full size instead of in a grey frame).
ICONS="$HERE/resources/icon/Sparehost.iconset"
iconutil -c icns "$ICONS" -o "$NEW/Contents/Resources/Sparehost.icns"
P="$NEW/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string io.github.badsoorat.sparehost" \
  -c "Add :CFBundleName string Sparehost" -c "Add :CFBundleDisplayName string Sparehost" \
  -c "Add :CFBundleExecutable string sparehost" -c "Add :CFBundlePackageType string APPL" \
  -c "Add :CFBundleIconFile string Sparehost" \
  -c "Add :CFBundleShortVersionString string $SPAREHOST" -c "Add :CFBundleVersion string $APP_BUILD" \
  -c "Add :SparehostVersion string $SPAREHOST" -c "Add :SparehostSource string $SOURCE_HASH" \
  -c "Add :LSMinimumSystemVersion string 14.0" \
  -c "Add :LSApplicationCategoryType string public.app-category.utilities" \
  -c "Add :NSHighResolutionCapable bool true" "$P" >/dev/null
# Updates (Sparkle): GitHub's latest release carries appcast.xml; SUPublicEDKey is the public half of the update key
# (`generate_keys --account sparehost` keeps the private half in the release Mac's login keychain). Checks once a day,
# installs automatically; both can be turned off in Settings. (A second PlistBuddy call: one with many more
# commands crashes.)
/usr/libexec/PlistBuddy -c "Add :SUFeedURL string https://github.com/badsoorat/sparehost/releases/latest/download/appcast.xml" \
  -c "Add :SUPublicEDKey string oxNg6MmGg6o9pdaYJhN+17lRefBZKQVrdGFRTsPf9As=" \
  -c "Add :SUEnableAutomaticChecks bool true" -c "Add :SUAutomaticallyUpdate bool true" \
  -c "Add :SUScheduledCheckInterval integer 86400" "$P" >/dev/null
# 1.1.4: what macOS shows when it asks whether Sparehost may use the microphone (without it macOS refuses outright).
# Curly apostrophes: PlistBuddy takes a straight one as a quote and drops it.
/usr/libexec/PlistBuddy -c "Add :NSMicrophoneUsageDescription string Sparehost passes this Mac’s microphone to your virtual machines and Android phones, so apps inside them can hear you, for meetings and dictation. Each one’s settings can turn it off." "$P" >/dev/null
# 1.1.5: Share camera sends this Mac’s camera to a virtual Mac (its Camera setting, and the toolbar's camera button).
/usr/libexec/PlistBuddy -c "Add :NSCameraUsageDescription string Sparehost passes this Mac’s camera to a virtual Mac while you share it from its toolbar, or to an Android phone whose Camera setting is on, so apps inside can see you." "$P" >/dev/null

# 4. Sparkle inside the app, without its XPC services (only sandboxed apps need them).
mkdir -p "$NEW/Contents/Frameworks"
ditto "$SPARKLE/Sparkle.framework" "$NEW/Contents/Frameworks/Sparkle.framework"
rm -rf "$NEW/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" "$NEW/Contents/Frameworks/Sparkle.framework/XPCServices"

# 4b. The Windows engine (1.2.0): QEMU, a program of its own, built from source by qemu/build-qemu.sh (a few minutes the
#     first time; later builds reuse it). Its licences go with the others; release.sh publishes its source.
QEMU="$(WORK="$WORK" bash qemu/build-qemu.sh)"
HELPER="$NEW/Contents/Helpers/qemu"
ENGINE="$NEW/Contents/Resources/windows-engine"   # its firmware and the Windows drivers: macOS wants only programs in Helpers
mkdir -p "$HELPER" "$ENGINE"
ditto "$QEMU/bin" "$HELPER/bin"; ditto "$QEMU/lib" "$HELPER/lib"
ditto "$QEMU/share" "$ENGINE/share"; ditto "$QEMU/drivers" "$ENGINE/drivers"
ditto windows-companion "$ENGINE/companion"   # Sparehost Companion for Windows: its source, built inside Windows
cp "$QEMU"/licenses/* "$NEW/Contents/Resources/Licenses/"

# 5. Sign with Sparehost's own certificate, so every version is the same app to macOS (it keeps permissions across
#    updates) and the updater accepts the next one. Without the certificate (someone else building), ad hoc.
#    Hardened runtime and the one entitlement terminal-mac uses. The guest helper inside keeps the release's signature.
if [ "$SIGN_IDENTITY" != - ] && ! security find-identity -p codesigning | grep -qF "\"$SIGN_IDENTITY\""; then
  echo "No \"$SIGN_IDENTITY\" in the keychain: signing ad hoc (updates won't install over it)."; SIGN_IDENTITY=-
fi
SPK="$NEW/Contents/Frameworks/Sparkle.framework/Versions/B"
for part in "$SPK/Autoupdate" "$SPK/Updater.app" "$NEW/Contents/Frameworks/Sparkle.framework"; do
  codesign --force --sign "$SIGN_IDENTITY" --timestamp=none --options runtime "$part"
done
for part in "$HELPER"/lib/*; do codesign --force --sign "$SIGN_IDENTITY" --timestamp=none --options runtime "$part"; done
codesign --force --sign "$SIGN_IDENTITY" --timestamp=none --options runtime --identifier io.github.badsoorat.sparehost.qemu \
  --entitlements resources/qemu.entitlements "$HELPER/bin/qemu-system-aarch64"
codesign --force --sign "$SIGN_IDENTITY" --timestamp=none --options runtime --identifier io.github.badsoorat.sparehost \
  --entitlements resources/terminal-mac.entitlements "$NEW"
codesign --verify --deep --strict "$NEW"
[ "$(cdhash "$NEW/Contents/Resources/guest-tools/TerminalMacGuest.app")" = "$GUEST_CDHASH" ] || { echo "The guest helper's signature changed; stopping." >&2; exit 1; }

rm -rf "$DIST/Sparehost.app"
mv "$NEW" "$DIST/Sparehost.app"
echo "Built (not installed): $DIST/Sparehost.app  (Sparehost $SPAREHOST, source $SOURCE_HASH)"
echo "  host: build $APP_BUILD, signed $( [ "$SIGN_IDENTITY" = - ] && echo "ad hoc" || echo "\"$SIGN_IDENTITY\""), Sparkle inside, hardened runtime, $(codesign -d --entitlements - --xml "$DIST/Sparehost.app" 2>/dev/null | grep -o 'com.apple.security.virtualization')"
echo "  guest helper: the release's own, CDHash $GUEST_CDHASH"
echo "  Windows engine: $("$DIST/Sparehost.app/Contents/Helpers/qemu/bin/qemu-system-aarch64" --version | head -1)"
echo "  Sparehost Companion: build $CLIP_BUILD, ad hoc"
