import XCTest
@testable import TerminalMacCore

final class ScreenshotRuleTests: XCTestCase {
    func testAppleCallOnlyWhileTheScreenIsShowing() {
        XCTAssertTrue(ScreenshotRule.direct(.showing))
    }

    func testNoAppleCallWithoutAWindow() {
        // `sparehost start` with no window: stopped the test copy every time (2026-12-11).
        XCTAssertFalse(ScreenshotRule.direct(.noWindow))
    }

    func testNoAppleCallWhenTheWindowIsOffScreen() {
        // Another Space, minimised, hidden or off-screen: stopped vm1 and the test copy (2026-12-11).
        XCTAssertFalse(ScreenshotRule.direct(.notShowing))
    }

    func testTheMessageNamesTheVirtualMacAndWhatToDo() {
        let text = ScreenshotRule.unavailable("vm1")
        XCTAssertTrue(text.contains("“vm1”"))
        XCTAssertTrue(text.contains("log in"))
    }
}
