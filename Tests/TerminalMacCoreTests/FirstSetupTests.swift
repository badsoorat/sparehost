import Foundation
import XCTest
@testable import TerminalMacCore

/// The text Vision read from photos of every macOS 26.6.2 setup screen (17 Nov 2026), a few lines each, with its
/// small mistakes kept ("Continuel", "Maс" with a Cyrillic letter).
final class FirstSetupTests: XCTestCase {
    private func boxes(_ lines: [String]) -> [ScreenTextBox] { lines.map { ScreenTextBox($0) } }

    private let photos: [(String, [String])] = [
        ("language", ["Language", "English (India)", "English (UK)", "English", "Español",
                      "By using this software, you agree to the terms of the software licence agreement for the software."]),
        ("country", ["ABC - India E 9:41AM", "Select Your Country or Region", "India", "Afghanistan", "Continuel"]),
        ("transfer", ["Transfer Your Data to This Mac", "From a Windows PC", "Set up with iPhone or iPad", "Set up as new", "Continue"]),
        ("languages", ["Written and Spoken Languages", "Preferred Languages", "English (India)", "Customise Settings", "Continue"]),
        ("accessibility", ["Accessibility", "Accessibility features adapt your Mac to your individual", "Vision", "Motor", "Not Now"]),
        ("data-privacy", ["Data & Privacy", "personal information.", "• Learn More....", "Continue"]),
        ("mac-account", ["Create a Mac Account", "Maс.", "Full Name", "Account Name", "Password", "Verify Password", "Continue"]),
        ("apple-account", ["Sign In to Your Apple Account", "Email or Phone Number", "Other Sign-In Options v", "Continuel"]),
        ("apple-account-skip", ["Sign In to Yc", "Are you sure you want to skip", "signing in with an Apple", "Don't Skip", "Skip",
                                "Other Sign-In Options v"]),
        ("terms", ["Terms and Conditions", "A. macOS Software Licence Agreement", "Disagree", "Agree"]),
        ("terms-confirm", ["Terms and Conditions", "have read and agree to the", "macOS Software Licence", "Disagree", "Agree"]),
        ("age-range", ["Age Range", "Child", "Teen", "Adult", "18 or older"]),
        ("location", ["Enable Location Services", "Enable Location Services on this Mac", "About Location Services & Privacy...", "Continue"]),
        ("analytics", ["Analytics", "Share Mac Analytics with Apple", "About Device Analytics & Privacy...", "Continue"]),
        ("screen-time", ["Screen Time", "Weekly Reports", "Screen Time Passcode", "Set Up Later", "Continue"]),
        ("filevault", ["Your Mac is Ready for FileVault", "Not Now", "Turn On"]),
        ("filevault-skip", ["Your Mac is Ready for FileVault", "Mac Data Will Not Be", "Securely Encrypted", "Cancel", "Continue", "Not Now"]),
        ("look", ["Choose Your Look", "Light", "Auto", "Dark", "Continue"]),
        ("updates", ["Update Mac Automatically", "Only Download Automatically", "Continue"]),
        ("welcome", ["woloome", "Get Started"]),
        ("desktop", ["Finder", "File", "Edit", "View", "Go", "Window", "Help", "Tue 17 Nov 9:56AM"]),
    ]

    func testEveryPhotographedScreenIsKnown() {
        for (id, lines) in photos {
            XCTAssertEqual(FirstSetup.identify(boxes(lines))?.id, id, "the \(id) screen")
        }
    }

    func testEveryClickOnAPhotographedScreenFindsItsWords() {
        for (id, lines) in photos {
            guard let screen = FirstSetup.macOS26.first(where: { $0.id == id }) else { continue }
            for action in screen.actions {
                switch action {
                case .click(let words) where id != "apple-account":
                    XCTAssertNotNil(ScreenText.find(words, in: boxes(lines)), "\(id): \(words)")
                case .clickWithin(let words) where id != "apple-account" || words.contains("Other"):
                    XCTAssertNotNil(ScreenText.find(words, in: boxes(lines), exact: false), "\(id): \(words)")
                default: break
                }
            }
        }
    }

