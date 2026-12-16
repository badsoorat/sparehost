#!/bin/bash
# Makes a Sparehost release in two steps, so the notes can be read before anything is public.
#   ./release.sh 1.0.1             prepare: tests, build, DMG, the update (a ZIP signed with the update key) and
#                                  appcast.xml (the version list the app reads), and QEMU's exact source (its licence,
#                                  the GPL, asks for it), all in dist.noindex/release-1.0.1/.
#                                  Nothing leaves this Mac.
#   ./release.sh 1.0.1 --publish   publish what was prepared: tag v1.0.1, push, and a GitHub release with the files.
# Needs: release-notes/1.0.1.md (short lines starting "- "), the "Sparehost Code Signing" certificate
# (scripts/create-signing-identity.sh) and Sparkle's update key in the login keychain (Sparkle's generate_keys
# --account sparehost); for --publish, git and the GitHub CLI (gh) signed in to an account that can publish to
# $GITHUB_REPO.
# Every installed Sparehost reads github.com/$GITHUB_REPO/releases/latest/download/appcast.xml, so the newest release's
# appcast.xml is what they see.
set -euo pipefail
cd "$(dirname "$0")"
HERE="$PWD"
GITHUB_REPO="${GITHUB_REPO:-badsoorat/sparehost}"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-sparehost}"
# Where the update's ZIP will be downloaded from; a local test points it elsewhere.
DOWNLOAD_BASE="${DOWNLOAD_BASE:-https://github.com/$GITHUB_REPO/releases/download}"

VERSION="${1:-}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || { echo "Usage: ./release.sh 1.2.3 [--publish] (1.2.3.4 for a fix)" >&2; exit 1; }
MODE="${2:-prepare}"
OUT="$HERE/dist.noindex/release-$VERSION"
NOTES="$HERE/release-notes/$VERSION.md"
[ -f "$NOTES" ] || { echo "Write the release notes first: release-notes/$VERSION.md (lines starting \"- \")." >&2; exit 1; }
[ -f "$HERE/release-notes/$VERSION-short.md" ] || { echo "Write the short list too: release-notes/$VERSION-short.md (a few lines starting \"- \", shown in the app after the update)." >&2; exit 1; }

if [ "$MODE" = --publish ]; then
  for f in "Sparehost-$VERSION.dmg" "Sparehost-$VERSION.dmg.sha256" "Sparehost-$VERSION.zip" "Sparehost-$VERSION-qemu-source.tar" appcast.xml; do
    [ -f "$OUT/$f" ] || { echo "$OUT/$f is missing: run ./release.sh $VERSION first." >&2; exit 1; }
  done
  [ -z "$(git status --porcelain)" ] || { echo "There are uncommitted changes: commit them, then prepare and publish again." >&2; exit 1; }
  [ "$(cat "$OUT/commit")" = "$(git rev-parse HEAD)" ] || { echo "The release was prepared from another commit: prepare it again." >&2; exit 1; }
  git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null && { echo "Tag v$VERSION already exists." >&2; exit 1; }
  git tag -a "v$VERSION" -m "Sparehost $VERSION"
  # To main by name: from a work branch a plain HEAD would publish that branch and leave main behind. All or nothing, so
  # the tag never goes up when main has moved on (then: merge it, prepare again).
  git push --atomic origin HEAD:main "v$VERSION"
  gh release create "v$VERSION" --repo "$GITHUB_REPO" --title "Sparehost $VERSION" --notes-file "$NOTES" \
    "$OUT/Sparehost-$VERSION.dmg" "$OUT/Sparehost-$VERSION.dmg.sha256" "$OUT/Sparehost-$VERSION.zip" "$OUT/Sparehost-$VERSION-qemu-source.tar" "$OUT/appcast.xml"
  echo "Published: https://github.com/$GITHUB_REPO/releases/tag/v$VERSION"
  exit 0
fi
[ "$MODE" = prepare ] || { echo "Usage: ./release.sh 1.2.3 [--publish]" >&2; exit 1; }

