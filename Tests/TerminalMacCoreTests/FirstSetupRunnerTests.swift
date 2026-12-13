import Foundation
import CoreGraphics
import XCTest
@testable import TerminalMacCore

/// A made-up virtual Mac for the setup runner: it shows one screen at a time and moves on when the screen's last
/// click (or, with no click, its last key) lands. Time passes only through the runner's pauses.
private final class FakeMac {
    struct Screen { let lines: [String]; let next: String?; var ticked = false }
    var screens: [Screen]
    var index = 0
    var clock = Date(timeIntervalSince1970: 0)
    var keys: [String] = []
    var typed: [String] = []
    var clicked: [String] = []
    var said: [String] = []
    var picture = true

    init(_ screens: [Screen]) { self.screens = screens }

    var boxes: [ScreenTextBox] {
        let lines = screens[min(index, screens.count - 1)].lines
        return lines.enumerated().map { i, text in
            // The desktop's menu bar sits at the top left; everything else further down.
            if lines.contains("Finder") { return ScreenTextBox(text, CGRect(x: 0.01 + Double(i) * 0.05, y: 0.005, width: 0.04, height: 0.02)) }
            return ScreenTextBox(text, CGRect(x: 0.4, y: 0.1 + Double(i) * 0.05, width: 0.2, height: 0.03))
        }
    }

    func text(at point: CGPoint) -> String? { boxes.first { $0.rect.contains(point) }?.text }

    var io: FirstSetupIO {
        FirstSetupIO(
            look: { [unowned self] in
                guard picture else { return nil }
                let screen = screens[min(index, screens.count - 1)]
                return SetupLook(boxes, ticked: { _ in screen.ticked })
            },
            click: { [unowned self] point in
                guard let text = text(at: point) else { return }
                clicked.append(text)
                if text.hasPrefix("Share Mac Analytics") { screens[index].ticked.toggle() }
                if text == screens[index].next { index += 1 }
            },
            key: { [unowned self] key in
                keys.append(key)
                if screens[index].next == "key:" + key { index += 1 }
            },
            type: { [unowned self] text in typed.append(text) },
            pause: { [unowned self] seconds in clock = clock.addingTimeInterval(seconds) },
            now: { [unowned self] in clock },
            say: { [unowned self] line in said.append(line) })
    }
}

final class FirstSetupRunnerTests: XCTestCase {
    private let values = FirstSetup.Values(fullName: "VM3", account: "vm3", password: "Secret24CharactersLong12",
                                           country: "India", city: "Kolkata")
    private let desktop = FakeMac.Screen(lines: ["Finder", "File", "Edit", "View", "Go", "Window"], next: nil)

    func testAnswersEveryScreenToTheDesktop() async throws {
        let mac = FakeMac([
            .init(lines: ["1RA3"], next: "key:space"),                                       // the handwritten hello
            .init(lines: ["Language", "English (India)", "English"], next: "key:return"),
            .init(lines: ["Transfer Your Data to This Mac", "Set up as new", "Continue"], next: "Continue"),
            .init(lines: ["Create a Mac Account", "Full Name", "Account Name", "Password", "Continue"], next: "Continue"),
            .init(lines: ["Terms and Conditions", "Disagree", "Agree"], next: "Agree"),
            .init(lines: ["Terms and Conditions", "have read and agree to the", "Disagree", "Agree"], next: "Agree"),
            .init(lines: ["Update Mac Automatically", "Only Download Automatically", "Continue"], next: "Only Download Automatically"),
            desktop,
        ])
        let answered = try await FirstSetupRunner.run(values, io: mac.io)
        XCTAssertEqual(answered, ["language", "transfer", "mac-account", "terms", "terms-confirm", "updates"])
        XCTAssertEqual(mac.keys.first, "space")
        XCTAssertEqual(mac.clicked.filter { $0 == "English" }.count, 1)
        XCTAssertFalse(mac.clicked.contains("Disagree"))
        XCTAssertTrue(mac.typed.contains("Secret24CharactersLong12"))                 // typed into the box
        XCTAssertFalse(mac.said.joined().contains("Secret24CharactersLong12"))        // never said
        XCTAssertTrue(mac.said.contains("✓ Create a Mac Account (account vm3)"))
        XCTAssertEqual(mac.said.last, "✓ The desktop")
    }

