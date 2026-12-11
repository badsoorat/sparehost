import Foundation

/// Which virtual Macs start again the next time Sparehost opens.
///
/// Quit runs twice. The first time, it asks the running virtual Macs to shut down and remembers them. When the last
/// one has stopped, Quit runs again with nothing running; that second time must keep the list. (Sparehost 1.0.0
/// cleared it there, so virtual Macs that were on at Quit stayed off at the next launch.)
public enum RestartOnLaunch {
    /// - Parameters:
    ///   - saved: the list remembered so far.
    ///   - running: the virtual Macs running as Quit is chosen.
    ///   - quitting: true when this is the second time round, after the first Quit shut them down.
    public static func afterQuit(saved: [String], running: [String], quitting: Bool) -> [String] {
        if quitting { return saved }
        return running
    }
}
