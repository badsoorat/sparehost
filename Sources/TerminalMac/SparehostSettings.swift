// Sparehost ▸ Settings… (⌘,): General, Updates, Installers, and each virtual Mac's own switches. Three of those change
// the virtual Mac itself (Make it passwordless, Keep it unlocked, Keep it awake: GuestSwitches.swift), so the user never
// has to open a file in it. That work happens inside the virtual Mac, in Sparehost Companion; Sparehost opens the
// companion there by itself the first time it is needed (Companion.open), through the guest helper.
// Every switch here also has a command (`sparehost settings`, `sparehost set`: SettingsCommands.swift), so an agent can
// read and change them with no window.
import AppKit
import SwiftUI
import TerminalMacCore
import ClipboardSync

// MARK: - Sparehost Companion, seen from Sparehost

@MainActor
enum Companion {
    static func box(_ exchange: URL) -> Mailbox? { try? Mailbox(exchange.appendingPathComponent(CompanionLink.folder), create: true) }

    /// The companion's answer, or nil when it isn't running in the virtual Mac.
    static func state(_ exchange: URL) async -> [String: String]? {
        guard let box = box(exchange) else { return nil }
        return try? await box.call(Request(action: "state", timeout: 5)).values   // 1.0.2 reads a few macOS settings
    }

    /// Whether the guest helper answers: false while the virtual Mac is starting or at its login screen.
    static func helperAnswers(_ exchange: URL) async -> Bool {
        guard let helper = try? Mailbox(exchange) else { return false }
        return (try? await helper.call(Request(action: "status", timeout: 3))) != nil
    }

    enum Outcome { case running, loginScreen, failed }

    /// Opens Sparehost Companion inside the virtual Mac, the way a person would, with Sparehost's own keyboard: Spotlight,
    /// Terminal, a new window (so nothing is typed into a program already running there), one `open` command, then the
    /// window closes itself. Nothing secret is typed. Then waits for the companion to answer.
    @MainActor private static var opening: Set<String> = []

    @MainActor static func open(_ exchange: URL) async -> Outcome {
        if await state(exchange) != nil { return .running }
        // One at a time per virtual Mac: the window's switch and a command can both ask at once, and two sets of keys
        // typed together would garble the command. A second caller waits for the first one's result.
        let key = exchange.path
        if opening.contains(key) {
            for _ in 0..<90 where opening.contains(key) { try? await Task.sleep(nanoseconds: 500_000_000) }
            return await state(exchange) != nil ? .running : .failed
        }
        opening.insert(key)
        defer { opening.remove(key) }
        // The guest helper runs only in a logged-in desktop, so its answer is the sign that it's safe to type: at the
        // login screen the keys would go into the password field (and lock the account after a few tries).
        guard await helperAnswers(exchange) else { return .loginScreen }
        // The keys go in with Sparehost's own keyboard (GuestActions: host-control, "drive"), which needs no permission
        // inside the virtual Mac; the helper types them only if that can't (its typing needs Accessibility there).
        let machineDirectory = exchange.deletingLastPathComponent()
        let name = machineDirectory.lastPathComponent
        func send(_ action: String, _ arguments: [String: String], pause: Double) async throws {
            _ = try await GuestActions.call(Request(action: action, arguments: arguments, timeout: 5), directory: machineDirectory, name: name)
            try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
        }
        let app = "\(CompanionLink.guestTools)/\(CompanionLink.appName)"
        do {
            stderr("companion: opening it in the virtual Mac")
            try await send("key", ["key": "escape"], pause: 0.3)
            try await send("key", ["key": "cmd+space"], pause: 0.8)
            try await send("type", ["text": "Terminal"], pause: 1.0)
            try await send("key", ["key": "return"], pause: 2.5)
            try await send("key", ["key": "cmd+n"], pause: 1.5)
            try await send("type", ["text": "open \"\(app)\" --args \(CompanionLink.quietFlag); exit"], pause: 0.3)
            try await send("key", ["key": "return"], pause: 1)
        } catch {
            stderr("companion: the guest helper did not take the keys: \(error.localizedDescription)")
            return .failed
        }
        for _ in 0..<40 {
            if await state(exchange) != nil { stderr("companion: running"); return .running }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        stderr("companion: did not answer after opening")
        return .failed
    }

    static let byHand = "In the virtual Mac, open Finder, choose Go ▸ Go to Folder, type /Volumes/My Shared Files/tools and open Sparehost Companion."
}

// MARK: - The Settings window

// One Settings window with tabs, General | <virtual Mac 1> | <virtual Mac 2>, Apple's
// toolbar-style tab view with grouped forms. Each virtual Mac has its own switches (vm.<name>.…). A switch that needs
// the virtual Mac running is dimmed with the reason, instead of an alert.

@MainActor
final class MachineSettingsModel: ObservableObject {
    let name: String
    @Published var title = ""
    @Published var version: String?
    @Published var isOn = false
    @Published var syncClipboard = false
    @Published var follow = true
    @Published var sharp = true
    @Published var memory = ""
    @Published var cores = ""
    @Published var disk = ""
    /// The three switches Sparehost Companion changes inside the virtual Mac (GuestSwitches), as it last said.
    @Published var guest = GuestSwitches.State()
    /// nil: it isn't running, or its companion can't be asked yet (guestNote says why).
    @Published var guestKnown = false
    @Published var guestNote = ""
    /// The switch being changed, and what happened last (one line per step), under that switch.
    @Published var working: GuestSwitches.Name?
    @Published var outcome: [GuestSwitches.Name: String] = [:]
    weak var window: NSWindow?
    private var library: MachineLibrary { .shared }

