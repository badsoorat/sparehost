import AppKit
import TerminalMacCore
import Darwin

@main
struct Entry {
    @MainActor static func main() {
        let command = CommandLine.arguments.dropFirst().first
        let guestMode = command == "guest" || (command == nil && Bundle.main.bundleIdentifier == "dev.terminal-mac.guest")
        if guestMode {
            do { try GuestGuard.requireVirtualMac() }
            catch { stderr("sparehost: \(error.localizedDescription)"); exit(1) }
        }
        // opened from Finder, the Dock or Launchpad (no command, no terminal), Sparehost sets up, starts or
        // shows the virtual Mac itself (SparehostApp.swift). Scripts and Terminal keep the command line.
        if !guestMode, FinderLaunch.applies(command: command) {
            NSApplication.shared.setActivationPolicy(.regular)
            let cli = CLI()
            Task { @MainActor in SparehostApp.shared.launchFromFinder(cli) }
            NSApplication.shared.run()
            return
        }
        if command == "__run" { _ = setsid() }
        let needsApplication = command == "__run" || guestMode
        if needsApplication { NSApplication.shared.setActivationPolicy(.accessory) }
        let cli = CLI()
        Task { @MainActor in
            do { try await cli.run(Array(CommandLine.arguments.dropFirst())); exit(0) }
            catch {
                stderr("sparehost: \(error.localizedDescription)")
                if guestMode {
                    let alert = NSAlert(); alert.messageText = "terminal-mac guest setup"
                    alert.informativeText = error.localizedDescription; alert.runModal()
                }
                exit(1)
            }
        }
        if needsApplication { NSApplication.shared.run() }
        else { CFRunLoopRun() }
    }
}
