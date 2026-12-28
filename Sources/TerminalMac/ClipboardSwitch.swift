import AppKit
import TerminalMacCore
import ClipboardSync

/// Turning Sync clipboard on or off. The toolbar, the menu, the Settings window and `sparehost set` all do it here, so it works
/// the same from each of them, on a running machine too.
@MainActor
enum ClipboardSwitch {
    /// `tell`: show a message here when Windows can't share its clipboard yet; the command line prints its own.
    static func set(_ on: Bool, machine name: String, tell: Bool = true) {
        SparehostPrefs.set(on, vm: name, "syncClipboard")
        guard let running = MachineLibrary.shared.running(name) else { return pass(on, to: name) }
        running.clipboard?.setOn(on)
        guard on else { return }
        // Sync needs Sparehost Companion inside. It is brought in now, whether or not a window shows the machine.
        if let windows = running as? WindowsRuntime {
            Task { @MainActor in
                guard let why = await windows.shareClipboard() else { return }
                windows.log("clipboard: not shared yet: \(why)")
                if tell { show(why, for: windows) }
            }
        } else if let mac = running as? MachineRuntime {
            Task { @MainActor in
                // One that was just started or is only quiet comes by itself.
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard let sync = mac.clipboard, sync.on, !sync.otherSideThere else { return }
                _ = await GuestSwitches.ready(mac.exchange, note: { _ in })
            }
        }
    }

    /// It runs in a `sparehost start` of its own: that process has its clipboard.
    private static func pass(_ on: Bool, to name: String) {
        guard let directory = try? MachineLibrary.shared.store.directory(name), CLI.isRunning(directory) else { return }
        Task { @MainActor in
            do {
                _ = try await Mailbox(directory.appendingPathComponent("host-control"))
                    .call(Request(action: "set", arguments: ["setting": "clipboard", "value": on ? "on" : "off"], timeout: 15))
            } catch { stderr("clipboard: “\(name)” didn't take the change: \(error.localizedDescription)") }
        }
    }

    private static func show(_ why: String, for windows: WindowsRuntime) {
        guard windows.clipboard?.on == true else { return }
        let own = MachineWindowController.containing(windows.name)
        // Its toolbar waits for the same answer while it shows the machine, and says so itself.
        if let own, own.window?.isVisible == true, own.selected == windows.name, !WindowsCompanionSetup.isIn(windows.directory) { return }
        guard let app = NSApp, let window = app.keyWindow ?? own?.window ?? app.windows.first(where: { $0.isVisible && $0.styleMask.contains(.titled) }),
              window.isVisible, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "The clipboard isn't shared with Windows yet"
        alert.informativeText = why.replacingOccurrences(of: ", then try again.", with: ", then turn Sync clipboard off and on.")
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }
}
