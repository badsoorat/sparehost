// What Sparehost and Sparehost Companion (the small app inside the virtual Mac) agree on. The companion does what the
// guest helper (terminal-mac's signed release) can't: Sync clipboard and Make Sparehost passwordless
// (both are app settings, so the user never has to open a file in the virtual Mac).
import Foundation

public enum CompanionLink {
    /// Requests and replies, in the VM's control share: exchange/companion/ (inside: /Volumes/My Shared Files/control/companion).
    public static let folder = "companion"
    public static let appName = "Sparehost Companion.app"
    public static let bundleID = "io.github.badsoorat.sparehost.companion"
    /// Sparehost opens the companion with this, so it starts quietly (no "ready" alert: Sparehost's own window says it).
    public static let quietFlag = "--from-sparehost"
    /// Inside the VM: where the tools share appears.
    public static let guestTools = "/Volumes/My Shared Files/tools"
    /// In the companion's "state" answer (2026-12-10; companion build 3 and later): the virtual Mac's
    /// macOS as "major.minor.patch" ("14.8.0") and its build ("23J21"), so Sparehost can name the tab ("macOS Sonoma 14.8").
    /// Older companions leave both out. "build" in the same answer is the companion's own CFBundleVersion.
    public static let osVersionKey = "osVersion"
    public static let osBuildKey = "osBuild"
}