    func testAgreeNeverClicksDisagree() {
        XCTAssertEqual(ScreenText.find("Agree", in: boxes(["Disagree", "Agree"]))?.text, "Agree")
        XCTAssertNil(ScreenText.find("Agree", in: boxes(["Disagree"])))
    }

    func testEnglishIsTheExactLine() {
        XCTAssertEqual(ScreenText.find("English", in: boxes(["English (India)", "English (UK)", "English"]))?.text, "English")
    }

    func testAStrayLetterStillMatches() {
        XCTAssertEqual(ScreenText.find("Continue", in: boxes(["Continuel"]))?.text, "Continuel")
        XCTAssertEqual(ScreenText.find("Don't Use", in: boxes(["Dont Use"]))?.text, "Dont Use")
    }

    func testAnUnknownScreenIsNotGuessed() {
        XCTAssertNil(FirstSetup.identify(boxes(["Something Apple added later", "Continue"])))
        XCTAssertNil(FirstSetup.identify(boxes(["1RA3"])))           // the handwritten hello
    }

    func testTheDesktopNeedsTheWholeMenuBar() {
        XCTAssertFalse(FirstSetup.isDesktop(boxes(["Finder", "File"])))
        XCTAssertTrue(FirstSetup.identify(boxes(["Finder", "File", "Edit", "View", "Go", "Window"]))?.done == true)
    }

    func testValuesFillAndNeverShowThePassword() {
        let values = FirstSetup.Values(fullName: "VM2", account: "vm2", password: "secret123", country: "India", city: "Kolkata")
        XCTAssertEqual(values.fill("{account} in {country}, {city}"), "vm2 in India, Kolkata")
        XCTAssertEqual(values.fill("{password}"), "secret123")
        XCTAssertFalse(values.shown("{password}").contains("secret123"))
    }

    func testAccountNames() {
        XCTAssertEqual(FirstSetup.Values.accountName("VM2"), "vm2")
        XCTAssertEqual(FirstSetup.Values.accountName("Insta Mac!"), "instamac")
        XCTAssertEqual(FirstSetup.Values.accountName("2nd"), "mac2nd")
    }

    func testPasswordsAreNewEachTime() {
        let a = FirstSetup.Values.newPassword(), b = FirstSetup.Values.newPassword()
        XCTAssertEqual(a.count, 24)
        XCTAssertTrue(a != b)
    }

    func testHostPlace() {
        XCTAssertEqual(FirstSetup.Values.hostCountry(Locale(identifier: "en_IN")), "India")
        XCTAssertEqual(FirstSetup.Values.hostCity(TimeZone(identifier: "Asia/Kolkata")!), "Kolkata")
        XCTAssertEqual(FirstSetup.Values.hostCity(TimeZone(identifier: "America/New_York")!), "New York")
    }

    func testAWrappedQuestionIsRecognised() {
        // The "don't use Location Services?" box over the location screen, as read on macOS 26.6.2 (2026-12-12).
        func box(_ text: String, _ x: Double, _ y: Double) -> ScreenTextBox {
            ScreenTextBox(text, CGRect(x: x, y: y, width: 0.17, height: 0.015))
        }
        let boxes = [box("Enable Location Sarvicac", 0.325, 0.360), box("Spotlight Su!", 0.323, 0.412),
                     box("Are you sure you don't want to", 0.412, 0.400), box("use Location Services?", 0.414, 0.417),
                     box("Don't Use", 0.472, 0.540), box("Continue", 0.727, 0.822)]
        XCTAssertEqual(FirstSetup.identify(boxes)?.id, "location-skip")
        // Lines far apart don't join.
        let apart = [box("Are you sure you don't want to", 0.412, 0.400), box("use Location Services?", 0.414, 0.600)]
        XCTAssertNil(FirstSetup.identify(apart))
    }
}
