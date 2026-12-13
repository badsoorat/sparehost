// Runs macOS's first setup screen by screen (update 4, `sparehost setup NAME`): look, find the screen by its words,
// answer it, wait for the next one. The looking, clicking and typing come from the caller (FirstSetupIO), so the same
// steps run on a real virtual Mac and on made-up screens in the tests.
import Foundation
import CoreGraphics

/// One look at the screen.
public struct SetupLook {
    public var boxes: [ScreenTextBox]
    /// Whether the tick box beside this label is ticked; nil when the picture can't tell.
    public var ticked: (ScreenTextBox) -> Bool?
    public init(_ boxes: [ScreenTextBox], ticked: @escaping (ScreenTextBox) -> Bool? = { _ in nil }) {
        self.boxes = boxes; self.ticked = ticked
    }
}

/// What the runner can do to the virtual Mac. Places are x and y from 0 to 1, from the top-left corner.
public struct FirstSetupIO {
    /// A new look; nil while there is no picture yet (the virtual Mac is still starting).
    public var look: () async throws -> SetupLook?
    public var click: (CGPoint) async throws -> Void
    public var key: (String) async throws -> Void
    public var type: (String) async throws -> Void
    public var pause: (Double) async throws -> Void
    public var now: () -> Date
    /// One line for the person (never holds the password).
    public var say: (String) -> Void

    public init(look: @escaping () async throws -> SetupLook?, click: @escaping (CGPoint) async throws -> Void,
                key: @escaping (String) async throws -> Void, type: @escaping (String) async throws -> Void,
                pause: @escaping (Double) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                now: @escaping () -> Date = Date.init, say: @escaping (String) -> Void) {
        self.look = look; self.click = click; self.key = key; self.type = type; self.pause = pause; self.now = now; self.say = say
    }
}

/// Setup stopped on a screen it doesn't know, or one that didn't move on. Nothing was typed blind.
public struct FirstSetupStuck: LocalizedError {
    public let reason: String
    /// The words on that screen, for the message.
    public let words: [String]
    public var errorDescription: String? {
        let read = words.prefix(8).joined(separator: " · ")
        return reason + (read.isEmpty ? "" : " It reads: \(read)")
    }
}

public enum FirstSetupRunner {
    /// How long the first setup screen may take to come after the start (installing and the first boot are slow).
    public static let startLimit: TimeInterval = 900
    /// A known screen is answered again at most this many times when it stays.
    public static let tries = 3

