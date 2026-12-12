import Foundation

/// Where a virtual Mac's screenshot comes from (1.0.2): Sparehost's own window while it is on screen (ViewPicture, the
/// picture the window already shows), otherwise the guest helper inside, otherwise a clear message.
///
/// Apple's private screenshot call is never used. On 2026-12-11 and 12 it stopped virtual Macs (an Apple assertion in
/// the VM process) whenever the screen view wasn't receiving pictures: no window (`sparehost start`), a window on
/// another Space or off screen, and once a window on screen while the guest sat at its lock screen.
public enum ScreenshotRule {
    /// Where the virtual Mac's screen view is now.
    public enum Screen: String, Equatable {
        /// In a window that is on screen (not minimised, hidden, covered or on another Space).
        case showing
        /// In a window that isn't on screen now.
        case notShowing
        /// In no window: another tab is in front, or it runs from `sparehost start` with no window.
        case noWindow
    }

    /// True when Sparehost's own window holds a current picture of that screen.
    public static func direct(_ screen: Screen) -> Bool {
        screen == .showing
    }

    /// What an agent is told when neither way can take the picture.
    public static func unavailable(_ name: String) -> String {
        "Can't take a screenshot of “\(name)” right now: its window isn't on screen, and the helper inside it isn't "
            + "running (it's probably at its login screen or still starting). Ask the user to bring its window on "
            + "screen, or to log in to it once."
    }
}
