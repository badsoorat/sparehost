import XCTest
@testable import TerminalMacCore

final class ScreenshotRuleTests: XCTestCase {
    func testOwnPictureWhileTheScreenIsShowing() {
        XCTAssertTrue(ScreenshotRule.direct(.showing))
    }

    func testOwnPictureWhenTheWindowIsOffScreen() {
        // 1.0.2.3: another Space, minimised, hidden, covered or off-screen. Apple's view keeps getting frames in a
        // window that isn't on screen (test VM, 2026-12-12); 1.0.2 refused here, so it failed wherever no helper ran.
        XCTAssertTrue(ScreenshotRule.direct(.notShowing))
    }

    func testOwnPictureBackstage() {
        // 1.0.2.3: a tab that isn't in front, or `sparehost start` with no window: the view waits in a window that is
        // never shown.
        XCTAssertTrue(ScreenshotRule.direct(.backstage))
    }

    func testNoPictureWithoutAWindow() {
        // A view in no window may hold an old frame: it is moved backstage first.
        XCTAssertFalse(ScreenshotRule.direct(.noWindow))
    }

    func testTheMessageNamesTheVirtualMacAndWhatToDo() {
        let text = ScreenshotRule.unavailable("vm1")
        XCTAssertTrue(text.contains("“vm1”"))
        XCTAssertTrue(text.contains("log in"))
    }
}
