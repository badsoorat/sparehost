import AppKit
import TerminalMacCore

// Machine ▸ Rename… and Delete…. Rename changes only the name its tab shows; the folder
// name stays its ID, so scripts and the command line keep working. Delete moves the virtual Mac's folder (its disk and
// everything in it) to the Trash, only while it is off.
@MainActor
enum MachineEditing {
    static func rename(_ name: String, on window: NSWindow?) {
        let library = MachineLibrary.shared
        guard let machine = library.machine(name) else { return }
        let alert = NSAlert()
        alert.messageText = "Rename “\(machine.title)”"
        alert.informativeText = "The name its tab shows. Leave it empty to show its system (“\(Machine(name: name, cpu: 1, memoryGiB: 1, diskGiB: 1, osVersion: machine.osVersion, os: machine.os).title)”)."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.stringValue = machine.displayName ?? ""
        field.placeholderString = machine.title
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let apply: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn, var saved = try? library.store.load(name) else { return }
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            saved.displayName = text.isEmpty ? nil : String(text.prefix(40))
            do { try library.store.save(saved) } catch { NSAlert(error: error).runModal() }
            library.reload()
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: apply) } else { apply(alert.runModal()) }
    }

    static func delete(_ name: String, on window: NSWindow?) {
        let library = MachineLibrary.shared
        guard let machine = library.machine(name), !library.state(name).isOn else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Move “\(machine.title)” to the Trash?"
        alert.informativeText = "Its disk and everything in it go to the Trash. Empty the Trash to free the space; until then you can put it back."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        let apply: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn, let directory = try? library.store.directory(name) else { return }
            guard !library.state(name).isOn else { return }
            do {
                // `sparehost create` in Terminal may be installing it now; its disk must not go from under it.
                if CLI.isRunning(directory) { throw Failure("It is still being set up. Stop that first.") }
                try FileManager.default.trashItem(at: directory, resultingItemURL: nil)
                stderr("delete: moved \(directory.path) to the Trash")
                for key in SparehostPrefs.defaults.dictionaryRepresentation().keys where key.hasPrefix("vm.\(name).") {
                    SparehostPrefs.defaults.removeObject(forKey: key)
                }
            } catch {
                let failed = NSAlert()
                failed.alertStyle = .warning
                failed.messageText = "“\(machine.title)” wasn't moved to the Trash"
                failed.informativeText = error.localizedDescription
                failed.runModal()
            }
            library.reload()
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: apply) } else { apply(alert.runModal()) }
    }
}
