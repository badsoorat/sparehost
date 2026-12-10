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

    /// The first start of a new version: the words to show once ("Background tells the user").
    static func justUpdated() -> (String, String)? {
        let now = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let prefs = SparehostPrefs.defaults
        let before = prefs.string(forKey: "lastRunVersion")
        prefs.set(now, forKey: "lastRunVersion")
        // Only when the version went up: reinstalling an older copy is not an update.
        guard let before, before.compare(now, options: .numeric) == .orderedAscending else { return nil }
        stderr("updates: now \(now), was \(before)")
        return ("Sparehost is updated to \(now)",
                "What's new is on its release page: github.com/badsoorat/sparehost/releases")
    }
}
