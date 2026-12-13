#!/bin/bash
# Runs the core tests (Tests/TerminalMacCoreTests) with only Xcode's Command Line Tools, which have no XCTest: the
# test files are compiled unchanged against a small stand-in (scripts/test-harness/XCTest.swift) and run in order.
# With Xcode, `swift test` runs the same tests.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
WORK="${WORK:-$HOME/Library/Caches/sparehost-build}/test-harness"
rm -rf "$WORK/Sources"; mkdir -p "$WORK/Sources/Runner" "$WORK/Sources/XCTest"
ln -s "$REPO/Sources/TerminalMacCore" "$WORK/Sources/TerminalMacCore"
ln -s "$REPO/scripts/test-harness/XCTest.swift" "$WORK/Sources/XCTest/XCTest.swift"
for f in "$REPO"/Tests/TerminalMacCoreTests/*Tests.swift; do ln -s "$f" "$WORK/Sources/Runner/"; done
cat > "$WORK/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "harness", platforms: [.macOS(.v14)],
    targets: [.target(name: "TerminalMacCore"), .target(name: "XCTest"),
              .executableTarget(name: "Runner", dependencies: ["TerminalMacCore", "XCTest"])],
    swiftLanguageModes: [.v5])
SWIFT
# main.swift: every test method of every XCTestCase, in file order.
{
  echo 'import Foundation'; echo 'import XCTest'; echo 'var ran = 0'
  for f in "$WORK"/Sources/Runner/*Tests.swift; do
    perl -0ne '
      my ($cls) = /final class (\w+): XCTestCase/ or next;
      while (/func (test\w+)\(\)\s*(async\s*)?(throws)?/g) {
        my $call = ($3 ? "try " : "") . ($2 ? "await " : "") . "t.$1()";
        print "do { let t = $cls(); defer { t.finish() }; try t.setUpWithError(); t.setUp(); $call; ran += 1 } catch { failures.append(\"$cls.$1 threw \\(error)\"); ran += 1 }\n";
      }' "$f"
  done
  echo 'print("tests run: \(ran), assertions: \(assertions), failures: \(failures.count)")'
  echo 'for f in failures { print("FAIL " + f) }'
  echo 'exit(failures.isEmpty ? 0 : 1)'
} > "$WORK/Sources/Runner/main.swift"
# A build error fails the run (an old Runner must never stand in for new tests).
if ! swift build --package-path "$WORK" --scratch-path "$WORK/.build" > "$WORK/build.log" 2>&1; then
  grep -E "error" "$WORK/build.log" | head -20; echo "The tests didn't build." >&2; exit 1
fi
grep -E "warning: unre|Build complete" "$WORK/build.log" || true
"$WORK/.build/debug/Runner"