    /// Answers every screen until the desktop. Returns the screens answered, in order.
    @discardableResult
    /// `logIn`: the account's password is the one an earlier run of setup made (kept in the keychain), so at the login
    /// screen it logs in with it once, as it typed it when it made the account.
    public static func run(_ values: FirstSetup.Values, screens: [FirstSetupScreen] = FirstSetup.macOS26,
                           logIn: Bool = false, io: FirstSetupIO) async throws -> [String] {
        var loggedIn = false
        var returnAgain = false
        let start = io.now()
        var known = false             // a setup screen has been seen
        var lastChange = start        // when the screen last moved on (or was answered)
        var lastHello: Date?
        var current: String?          // the screen answered last
        var answers = 0               // times `current` was answered
        var again = false             // its words were missing: answer it again at the next look
        var missingSince: Date?       // since when the screen's words have been missing (it may still be loading)
        var answered: [String] = []
        var lastWords: [String] = []
        while true {
            try Task.checkCancellation()
            let look = try await io.look()
            let now = io.now()
            lastWords = look?.boxes.map(\.text) ?? []
            let screen = look.flatMap { FirstSetup.identify($0.boxes, in: screens) }
            if !known, let look, ShutdownAnswer.isLoginScreen(look.boxes), logIn, !loggedIn {
                // Setup stopped after making the account and the virtual Mac started again: setup's own password.
                loggedIn = true
                returnAgain = true
                io.say("Logging in with the password setup made…")
                try await io.type(values.password)
                try await io.pause(1.5)       // a Return sent straight after the typing was lost once (2026-12-13)
                try await io.key("return")
                try await io.pause(10)
                lastChange = io.now()
                continue
            }
            if !known, let look, ShutdownAnswer.isLoginScreen(look.boxes), loggedIn, returnAgain,
               !ScreenText.contains("Enter Password", in: look.boxes) {
                // Its password is still in the field (dots): the Return was lost. Once more.
                returnAgain = false
                try await io.key("return")
                try await io.pause(10)
                continue
            }
            if !known, let look, ShutdownAnswer.isLoginScreen(look.boxes) {
                // Past setup already, with a password: only a person can log in.
                throw FirstSetupStuck(reason: "It's past setup and waiting at its login screen. Log in to it once, then run this again.",
                                      words: [])
            }
            guard let look, let screen else {
                if !known {
                    // The boot screen, then the hello screen, whose handwriting Vision can't read: a key moves it on.
                    if now.timeIntervalSince(start) > startLimit {
                        throw FirstSetupStuck(reason: "No setup screen came in \(Int(startLimit / 60)) minutes.", words: lastWords)
                    }
                    if look != nil, lastHello.map({ now.timeIntervalSince($0) >= FirstSetup.helloEvery }) ?? true {
                        // After its login, macOS can bring back windows with no app in front, and then its menu bar
                        // is empty (a test VM, 2026-12-12): switching apps fills it. Before, the hello screen's key.
                        // Just after its login, a Return first, in case the login screen's was lost (its field
                        // then shows dots, not "Enter Password").
                        try await io.key(!loggedIn ? FirstSetup.helloKey : returnAgain ? "return" : "cmd+tab")
                        returnAgain = false
                        lastHello = now
                    }
                } else if now.timeIntervalSince(lastChange) > FirstSetup.unknownLimit {
                    throw FirstSetupStuck(reason: "A screen Sparehost doesn't know stayed for \(Int(FirstSetup.unknownLimit)) seconds, so it stopped.",
                                          words: lastWords)
                }
                try await io.pause(2)
                continue
            }
            known = true
            if screen.done {
                io.say("✓ The desktop")
                return answered
            }
            if screen.id == current {
                // Still there after its answer: the next screen can take a while (making the account takes minutes).
                guard again || now.timeIntervalSince(lastChange) > screen.patience else { try await io.pause(2); continue }
                guard answers < tries else {
                    throw FirstSetupStuck(reason: "“\(title(screen, look))” didn't move on after \(tries) answers.", words: lastWords)
                }
            } else {
                current = screen.id
                answers = 0
                missingSince = nil
            }
            answers += 1
            again = false
            lastChange = now
            do {
                try await answer(screen, look: look, values: values, io: io)
                io.say("✓ \(title(screen, look))" + (screen.id == "mac-account" ? " (account \(values.account))" : ""))
                answered.append(screen.id)
                missingSince = nil
            } catch let missing as Missing {
                // Its words aren't there yet: a screen can load for a while (the Apple Account screen shows a spinner
                // first, 2026-12-12). It looks again every few seconds, as long as the screen's patience; a missing
                // word isn't an answer.
                if missingSince == nil {
                    missingSince = now
                    io.say("… \(title(screen, look)): waiting for “\(missing.words)”")
                }
                guard let since = missingSince, now.timeIntervalSince(since) <= screen.patience else {
                    throw FirstSetupStuck(reason: "“\(missing.words)” didn't appear on “\(title(screen, look))” in \(Int(screen.patience)) seconds.",
                                          words: lastWords)
                }
                answers -= 1
                again = true
                try await io.pause(3)
            }
            try await io.pause(1.5)
        }
    }

    struct Missing: Error { let words: String }

    /// The screen's own title as read, else its first title word.
    static func title(_ screen: FirstSetupScreen, _ look: SetupLook) -> String {
        for title in screen.titles {
            if let box = ScreenText.find(title, in: look.boxes, exact: false) { return box.text }
        }
        return screen.titles.first ?? screen.id
    }

