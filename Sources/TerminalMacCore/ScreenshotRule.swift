import Foundation

/// Where a virtual Mac's screenshot comes from: the picture Sparehost's own screen view holds (ViewPicture), otherwise
/// the guest helper inside, otherwise a clear message.
///
/// 1.0.2.3: the view's picture is used wherever the view is, on screen or not. Apple's view keeps getting the virtual
/// Mac's frames in any window, even one never put on screen (a test VM, 2026-12-12), and a still screen sends no new
/// frame, so the last one stays right. 1.0.2 used it only while the window was on screen, so with the window on
/// another Space, minimised, hidden or behind others, or its tab not in front, a screenshot needed the helper inside.
/// A view in no window is moved to Sparehost's window that is never shown (backstage) first.
///
/// Apple's private screenshot call is never used. On 2026-12-11 and 12 it stopped virtual Macs (an Apple assertion in
/// the VM process) with no window (`sparehost start`), a window on another Space or off screen, and once a window on
/// screen while the guest sat at its lock screen.
public enum ScreenshotRule {
    /// Where the virtual Mac's screen view is now.
    public enum Screen: String, Equatable {
        /// In a window that is on screen (not minimised, hidden, covered or on another Space).
        case showing
        /// In a window that isn't on screen now.
        case notShowing
        /// In Sparehost's window that is never put on screen (1.0.2.3): from the start, and while its tab isn't in front.
        case backstage
        /// In no window (before it is moved backstage).
        case noWindow
    }

    /// True when Sparehost's own view holds a current picture of that screen: it is in a window, shown or not.
    public static func direct(_ screen: Screen) -> Bool {
        screen != .noWindow
    }

    /// What an agent is told when neither way can take the picture.
    public static func unavailable(_ name: String) -> String {
        "Can't take a screenshot of “\(name)” right now: Sparehost has no picture of its screen yet (it is probably "
            + "still starting), and the helper inside it isn't running. Try again in a few seconds; if it keeps "
            + "failing, ask the user to log in to it once."
    }
}