    func testAnUnknownScreenStopsAfterTwoMinutes() async throws {
        let mac = FakeMac([
            .init(lines: ["Set up as new", "Transfer Your Data to This Mac", "Continue"], next: "Continue"),
            .init(lines: ["Something Apple added later", "Continue"], next: "Continue"),
        ])
        do {
            try await FirstSetupRunner.run(values, io: mac.io)
            XCTFail("it should stop")
        } catch let stuck as FirstSetupStuck {
            XCTAssertTrue(stuck.words.contains("Something Apple added later"))
            XCTAssertTrue(stuck.localizedDescription.contains("doesn't know"))
        }
        XCTAssertEqual(mac.clicked, ["Set up as new", "Continue"])                    // nothing clicked on the unknown screen
        XCTAssertTrue(mac.clock.timeIntervalSince1970 >= FirstSetup.unknownLimit)
    }

    func testAScreenThatStaysIsAnsweredThreeTimesThenStops() async throws {
        let mac = FakeMac([.init(lines: ["Age Range", "Child", "Teen", "Adult"], next: "nothing moves it")])
        do {
            try await FirstSetupRunner.run(values, io: mac.io)
            XCTFail("it should stop")
        } catch let stuck as FirstSetupStuck {
            XCTAssertTrue(stuck.localizedDescription.contains("didn't move on"))
        }
        XCTAssertEqual(mac.clicked, ["Adult", "Adult", "Adult"])
    }

    func testMissingWordsAreLookedForAgain() async throws {
        // The account screen's words aren't all there at the first look (still drawing): it looks again.
        let mac = FakeMac([
            .init(lines: ["Accessibility features adapt your Mac"], next: "Not Now"),
            desktop,
        ])
        var looks = 0
        var io = mac.io
        let look = io.look
        io.look = {
            looks += 1
            if looks == 1 { return SetupLook([ScreenTextBox("Accessibility features adapt your Mac", CGRect(x: 0.4, y: 0.1, width: 0.2, height: 0.03))]) }
            return try await look()
        }
        mac.screens[0] = .init(lines: ["Accessibility features adapt your Mac", "Not Now"], next: "Not Now")
        try await FirstSetupRunner.run(values, io: io)
        XCTAssertEqual(mac.clicked, ["Not Now"])
        XCTAssertTrue(mac.said.contains { $0.hasPrefix("… ") && $0.contains("Not Now") })
    }

    func testAMenuAlreadyOpenIsNotClosedAgain() async throws {
        // A slow Apple Account screen opened its menu after the runner had looked: the next try sees the item and
        // clicks it, instead of clicking the menu's button again, which would close it (a test VM, 2026-12-12).
        let mac = FakeMac([
            .init(lines: ["Sign In to Your Apple Account", "Other Sign-In Options", "• Sign in Later in Settings"],
                  next: "• Sign in Later in Settings"),
            desktop,
        ])
        try await FirstSetupRunner.run(values, io: mac.io)
        XCTAssertEqual(mac.clicked, ["• Sign in Later in Settings"])
    }

    func testTheLoginScreenIsPassedWithSetupsOwnPassword() async throws {
        // Setup stopped after making the account, and the virtual Mac started again at its login screen.
        let mac = FakeMac([.init(lines: ["vmfresh", "Enter Password"], next: "key:return"), desktop])
        try await FirstSetupRunner.run(values, logIn: true, io: mac.io)
        XCTAssertEqual(mac.typed, [values.password])
        XCTAssertEqual(mac.keys, ["return"])
    }

    func testALostReturnAtTheLoginScreenIsPressedAgain() async throws {
        // The password went in but its Return was lost: the field shows dots, so "Enter Password" is gone.
        let mac = FakeMac([.init(lines: ["vmfresh", "Enter Password"], next: "key:return"),
                           .init(lines: ["vmfresh"], next: "key:return"), desktop])
        // and with the login screen's clock in view, as on macOS 26
        let clock = ScreenTextBox("11:17", CGRect(x: 0.411, y: 0.141, width: 0.18, height: 0.08))
        var io = mac.io
        let look = io.look
        io.look = {
            guard let seen = try await look() else { return nil }
            return mac.index == 1 ? SetupLook(seen.boxes + [clock], ticked: seen.ticked) : seen
        }
        try await FirstSetupRunner.run(values, logIn: true, io: io)
        XCTAssertEqual(mac.keys, ["return", "return"])
    }