    /// Does one screen's actions. Clicks look again first when something was done since the last look (a click can
    /// open a menu whose words weren't there before).
    static func answer(_ screen: FirstSetupScreen, look first: SetupLook, values: FirstSetup.Values, io: FirstSetupIO) async throws {
        var look = first
        var fresh = true
        func current() async throws -> SetupLook {
            if !fresh, let again = try await io.look() { look = again }
            fresh = true
            return look
        }
        let actions = screen.actions
        var index = 0
        while index < actions.count {
            let action = actions[index]
            index += 1
            // A click that opens a menu (a click, a wait, then a click on its item): when that item already shows,
            // the menu is open from an earlier try, and clicking again would close it (a slow Apple Account screen
            // opened its menu late and each retry closed it, a test VM, 2026-12-12).
            if index + 1 < actions.count, case .wait = actions[index],
               case .click(let item) = actions[index + 1],
               ScreenText.find(item, in: try await current().boxes) != nil {
                switch action {
                case .click, .clickWithin: index += 1; continue
                default: break
                }
            }
            switch action {
            case .click(let words), .clickWithin(let words):
                let exact: Bool
                if case .click = action { exact = true } else { exact = false }
                guard let box = ScreenText.find(words, in: try await current().boxes, exact: exact) else { throw Missing(words: words) }
                try await io.click(box.center)
                fresh = false
                try await io.pause(0.8)
            case .untick(let words):
                let seen = try await current()
                guard let box = ScreenText.find(words, in: seen.boxes) else { throw Missing(words: words) }
                // Its checkmark read as part of the line: ticked, and the box starts at the mark.
                let markRead = ScreenText.markBefore(ScreenText.normalized(words), in: ScreenText.normalized(box.text))
                switch markRead ? true : seen.ticked(box) {
                case true?:
                    try await io.click(box.center)
                    fresh = false
                    try await io.pause(0.8)
                    let after = try await current()
                    let still = ScreenText.find(words, in: after.boxes)
                    if let still, ScreenText.markBefore(ScreenText.normalized(words), in: ScreenText.normalized(still.text))
                        || (!markRead && after.ticked(box) == true) {
                        io.say("! “\(words)” is still ticked")
                    }
                case false?: break
                case nil: io.say("! couldn't see whether “\(words)” is ticked; left as macOS set it")
                }
            case .press(let key):
                try await io.key(key)
                fresh = false
                try await io.pause(0.4)
            case .type(let text):
                try await io.type(values.fill(text))
                fresh = false
                try await io.pause(0.4)
            case .wait(let seconds):
                try await io.pause(seconds)
            }
        }
    }
}

/// macOS's "Are you sure you want to shut down your computer now?" box, and the login screen, which ignores a shut-down
/// request (seen on a test VM, 2026-12-12: it stayed "stopping" with nothing on screen). After its own stop request
/// only, Sparehost answers what it reads: Shut Down when that button is there beside Restart (the box, or the login
/// screen's power menu); at the login screen, the power button at the top right, which opens that menu.
public enum ShutdownAnswer: Equatable {
    case click(CGPoint)
    case escape          // another menu is open over the login screen (its keyboard menu, 2026-12-13): closed first
    case nothing

    /// Seconds between two clicks on the power button: its menu can take a few seconds to show, and a second click
    /// before that closes it again (a test VM, 2026-12-13).
    public static let powerPatience: Double = 5

    /// The login screen's power button, x and y from 0 to 1 (1238, 14 of 1280 × 800 points, macOS 26).
    public static let powerButton = CGPoint(x: 0.967, y: 0.0175)

    public static func next(_ boxes: [ScreenTextBox]) -> ShutdownAnswer {
        if let shutDown = ScreenText.find("Shut Down", in: boxes), ScreenText.find("Restart", in: boxes) != nil {
            return .click(shutDown.center)
        }
        if isLoginScreen(boxes) {
            if ScreenText.contains("Input Sources", in: boxes) { return .escape }
            return .click(powerButton)
        }
        return .nothing
    }

    /// The login or lock screen: its password box, and no menu bar.
    public static func isLoginScreen(_ boxes: [ScreenTextBox]) -> Bool {
        (ScreenText.contains("Enter Password", in: boxes) || ScreenText.contains("password is required", in: boxes)
            || hasLockClock(boxes))
            && !FirstSetup.isDesktop(boxes)
    }

    /// The login and lock screens' large clock: a time alone, high up and near the middle. With a password typed in
    /// its field, "Enter Password" gives way to dots (2026-12-13), so the clock tells it.
    public static func hasLockClock(_ boxes: [ScreenTextBox]) -> Bool {
        boxes.contains { box in
            let text = box.text.trimmingCharacters(in: .whitespaces)
            guard text.range(of: #"^\d{1,2}:\d{2}$"#, options: .regularExpression) != nil else { return false }
            return box.rect.minY < 0.3 && box.rect.midX > 0.35 && box.rect.midX < 0.65
        }
    }
}
