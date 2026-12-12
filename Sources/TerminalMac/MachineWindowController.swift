import AppKit
import SwiftUI
import Virtualization
import TerminalMacCore
import ClipboardSync

// a window with one or two tabs, one per virtual Mac, in its title bar.
// The title bar becomes tabs: each virtual Mac's name appears in its tab, with no app name in the title bar, and
// both tabs can be detached to see both in two windows. Everything here is Apple's own: the tabs are a toolbar item group
// (titles, select one), "+" a bordered toolbar button, the off screen SwiftUI's ContentUnavailableView with a glass
// Start button, the close question an NSAlert sheet.
//
// Each tab's virtual Mac keeps its own screen view (MachineRuntime.view). The window shows the front tab's view, or
// the off screen; moving a tab to another window moves its view there, still running.

// MARK: - The off screen

@MainActor
final class StoppedModel: ObservableObject {
    @Published var title = ""
    @Published var detail = ""
    @Published var button: String? = "Start"
    @Published var busy = false
    /// 0…1 while a download or install can be measured.
    @Published var progress: Double?
    /// One line under the bar: "1.8 GB of 19.8 GB · 10%".
    @Published var note: String?
    var action: () -> Void = {}
}

struct StoppedView: View {
    @ObservedObject var model: StoppedModel
    var body: some View {
        ContentUnavailableView {
            Label(model.title, systemImage: "desktopcomputer")
        } description: {
            Text(model.detail)
        } actions: {
            VStack(spacing: 14) {
                if let progress = model.progress {
                    VStack(spacing: 6) {
                        ProgressView(value: progress).frame(width: 280)
                        if let note = model.note {
                            Text(note).font(.callout).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).fixedSize()
                        }
                    }
                } else if model.busy {
                    ProgressView().controlSize(.regular)
                }
                if let button = model.button {
                    if model.progress != nil || model.busy { Button(button, action: model.action).controlSize(.large) }
                    else { primary(button) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func primary(_ title: String) -> some View {
        if #available(macOS 26.0, *) {
            Button(title, action: model.action).buttonStyle(.glassProminent).controlSize(.extraLarge)
                .keyboardShortcut(.defaultAction)
        } else {
            Button(title, action: model.action).buttonStyle(.borderedProminent).controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
    }
}

// MARK: - The window

@MainActor
final class MachineWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    static private(set) var all: [MachineWindowController] = []
    static func containing(_ name: String) -> MachineWindowController? { all.first { $0.tabs.contains(name) } }
    /// The window menus and shortcuts act on: the key window's, else the main one's, else the first.
    static var front: MachineWindowController? {
        (NSApp.keyWindow?.windowController as? MachineWindowController)
            ?? (NSApp.mainWindow?.windowController as? MachineWindowController)
            ?? all.first { $0.window?.isVisible == true } ?? all.first
    }

    /// Each empty tab's New Virtual Mac form, kept while the tab exists (also when it moves to another window).
    private static var forms: [String: (model: NewMachineModel, view: NSView)] = [:]

    /// "Virtual Mac 1", "Virtual Mac 2": empty tabs are numbered after the virtual Macs that exist, in window order.
    static func slotTitle(_ id: String) -> String {
        let slots = all.flatMap(\.tabs).filter(MachineLibrary.isSlot)
        guard let index = slots.firstIndex(of: id) else { return "Virtual Mac" }
        return "Virtual Mac \(MachineLibrary.shared.machines.count + index + 1)"
    }

    /// File ▸ New Virtual Mac… and "+": an empty tab opens here while there is room for another; when every empty tab
    /// is already showing, the first one comes forward.
    static func showSlot(in preferred: MachineWindowController?) {
        let shown = all.flatMap(\.tabs).filter(MachineLibrary.isSlot).count
        guard shown < MachineLibrary.shared.freeSlots else {
            if let owner = all.first(where: { $0.tabs.contains(where: MachineLibrary.isSlot) }),
               let slot = owner.tabs.first(where: MachineLibrary.isSlot) { owner.select(slot); owner.showWindow(nil) }
            return
        }
        let slot = MachineLibrary.newSlot()
        if let preferred { preferred.add(slot); preferred.showWindow(nil) }
        else { MachineWindowController(tabs: [slot]).showWindow(nil) }
    }

    nonisolated static let tabsID = NSToolbarItem.Identifier("sparehost.tabs")
    nonisolated static let newID = NSToolbarItem.Identifier("sparehost.new")

    private(set) var tabs: [String]
    private(set) var selected: String
    /// Tabs whose virtual Mac is shutting down because the tab (or window) was closed: they go once it has stopped.
    private var closing: Set<String> = []
    private var starting: Set<String> = []
    private let container = NSView()
    private let stoppedModel = StoppedModel()
    private lazy var stoppedView = NSHostingView(rootView: StoppedView(model: stoppedModel))
    private(set) var bar: WindowToolbar!
    private weak var tabsItem: NSToolbarItemGroup?
    private lazy var gestures = TabGestures(owner: self)
    private weak var plusItem: NSToolbarItem?
    private var observer: NSObjectProtocol?
    private var library: MachineLibrary { .shared }

    init(tabs: [String], selected: String? = nil) {
        precondition(!tabs.isEmpty)
        self.tabs = tabs
        let front = selected.flatMap { tabs.contains($0) ? $0 : nil } ?? tabs[0]
        self.selected = front
        let size = Self.contentSize(for: front)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.titleVisibility = .hidden          // the tabs are the title (no app name in the title bar)
        window.tabbingMode = .disallowed          // Apple's own tabs sit in a strip below; Sparehost's are in the bar
        window.isReleasedWhenClosed = false
        window.contentView = container
        super.init(window: window)
        window.delegate = self
        bar = WindowToolbar(window: window, view: nil, vmName: front, ownsToolbar: false) { [weak self] chord in
            self?.pressViaHelper(chord)
        }
        let toolbar = NSToolbar(identifier: "sparehost.window")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        window.toolbarStyle = bar.style == "compact" ? .unifiedCompact : .unified
        window.toolbar = toolbar
        window.setContentSize(size)
        window.center()
        observer = NotificationCenter.default.addObserver(forName: MachineLibrary.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        Self.all.append(self)
        refresh()
    }
    required init?(coder: NSCoder) { nil }

    private static func contentSize(for name: String) -> NSSize {
        guard let machine = MachineLibrary.shared.machine(name) else { return NSSize(width: 1280, height: 800) }
        return NSSize(width: machine.width, height: machine.height)
    }

    // MARK: Tabs

    func tabTitle(_ name: String) -> String {
        let title = library.title(name)
        return library.state(name) == .stopping ? "\(title) – Shutting Down…" : title
    }

    /// What a tab shows: its title with an em space each side, room for the × that appears there under the pointer
    /// (TabGestures), so the × never covers the name.
    func tabLabel(_ name: String) -> String { "\u{2003}\(tabTitle(name))\u{2003}" }

    func select(_ name: String) {
        guard tabs.contains(name) else { return }
        selected = name
        refresh()
    }

    func add(_ name: String) {
        if !tabs.contains(name) { tabs.append(name) }
        select(name)
    }

    func selectNext(_ step: Int) {
        guard tabs.count > 1, let index = tabs.firstIndex(of: selected) else { return }
        select(tabs[(index + step + tabs.count) % tabs.count])
    }

    @objc private func tabPicked(_ sender: NSToolbarItemGroup) {
        let index = sender.selectedIndex
        guard tabs.indices.contains(index) else { refreshTabsItem(); return }
        select(tabs[index])
    }

    /// Everything shown follows the library: tab titles, "+", the front tab's screen or off screen, the toolbar.
    func refresh() {
        // It shut down while the question was open: the question goes.
        if let sheet = slowStopSheet, let window, !tabs.contains(where: { library.state($0) == .stopping }) {
            slowStopSheet = nil
            window.endSheet(sheet.window)
        }
        guard let window else { return }
        // Tabs closed while their virtual Mac shut down go now; so do tabs of virtual Macs that were deleted.
        for name in closing where !library.state(name).isOn { closing.remove(name); tabs.removeAll { $0 == name } }
        // A deleted virtual Mac's tab becomes an empty one, ready to set up another (two tabs, each sets one up).
        tabs = tabs.map { MachineLibrary.isSlot($0) || library.machine($0) != nil ? $0 : MachineLibrary.newSlot() }
        // No more empty tabs than there is room for (a virtual Mac made from the command line takes one).
        var room = library.freeSlots - Self.all.filter { $0 !== self }.flatMap(\.tabs).filter(MachineLibrary.isSlot).count
        tabs = tabs.filter { name in
            guard MachineLibrary.isSlot(name) else { return true }
            room -= 1
            return room >= 0
        }
        var seen = Set<String>()
        tabs = tabs.filter { seen.insert($0).inserted }
        let shown = Set(Self.all.flatMap(\.tabs))
        Self.forms = Self.forms.filter { shown.contains($0.key) }
        guard !tabs.isEmpty else { window.close(); return }
        if !tabs.contains(selected) { selected = tabs[0] }
        refreshTabsItem()
        refreshPlus()
        refreshContent()
        window.title = library.title(selected)
        Self.saveLayout()
    }

    private func refreshTabsItem() {
        guard let group = tabsItem else { return }
        let titles = tabs.map(tabLabel)
        // A changed name ("VM1 – Shutting Down…", a rename) gets new tabs: AppKit sizes a tab when it is made, so a
        // name changed in place kept the old width and spilled over the window's buttons and "+".
        if group.subitems.map(\.title) != titles {
            group.subitems = titles.map { title in
                let item = NSToolbarItem(itemIdentifier: NSToolbarItem.Identifier("sparehost.tab.\(UUID().uuidString)"))
                item.title = title; item.label = title.trimmingCharacters(in: .whitespaces); item.autovalidates = false
                return item
            }
        }
        // One tab shows its name only: Apple draws a lone selected segment dimmed.
        group.selectedIndex = tabs.count > 1 ? (tabs.firstIndex(of: selected) ?? 0) : -1
        // Drag-out and right-click go on the control AppKit makes for the group, once it is laid out.
        DispatchQueue.main.async { [weak self] in self?.gestures.attach() }
    }

    private func refreshPlus() {
        guard let plusItem else { return }
        // "+" opens an empty tab: hidden while every free one is already showing.
        let full = library.freeSlots <= Self.all.flatMap(\.tabs).filter(MachineLibrary.isSlot).count
        if #available(macOS 15.0, *) { plusItem.isHidden = full } else { plusItem.isEnabled = !full }
    }

    private func refreshContent() {
        let name = selected
        let state = library.state(name)
        if let runtime = library.runtimes[name] {
            starting.remove(name)
            show(runtime.view)
            bar.retarget(view: runtime.view, sharp: runtime.machine.displayScale == 2, clipboard: toggle(for: runtime), vmName: name)
            return
        }
        bar.retarget(view: nil, sharp: false, clipboard: nil, vmName: name)
        if state == .empty { show(form(for: name)); return }
        stoppedModel.title = library.title(name)
        let version = library.machine(name)?.versionTitle
        stoppedModel.busy = starting.contains(name)
        stoppedModel.progress = nil
        stoppedModel.note = nil
        switch state {
        case .installing:
            let job = library.installs[name]
            if let failed = job?.failed {
                stoppedModel.detail = failed
                stoppedModel.button = "Try Again"
                stoppedModel.action = { MachineLibrary.shared.retryInstall(name) }
            } else {
                stoppedModel.detail = job?.progress.status ?? "Starting…"
                stoppedModel.progress = job?.progress.percent.map { $0 / 100 }
                stoppedModel.note = job?.progress.amount
                stoppedModel.busy = job?.progress.percent == nil
                stoppedModel.button = "Stop"
                stoppedModel.action = { MachineLibrary.shared.cancelInstall(name, remove: false) }
            }
        case .elsewhere:
            stoppedModel.detail = "Running in another Sparehost window, opened from the command line."
            stoppedModel.button = "Show"
            stoppedModel.action = { [weak self] in self?.showElsewhere(name) }
        case .notInstalled:
            stoppedModel.detail = "Not set up yet."
            stoppedModel.button = "Set Up"
            stoppedModel.action = { NewMachineFlow.retry(name) }
        default:
            stoppedModel.detail = [version, "Off"].compactMap { $0 }.joined(separator: " · ")
            stoppedModel.button = "Start"
            stoppedModel.action = { [weak self] in self?.start(name) }
        }
        show(stoppedView)
    }

    /// The empty tab's form. Create turns the tab into the new virtual Mac's, in the same place.
    private func form(for slot: String) -> NSView {
        let heading = "Set up \(library.title(slot))"
        if let existing = Self.forms[slot] {
            if existing.model.heading != heading { existing.model.heading = heading }
            existing.model.window = window
            return existing.view
        }
        let model = NewMachineModel()
        model.heading = heading
        model.window = window
        model.onCreate = { [weak self] job in
            guard let self else { MachineLibrary.shared.install(job); return }
            if let index = tabs.firstIndex(of: slot) { tabs[index] = job.name } else { tabs.append(job.name) }
            selected = job.name
            Self.forms[slot] = nil
            MachineLibrary.shared.install(job)   // adds the new virtual Mac and refreshes every window
        }
        let view = NSHostingView(rootView: SlotView(model: model))
        Self.forms[slot] = (model, view)
        Task { @MainActor in await model.load() }
        return view
    }

    private func show(_ view: NSView) {
        guard container.subviews.first !== view else { return }
        // A virtual Mac's view leaving the window goes backstage (1.0.2.3), so its screenshots stay current.
        for shown in container.subviews {
            if let runtime = MachineLibrary.shared.runtimes.values.first(where: { $0.viewMade && $0.view === shown }) { runtime.leaveWindow() }
            else { shown.removeFromSuperview() }
        }
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        if view is VZVirtualMachineView { window?.makeFirstResponder(view) }
    }

    private func toggle(for runtime: MachineRuntime) -> ClipboardToggle? {
        guard let sync = runtime.clipboard else { return nil }
        let exchange = runtime.exchange
        return ClipboardToggle(isOn: { sync.on }, set: { sync.setOn($0) }, guestThere: { sync.otherSideThere },
                               // Opens Sparehost Companion, or waits for an older one to update itself (build 7: the direct line).
                               openGuest: { done in Task { @MainActor in
                                   switch await GuestSwitches.ready(exchange, note: { _ in }) {
                                   case .ready: done(.running)
                                   case .notYet(let outcome): done(outcome)
                                   case .failed: done(.failed)
                                   }
                               } })
    }

    // MARK: Start, close

    func start(_ name: String) {
        guard library.runtimes[name] == nil, !starting.contains(name) else { return }
        starting.insert(name)
        refresh()
        SparehostApp.shared.start(name) { [weak self] in self?.starting.remove(name); self?.refresh() }
    }

    private func showElsewhere(_ name: String) {
        Task { @MainActor in
            _ = try? await Mailbox(library.store.directory(name).appendingPathComponent("host-control"))
                .call(Request(action: "show", timeout: 5))
        }
    }

    /// Closing a tab shuts its virtual Mac down. The tab stays, showing the virtual Mac, until it has stopped, in
    /// case it asks something first.
    func closeTab(_ name: String) {
        let state = library.state(name)
        if state == .installing {
            guard library.installs[name]?.isRunning == true, let window else { remove(name); library.cancelInstall(name, remove: true); return }
            let alert = NSAlert()
            alert.messageText = "Stop setting up “\(library.title(name))”?"
            alert.informativeText = "What is already downloaded stays on this Mac, so setting it up again picks up where it stopped."
            alert.addButton(withTitle: "Stop")
            alert.addButton(withTitle: "Keep Going")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                self?.remove(name)   // first, or the tab would turn into an empty one when its virtual Mac goes
                MachineLibrary.shared.cancelInstall(name, remove: true)
            }
            return
        }
        guard state.isOn, state != .elsewhere else { remove(name); return }
        if closing.contains(name) { return }
        confirmShutDown([name]) { [weak self] in self?.shutDown([name]) }
    }

    private func remove(_ name: String) {
        tabs.removeAll { $0 == name }
        closing.remove(name)
        if tabs.isEmpty { window?.close() } else { refresh() }
    }

    private func shutDown(_ names: [String]) {
        for name in names {
            closing.insert(name)
            Task { @MainActor in
                do { try await library.requestStop(name) }
                catch {
                    closing.remove(name)
                    offerTurnOff(name, because: error, thenClose: true)
                }
                refresh()
            }
        }
        refresh()
    }

    /// "Shut down “macOS Sonoma”?" as a sheet, with "Don't ask again".
    private func confirmShutDown(_ names: [String], then go: @escaping () -> Void) {
        guard SparehostPrefs.bool(vm: nil, "askBeforeShutDown", default: true), let window else { go(); return }
        let alert = NSAlert()
        let titles = names.map { library.title($0) }
        alert.messageText = titles.count == 1 ? "Shut down “\(titles[0])”?" : "Shut down \(titles.count) virtual Macs?"
        alert.informativeText = "It shuts down like a Mac does. If it asks anything first, you'll see it in its tab."
        alert.addButton(withTitle: "Shut Down")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            if alert.suppressionButton?.state == .on { SparehostPrefs.set(false, vm: nil, "askBeforeShutDown") }
            go()
        }
    }

    /// Machine ▸ Shut Down: the tab stays and shows Start once it has stopped.
    func shutDownKeepingTab(_ name: String) {
        guard library.runtimes[name] != nil else { return }
        confirmShutDown([name]) { [weak self] in
            Task { @MainActor in
                do { try await MachineLibrary.shared.requestStop(name) }
                catch { self?.offerTurnOff(name, because: error, thenClose: false) }
                self?.refresh()
            }
        }
    }

    /// Asked to shut down a minute ago and still on. macOS doesn't answer Shut Down while it is being set up (seen on
    /// its Language screen, 2026-12-10) or while it asks something, so the window says so instead of waiting silently.
    private var slowStopSheet: NSAlert?
    func askAboutSlowStop(_ name: String) {
        guard let window, library.state(name) == .stopping, slowStopSheet == nil, window.attachedSheet == nil else { return }
        select(name)
        showWindow(nil)
        let alert = NSAlert()
        alert.messageText = "“\(library.title(name))” hasn't shut down"
        alert.informativeText = "macOS doesn't answer Shut Down while it's being set up or while it's asking something. Answer it in the window, or turn it off. Turning it off loses anything unsaved inside it."
        alert.addButton(withTitle: "Keep Waiting")
        alert.addButton(withTitle: "Turn Off")
        slowStopSheet = alert
        stderr("\(name): shutdown is slow, asked the user")
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.slowStopSheet = nil
            if response == .alertSecondButtonReturn {
                Task { @MainActor in await MachineLibrary.shared.turnOff(name) }
            } else if response == .alertFirstButtonReturn {
                // Asked again after another minute.
                MachineLibrary.shared.runtimes[name]?.stopDeadline = Date().addingTimeInterval(60)
            }
        }
    }

    func offerTurnOff(_ name: String, because error: Error, thenClose: Bool) {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(library.title(name))” can't be asked to shut down right now"
        alert.informativeText = "It may still be starting or paused. Turning it off loses anything unsaved inside it.\n(\(error.localizedDescription))"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Turn Off")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            if thenClose { self?.closing.insert(name) }
            Task { @MainActor in await MachineLibrary.shared.turnOff(name) }
        }
    }