    func testALostReturnWithoutTheClock() async throws {
        let mac = FakeMac([.init(lines: ["vmfresh", "Enter Password"], next: "key:return"),
                           .init(lines: ["vmfresh"], next: "key:return"), desktop])
        try await FirstSetupRunner.run(values, logIn: true, io: mac.io)
        XCTAssertEqual(mac.keys, ["return", "return"])
    }

    func testAfterLoggingInAnEmptyMenuBarIsFilledBySwitchingApps() async throws {
        // Windows came back with no app in front: no menu bar, so not yet the desktop.
        let mac = FakeMac([.init(lines: ["vmfresh", "Enter Password"], next: "key:return"),
                           .init(lines: ["Last login: Sat Dec 12"], next: "key:cmd+tab"), desktop])
        try await FirstSetupRunner.run(values, logIn: true, io: mac.io)
        XCTAssertEqual(mac.keys, ["return", "return", "cmd+tab"])
    }

    func testTheLoginScreenStopsWithoutSetupsPassword() async throws {
        let mac = FakeMac([.init(lines: ["vmfresh", "Enter Password"], next: nil), desktop])
        do { try await FirstSetupRunner.run(values, io: mac.io); XCTFail("should stop") } catch is FirstSetupStuck {}
        XCTAssertTrue(mac.typed.isEmpty)
    }

    func testATickReadAsALetterCountsAsTicked() async throws {
        // As read on 2026-12-13: the ticked box's checkmark came out as "V".
        let mac = FakeMac([.init(lines: ["Analytics", "V Share Mac Analytics with Apple", "Continue"], next: "Continue"), desktop])
        try await FirstSetupRunner.run(values, io: mac.io)
        XCTAssertEqual(mac.clicked, ["V Share Mac Analytics with Apple", "Continue"])
    }

    func testAScreenStillLoadingIsWaitedFor() async throws {
        // The Apple Account screen shows a spinner first; its link comes after about a minute here.
        let mac = FakeMac([
            .init(lines: ["Sign In to Your Apple Account", "Sign in to use iCloud"], next: nil),
            desktop,
        ])
        var io = mac.io
        let look = io.look
        io.look = {
            if mac.clock.timeIntervalSince1970 > 60, mac.index == 0 {
                mac.screens[0] = .init(lines: ["Sign In to Your Apple Account", "Other Sign-In Options", "Sign In Later in Settings"],
                                       next: "Sign In Later in Settings")
            }
            return try await look()
        }
        try await FirstSetupRunner.run(values, io: io)
        // Its item already shows here, so the menu's button isn't clicked (it would close the menu).
        XCTAssertEqual(mac.clicked, ["Sign In Later in Settings"])
        XCTAssertEqual(mac.said.filter { $0.hasPrefix("… ") }.count, 1)                // said once, not every look
    }

    func testAScreenThatNeverFinishesLoadingStops() async throws {
        let mac = FakeMac([.init(lines: ["Sign In to Your Apple Account", "Sign in to use iCloud"], next: nil)])
        do {
            try await FirstSetupRunner.run(values, io: mac.io)
            XCTFail("it should stop")
        } catch let stuck as FirstSetupStuck {
            XCTAssertTrue(stuck.localizedDescription.contains("didn't appear"))
        }
        XCTAssertTrue(mac.clicked.isEmpty)
    }

    func testNoPictureYetWaitsQuietly() async throws {
        let mac = FakeMac([desktop])
        mac.picture = false
        var io = mac.io
        let look = io.look
        var looks = 0
        io.look = { looks += 1; if looks > 5 { mac.picture = true }; return try await look() }
        try await FirstSetupRunner.run(values, io: io)
        XCTAssertTrue(mac.keys.isEmpty)                                               // no key before a picture
    }

