import XCTest
@testable import TerminalMacCore

/// Copied files arriving on the direct line (ClipFiles.swift): nothing may land outside the cache folder.
final class ClipFilesTests: XCTestCase {
    func testOrdinaryPathsPass() {
        XCTAssertEqual(ClipFiles.safeComponents("Report.pdf"), ["Report.pdf"])
        XCTAssertEqual(ClipFiles.safeComponents("Photos/2026/a b.jpg"), ["Photos", "2026", "a b.jpg"])
        XCTAssertEqual(ClipFiles.safeComponents("Sparehost.app/Contents/MacOS/sparehost"), ["Sparehost.app", "Contents", "MacOS", "sparehost"])
    }

    func testPathsThatCouldEscapeAreRefused() {
        for path in ["", "/etc/passwd", "../x", "a/../../x", "a/./b", "a//b", "a/", ".", "..", "a\u{0}b",
                     String(repeating: "x", count: 256)] {
            XCTAssertNil(ClipFiles.safeComponents(path), path)
        }
    }

    func testAPasteMustLeaveAGigabyteFree() {
        let gb: Int64 = 1 << 30
        XCTAssertTrue(ClipFiles.fits(gb, available: 3 * gb))
        XCTAssertTrue(ClipFiles.fits(2 * gb, available: 3 * gb))
        XCTAssertFalse(ClipFiles.fits(2 * gb + 1, available: 3 * gb))
        XCTAssertFalse(ClipFiles.fits(-1, available: 3 * gb))
    }
}
