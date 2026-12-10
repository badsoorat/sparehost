import XCTest
import Foundation
@testable import TerminalMacCore

final class MacOSNameTests: XCTestCase {
    func testTitlesForKnownAndUnknownMajors() {
        XCTAssertEqual(MacOSName.title(major: 12), "macOS Monterey")
        XCTAssertEqual(MacOSName.title(major: 13), "macOS Ventura")
        XCTAssertEqual(MacOSName.title(major: 14), "macOS Sonoma")
        XCTAssertEqual(MacOSName.title(major: 15), "macOS Sequoia")
        XCTAssertEqual(MacOSName.title(major: 26), "macOS Tahoe")
        XCTAssertEqual(MacOSName.title(major: 27), "macOS 27")
    }

    func testFullNames() {
        XCTAssertEqual(MacOSName.full(version: "14.8.1"), "macOS Sonoma 14.8.1")
        XCTAssertEqual(MacOSName.full(version: "26.0"), "macOS Tahoe 26.0")
        XCTAssertEqual(MacOSName.full(version: "27.2.1"), "macOS 27.2.1")
        XCTAssertEqual(MacOSName.full(version: ""), "macOS")
    }

    func testVersionsParseAndOrderNumerically() throws {
        XCTAssertGreaterThan(try XCTUnwrap(MacOSVersion("14.10")), try XCTUnwrap(MacOSVersion("14.9")))
        XCTAssertEqual(MacOSVersion("14"), MacOSVersion(major: 14, minor: 0, patch: 0))
        XCTAssertEqual(MacOSVersion("14.8.1"), MacOSVersion(OperatingSystemVersion(majorVersion: 14, minorVersion: 8, patchVersion: 1)))
        for bad in ["", "abc", "14.", ".14", "14.8.1.2", "14.x", "-1"] { XCTAssertNil(MacOSVersion(bad), bad) }
        XCTAssertEqual(MacOSVersion(major: 26).description, "26.0")
        XCTAssertEqual(MacOSVersion("14.8.1")?.description, "14.8.1")
    }
}