    init(name: String) { self.name = name; reload() }

    func reload() {
        guard let machine = library.machine(name) else { return }
        title = machine.title
        version = machine.versionTitle
        isOn = library.runtimes[name] != nil
        syncClipboard = SparehostPrefs.bool(vm: name, "syncClipboard", default: false)
        follow = SparehostPrefs.bool(vm: name, "followWindow", default: true)
        sharp = machine.displayScale == 2
        memory = "\(machine.memoryGiB) GB"
        cores = "\(machine.cpu)"
        disk = "Up to \(machine.diskGiB) GB"
        if working == nil { checkGuest() }
    }

    func setSyncClipboard(_ on: Bool) {
        SparehostPrefs.set(on, vm: name, "syncClipboard")
        library.runtimes[name]?.clipboard?.setOn(on)
        syncClipboard = on
        MachineWindowController.containing(name)?.refresh()
    }

    func setFollow(_ on: Bool) {
        SparehostPrefs.set(on, vm: name, "followWindow")
        follow = on
        MachineWindowController.containing(name)?.refresh()
    }

    /// 2x (Retina) or 1x: applies at the next start, so only while it is off.
    func setSharp(_ on: Bool) {
        guard !isOn, var machine = try? library.store.load(name) else { return }
        machine.scale = on ? 2 : 1
        try? library.store.save(machine)
        library.reload()
        sharp = on
    }

    /// The switches show what the virtual Mac really is: its companion is asked.
    func checkGuest() {
        guard let runtime = library.runtimes[name] else {
            guestKnown = false
            guestNote = "Start “\(title)” to change these."
            return
        }
        Task { @MainActor in
            if let state = await GuestSwitches.state(runtime.exchange) {
                guest = state
                guestKnown = true
                guestNote = ""
            } else if await Companion.helperAnswers(runtime.exchange) {
                guestKnown = false
                guestNote = "Turning one on also opens Sparehost Companion inside it, once."
            } else {
                guestKnown = false
                guestNote = "It's at its login screen or still starting. Log in there once; after that these can change it."
            }
        }
    }

    /// What a switch says under its title.
    func note(_ switchName: GuestSwitches.Name) -> String {
        if working == switchName, let text = outcome[switchName] { return text }
        if let text = outcome[switchName] { return text }
        if !guestKnown, !guestNote.isEmpty { return guestNote }
        return (guestKnown && guest.isOn(switchName) ? "On. " : "") + GuestSwitches.detail(switchName, guestKnown ? guest : nil)
    }

