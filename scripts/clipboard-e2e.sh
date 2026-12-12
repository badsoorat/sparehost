#!/bin/bash
# End-to-end test of Sync clipboard (1.0.2) on this Mac, no virtual Mac needed: Sparehost's side and Sparehost
# Companion's side run in one process, each with its own private named pasteboard (never the general clipboard), joined
# by a socket pair as Apple's virtio socket joins them. Covers both ways, many copies in a row, formatted text, images,
# a 100 MB copy, copied files and folders (sent at the paste), sync off, and the Companion leaving.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
WORK="${WORK:-$HOME/Library/Caches/sparehost-build}/clipboard-e2e"
rm -rf "$WORK/Sources" "$WORK/run"; mkdir -p "$WORK/Sources/E2E" "$WORK/run"
ln -s "$REPO/Sources/TerminalMacCore" "$WORK/Sources/TerminalMacCore"
ln -s "$REPO/Sources/ClipboardSync" "$WORK/Sources/ClipboardSync"
ln -s "$REPO/scripts/clipboard-e2e/main.swift" "$WORK/Sources/E2E/main.swift"
cat > "$WORK/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "clipboard-e2e", platforms: [.macOS(.v14)],
    targets: [.target(name: "TerminalMacCore"),
              .target(name: "ClipboardSync", dependencies: ["TerminalMacCore"], linkerSettings: [.linkedFramework("AppKit")]),
              .executableTarget(name: "E2E", dependencies: ["ClipboardSync", "TerminalMacCore"])],
    swiftLanguageModes: [.v5])
SWIFT
swift build --package-path "$WORK" --scratch-path "$WORK/.build" 2>&1 | grep -E "error|Build complete" || true
"$WORK/.build/debug/E2E" "$WORK/run"