# 1. Tests, then the app (signed with the certificate: an update signed otherwise would be refused) and its DMG.
bash scripts/test.sh
security find-identity -p codesigning | grep -qF '"Sparehost Code Signing"' \
  || { echo 'No "Sparehost Code Signing" certificate in the keychain: run scripts/create-signing-identity.sh, or restore your backup.' >&2; exit 1; }
rm -rf "$OUT"; mkdir -p "$OUT"
VERSION="$VERSION" SIGN_IDENTITY="Sparehost Code Signing" ./package.sh
APP="$HERE/dist.noindex/Sparehost.app"
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Contents/Info.plist")
mv "dist.noindex/Sparehost-$VERSION.dmg" "dist.noindex/Sparehost-$VERSION.dmg.sha256" "$OUT/"

# QEMU's source goes out with every app that carries QEMU: no source, no release.
[ -x "$APP/Contents/Helpers/qemu/bin/qemu-system-aarch64" ] || { echo "The app has no Windows engine (QEMU) in it: see build.sh, step 4b." >&2; exit 1; }
QEMU_SOURCE="$(dirname "$(bash qemu/build-qemu.sh)")/source.tar"
[ -s "$QEMU_SOURCE" ] || { echo "QEMU's source archive is missing ($QEMU_SOURCE): run qemu/build-qemu.sh." >&2; exit 1; }
if [ "$(tar -tvf "$QEMU_SOURCE" | awk '{print $3}' | grep -cx "$(id -un)")" != 0 ]; then echo "$QEMU_SOURCE names its owner, this Mac's user: pack it again (qemu/build-qemu.sh)." >&2; exit 1; fi
cp "$QEMU_SOURCE" "$OUT/Sparehost-$VERSION-qemu-source.tar"

# 2. The update: the app in a ZIP, signed with the update key (its public half is SUPublicEDKey inside the app).
ZIP="$OUT/Sparehost-$VERSION.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
SPARKLE="$(bash scripts/fetch-sparkle.sh)"
SIGNED=$("$SPARKLE/bin/sign_update" --account "$SPARKLE_ACCOUNT" "$ZIP")   # sparkle:edSignature="…" length="…"
"$SPARKLE/bin/sign_update" --account "$SPARKLE_ACCOUNT" --verify "$ZIP" "$(sed -E 's/.*edSignature="([^"]+)".*/\1/' <<<"$SIGNED")"

# 3. appcast.xml: this version only (Sparkle installs the newest it finds), with the notes as a short list.
NOTES_HTML=$(sed -E -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' "$NOTES" \
  | awk '/^- /{ if (!l) print "<ul>"; l=1; print "<li>" substr($0,3) "</li>"; next } { if (l) print "</ul>"; l=0; if (NF) print "<p>" $0 "</p>" } END { if (l) print "</ul>" }')
cat > "$OUT/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Sparehost</title>
    <link>https://github.com/$GITHUB_REPO</link>
    <item>
      <title>Sparehost $VERSION</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <description><![CDATA[
$NOTES_HTML
      ]]></description>
      <enclosure url="$DOWNLOAD_BASE/v$VERSION/Sparehost-$VERSION.zip" type="application/octet-stream" $SIGNED/>
    </item>
  </channel>
</rss>
XML
xmllint --noout "$OUT/appcast.xml"
git rev-parse HEAD > "$OUT/commit" 2>/dev/null || echo none > "$OUT/commit"
[ -z "$(git status --porcelain 2>/dev/null)" ] || echo "Note: there are uncommitted changes; --publish needs them committed and the release prepared again."
echo
echo "Prepared Sparehost $VERSION (build $BUILD) in $OUT. Nothing is published."
ls -lh "$OUT" | awk 'NR>1 {print "  " $9 "  " $5}'
echo "Notes:"; sed 's/^/  /' "$NOTES"
echo "To publish: ./release.sh $VERSION --publish"
