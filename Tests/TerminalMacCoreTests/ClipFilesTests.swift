import XCTest
import Foundation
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

    func testACopysIDCantLeadOutOfTheCache() {
        XCTAssertTrue(ClipFiles.isID("7c9e6679-7425-40de-944b-e07fc1f90ae7"))
        for id in ["../../../../LaunchAgents", "", "..", "x", "/tmp"] { XCTAssertFalse(ClipFiles.isID(id), id) }
    }

    func testKindsThatPointAtFilesAreKnown() {
        let nothing = Data()
        for kind in ["public.file-url", "NSFilenamesPboardType", "com.apple.pasteboard.promised-file-url", "Apple files promise pasteboard type",
                     "CorePasteboardFlavorType 0x6675726C", "com.apple.finder.node"] { XCTAssertTrue(ClipFiles.namesFiles(kind, nothing), kind) }
        XCTAssertTrue(ClipFiles.namesFiles("public.url", Data("file:///etc/hosts".utf8)))
        XCTAssertFalse(ClipFiles.namesFiles("public.url", Data("https://example.com".utf8)))
        for kind in ["public.utf8-plain-text", "public.html", "public.rtf", "public.png", "com.apple.webarchive"] { XCTAssertFalse(ClipFiles.namesFiles(kind, nothing), kind) }
    }

    func testTwoFilesWithOneNameBothCross() {
        XCTAssertEqual(ClipFiles.different(["x.txt", "X.txt", "y", "y", "x 2.txt"]), ["x.txt", "X 2.txt", "y", "y 2", "x 2 2.txt"])
    }

    func testAPasteMustLeaveAGigabyteFree() {
        let gb: Int64 = 1 << 30
        XCTAssertTrue(ClipFiles.fits(gb, available: 3 * gb))
        XCTAssertTrue(ClipFiles.fits(2 * gb, available: 3 * gb))
        XCTAssertFalse(ClipFiles.fits(2 * gb + 1, available: 3 * gb))
        XCTAssertFalse(ClipFiles.fits(-1, available: 3 * gb))
    }
}
