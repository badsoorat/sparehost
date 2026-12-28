import AppKit
import Virtualization
import TerminalMacCore
import Darwin

// A finished build that installs on other Macs too. One app runs up to two virtual Macs, each in a tab (MachineLibrary,
// MachineWindowController), so the title bar becomes tabs.
//
// Opened by macOS (a double-click in Finder, the Dock, Launchpad or `open`), with no command and no terminal,
// Sparehost:
//   - reopens the windows and tabs from last time and starts the virtual Macs that were on at Quit (the first 2.0
//     launch starts "default", as 1.2 did); every virtual Mac this Mac still has room for gets an empty tab with the
//     New Virtual Mac form, so a fresh install opens with two empty tabs,
//     each leading the user to set one up;
//   - another Sparehost already open: brings that one forward and quits.
// Quit shuts every virtual Mac down, like a real Mac's Shut Down, and ends when the last has stopped. Closing a tab
// shuts its virtual Mac down. Menus follow Apple's layout: File, Edit, View, Machine, Window, Help.

enum FinderLaunch {
    /// Started by launchd with no command and no terminal: Finder, the Dock, Launchpad or `open`.
    /// Scripts and Terminal keep the command-line behaviour (help, or setup in the terminal).
    static func applies(command: String?) -> Bool {
        command == nil && getppid() == 1 && isatty(STDIN_FILENO) == 0
    }
}