    /// Keep it unlocked is only for a virtual Mac that has a password.
    func canChange(_ switchName: GuestSwitches.Name) -> Bool {
        guard isOn, working == nil else { return false }
        if switchName == .unlocked, guestKnown, !guest.hasPassword { return false }
        return true
    }

    /// Turns one of the three on or off. The work happens inside the virtual Mac, in Sparehost Companion; a password is
    /// asked only when it has one (and a new one when passwordless turns off).
    func set(_ switchName: GuestSwitches.Name, _ turnOn: Bool) {
        guard let runtime = library.runtimes[name], working == nil else { return }
        let exchange = runtime.exchange
        working = switchName
        outcome[switchName] = "Checking the virtual Mac…"
        Task { @MainActor in
            defer { working = nil }
            let state: GuestSwitches.State
            switch await GuestSwitches.ready(exchange, note: { self.outcome[switchName] = $0 }) {
            case .ready(let ready): state = ready
            case .loginScreen: outcome[switchName] = "It's at its login screen or still starting. Log in there once, then turn this on."; return
            case .failed(let why): outcome[switchName] = why + " Then try again."; return
            }
            guest = state; guestKnown = true
            do {
                let needs = try GuestSwitches.needs(switchName, on: turnOn, state)
                var password = ""
                if needs.current {
                    outcome[switchName] = "Type its password."
                    guard let typed = await askPassword(switchName, turnOn: turnOn) else { outcome[switchName] = nil; checkGuest(); return }
                    password = typed
                }
                var newPassword = ""
                if needs.new {
                    outcome[switchName] = "Choose its new password."
                    guard let typed = await askNewPassword() else { outcome[switchName] = nil; checkGuest(); return }
                    newPassword = typed
                }
                outcome[switchName] = "Changing it inside the virtual Mac…"
                let (after, steps) = try await GuestSwitches.change(switchName, on: turnOn, exchange: exchange, password: password, newPassword: newPassword)
                guest = after
                outcome[switchName] = ([after.isOn(switchName) ? "On." : "Off."] + steps).joined(separator: "\n")
                runtime.log("settings: \(switchName.rawValue) \(after.isOn(switchName) ? "on" : "off") (\(steps.filter { $0.hasPrefix("!") }.count) to look at)")
            } catch {
                outcome[switchName] = "Not changed: \(error.localizedDescription)"
                runtime.log("settings: \(switchName.rawValue) not changed: \(error.localizedDescription)")
            }
        }
    }

    /// macOS's own sheet with a password field. The password goes to the companion once and is not kept. A blank one
    /// is allowed (it may have none).
    private func askPassword(_ switchName: GuestSwitches.Name, turnOn: Bool) async -> String? {
        guard let window else { return nil }
        let alert = NSAlert()
        alert.messageText = "\(GuestSwitches.title(switchName)): “\(title)”"
        alert.informativeText = "Type the virtual Mac's password. Sparehost uses it once to make the change and doesn't keep it."
        alert.addButton(withTitle: turnOn ? "Turn On" : "Turn Off")
        alert.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.placeholderString = "Password"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        return await withCheckedContinuation { done in
            alert.beginSheetModal(for: window) { response in
                done.resume(returning: response == .alertFirstButtonReturn ? field.stringValue : nil)
            }
        }
    }

    /// Passwordless off gives it a password again: typed twice, not blank.
    private func askNewPassword() async -> String? {
        guard let window else { return nil }
        var problem = ""
        while true {
            let alert = NSAlert()
            alert.messageText = "A new password for “\(title)”"
            alert.informativeText = (problem.isEmpty ? "" : problem + "\n\n") + "Turning passwordless off gives the virtual Mac this password, its login keychain's too. Sparehost doesn't keep it."
            alert.addButton(withTitle: "Turn Off")
            alert.addButton(withTitle: "Cancel")
            let first = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 22))
            first.placeholderString = "New password"
            let second = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
            second.placeholderString = "Again"
            let stack = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 52))
            stack.addSubview(first); stack.addSubview(second)
            first.nextKeyView = second
            alert.accessoryView = stack
            alert.window.initialFirstResponder = first
            let typed: (String, String)? = await withCheckedContinuation { done in
                alert.beginSheetModal(for: window) { response in
                    done.resume(returning: response == .alertFirstButtonReturn ? (first.stringValue, second.stringValue) : nil)
                }
            }
            guard let typed else { return nil }
            if typed.0.isEmpty { problem = "The new password can't be blank."; continue }
            if typed.0 != typed.1 { problem = "The two didn't match."; continue }
            return typed.0
        }
    }
}

