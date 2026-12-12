import AppKit
import Sparkle

// In-app updates with Sparkle, automatic or manual (Settings ▸ General ▸ Updates).
// Updates are GitHub releases of badsoorat/sparehost. Each carries appcast.xml (the version list) and an update signed
// with the update key, whose public half is SUPublicEDKey in Info.plist; Sparkle refuses anything else, and an update
// whose app isn't signed with the same certificate. Automatic updates install when Sparehost quits, and quitting shuts
// the virtual Macs down first, so nothing is swapped under a running one.
// Only the app opened from Finder runs the updater, never a `sparehost` command-line process.

@MainActor final class Updates: NSObject, SPUUpdaterDelegate, NSMenuItemValidation {
    static let shared = Updates()
    private(set) var controller: SPUStandardUpdaterController?
    var updater: SPUUpdater? { controller?.updater }

    func start() {
        guard controller == nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    }

    @objc func checkForUpdates(_ sender: Any?) { controller?.checkForUpdates(sender) }

    /// Check for Updates… is hidden when the updater doesn't run (a window opened by the command line), and greyed
    /// while Sparkle is already checking or installing.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.isHidden = controller == nil
        return controller?.updater.canCheckForUpdates ?? false
    }

    /// A test copy reads a local version list instead of GitHub's (updates still need the update key's signature).
    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        ProcessInfo.processInfo.environment["SPAREHOST_FEED_URL"]
    }

    /// The first start of a new version: what to show once ("Background tells the user"): the short list built into
    /// the app ("Whats New.txt", from release-notes/VERSION-short.md) and a link to the release page with the full notes.
    static func justUpdated() -> (title: String, text: String, link: (title: String, url: URL))? {
        let now = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let prefs = SparehostPrefs.defaults
        let before = prefs.string(forKey: "lastRunVersion")
        prefs.set(now, forKey: "lastRunVersion")
        // Only when the version went up: reinstalling an older copy is not an update.
        guard let before, before.compare(now, options: .numeric) == .orderedAscending else { return nil }
        stderr("updates: now \(now), was \(before)")
        let list = Bundle.main.url(forResource: "Whats New", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let lines = list.split(separator: "\n").compactMap { line in line.hasPrefix("- ") ? "• " + line.dropFirst(2) : nil }
        let page = URL(string: "https://github.com/badsoorat/sparehost/releases/tag/v\(now)")!
        return ("Sparehost is updated to \(now)", lines.joined(separator: "\n"), ("What's new in \(now)", page))
    }
}

/// A link in a window: blue, underlined, a pointing hand, opens the page in the browser (an alert's text can't hold
/// a working link).
@MainActor final class LinkButton: NSButton {
    private let url: URL
    init(_ title: String, url: URL) {
        self.url = url
        super.init(frame: .zero)
        isBordered = false
        attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
        ])
        setAccessibilityRole(.link)
        toolTip = url.absoluteString
        target = self
        action = #selector(openPage)
        sizeToFit()
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    @objc private func openPage() { NSWorkspace.shared.open(url) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
