// macOS's first setup (Setup Assistant), done by Sparehost with no window (update 4, `sparehost setup NAME`).
//
// Sparehost looks at the virtual Mac's screen, reads its text with Apple's Vision framework (ScreenText), finds which
// setup screen it is by its title, and answers it the way a person would: clicks found by their words, a few keys, the
// account's details. A screen it doesn't know stops the setup with a clear message; nothing is typed blind.
//
// The answers follow Cirrus Labs' tested setup of macOS 26.6.2 (github.com/cirruslabs/macos-image-templates,
// templates/vanilla-tahoe.pkr.hcl, MIT licence), changed to click by words instead of counting Tab presses, and checked
// against photos of every macOS 26.6.2 setup screen. Choices made for the user: set up as new, no Apple Account
// (signing in is the user's own step later), no Location Services, no Screen Time, no Siri, no FileVault (a virtual
// Mac's disk is a file on the user's Mac, which has its own), updates only downloaded (no restart in the middle of an
// agent's work), and this Mac's own country and time zone.
import Foundation
import CoreGraphics
import Vision

// MARK: Reading the screen

/// One piece of text on the screen and where it is: x and y from 0 to 1, from the top-left corner (as NoPortDriver
/// clicks).
public struct ScreenTextBox: Equatable, Sendable {
    public let text: String
    public let rect: CGRect
    public init(_ text: String, _ rect: CGRect = .zero) { self.text = text; self.rect = rect }
    public var center: CGPoint { CGPoint(x: rect.midX, y: rect.midY) }
}

public enum ScreenText {
    /// Every line of text Vision finds in a picture of the screen.
    public static func read(_ image: CGImage) -> [ScreenTextBox] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let box = observation.boundingBox      // Vision's 0...1, from the bottom-left corner
            return ScreenTextBox(text, CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
        }
    }

    /// Lower case letters, digits and single spaces only: "Don't Use" and "Dont use" read the same.
    public static func normalized(_ text: String) -> String {
        let joined = text.lowercased().replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "\u{2019}", with: "")
        let kept = joined.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    /// The box whose text is `target`. Exact: the whole line is the target, allowing one stray character Vision
    /// sometimes adds ("Continuel"). Otherwise the line may also contain more words.
    public static func find(_ target: String, in boxes: [ScreenTextBox], exact: Bool = true) -> ScreenTextBox? {
        let want = normalized(target)
        guard !want.isEmpty else { return nil }
        if let hit = boxes.first(where: { normalized($0.text) == want }) { return hit }
        if let hit = boxes.first(where: {
            let line = normalized($0.text)
            return (line.hasPrefix(want) && line.count <= want.count + 1) || markBefore(want, in: line)
        }) { return hit }
        if exact { return nil }
        return boxes.first { normalized($0.text).contains(want) }
    }

    /// The line is a one-letter mark, then the target: a ticked box's checkmark that Vision reads as a letter
    /// ("V Share Mac Analytics with Apple", macOS 26.6.2, 2026-12-13).
    public static func markBefore(_ want: String, in line: String) -> Bool {
        guard line.hasSuffix(" " + want) else { return false }
        return line.dropLast(want.count + 1).count == 1
    }

    /// Whether some line contains this text.
    public static func contains(_ phrase: String, in boxes: [ScreenTextBox]) -> Bool {
        let want = normalized(phrase)
        return boxes.contains { normalized($0.text).contains(want) }
    }

    /// Whether some line, or a line with the one below it in the same paragraph (same left edge, next line down),
    /// contains this text: a box's question can wrap ("Are you sure you don't want to" / "use Location Services?",
    /// macOS 26.6.2).
    public static func containsWrapped(_ phrase: String, in boxes: [ScreenTextBox]) -> Bool {
        if contains(phrase, in: boxes) { return true }
        let want = normalized(phrase)
        for line in boxes where line.rect != .zero {
            let below = boxes.filter {
                $0.rect != .zero && abs($0.rect.minX - line.rect.minX) < 0.01
                    && $0.rect.minY > line.rect.minY && $0.rect.minY - line.rect.maxY < 0.02
            }.min { $0.rect.minY < $1.rect.minY }
            if let below, normalized(line.text + " " + below.text).contains(want) { return true }
        }
        return false
    }
}