struct MachinePane: View {
    @ObservedObject var model: MachineSettingsModel
    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { model.syncClipboard }, set: { model.setSyncClipboard($0) })) {
                    Text("Sync clipboard")
                    Text("Copy on this Mac or the virtual Mac, paste on the other.")
                }
                ForEach(GuestSwitches.Name.allCases, id: \.self) { switchName in
                    Toggle(isOn: Binding(get: { model.guest.isOn(switchName) }, set: { model.set(switchName, $0) })) {
                        Text(GuestSwitches.title(switchName))
                        Text(model.note(switchName))
                    }
                    .disabled(!model.canChange(switchName))
                }
                Toggle(isOn: Binding(get: { model.follow }, set: { model.setFollow($0) })) {
                    Text("Resize with window")
                    Text(model.sharp ? "The virtual Mac's screen follows the window's size." : "Needs the sharp screen below.")
                }
                .disabled(!model.sharp)
            }
            Section {
                Picker(selection: Binding(get: { model.sharp }, set: { model.setSharp($0) })) {
                    Text("Sharp (Retina)").tag(true)
                    Text("Standard").tag(false)
                } label: {
                    Text("Screen")
                    Text(model.isOn ? "Shut it down to change this." : "Applies the next time it starts.")
                }
                .disabled(model.isOn)
            }
            Section {
                LabeledContent("Memory", value: model.memory)
                LabeledContent("Cores", value: model.cores)
                LabeledContent("Disk", value: model.disk)
            } footer: {
                Text("Sparehost sized these for \(model.version ?? "its macOS") when it was made.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .scrollDisabled(true)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
final class GeneralSettingsModel: ObservableObject {
    @Published var keepBar = SparehostPrefs.defaults.object(forKey: "fullScreenBar") == nil || SparehostPrefs.defaults.bool(forKey: "fullScreenBar")
    @Published var askBeforeShutDown = SparehostPrefs.bool(vm: nil, "askBeforeShutDown", default: true)
    @Published var installers: [InstallerCache.Item] = []
    @Published var settingUp = false
    @Published var command = SparehostCommand.status
    weak var window: NSWindow?

    // MARK: Updates (Sparkle; see Updates.swift)

    @Published var autoCheck = false
    @Published var autoInstall = false
    @Published var lastChecked = ""
    var hasUpdater: Bool { Updates.shared.updater != nil }
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"

    func reloadUpdates() {
        guard let updater = Updates.shared.updater else { return }
        autoCheck = updater.automaticallyChecksForUpdates
        autoInstall = updater.automaticallyDownloadsUpdates
        lastChecked = updater.lastUpdateCheckDate.map {
            "Last checked " + $0.formatted(date: .abbreviated, time: .shortened) + "."
        } ?? "Not checked yet."
    }
    func setAutoCheck(_ on: Bool) { Updates.shared.updater?.automaticallyChecksForUpdates = on; reloadUpdates() }
    func setAutoInstall(_ on: Bool) { Updates.shared.updater?.automaticallyDownloadsUpdates = on; reloadUpdates() }

    // MARK: The sparehost command (added by itself on start)

    static func detail(_ status: SparehostCommand.Status) -> String {
        switch status {
        case .installed: return "sparehost is ready in ~/.local/bin. Scripts and AI agents use it to drive your virtual Macs."
        case .notInstalled: return "sparehost isn't installed. Scripts and AI agents use it to drive your virtual Macs."
        case .otherCopy: return "sparehost runs another copy of Sparehost."
        case .someoneElses: return "~/.local/bin/sparehost is a different file, so Sparehost leaves it alone."
        case .notFromHere: return "Move Sparehost to Applications to add sparehost: this copy runs from a disk image or Downloads."
        }
    }

    func installCommand() { change { try SparehostCommand.install() } }
    func removeCommand() { change { try SparehostCommand.remove() } }

    private func change(_ act: () throws -> Void) {
        do { try act() } catch {
            let failed = NSAlert()
            failed.messageText = "The sparehost command didn't change"
            failed.informativeText = error.localizedDescription
            if let window { failed.beginSheetModal(for: window) } else { failed.runModal() }
        }
        command = SparehostCommand.status
    }
    func reloadSwitches() {
        keepBar = SparehostPrefs.bool(vm: nil, "fullScreenBar", default: true)
        askBeforeShutDown = SparehostPrefs.bool(vm: nil, "askBeforeShutDown", default: true)
        reloadUpdates()
    }
    func setKeepBar(_ on: Bool) { SparehostPrefs.defaults.set(on, forKey: "fullScreenBar"); keepBar = on }
    func setAsk(_ on: Bool) { SparehostPrefs.set(on, vm: nil, "askBeforeShutDown"); askBeforeShutDown = on }

    // MARK: Installers (the user can delete a kept installer)

    private var cache: InstallerCache { InstallerCache(root: MachineLibrary.shared.store.root) }

    func reloadInstallers() {
        installers = cache.items()
        settingUp = !MachineLibrary.shared.installing.isEmpty
    }

    var installersFooter: String {
        if installers.isEmpty {
            return "None kept. Sparehost deletes a macOS installer once macOS is installed, unless you choose to keep it when you set up a virtual Mac."
        }
        let total = ByteCountFormatter.string(fromByteCount: installers.reduce(0) { $0 + $1.bytes }, countStyle: .file)
        return "They use \(total). A kept installer skips the download when you make another virtual Mac with that macOS; deleted ones download again from Apple when needed."
            + (settingUp ? " Delete is off while a virtual Mac is being set up." : "")
    }

    static func detail(_ item: InstallerCache.Item) -> String {
        let size = ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
        return item.complete ? "Build \(item.build) · \(size)" : "Partly downloaded · \(size) so far"
    }

    func showInFinder(_ item: InstallerCache.Item) {
        if item.complete { NSWorkspace.shared.activateFileViewerSelecting([item.file]) }
        else { NSWorkspace.shared.open(cache.folder) }
    }

    /// Deleted for good after one confirmation: the point is to free the space, and Apple has it to download again.
    func delete(_ item: InstallerCache.Item) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = item.complete ? "Delete the \(item.title) installer?" : "Delete the partly downloaded \(item.title) installer?"
        alert.informativeText = "This frees \(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)) now; it doesn't go to the Trash. "
            + (item.complete ? "If you need it again, Sparehost downloads it from Apple." : "A setup that was stopped will start its download again.")
        let delete = alert.addButton(withTitle: "Delete")
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        let act: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            do { try self.cache.remove(item) } catch {
                let failed = NSAlert()
                failed.messageText = "The installer couldn't be deleted"
                failed.informativeText = error.localizedDescription
                failed.runModal()
            }
            self.reloadInstallers()
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: act) } else { act(alert.runModal()) }
    }
}