@MainActor
final class SparehostApp: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    static let shared = SparehostApp()
    /// The first virtual Mac's folder name, from before 2.0.
    static let firstMachine = "default"

    private var cli: CLI?
    private var steps: [String: GuestStepsPanel] = [:]
    private var menuInstalled = false
    private var windowMenu: NSMenu?
    private var library: MachineLibrary { .shared }
    private var front: MachineWindowController? { MachineWindowController.front }
    /// Menu items for an iPhone or iPad in front (View, Virtual Machine): shown only then.
    static let phoneTag = 4_127, phoneAliasTag = 4_128
    /// Only an iPhone or iPad has these, or only an Android phone.
    static let applePhoneTag = 4_129, androidPhoneTag = 4_130
    private weak var phoneDevicesMenu: NSMenu?
    /// The front tab's virtual Mac; nil on Home (for what acts on a virtual Mac's screen: keys, clipboard, tabs).
    private var frontName: String? { front.flatMap { $0.onHome ? nil : $0.selected } }
    /// What the Virtual Mac menu acts on: the front tab's virtual Mac, or on Home the selected card (1.1.0: every
    /// command of a card's menu is in the menu bar too).
    private var targetName: String? { front.flatMap { $0.onHome ? $0.homeModel.selection : $0.selected } }

    // MARK: Opened from Finder

    func launchFromFinder(_ cli: CLI) {
        self.cli = cli
        installMenu()
        logTo(cli.store.root.appendingPathComponent("sparehost.log"))
        stderr("Sparehost \(sparehostVersion) opened from Finder (\(Date()))")
        guard VZVirtualMachine.isSupported else {
            fail("Sparehost can't run on this Mac", "It needs a Mac with Apple silicon (M1 or later) and macOS 14 or later.", quit: true); return
        }
        library.configure(store: cli.store, tools: cli.toolsURL, isApp: true, executable: cli.executableURL)
        guard library.claimApp() else {
            // Another Sparehost is open: it comes forward, this one leaves.
            Task { @MainActor in
                _ = try? await Mailbox(MachineLibrary.appControlURL(cli.store.root)).call(Request(action: "activate", timeout: 5))
                exit(0)
            }
            return
        }
        library.listen()
        library.reload()
        // A stopped download is deleted. Anything left from a setup that ended with Sparehost (or a crash) goes now.
        for item in InstallerCache(root: cli.store.root).removeStoppedDownloads() {
            stderr("Deleted a partly downloaded \(item.title) installer (\(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))).")
        }
        restoreWindows()
        Updates.shared.start()
        var link: (title: String, url: URL)?
        if let updated = Updates.justUpdated() {
            link = updated.link
            tellLater = tellLater.map { ($0.0, $0.1 + "\n\n" + updated.title + ":\n" + updated.text) } ?? (updated.title, updated.text)
        }
        if let said = SparehostCommand.atStart() {
            if let (title, text) = tellLater { tellLater = (title, text + "\n\n" + said) }
            else { tellLater = ("The sparehost command is ready", said) }
        }
        if let (title, text) = tellLater {
            tellLater = nil
            let alert = NSAlert(); alert.messageText = title; alert.informativeText = text
            if let link { alert.accessoryView = LinkButton(link.title, url: link.url) }
            // A sheet on a window, never a modal box: a modal box stops the app's main loop, so `sparehost start` and
            // every other command waited until someone clicked OK (2026-12-11, the test copy).
            func mainWindow() -> NSWindow? { NSApp.windows.first { $0.isVisible && $0.canBecomeMain } }
            if mainWindow() == nil { showSomeWindow() }
            if let window = mainWindow() { alert.beginSheetModal(for: window) }
        }
    }
    private var tellLater: (String, String)?

    /// Sparehost opens on Home. The virtual Macs that were on when Quit was chosen start again, each in its tab.
    private func restoreWindows() {
        let installed = Set(library.installed.map(\.name))
        let restart = library.restartOnLaunch.filter(installed.contains)
        let home = homeWindow()
        home.showWindow(nil)
        library.restartOnLaunch = []
        var places = MachineLibrary.maxRunning   // only macOS ones take one
        let again = restart.filter { name in
            guard library.state(name) == .stopped else { return false }
            if library.notMac(name) { return true }
            places -= 1
            return places >= 0
        }
        for name in again { home.start(name) }
        if let first = again.first { home.select(first) }   // the one in use at Quit comes back in front
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The window with Home, made again if it was closed.
    func homeWindow() -> MachineWindowController {
        MachineWindowController.home ?? MachineWindowController(tabs: [], home: true)
    }

    /// Two places are taken: Home asks which virtual Mac to shut down so `name` (or the setup `job`) can go; it then
    /// goes by itself.
    func askToFree(title: String, name: String? = nil, job: InstallJob? = nil, show: Bool = true) {
        let home = homeWindow()
        home.showWindow(nil)
        home.showHome()
        NSApp.activate(ignoringOtherApps: true)
        if let name { home.homeModel.selection = name }
        home.homeModel.askToFree(starting: title, name: name, job: job, show: show)
    }

    /// Starts a virtual Mac; a problem shows on its window. `done` runs either way. Its place is held from now, so
    /// nothing else takes it before it is running.
    func start(_ name: String, firstRun: Bool = false, done: @escaping () -> Void = {}) {
        library.reserve(name)
        Task { @MainActor in
            defer {
                library.unreserve(name)
                done()
                library.startWaiting()   // a start that failed frees its place again
            }
            do { try await library.start(name) }
            catch is CancellationError { return }   // shut down before it started
            catch { present(error, starting: name); return }
            guard let directory = try? library.store.directory(name) else { return }
            // agents see and use the virtual Mac through Sparehost itself (GuestDrive), so the helper's two
            // approvals inside it are only asked for when Apple's direct calls are missing on this Mac.
            let direct = library.notMac(name) || NoPortAPI.problems().isEmpty
            if !direct, firstRun || !FileManager.default.fileExists(atPath: TerminalViewer.readyMarker(directory).path), steps[name] == nil {
                steps[name] = GuestStepsPanel(directory: directory, title: library.title(name),
                                              near: MachineWindowController.containing(name)?.window) { [weak self] in self?.steps[name] = nil }
            }
        }
    }

    private func present(_ error: Error, starting name: String) {
        stderr("start \(name): \(error.localizedDescription)")
        let alert = NSAlert()
        alert.alertStyle = .warning
        if error is MachineLibrary.TooMany, library.isApp {
            askToFree(title: library.title(name), name: name)   // which one shuts down so this one can start
            return
        } else if error is MachineLibrary.TooMany {
            alert.messageText = "Two virtual Macs are already running"
            alert.informativeText = error.localizedDescription
        } else {
            alert.messageText = "“\(library.title(name))” didn't start"
            alert.informativeText = error.localizedDescription
        }
        if let window = MachineWindowController.containing(name)?.window, window.isVisible { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }

    /// Shows a virtual Mac: its tab while it runs; else its card on Home, or, with `start`, it starts in a new tab
    /// (two running already: Home asks which one to shut down first). Used by Home, the command line (`sparehost
    /// start`, `show`), the Window menu and setups that finish.
    func open(_ name: String, start: Bool, show: Bool) {
        installMenu()
        // `sparehost start` runs one virtual Mac in its own process, which ends with it: its window has no Home, so
        // nothing else can be started or made there.
        guard library.isApp else {
            let controller = MachineWindowController.containing(name) ?? MachineWindowController(tabs: [name])
            if show {
                NSApp.setActivationPolicy(.regular)
                controller.showWindow(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            return
        }
        let state = library.state(name)
        let controller = MachineWindowController.containing(name) ?? homeWindow()
        if show {
            NSApp.setActivationPolicy(.regular)
            controller.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        if start, state == .stopped {
            guard library.hasPlace(for: name) else { askToFree(title: library.title(name), name: name, show: show); return }
            controller.start(name)
            if show { controller.select(name) }   // Start from Home (show false) stays on Home; its tab is added behind
        } else if state.isOn {
            controller.add(name, select: show)
        } else if show {
            controller.showHome()
            controller.homeModel.selection = name
        }
    }

    /// The Dock icon, or a second copy of Sparehost opened: Home comes forward (made again if it was closed).
    func showSomeWindow() {
        NSApp.activate(ignoringOtherApps: true)
        guard library.isApp else { MachineWindowController.front?.showWindow(nil); return }
        homeWindow().showWindow(nil)
    }

    // MARK: Every window process

    /// The `sparehost start` process (one virtual Mac, no Dock icon) gets the same menu once it shows a window.
    func adoptForCommandLine() { installMenu() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showSomeWindow() }
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// A stopped download is deleted. A setup still running deletes its own as it is told to stop; this takes one
    /// that had failed and was waiting for Try Again.
    func applicationWillTerminate(_ notification: Notification) {
        guard library.isApp else { return }
        InstallerCache(root: library.store.root).removeStoppedDownloads()
    }

    /// Quit = shut every virtual Mac down, like a real Mac's Shut Down. Sparehost ends when the last one has stopped
    /// (MachineLibrary.didStop). They start again next time.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let jobs = library.installing
        if !jobs.isEmpty, !library.quitting {
            let alert = NSAlert()
            alert.messageText = "Stop setting up \(Self.list(jobs.map(\.title)).hasPrefix("“") ? Self.list(jobs.map(\.title)) : "“\(Self.list(jobs.map(\.title)))”")?"
            alert.informativeText = "What is already downloaded stays on this Mac. Next time, setting it up picks up where it stopped."
            alert.addButton(withTitle: "Keep Going")
            alert.addButton(withTitle: "Stop and Quit")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            for job in jobs { job.cancel() }
        }
        let on = library.runningMachines
        guard !on.isEmpty else {
            // Keep the tabs for next time: closing windows while the app ends must not save an empty layout.
            // When this is Quit's second time round (the last virtual Mac has just stopped), keep the restart list.
            if library.isApp {
                library.restartOnLaunch = RestartOnLaunch.afterQuit(saved: library.restartOnLaunch, running: [], quitting: library.quitting)
            }
            library.quitting = true
            return .terminateNow
        }
        let names = Self.list(on.map { library.title($0.name) })
        if library.quitting || on.contains(where: \.stopping) {
            let alert = NSAlert()
            alert.messageText = on.count == 1 ? "“\(names)” is still shutting down" : "\(names) are still shutting down"
            alert.informativeText = "Wait for \(on.count == 1 ? "it" : "them") to finish, or turn \(on.count == 1 ? "it" : "them") off now. Turning off loses anything unsaved inside."
            alert.addButton(withTitle: "Wait")
            alert.addButton(withTitle: "Turn Off Now")
            if alert.runModal() == .alertSecondButtonReturn {
                library.quitting = true
                for runtime in on { Task { @MainActor in await self.library.turnOff(runtime.name) } }
            }
            return .terminateCancel
        }
        if library.isApp { library.restartOnLaunch = RestartOnLaunch.afterQuit(saved: library.restartOnLaunch, running: on.map(\.name), quitting: false) }
        library.quitting = true
        var cannot: [RunningMachine] = []
        for runtime in on {
            do {
                library.captureThumbnail(runtime.name)   // its card shows the screen as it was at Quit
                try runtime.requestStop()
                // In case the virtual Mac asks something before it shuts down.
                if let controller = MachineWindowController.containing(runtime.name) {
                    controller.select(runtime.name); controller.showWindow(nil)
                }
            } catch { cannot.append(runtime) }
        }
        stderr("Quit: asked \(on.count - cannot.count) machine(s) to shut down.")
        if !cannot.isEmpty {
            let alert = NSAlert()
            let list = Self.list(cannot.map { library.title($0.name) })
            alert.messageText = "Turn off \(cannot.count == 1 ? "“\(list)”" : list)?"
            alert.informativeText = "It can't be asked to shut down right now (for example while it is paused or still starting). Turning it off loses anything unsaved inside it."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Turn Off")
            if alert.runModal() == .alertSecondButtonReturn {
                for runtime in cannot { Task { @MainActor in await self.library.turnOff(runtime.name) } }
            } else if cannot.count == on.count {
                library.quitting = false
            }
        }
        return .terminateCancel
    }

    static func list(_ names: [String]) -> String {
        names.count <= 1 ? names.joined() : names.dropLast().map { "“\($0)”" }.joined(separator: ", ") + " and “\(names.last!)”"
    }

    // MARK: Menus (Apple's order: app, File, Edit, View, Machine, Window, Help)

    private func installMenu() {
        guard !menuInstalled else { return }
        menuInstalled = true
        NSApp.delegate = self
        let main = NSMenu()

        let app = NSMenu(title: "Sparehost")
        app.addItem(item("About Sparehost", #selector(showAbout(_:)), symbol: "info.circle"))
        app.addItem(.separator())
        app.addItem(item("Settings…", #selector(showSettings(_:)), key: ",", symbol: "gearshape"))
        // Shown only once the updater runs (the app opened from Finder), see Updates.validateMenuItem.
        let check = NSMenuItem(title: "Check for Updates…", action: #selector(Updates.checkForUpdates(_:)), keyEquivalent: "")
        check.target = Updates.shared
        check.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
        app.addItem(check)
        app.addItem(.separator())
        let services = NSMenu(title: "Services")
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        NSApp.servicesMenu = services
        app.addItem(servicesItem)
        app.addItem(.separator())
        app.addItem(NSMenuItem(title: "Hide Sparehost", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        let others = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        app.addItem(others)
        app.addItem(NSMenuItem(title: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""))
        app.addItem(.separator())
        app.addItem(NSMenuItem(title: "Quit Sparehost", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        let file = NSMenu(title: "File")
        file.addItem(item("New Virtual Machine…", #selector(newVirtualMachine(_:)), key: "n", symbol: "plus"))
        file.addItem(.separator())
        file.addItem(item("Close Tab", #selector(closeTab(_:)), key: "w", symbol: "xmark"))

        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))

        let view = NSMenu(title: "View")
        // An iPhone or iPad in front: iPhone Mirroring's View menu, word for word, then Keep on Top. Hidden otherwise.
        for (title, action, key, mods, symbol) in [
            ("Home Screen", #selector(phoneHomeScreen(_:)), "1", NSEvent.ModifierFlags.command, "circle.grid.3x3.fill"),
            ("App Switcher", #selector(phoneAppSwitcher(_:)), "2", .command, "iphone.app.switcher"),
            ("Spotlight", #selector(phoneSpotlight(_:)), "3", .command, "magnifyingglass"),
            ("Back", #selector(phoneGoBack(_:)), "[", .command, "arrowtriangle.left"),
            ("-", #selector(phoneHomeScreen(_:)), "", .command, ""),
            ("Larger", #selector(phoneLarger(_:)), "+", .command, "plus.magnifyingglass"),
            ("Larger", #selector(phoneLarger(_:)), "=", .command, ""),   // Command-= too, the + key without Shift
            ("Actual Size", #selector(phoneActualSize(_:)), "0", .command, "iphone"),
            ("Smaller", #selector(phoneSmaller(_:)), "-", .command, "minus.magnifyingglass"),
            ("Keep on Top", #selector(phoneKeepOnTop(_:)), "t", [.command, .option], "pin"),
            ("-", #selector(phoneHomeScreen(_:)), "", .command, ""),
        ] {
            if title == "-" { let sep = NSMenuItem.separator(); sep.tag = Self.phoneTag; view.addItem(sep); continue }
            let entry = item(title, action, key: key, symbol: symbol.isEmpty ? nil : symbol)
            entry.keyEquivalentModifierMask = mods
            entry.tag = key == "=" ? Self.phoneAliasTag : title == "Spotlight" ? Self.applePhoneTag : title == "Back" ? Self.androidPhoneTag : Self.phoneTag
            entry.isHidden = key == "="
            view.addItem(entry)
        }
        view.addItem(NSMenuItem(title: "Hide Toolbar", action: #selector(NSWindow.toggleToolbarShown(_:)), keyEquivalent: ""))
        view.addItem(NSMenuItem(title: "Customize Toolbar…", action: #selector(NSWindow.runToolbarCustomizationPalette(_:)), keyEquivalent: ""))
        view.addItem(.separator())
        let sortMenu = NSMenu(title: "Sort By")
        for (index, (title, symbol)) in [("Last Used", "clock"), ("Name", "textformat"), ("Size", "internaldrive")].enumerated() {
            let entry = item(title, #selector(sortHome(_:)), symbol: symbol)
            entry.tag = index
            sortMenu.addItem(entry)
        }
        let sortItem = NSMenuItem(title: "Sort By", action: nil, keyEquivalent: "")
        sortItem.image = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: nil)
        sortItem.submenu = sortMenu
        view.addItem(sortItem)
        view.addItem(.separator())
        let full = NSMenuItem(title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.control, .command]
        view.addItem(full)

        let machine = NSMenu(title: "Virtual Machine")
        view.delegate = self
        machine.delegate = self
        // An iPhone or iPad in front: its own actions. Hidden otherwise.
        let lockItem = item("Lock", #selector(phoneLock(_:)), key: "l", symbol: "lock")
        let shotItem = item("Screenshot to Desktop", #selector(phoneScreenshot(_:)), key: "s", symbol: "camera")
        shotItem.keyEquivalentModifierMask = [.command, .shift]
        let devicesItem = NSMenuItem(title: "iPhone or iPad", action: nil, keyEquivalent: "")
        devicesItem.image = NSImage(systemSymbolName: "iphone", accessibilityDescription: nil)
        let devices = NSMenu(title: "iPhone or iPad")
        devices.delegate = self
        devicesItem.submenu = devices
        phoneDevicesMenu = devices
        let backItem = item("Back into Sparehost", #selector(phoneBack(_:)), symbol: "rectangle.stack")
        let phoneSep = NSMenuItem.separator()
        for entry in [lockItem, shotItem, devicesItem, backItem, phoneSep] { entry.tag = entry === devicesItem ? Self.applePhoneTag : Self.phoneTag; machine.addItem(entry) }
        let openItem = item("Open", #selector(openMachine(_:)), key: "o", symbol: "macwindow")
        machine.addItem(openItem)
        machine.addItem(.separator())
        for key in WindowToolbar.Key.allCases {
            let entry = item(["Desktop on the Left", "Desktop on the Right", "Mission Control"][key.rawValue], #selector(pressKey(_:)), symbol: key.symbol)
            entry.tag = key.rawValue
            machine.addItem(entry)
        }
        machine.addItem(.separator())
        // The toolbar's three switches are here too: a person can hide the toolbar or take a button out of it.
        machine.addItem(item("Sync Clipboard", #selector(toggleClipboard(_:)), symbol: "doc.on.clipboard"))
        machine.addItem(item("Microphone", #selector(toggleMicrophone(_:)), symbol: "mic"))
        machine.addItem(item("Share Camera", #selector(toggleCamera(_:)), symbol: "video"))
        machine.addItem(.separator())
        machine.addItem(item("Start", #selector(startMachine(_:)), symbol: "play"))
        machine.addItem(item("Shut Down…", #selector(shutDownMachine(_:)), symbol: "power"))
        machine.addItem(item("Turn Off…", #selector(turnOffMachine(_:)), symbol: "bolt.slash"))
        machine.addItem(.separator())
        machine.addItem(item("Settings for This Virtual Machine…", #selector(showMachineSettings(_:)), symbol: "gearshape"))
        machine.addItem(item("Rename…", #selector(renameMachine(_:)), symbol: "pencil"))
        machine.addItem(item("Show in Finder", #selector(showMachineInFinder(_:)), symbol: "folder"))
        machine.addItem(.separator())
        machine.addItem(item("Move to Trash…", #selector(deleteMachine(_:)), symbol: "trash"))

        let window = NSMenu(title: "Window")
        window.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        window.addItem(NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        window.addItem(.separator())
        let showHome = item("Home", #selector(showHome(_:)), key: "h", symbol: "house")
        showHome.keyEquivalentModifierMask = [.command, .shift]
        window.addItem(showHome)
        window.addItem(.separator())
        let previous = item("Show Previous Tab", #selector(showPreviousTab(_:)), key: "\t", symbol: "chevron.left")
        previous.keyEquivalentModifierMask = [.control, .shift]
        window.addItem(previous)
        let next = item("Show Next Tab", #selector(showNextTab(_:)), key: "\t", symbol: "chevron.right")
        next.keyEquivalentModifierMask = [.control]
        window.addItem(next)
        window.addItem(item("Move Tab to New Window", #selector(moveTabToNewWindow(_:)), symbol: "macwindow.badge.plus"))
        window.addItem(item("Merge All Windows", #selector(mergeAllWindows(_:)), symbol: "rectangle.on.rectangle"))
        window.addItem(.separator())
        window.addItem(NSMenuItem(title: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""))
        window.delegate = self
        windowMenu = window

        let help = NSMenu(title: "Help")
        help.addItem(item("Sparehost Help", #selector(showHelp(_:)), key: "?", symbol: "questionmark.circle"))

        // Every menu item has an icon (1.1.0): the standard ones get theirs here.
        let standard = ["Check for Updates…": "arrow.triangle.2.circlepath", "Services": "gearshape.2", "Hide Sparehost": "eye.slash",
                        "Hide Others": "eye.slash.circle", "Show All": "eye", "Quit Sparehost": "xmark.rectangle", "Undo": "arrow.uturn.backward",
                        "Redo": "arrow.uturn.forward", "Cut": "scissors", "Copy": "doc.on.doc", "Paste": "doc.on.clipboard",
                        "Select All": "checkmark.rectangle", "Hide Toolbar": "menubar.rectangle", "Customize Toolbar…": "slider.horizontal.3",
                        "Enter Full Screen": "arrow.up.left.and.arrow.down.right", "Minimize": "minus.rectangle", "Zoom": "plus.rectangle",
                        "Bring All to Front": "square.stack"]
        for menu in [app, file, edit, view, machine, window, help] {
            for entry in menu.items where entry.image == nil && !entry.isSeparatorItem {
                if let symbol = standard[entry.title] { entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            }
            let holder = NSMenuItem(title: menu.title, action: nil, keyEquivalent: ""); holder.submenu = menu; main.addItem(holder)
        }
        NSApp.mainMenu = main
        NSApp.windowsMenu = window
        NSApp.helpMenu = help
    }

    private func item(_ title: String, _ action: Selector, key: String = "", symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }

    /// Window menu: the virtual Macs that are off, to start ("Open “macOS Sonoma”"), as Home's cards do.
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === phoneDevicesMenu {
            menu.removeAllItems()
            guard let bar = front?.phoneShown?.view.bar else { return }
            for entry in bar.deviceMenu().items { entry.menu?.removeItem(entry); menu.addItem(entry) }
            return
        }
        // The phone's items show only while a phone is in front.
        let phone = front?.phoneShown != nil
        for entry in menu.items where entry.tag == Self.phoneTag || entry.tag == Self.phoneAliasTag {
            entry.isHidden = !phone || entry.tag == Self.phoneAliasTag
        }
        let android = front?.phoneShown?.view.bar.isAndroid == true
        for entry in menu.items where entry.tag == Self.applePhoneTag { entry.isHidden = !phone || android }
        for entry in menu.items where entry.tag == Self.androidPhoneTag { entry.isHidden = !phone || !android }
        guard menu === windowMenu, library.isApp else { return }
        for old in menu.items where old.representedObject is String && old.action == #selector(openClosedMachine(_:)) { menu.removeItem(old) }
        while menu.items.last?.isSeparatorItem == true, menu.items.last?.tag == 77 { menu.removeItem(at: menu.items.count - 1) }
        let closed = library.installed.filter { MachineWindowController.containing($0.name) == nil }
        guard !closed.isEmpty, let index = menu.items.firstIndex(where: { $0.action == #selector(NSApplication.arrangeInFront(_:)) }) else { return }
        var at = index + 1
        let separator = NSMenuItem.separator(); separator.tag = 77
        menu.insertItem(separator, at: at); at += 1
        for machine in closed {
            let entry = item("Open “\(machine.title)”", #selector(openClosedMachine(_:)))
            entry.image = SystemMark.menuImage(machine.guest)   // the same mark as its card
            entry.representedObject = machine.name
            menu.insertItem(entry, at: at); at += 1
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let name = targetName
        let state = name.map { library.state($0) }
        let runtime = name.flatMap { library.running($0) }
        let title = name.map { library.title($0) } ?? "This Virtual Machine"
        let isMachine = name != nil
        switch item.action {
        case #selector(phoneHomeScreen(_:)), #selector(phoneAppSwitcher(_:)), #selector(phoneSpotlight(_:)), #selector(phoneLock(_:)),
             #selector(phoneScreenshot(_:)), #selector(phoneGoBack(_:)):
            return front?.phoneShown?.stateName == "running"
        case #selector(phoneKeepOnTop(_:)):
            item.state = phoneBar?.keepOnTop == true ? .on : .off
            return front?.phoneAlone != nil && front?.window?.styleMask.contains(.fullScreen) == false
        case #selector(phoneBack(_:)): return front?.phoneAlone != nil
        case #selector(phoneLarger(_:)), #selector(phoneSmaller(_:)):
            guard let front, let phone = front.phoneAlone else { return false }
            return front.canSetPhoneSize(MachineWindowController.phoneSizeStep(phone.name) + (item.action == #selector(phoneLarger(_:)) ? 1 : -1))
        case #selector(phoneActualSize(_:)):
            guard let front, let phone = front.phoneAlone else { return false }
            item.state = MachineWindowController.phoneSizeStep(phone.name) == 0 ? .on : .off
            return front.canSetPhoneSize(0)
        case #selector(newVirtualMachine(_:)), #selector(showHome(_:)):
            return library.isApp   // only disk space limits how many; the form says if it's short
        case #selector(closeTab(_:)):
            item.title = front?.onHome == true ? "Close Window" : "Close Tab"
            return front != nil
        case #selector(pressKey(_:)): return frontName.flatMap { library.runtimes[$0] } != nil
        case #selector(toggleClipboard(_:)):
            let clipboard = frontName.flatMap { library.running($0)?.clipboard }
            item.state = clipboard?.on == true ? .on : .off
            return clipboard != nil
        case #selector(toggleMicrophone(_:)):
            let mic = front?.onHome == false ? front?.bar.mic : nil
            item.state = mic?.isMuted() == false ? .on : .off
            return mic != nil
        case #selector(toggleCamera(_:)):
            let camera = front?.onHome == false ? front?.bar.camera : nil
            item.state = camera?.isOn() == true ? .on : .off
            return camera != nil
        case #selector(openMachine(_:)):
            item.title = isMachine ? "Open “\(title)”" : "Open"
            return isMachine && state != .installing && !library.isWaiting(name ?? "")
        case #selector(showMachineInFinder(_:)): return isMachine
        case #selector(sortHome(_:)):
            item.state = front?.homeModel.sort == HomeModel.Sort.allCases[item.tag] ? .on : .off
            return front?.onHome == true
        case #selector(startMachine(_:)):
            item.title = "Start “\(title)”"
            return state == .stopped
        case #selector(shutDownMachine(_:)):
            item.title = "Shut Down “\(title)”…"
            return runtime != nil && runtime?.stopping == false
        case #selector(turnOffMachine(_:)):
            item.title = "Turn Off “\(title)”…"
            return runtime != nil
        case #selector(showMachineSettings(_:)):
            item.title = "Settings for “\(title)”…"
            return isMachine
        case #selector(renameMachine(_:)): return isMachine
        case #selector(deleteMachine(_:)): return state == .stopped || (state == .notInstalled && library.installs[name ?? ""] == nil)
        case #selector(moveTabToNewWindow(_:)): return frontName != nil && ((front?.tabs.count ?? 0) > 1 || front?.hasHome == true)
        case #selector(mergeAllWindows(_:)): return MachineWindowController.all.count > 1
        case #selector(showNextTab(_:)), #selector(showPreviousTab(_:)):
            return (front?.tabs.count ?? 0) + (front?.hasHome == true ? 1 : 0) > 1
        default: return true
        }
    }

    // MARK: Menu commands

    /// File ▸ New Virtual Mac… and Home's New card: the form, as a sheet over Home.
    @objc func newVirtualMachine(_ sender: Any?) {
        let home = homeWindow()
        home.showWindow(nil)
        home.showHome()
        NSApp.activate(ignoringOtherApps: true)
        home.homeModel.newVirtualMachine()
    }
    /// A download whose Microsoft link ran out: Microsoft's page again, for a new one.
    func newWindowsLink(for title: String, then use: @escaping (WindowsLink) -> Void) {
        let home = homeWindow()
        home.showWindow(nil)
        home.showHome()
        home.homeModel.getWindows(use)
    }
    @objc func showHome(_ sender: Any?) {
        let home = homeWindow()
        home.showHome()
        home.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc func closeTab(_ sender: Any?) { if let front { front.closeTab(front.selected) } }
    @objc func pressKey(_ sender: NSMenuItem) {
        guard let key = WindowToolbar.Key(rawValue: sender.tag) else { return }
        front?.bar.press(key)
    }
    @objc func toggleClipboard(_ sender: Any?) {
        guard let name = frontName, let sync = library.running(name)?.clipboard else { return }
        ClipboardSwitch.set(!sync.on, machine: name)
        front?.refresh()
    }
    @objc func toggleMicrophone(_ sender: Any?) { front?.bar.toggleMic() }
    @objc func toggleCamera(_ sender: Any?) { front?.bar.toggleCamera() }
    @objc func startMachine(_ sender: Any?) {
        guard let front, let name = targetName else { return }
        if front.onHome { front.homeModel.start(name) } else { open(name, start: true, show: true) }
    }
    @objc func shutDownMachine(_ sender: Any?) {
        guard let front, let name = targetName else { return }
        if front.onHome { front.homeModel.shutDown(name) } else { front.shutDownKeepingTab(name) }
    }
    @objc func openMachine(_ sender: Any?) { if let front, let name = targetName { front.homeModel.open(name) } }
    @objc func showMachineInFinder(_ sender: Any?) { if let front, let name = targetName { front.homeModel.showInFinder(name) } }
    @objc func sortHome(_ sender: NSMenuItem) { front?.homeModel.sort = HomeModel.Sort.allCases[sender.tag] }
    @objc func turnOffMachine(_ sender: Any?) {
        guard let front, let window = front.window, let name = targetName else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Turn off “\(library.title(name))”?"
        alert.informativeText = "Like holding the power button: anything unsaved inside it is lost."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Turn Off")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            Task { @MainActor in await MachineLibrary.shared.turnOff(name) }
        }
    }
    @objc func renameMachine(_ sender: Any?) { if let front, let name = targetName { MachineEditing.rename(name, on: front.window) } }
    @objc func deleteMachine(_ sender: Any?) { if let front, let name = targetName { MachineEditing.delete(name, on: front.window) } }
    @objc func moveTabToNewWindow(_ sender: Any?) { if let front, let name = frontName { front.moveToNewWindow(name) } }
    @objc func mergeAllWindows(_ sender: Any?) { front?.mergeAll() }

    // MARK: iPhone and iPad (View and Virtual Machine menus)

    private var phoneBar: IOSBarModel? { front?.phoneShown?.view.bar }
    @objc func phoneHomeScreen(_ sender: Any?) { phoneBar?.home() }
    @objc func phoneAppSwitcher(_ sender: Any?) { phoneBar?.appSwitcher() }
    @objc func phoneGoBack(_ sender: Any?) { phoneBar?.back() }
    @objc func phoneSpotlight(_ sender: Any?) { phoneBar?.spotlight() }
    @objc func phoneLock(_ sender: Any?) { phoneBar?.lock() }
    @objc func phoneScreenshot(_ sender: Any?) { phoneBar?.screenshot() }
    @objc func phoneKeepOnTop(_ sender: Any?) { if let bar = phoneBar { bar.setKeepOnTop(!bar.keepOnTop) } }
    @objc func phoneBack(_ sender: Any?) { phoneBar?.backIntoSparehost() }
    @objc func phoneLarger(_ sender: Any?) { phoneSize(+1) }
    @objc func phoneSmaller(_ sender: Any?) { phoneSize(-1) }
    @objc func phoneActualSize(_ sender: Any?) { front?.setPhoneSize(0) }
    private func phoneSize(_ delta: Int) {
        guard let front, let phone = front.phoneAlone else { return }
        front.setPhoneSize(MachineWindowController.phoneSizeStep(phone.name) + delta)
    }
    @objc func showNextTab(_ sender: Any?) { front?.selectNext(1) }
    @objc func showPreviousTab(_ sender: Any?) { front?.selectNext(-1) }
    @objc func openClosedMachine(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        open(name, start: true, show: true)
    }

    @objc func showSettings(_ sender: Any?) { SettingsWindow.show() }
    /// A virtual Mac's own settings: the Settings window, on it.
    @objc func showMachineSettings(_ sender: Any?) {
        guard let name = targetName else { return }
        SettingsWindow.show(machine: name)
    }

    @objc func showHelp(_ sender: Any?) {
        let readMe = appBundle.resourceURL?.appendingPathComponent("Read Me.txt")
        if let readMe, FileManager.default.fileExists(atPath: readMe.path) { NSWorkspace.shared.open(readMe); return }
        let alert = NSAlert()
        alert.messageText = "Sparehost Help isn't in this copy"
        alert.informativeText = "This build has no Read Me inside it. The Read Me next to Sparehost in its disk image explains how it works."
        alert.runModal()
    }

    @objc func showAbout(_ sender: Any?) {
        let credits = NSAttributedString(string: "Virtual machines in tabs, for you and for AI agents.\nMade from terminal-mac \(appVersion) by Govijr (MIT licence). Updates by Sparkle, Windows by QEMU (GPL 2).\ngithub.com/badsoorat/sparehost",
                                         attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "Sparehost", .applicationVersion: sparehostVersion,
                                                     .version: "", .credits: credits])
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: Helpers

    /// When opened from Finder there is no terminal: messages go to a log file instead of nowhere.
    private func logTo(_ url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        dup2(fd, STDERR_FILENO); dup2(fd, STDOUT_FILENO); close(fd)
    }

    /// An alert whose title names the problem (Apple: "the alert's title says what happened").
    private func fail(_ title: String, _ message: String, quit: Bool) {
        stderr("Sparehost: \(title). \(message)")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        if quit { exit(1) }
    }
}

var sparehostVersion: String { appBundle.object(forInfoDictionaryKey: "SparehostVersion") as? String ?? "dev" }

/// The sparehost command, added by itself when Sparehost starts, shown in
/// Settings ▸ General. The links are CommandLineTool (TerminalMacCore/CommandLineTool.swift, with its tests).
/// Only the real home folder: a test copy has none unless SPAREHOST_COMMAND_HOME names a throwaway one.
@MainActor enum SparehostCommand {
    enum Status { case installed, notInstalled, otherCopy, someoneElses, notFromHere }

    static var tool: CommandLineTool? {
        let env = ProcessInfo.processInfo.environment
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        if let test = env["SPAREHOST_COMMAND_HOME"] { return CommandLineTool(executable: executable, home: URL(fileURLWithPath: test)) }
        guard MachineLibrary.shared.store.isDefault, env["SPAREHOST_DEFAULTS"] == nil else { return nil }
        return CommandLineTool(executable: executable, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    /// Adds the command unless the user removed it; the words to show the first time it is added.
    static func atStart() -> String? {
        guard let tool, !SparehostPrefs.defaults.bool(forKey: "commandRemoved") else { return nil }
        let result = tool.installAtStart()
        stderr("command: \(result) (\(tool.display(tool.sparehost)))")
        guard result == .installed, !SparehostPrefs.defaults.bool(forKey: "toldAboutCommand") else { return nil }
        SparehostPrefs.defaults.set(true, forKey: "toldAboutCommand")
        return "Terminal, scripts and AI agents can now use the sparehost command to start and drive your virtual machines. You can remove it in Settings ▸ General."
    }

    static var status: Status? {
        guard let tool else { return nil }
        if tool.runsFromTemporaryPlace { return .notFromHere }
        switch tool.state(tool.sparehost) {
        case .here: return .installed
        case .missing: return .notInstalled
        case .sparehost: return .otherCopy
        case .foreign, .terminalMac: return .someoneElses
        }
    }

    static func install() throws {
        guard let tool else { return }
        _ = try tool.installSparehost()
        SparehostPrefs.defaults.set(false, forKey: "commandRemoved")
    }

    /// Removed by the user: not added again on the next start.
    static func remove() throws {
        guard let tool else { return }
        try tool.removeSparehost()
        SparehostPrefs.defaults.set(true, forKey: "commandRemoved")
    }
}

// MARK: - Setup window (first run from Finder)

// MARK: - Finish setup inside the virtual Mac

/// Shown once the virtual Mac first starts, until its helper is installed and allowed (or the person says Later).
/// The same three steps `sparehost up` prints in a terminal.
@MainActor
final class GuestStepsPanel: NSObject {
    private let panel: NSPanel
    private let status = NSTextField(labelWithString: "Waiting for the virtual Mac…")
    private let exchange: URL
    private let marker: URL
    private let onClose: () -> Void
    private var timer: Timer?
    private var asking = false

    init(directory: URL, title: String, near window: NSWindow?, onClose: @escaping () -> Void) {
        exchange = directory.appendingPathComponent("exchange")
        marker = TerminalViewer.readyMarker(directory)
        self.onClose = onClose
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 220), styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.title = "Finish Setup: \(title)"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true   // 2.0: only while Sparehost is in front
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false

        let heading = NSTextField(labelWithString: "Finish inside the virtual Mac")
        heading.font = .boldSystemFont(ofSize: 13)
        let steps = NSTextField(wrappingLabelWithString: """
        1. In the Sparehost window, finish macOS setup and sign in.
        2. In the virtual Mac, open Finder, choose Go ▸ Go to Folder, type /Volumes/My Shared Files/tools and open TerminalMacGuest.
        3. Use its two buttons to allow Screen Recording and Accessibility.
        """)
        steps.font = .systemFont(ofSize: 12)
        steps.isSelectable = true
        steps.preferredMaxLayoutWidth = 320
        let why = NSTextField(wrappingLabelWithString: "This lets AI agents (like Claude) see and use the virtual Mac. You can do it later.")
        why.font = .systemFont(ofSize: 11); why.textColor = .secondaryLabelColor; why.preferredMaxLayoutWidth = 320
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor
        let later = NSButton(title: "Later", target: nil, action: nil)
        later.bezelStyle = .push
        let row = NSStackView()
        row.orientation = .horizontal
        row.setViews([status], in: .leading)
        row.setViews([later], in: .trailing)
        let all = NSStackView(views: [heading, steps, why, row])
        all.orientation = .vertical; all.alignment = .leading; all.spacing = 10
        all.translatesAutoresizingMaskIntoConstraints = false
        row.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(all)
        NSLayoutConstraint.activate([all.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
                                     all.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
                                     all.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
                                     all.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
                                     row.widthAnchor.constraint(equalTo: all.widthAnchor)])
        panel.contentView = content
        later.target = self; later.action = #selector(close)

        // Top right of the screen the virtual Mac's window is on.
        if let screen = window?.screen ?? NSScreen.main {
            let size = panel.frame.size, area = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: area.maxX - size.width - 20, y: area.maxY - size.height - 20))
        }
        panel.orderFrontRegardless()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    private func check() {
        guard !asking else { return }
        asking = true
        Task { @MainActor in
            defer { asking = false }
            let values = try? await Mailbox(exchange).call(Request(action: "status", timeout: 2)).values
            switch GuestReadiness(values) {
            case .unavailable: status.stringValue = "Waiting for TerminalMacGuest…"
            case .permissions: status.stringValue = "Connected. Waiting for the two approvals…"
            case .ready:
                timer?.invalidate(); timer = nil
                FileManager.default.createFile(atPath: marker.path, contents: nil, attributes: [.posixPermissions: 0o600])
                status.stringValue = "✓ All set."
                stderr("Your virtual Mac is ready.")
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                close()
            }
        }
    }

    @objc private func close() {
        timer?.invalidate(); timer = nil
        panel.orderOut(nil)
        onClose()
    }
}
