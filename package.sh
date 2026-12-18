#!/bin/bash
# Packs Sparehost into one file to install on other Macs: dist.noindex/Sparehost-VERSION.dmg (Sparehost.app and a
# shortcut to Applications, on a window that says what to do). Offline; installs nothing here.
#   ./package.sh             build first (build.sh, which takes VERSION and SIGN_IDENTITY), then pack
#   ./package.sh --no-build  pack the app already in dist.noindex/
# The window's picture is drawn by scripts/make-dmg-background.swift; Finder is asked to place the icons on it, so
# the first run on a Mac asks that Mac's owner to allow it (System Settings ▸ Privacy & Security ▸ Automation).
# The app's own "Read Me" is not on the disk image: the same words are in the app (Help ▸ Sparehost Help) and in
# README.md.
set -euo pipefail
cd "$(dirname "$0")"
HERE="$PWD"
DIST="${DIST:-$HERE/dist.noindex}"
[ "${1:-}" = "--no-build" ] || DIST="$DIST" ./build.sh
APP="$DIST/Sparehost.app"
codesign --verify --deep --strict "$APP"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
DMG="$DIST/Sparehost-$VERSION.dmg"
VOLUME="Sparehost $VERSION"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/sparehost-dmg.XXXXXX")"
RW="$STAGE.rw.dmg"
MNT=
cleanup() { [ -n "$MNT" ] && [ -d "$MNT" ] && hdiutil detach "$MNT" -quiet -force 2>/dev/null; rm -rf "$STAGE" "$RW"; }
trap cleanup EXIT

# 1. What goes on the disk image, and the picture behind it (our own drawing, two sizes in one HiDPI file).
ditto "$APP" "$STAGE/Sparehost.app"
ln -s /Applications "$STAGE/Applications"
# The disk image carries Sparehost's own icon, so the title bar, the desktop and the sidebar show it instead of
# macOS's plain disk-image icon. The file must be called this and sit at the volume's root; the flag that turns it
# on is set further down, once the image is mounted.
# A stand-in by the same name, only so Finder records a place for it in the window; the real icon is put in
# afterwards, on a mount Finder cannot see (Finder deletes this file on sight while the image is writable).
: > "$STAGE/.VolumeIcon.icns"
mkdir -p "$STAGE/.background"
swift scripts/make-dmg-background.swift "$STAGE/.background" >/dev/null
tiffutil -cathidpicheck "$STAGE/.background/background.png" "$STAGE/.background/background@2x.png" \
  -out "$STAGE/.background/background.tiff" >/dev/null
rm -f "$STAGE/.background/background.png" "$STAGE/.background/background@2x.png"

# 2. A disk image we can still change, a little roomier than its contents (Finder writes the layout into it).
SIZE=$(( $(du -sm "$STAGE" | cut -f1) + 30 ))
rm -f "$RW" "$DMG" "$DMG.sha256"
hdiutil create -quiet -size "${SIZE}m" -fs HFS+ -volname "$VOLUME" -srcfolder "$STAGE" -format UDRW "$RW"
# It mounts under /Volumes, where Finder can see it (a mount point of our own is invisible to Finder), and macOS
# adds a number to the name if a volume of that name is already there, so the real name comes back from hdiutil.
MNT=$(hdiutil attach "$RW" -noautoopen | grep -o '/Volumes/.*' | tail -1)
[ -d "$MNT" ] || { echo "The disk image did not mount." >&2; exit 1; }
MOUNTED_NAME=$(basename "$MNT")
# Finder sees a new disk a moment after it mounts (about a second, 2026-12-18); asking sooner fails with -1728.
for _ in $(seq 1 20); do
  [ "$(osascript -e "tell application \"Finder\" to exists disk \"$MOUNTED_NAME\"" 2>/dev/null)" = true ] && break
  sleep 0.5
done

# 3. The window itself: no toolbar, 680 x 424, big icons on the picture, the app on the left and Applications on the
#    right (the same places the picture was drawn for). Finder keeps this in the image's own .DS_Store.
osascript - "$MOUNTED_NAME" "$MNT/.background/background.tiff" <<'APPLESCRIPT' >/dev/null || { echo "Finder would not lay the window out (allow this Terminal to control Finder in System Settings > Privacy & Security > Automation, then run again)." >&2; exit 1; }
on run argv
  set volumeName to item 1 of argv
  set picturePath to item 2 of argv
  tell application "Finder"
    open disk volumeName
    delay 1
    tell container window of disk volumeName
      set current view to icon view
      set toolbar visible to false
      set statusbar visible to false
      set bounds to {200, 120, 880, 572}
      tell its icon view options
        set arrangement to not arranged
        set icon size to 128
        set text size to 13
        set label position to bottom
        -- the whole path, not a name inside the disk: Finder cannot resolve the short form from here
        set background picture to POSIX file picturePath
      end tell
      set position of item "Sparehost.app" to {190, 262}
      set position of item "Applications" to {490, 262}
      -- far below the window: anyone whose Finder shows hidden files still would not see it
      set position of item ".background" to {340, 1200}
      set position of item ".VolumeIcon.icns" to {480, 1200}
    end tell
    update disk volumeName without registering applications
    delay 2
    close container window of disk volumeName
  end tell
end run
APPLESCRIPT
# Finder's own leftovers, which would otherwise ride along inside the image.
rm -rf "$MNT/.fseventsd" "$MNT/.Trashes" "$MNT/.TemporaryItems" 2>/dev/null || true
sync
hdiutil detach "$MNT" -quiet

# 4. Sparehost's own icon for the disk image, so the title bar, the desktop and the sidebar show it instead of
#    macOS's plain one. It goes on now, on a mount Finder is not shown (-nobrowse): while the image is writable and
#    Finder can see it, Finder deletes .VolumeIcon.icns on sight and clears the flag [tested].
MNT=$(hdiutil attach "$RW" -nobrowse -noautoopen | grep -o '/Volumes/.*' | tail -1)
[ -d "$MNT" ] || { echo "The disk image did not mount for its icon." >&2; exit 1; }
iconutil -c icns resources/icon/Sparehost.iconset -o "$MNT/.VolumeIcon.icns"
SetFile -a C "$MNT"
sync
hdiutil detach "$MNT" -quiet
MNT=

hdiutil convert "$RW" -quiet -format UDZO -imagekey zlib-level=9 -o "$DMG"
hdiutil verify -quiet "$DMG"
(cd "$DIST" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "Packed (not installed): $DMG  ($(du -h "$DMG" | cut -f1), sha256 $(cut -c1-12 "$DMG.sha256"))"
