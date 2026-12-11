import XCTest
@testable import TerminalMacCore

final class RestartOnLaunchTests: XCTestCase {
    func testQuitRemembersTheRunningOnes() {
        XCTAssertEqual(RestartOnLaunch.afterQuit(saved: [], running: ["vm1", "vm2"], quitting: false), ["vm1", "vm2"])
    }

    func testSecondQuitKeepsTheList() {
        // The last virtual Mac has stopped and Quit runs again with nothing running.
        XCTAssertEqual(RestartOnLaunch.afterQuit(saved: ["vm1", "vm2"], running: [], quitting: true), ["vm1", "vm2"])
    }

    func testQuitWithNothingRunningClearsTheList() {
        XCTAssertEqual(RestartOnLaunch.afterQuit(saved: ["vm1"], running: [], quitting: false), [])
    }

    func testFirstQuitReplacesAnOldList() {
        XCTAssertEqual(RestartOnLaunch.afterQuit(saved: ["old"], running: ["vm1"], quitting: false), ["vm1"])
    }
}