// MARK: The setup screens

public enum FirstSetupAction: Equatable, Sendable {
    case click(String)          // a button or label, found by its words (the whole line)
    case clickWithin(String)    // a line that contains these words (a title, a long label)
    case press(String)          // a key as NoPortDriver names it: "return", "tab", "shift+tab", "cmd+a"
    case type(String)           // text; {fullName}, {account}, {password}, {country}, {city} are filled in
    case wait(Double)           // seconds
    case untick(String)         // the tick box of this label, clicked only if the picture shows it ticked
}

public struct FirstSetupScreen: Equatable, Sendable {
    public let id: String
    /// Words on this screen only; any one of them is enough.
    public let titles: [String]
    public let actions: [FirstSetupAction]
    /// How long the next screen may take to come (making the account takes about two minutes).
    public let patience: TimeInterval
    /// The desktop: setup is over.
    public let done: Bool

    public init(_ id: String, _ titles: [String], _ actions: [FirstSetupAction], patience: TimeInterval = 90,
                done: Bool = false) {
        self.id = id; self.titles = titles; self.actions = actions; self.patience = patience; self.done = done
    }

    public func matches(_ boxes: [ScreenTextBox]) -> Bool { titles.contains { ScreenText.containsWrapped($0, in: boxes) } }
}

public enum FirstSetup {
    /// The first screen, "hello" written by hand in many languages, has no text Vision reads reliably: before any
    /// screen is known, this key is pressed every `helloEvery` seconds.
    public static let helloKey = "space"
    public static let helloEvery: TimeInterval = 20
    /// A screen that is not on the list for this long stops the setup.
    public static let unknownLimit: TimeInterval = 120

    /// macOS 26 (Tahoe), checked on 26.6.2. Dialogs come before the screen they cover, which is still readable
    /// behind them.
    public static let macOS26: [FirstSetupScreen] = [
        FirstSetupScreen("desktop", ["Finder"], [], done: true),
        FirstSetupScreen("welcome", ["Get Started"], [.click("Get Started")], patience: 120),
        FirstSetupScreen("apple-account-skip", ["Are you sure you want to skip"], [.click("Skip")]),
        FirstSetupScreen("terms-confirm", ["have read and agree"], [.click("Agree")]),
        FirstSetupScreen("location-skip", ["don't want to use Location"], [.click("Don't Use")]),
        FirstSetupScreen("filevault-skip", ["Mac Data Will Not Be"], [.click("Continue")]),
        // Before "language": its title holds that word too.
        FirstSetupScreen("languages", ["Written and Spoken Languages"], [.click("Continue")]),
        FirstSetupScreen("language", ["Language"], [.click("English"), .press("return")], patience: 120),
        FirstSetupScreen("country", ["Select Your Country or Region"],
                         [.clickWithin("Select Your Country or Region"), .type("{country}"), .wait(1), .click("Continue")]),
        FirstSetupScreen("transfer", ["Transfer Your Data to"], [.click("Set up as new"), .click("Continue")]),
        FirstSetupScreen("accessibility", ["Accessibility features adapt"], [.click("Not Now")]),
        FirstSetupScreen("data-privacy", ["Data & Privacy"], [.click("Continue")], patience: 120),
        FirstSetupScreen("mac-account", ["Create a Mac Account"],
                         [.click("Full Name"), .press("cmd+a"), .type("{fullName}"), .press("tab"), .press("cmd+a"), .type("{account}"),
                          .press("tab"), .type("{password}"), .press("tab"), .type("{password}"), .click("Continue")],
                         patience: 300),
        FirstSetupScreen("apple-account", ["Sign In to Your Apple Account", "Sign In to Your Account"],
                         [.clickWithin("Other Sign-In Options"), .wait(3), .click("Sign In Later in Settings")]),
        FirstSetupScreen("terms", ["Terms and Conditions"], [.click("Agree")]),
        FirstSetupScreen("age-range", ["Age Range"], [.click("Adult")]),
        FirstSetupScreen("location", ["Enable Location Services"], [.click("Continue")]),
        FirstSetupScreen("time-zone", ["Select Your Time Zone"],
                         [.press("tab"), .press("tab"), .press("tab"), .type("{city}"), .press("return"), .wait(1),
                          .click("Continue")]),
        FirstSetupScreen("analytics", ["Share Mac Analytics"], [.untick("Share Mac Analytics with Apple"), .click("Continue")]),
        FirstSetupScreen("screen-time", ["Screen Time"], [.click("Set Up Later")]),
        FirstSetupScreen("siri", ["Enable Ask Siri", "Ask Siri"], [.clickWithin("Enable Ask Siri"), .click("Continue")]),
        FirstSetupScreen("filevault", ["Ready for FileVault"], [.click("Not Now")]),
        FirstSetupScreen("look", ["Choose Your Look"], [.click("Continue")]),
        FirstSetupScreen("updates", ["Update Mac Automatically"], [.click("Only Download Automatically")]),
    ]

