#!/bin/bash
# Fetches Sparkle, the updater Sparehost uses (https://sparkle-project.org, its own licence), at one pinned version,
# checks it against the release's SHA-256, and prints the folder holding Sparkle.framework and Sparkle's tools (bin/).
# Kept outside the repo: nothing of Sparkle is committed.
#   dir="$(bash scripts/fetch-sparkle.sh)"
set -euo pipefail
VERSION=2.10.1
SHA256=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
CACHE="${WORK:-$HOME/Library/Caches/sparehost-build}/vendor/Sparkle-$VERSION"
if [ ! -f "$CACHE/x/Sparkle.framework/Versions/B/Sparkle" ]; then
  mkdir -p "$CACHE"
  curl -fsSL -o "$CACHE/Sparkle-$VERSION.tar.xz" "https://github.com/sparkle-project/Sparkle/releases/download/$VERSION/Sparkle-$VERSION.tar.xz"
  echo "$SHA256  $CACHE/Sparkle-$VERSION.tar.xz" | shasum -a 256 -c >/dev/null || { echo "Sparkle's download doesn't match its checksum; stopping." >&2; exit 1; }
  rm -rf "$CACHE/x" && mkdir -p "$CACHE/x"
  tar -xJf "$CACHE/Sparkle-$VERSION.tar.xz" -C "$CACHE/x"
fi
echo "$CACHE/x"