    // MARK: Moving tabs between windows

    /// Window ▸ Move Tab to New Window (and dragging a tab out): the tab's virtual Mac keeps running in its own window.
    func moveToNewWindow(_ name: String, topLeft: NSPoint? = nil) {
        guard tabs.count > 1, tabs.contains(name) else { return }
        tabs.removeAll { $0 == name }
        if selected == name { selected = tabs[0] }
        let other = MachineWindowController(tabs: [name])
        if let topLeft { other.window?.setFrameTopLeftPoint(topLeft) }
        else if let frame = window?.frame { other.window?.setFrameTopLeftPoint(NSPoint(x: frame.minX + 40, y: frame.maxY - 40)) }
        refresh()
        other.showWindow(nil)
        // After a drag the mouse loop has just ended; the pulled-out window comes to the front then.
        DispatchQueue.main.async { other.window?.makeKeyAndOrderFront(nil) }
    }

    /// Window ▸ Merge All Windows: every tab comes into this window.
    func mergeAll() {
        for other in Self.all where other !== self {
            for name in other.tabs where !tabs.contains(name) { tabs.append(name) }
            other.tabs = []
            other.window?.close()
        }
        refresh()
    }

    // MARK: Toolbar

    nonisolated func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        MainActor.assumeIsolated { [Self.tabsID, Self.newID, .flexibleSpace] + bar.trailingItemIdentifiers }
    }
    nonisolated func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space, .flexibleSpace]
    }
    nonisolated func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                             willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        MainActor.assumeIsolated { makeItem(id) }
    }

    private func makeItem(_ id: NSToolbarItem.Identifier) -> NSToolbarItem? {
        switch id {
        case Self.tabsID:
            let titles = tabs.map(tabLabel)
            let group = NSToolbarItemGroup(itemIdentifier: id, titles: titles, selectionMode: .selectOne, labels: tabs.map(tabTitle),
                                           target: self, action: #selector(tabPicked(_:)))
            group.label = "Virtual Macs"
            group.paletteLabel = "Tabs"
            group.autovalidates = false
            group.subitems.forEach { $0.autovalidates = false }
            group.selectedIndex = tabs.count > 1 ? (tabs.firstIndex(of: selected) ?? 0) : -1
            tabsItem = group
            return group
        case Self.newID:
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Virtual Mac")
            item.label = "New Virtual Mac"
            item.toolTip = "New Virtual Mac"
            item.isBordered = true
            item.target = SparehostApp.shared
            item.action = #selector(SparehostApp.newVirtualMachine(_:))
            plusItem = item
            refreshPlus()
            return item
        default:
            return bar.makeItem(id)
        }
    }

    private func pressViaHelper(_ chord: String) {
        guard let runtime = library.runtimes[selected] else { return }
        Task { @MainActor in
            do { _ = try await Mailbox(runtime.exchange).call(Request(action: "key", arguments: ["key": chord], timeout: 5)) }
            catch { runtime.log("toolbar: the guest helper did not press \(chord): \(error.localizedDescription)") }
        }
    }

    // MARK: Window

    /// The close button closes the window's tabs: their virtual Macs shut down first.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let on = tabs.filter { library.state($0).isOn && library.state($0) != .elsewhere && !closing.contains($0) }
        guard !on.isEmpty else {
            if closing.isEmpty { return true }
            return false   // still shutting down: the window goes when they have stopped
        }
        confirmShutDown(on) { [weak self] in
            guard let self else { return }
            tabs.removeAll { !on.contains($0) && !self.closing.contains($0) }
            shutDown(on)
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        Self.all.removeAll { $0 === self }
        gestures.detach()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        Self.saveLayout()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let view = container.subviews.first as? VZVirtualMachineView { window?.makeFirstResponder(view) }
        WindowToolbar.applyFullScreenBar()   // the full-screen toolbar setting may have changed since it went full screen
    }

    // In full screen the toolbar stays on screen.
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        bar.fullScreenOptions(proposedOptions)
    }

    static func saveLayout() {
        guard MachineLibrary.shared.isApp, !MachineLibrary.shared.quitting else { return }
        MachineLibrary.shared.savedWindows = all.map(\.tabs).filter { !$0.isEmpty }
    }
}