    func testNoSetupScreenAtAllStopsInTime() async throws {
        let mac = FakeMac([.init(lines: ["1RA3"], next: nil)])
        do {
            try await FirstSetupRunner.run(values, io: mac.io)
            XCTFail("it should stop")
        } catch let stuck as FirstSetupStuck {
            XCTAssertTrue(stuck.localizedDescription.contains("No setup screen"))
        }
        // The hello key, about every 20 seconds, for the whole wait.
        XCTAssertGreaterThan(mac.keys.count, Int(FirstSetupRunner.startLimit / FirstSetup.helloEvery) - 2)
        XCTAssertTrue(mac.keys.count <= Int(FirstSetupRunner.startLimit / FirstSetup.helloEvery) + 1)
    }

    func testAnalyticsIsUntickedOnlyWhenTicked() async throws {
        for ticked in [true, false] {
            var analytics = FakeMac.Screen(lines: ["Analytics", "Share Mac Analytics with Apple", "Continue"], next: "Continue")
            analytics.ticked = ticked
            let mac = FakeMac([analytics, desktop])
            try await FirstSetupRunner.run(values, io: mac.io)
            XCTAssertEqual(mac.clicked.contains("Share Mac Analytics with Apple"), ticked)
            XCTAssertEqual(mac.clicked.last, "Continue")
        }
    }

    // MARK: Shut down

    private func boxes(_ lines: [String]) -> [ScreenTextBox] {
        lines.enumerated().map { ScreenTextBox($1, CGRect(x: 0.4, y: 0.3 + Double($0) * 0.05, width: 0.1, height: 0.03)) }
    }

    func testTheShutDownBoxIsAnswered() {
        let box = boxes(["Are you sure you want to shut down your computer now?", "Restart", "Sleep", "Cancel", "Shut Down"])
        XCTAssertEqual(ShutdownAnswer.next(box), .click(box[4].center))
    }

    func testTheLoginScreenOpensItsPowerMenuThenShutsDown() {
        XCTAssertEqual(ShutdownAnswer.next(boxes(["Sat 12 Dec", "7:38", "VM1", "Enter Password", "Your password is required to log in"])),
                       .click(ShutdownAnswer.powerButton))
        let menu = boxes(["Restart", "Shut Down", "Sleep", "Enter Password"])
        XCTAssertEqual(ShutdownAnswer.next(menu), .click(menu[1].center))
    }

    func testTheLoginScreenWithAPasswordTypedIsKnownByItsClock() {
        // As read on 2026-12-13: dots in the field, so no "Enter Password".
        let boxes = [ScreenTextBox("U.S.", CGRect(x: 0.905, y: 0.010, width: 0.03, height: 0.015)),
                     ScreenTextBox("Sat Dec 12", CGRect(x: 0.458, y: 0.097, width: 0.09, height: 0.02)),
                     ScreenTextBox("11:17", CGRect(x: 0.411, y: 0.141, width: 0.18, height: 0.08)),
                     ScreenTextBox("vmfresh", CGRect(x: 0.475, y: 0.842, width: 0.05, height: 0.015))]
        XCTAssertTrue(ShutdownAnswer.isLoginScreen(boxes))
        // The menu bar's clock is no lock clock.
        XCTAssertFalse(ShutdownAnswer.hasLockClock([ScreenTextBox("10:28", CGRect(x: 0.937, y: 0.01, width: 0.04, height: 0.015))]))
    }

    func testAnotherMenuOverTheLoginScreenIsClosedFirst() {
        let boxes = [ScreenTextBox("vmfresh", .zero), ScreenTextBox("Enter Password", .zero),
                     ScreenTextBox("Other Input Sources", .zero)]
        XCTAssertEqual(ShutdownAnswer.next(boxes), .escape)
    }

    func testNothingElseIsClicked() {
        XCTAssertEqual(ShutdownAnswer.next(boxes(["Shut Down…", "Log Out"])), .nothing)         // a menu item, no Restart
        XCTAssertEqual(ShutdownAnswer.next(boxes(["Safari", "File", "Edit"])), .nothing)
        XCTAssertEqual(ShutdownAnswer.next([]), .nothing)
    }
}