    /// Which screen this is, or nil.
    public static func identify(_ boxes: [ScreenTextBox], in screens: [FirstSetupScreen] = macOS26) -> FirstSetupScreen? {
        if isDesktop(boxes) { return screens.first { $0.done } }
        return screens.first { !$0.done && $0.matches(boxes) }
    }

    /// The desktop's menu bar: Finder's menus in a row, or, with another app in front (a welcome window can open after
    /// setup), three or more words in the menu bar's place at the top left. Apple's setup screens show one there at
    /// most, their own app's name ("Language Chooser", 2026-12-12).
    public static func isDesktop(_ boxes: [ScreenTextBox]) -> Bool {
        if ["Finder", "File", "Edit", "View", "Go", "Window"].allSatisfy({ ScreenText.find($0, in: boxes) != nil }) { return true }
        let bar = boxes.filter { $0.rect != .zero && $0.rect.maxY < 0.045 && $0.rect.minX < 0.6 }
        return bar.count >= 3
    }

    /// The account and place the setup uses. The password is made here, kept in memory only, never logged, and
    /// removed again when the virtual Mac is made passwordless.
    public struct Values: Sendable {
        public var fullName: String
        public var account: String
        public var password: String
        public var country: String
        public var city: String

        public init(fullName: String, account: String, password: String = Values.newPassword(),
                    country: String = Values.hostCountry(), city: String = Values.hostCity()) {
            self.fullName = fullName; self.account = account; self.password = password
            self.country = country; self.city = city
        }

        public func fill(_ text: String) -> String {
            text.replacingOccurrences(of: "{fullName}", with: fullName)
                .replacingOccurrences(of: "{account}", with: account)
                .replacingOccurrences(of: "{password}", with: password)
                .replacingOccurrences(of: "{country}", with: country)
                .replacingOccurrences(of: "{city}", with: city)
        }

        /// What a log may show of a typed text: never the password.
        public func shown(_ text: String) -> String {
            text.contains("{password}") ? "(the temporary password)" : fill(text)
        }

        /// macOS's account name rule: lower case letters and digits, starting with a letter.
        public static func accountName(_ name: String) -> String {
            let kept = name.lowercased().unicodeScalars.filter { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
            let text = String(String.UnicodeScalarView(kept))
            guard let first = text.first, first.isLetter else { return "mac" + text }
            return text
        }

        /// 24 letters and digits, no look-alikes; typed by Sparehost only.
        public static func newPassword() -> String {
            let letters = Array("abcdefghjkmnpqrstuvwxyzABCDEFGHJKMNPQRSTUVWXYZ23456789")
            var generator = SystemRandomNumberGenerator()
            return String((0..<24).map { _ in letters[Int(generator.next(upperBound: UInt64(letters.count)))] })
        }

        /// This Mac's country, in English, as the setup's list names it.
        public static func hostCountry(_ locale: Locale = .current) -> String {
            let region: String?
            if #available(macOS 13, *) { region = locale.region?.identifier } else { region = locale.regionCode }
            guard let code = region else { return "United States" }
            return Locale(identifier: "en_US").localizedString(forRegionCode: code) ?? "United States"
        }

        /// The city in this Mac's time zone ("Asia/Kolkata" → "Kolkata").
        public static func hostCity(_ zone: TimeZone = .current) -> String {
            let city = zone.identifier.split(separator: "/").last.map(String.init) ?? "UTC"
            return city.replacingOccurrences(of: "_", with: " ")
        }
    }
}