struct GeneralPane: View {
    @ObservedObject var model: GeneralSettingsModel
    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { model.keepBar }, set: { model.setKeepBar($0) })) {
                    Text("Keep toolbar in full screen")
                    Text("The buttons stay visible when the window fills the screen.")
                }
                Toggle(isOn: Binding(get: { model.askBeforeShutDown }, set: { model.setAsk($0) })) {
                    Text("Ask before closing a tab")
                    Text("Closing a tab shuts its virtual Mac down.")
                }
                if let status = model.command {
                    LabeledContent {
                        switch status {
                        case .installed: Button("Remove") { model.removeCommand() }
                        case .notInstalled: Button("Install") { model.installCommand() }
                        case .otherCopy: Button("Use This Copy") { model.installCommand() }
                        case .someoneElses, .notFromHere: EmptyView()
                        }
                    } label: {
                        Text("Terminal command")
                        Text(GeneralSettingsModel.detail(status))
                    }
                }
            }
            if model.hasUpdater {
                Section {
                    Toggle(isOn: Binding(get: { model.autoCheck }, set: { model.setAutoCheck($0) })) {
                        Text("Check for updates automatically")
                        Text("Once a day, from Sparehost's releases on GitHub.")
                    }
                    Toggle(isOn: Binding(get: { model.autoInstall }, set: { model.setAutoInstall($0) })) {
                        Text("Install updates automatically")
                        Text("Downloaded quietly, installed when you quit Sparehost.")
                    }
                    .disabled(!model.autoCheck)
                    LabeledContent {
                        Button("Check Now") { Updates.shared.checkForUpdates(nil) }
                    } label: {
                        Text("Sparehost \(model.version)")
                        Text(model.lastChecked)
                    }
                } header: {
                    Text("Updates")
                }
            }
            Section {
                ForEach(model.installers) { item in
                    LabeledContent {
                        HStack(spacing: 8) {
                            Button("Show in Finder") { model.showInFinder(item) }
                            Button("Delete…") { model.delete(item) }.disabled(model.settingUp)
                        }
                    } label: {
                        Text(item.title)
                        Text(GeneralSettingsModel.detail(item))
                    }
                }
            } header: {
                Text("Installers")
            } footer: {
                Text(model.installersFooter).foregroundStyle(.secondary)
            }
        }
        .onAppear { model.reloadInstallers(); model.command = SparehostCommand.status; model.reloadUpdates() }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .scrollDisabled(true)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    private static var current: SettingsWindow?
    private let window: NSWindow
    private let tabs = NSTabViewController()
    private let general = GeneralSettingsModel()
    private var models: [String: MachineSettingsModel] = [:]
    private var names: [String] = []
    private var observer: NSObjectProtocol?

    /// ⌘, and Machine ▸ Settings for “…”: opens on that virtual Mac's tab.
    static func show(selecting name: String?) {
        if current == nil { current = SettingsWindow() }
        guard let current else { return }
        current.rebuild()
        if let name, let index = current.names.firstIndex(of: name) { current.tabs.selectedTabViewItemIndex = index + 1 }
        current.window.title = current.tabs.tabViewItems[max(0, current.tabs.selectedTabViewItemIndex)].label
        current.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private override init() {
        tabs.tabStyle = .toolbar
        window = NSWindow(contentViewController: tabs)
        super.init()
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        general.window = window
        let pane = hosting(GeneralPane(model: general))
        pane.title = "General"   // the window's title follows the chosen pane's, as in System Settings
        let item = NSTabViewItem(viewController: pane)
        item.label = "General"
        item.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        tabs.addTabViewItem(item)
        window.center()
        observer = NotificationCenter.default.addObserver(forName: MachineLibrary.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
    }

    private func hosting<V: View>(_ view: V) -> NSViewController {
        let controller = NSHostingController(rootView: view)
        controller.sizingOptions = [.preferredContentSize]
        return controller
    }

    /// One tab per virtual Mac, named as its tab is.
    private func rebuild() {
        general.reloadInstallers()   // a setup that finishes deletes or keeps its installer
        general.reloadSwitches()     // `sparehost set` may have changed one (SettingsCommands.swift)
        let now = MachineLibrary.shared.machines.map(\.name)
        if now != names {
            let selected = tabs.selectedTabViewItemIndex
            while tabs.tabViewItems.count > 1 { tabs.removeTabViewItem(tabs.tabViewItems[1]) }
            for name in now {
                let model = models[name] ?? MachineSettingsModel(name: name)
                model.window = window
                models[name] = model
                let item = NSTabViewItem(viewController: hosting(MachinePane(model: model)))
                item.image = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
                tabs.addTabViewItem(item)
            }
            models = models.filter { now.contains($0.key) }
            names = now
            tabs.selectedTabViewItemIndex = min(max(selected, 0), tabs.tabViewItems.count - 1)
        }
        for (index, name) in names.enumerated() {
            models[name]?.reload()
            let title = MachineLibrary.shared.title(name)
            tabs.tabViewItems[index + 1].label = title
            tabs.tabViewItems[index + 1].viewController?.title = title
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        SettingsWindow.current = nil
    }
}
