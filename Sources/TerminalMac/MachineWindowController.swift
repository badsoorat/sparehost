import AppKit
import SwiftUI
import Virtualization
import TerminalMacCore
import ClipboardSync

// The main window: Home (every virtual Mac as a card, HomeView) behind a house button of its own at the left of the
// title bar, kept apart from the tabs, then a tab for each running virtual Mac. A tab is there while its virtual Mac runs: shutting it down, from anywhere, closes the tab and
// leaves Home. A tab dragged out becomes a window of its own, without Home, which closes with its last virtual Mac.
// Everything here is Apple's own: the house is a toolbar item group and the tabs a segmented control (TabStrip), the off screen SwiftUI's
// ContentUnavailableView, the close question an NSAlert sheet.
//
// Each tab's virtual Mac keeps its own screen view (MachineRuntime.view). The window shows the front tab's view;
// moving a tab to another window moves its view there, still running.

// MARK: - The off screen

@MainActor
final class StoppedModel: ObservableObject {
    @Published var title = ""
    /// Its system, for the mark above its name (the same as its card's).
    @Published var system: GuestOS = .macOS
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
            Label { Text(model.title) } icon: { SystemMark(system: model.system, size: 44, compact: true).foregroundStyle(.secondary) }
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

    /// The standard main button, not a glass one: glass is for the controls floating above the content, and a glass Start
    /// goes so pale in a window behind others that it looks switched off.
    private func primary(_ title: String) -> some View {
        var size = ControlSize.large
        if #available(macOS 26.0, *) { size = .extraLarge }
        return Button(title, action: model.action).buttonStyle(.borderedProminent).controlSize(size)
            .keyboardShortcut(.defaultAction)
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

    /// The window with Home (there is one at most; it can be closed and comes back from the Dock or the Window menu).
    static var home: MachineWindowController? { all.first { $0.hasHome } }
    /// Home's place in `selected`: "+" is never in a folder name, so it can't be a virtual Mac's.
    static let homeID = "+home"

    nonisolated static let homeItemID = NSToolbarItem.Identifier("sparehost.home")
    nonisolated static let tabsID = NSToolbarItem.Identifier("sparehost.tabs")
    /// Home's + (New Virtual Mac), at the trailing end, as Apple places a window's main action.
    nonisolated static let newItemID = NSToolbarItem.Identifier("sparehost.new")

    /// Home, behind the house button: only the main window has it.
    let hasHome: Bool
    /// The running virtual Macs' tabs, in order. Home is not one of them.
    private(set) var tabs: [String]
    /// A tab's name, or `homeID`.
    private(set) var selected: String
    var onHome: Bool { selected == Self.homeID }
    /// The red button was pressed: the window closes once its virtual Macs have shut down.
    private var closeWhenStopped = false
    private(set) lazy var homeModel = HomeModel(owner: self)
    private lazy var homeView = NSHostingView(rootView: HomeView(model: homeModel))
    private weak var homeItem: NSToolbarItemGroup?
    /// Tabs whose virtual Mac is shutting down because the tab (or window) was closed: they go once it has stopped.
    private var closing: Set<String> = []
    private var starting: Set<String> = []
    private let container = NSView()
    private let stoppedModel = StoppedModel()
    private lazy var stoppedView = NSHostingView(rootView: StoppedView(model: stoppedModel))
    private(set) var bar: WindowToolbar!
    private weak var tabsItem: NSToolbarItem?
    private weak var tabStrip: TabStrip?
    private lazy var gestures = TabGestures(owner: self)
    private var observer: NSObjectProtocol?
    private var cameraObserver: NSObjectProtocol?
    private var sheetObservers: [NSObjectProtocol] = []
    /// Between entering full screen and leaving it (the style mask changes a moment later than the delegate hears).
    private var inFullScreen = false
    /// When this window was made by pulling a tab out (moveToNewWindow).
    private var pulledOutAt: Date?
    private var library: MachineLibrary { .shared }

    /// `home`: the main window, with Home. Without it, a window of tabs (one dragged out).
    init(tabs: [String], selected: String? = nil, home: Bool = false) {
        precondition(!tabs.isEmpty || home)
        hasHome = home
        self.tabs = tabs
        let front = selected.flatMap { tabs.contains($0) || (home && $0 == Self.homeID) ? $0 : nil } ?? (home ? Self.homeID : tabs[0])
        self.selected = front
        let size = Self.contentSize(for: front)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.titleVisibility = .hidden          // the tabs are the title (no app name in the title bar)
        window.tabbingMode = .disallowed          // Apple's own tabs sit in a strip below; Sparehost's are in the bar
        window.isReleasedWhenClosed = false
        // The Window menu has its own Home item; macOS's list of windows would name the main window "Home" again.
        window.isExcludedFromWindowsMenu = home
        window.contentView = container
        super.init(window: window)
        window.delegate = self
        bar = WindowToolbar(window: window, view: nil, vmName: front, ownsToolbar: false) { [weak self] chord in
            self?.pressViaHelper(chord)
        }
        // Its own name for each kind of window (windows that share a name share their toolbar's arrangement).
        // "-2" since 1.1.0: a saved arrangement from before wouldn't show the new + (a saved toolbar keeps its items).
        let toolbar = NSToolbar(identifier: home ? "sparehost.home-window-2" : "sparehost.tabs-window")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        window.toolbarStyle = bar.style == "compact" ? .unifiedCompact : .unified
        window.toolbar = toolbar
        window.contentMinSize = NSSize(width: 480, height: 320)   // as after the phone look (IOSWindow.swift): Home stays usable
        window.setContentSize(size)
        window.center()
        observer = NotificationCenter.default.addObserver(forName: MachineLibrary.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        // The camera's download moves the strip's bar; nothing else here changes with it.
        cameraObserver = NotificationCenter.default.addObserver(forName: CameraSetup.movedNote, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshCameraStrip() }
        }
        // In full screen macOS shows the window's three dots only while the menu bar is down. A sheet opened at that
        // moment left them stuck on the bar, over the Home button, after the menu bar went back up (seen on macOS 26.6,
        // 2026-12-15). Under a sheet the dots do nothing, so in full screen they are hidden for as long as it is open.
        for (name, hide) in [(NSWindow.willBeginSheetNotification, true), (NSWindow.didEndSheetNotification, false),
                             (NSWindow.didExitFullScreenNotification, false)] {
            sheetObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.hideWindowButtons(hide) }
            })
        }
        Self.all.append(self)
        refresh()
    }

    private func hideWindowButtons(_ hide: Bool) {
        guard let window, !hide || window.styleMask.contains(.fullScreen) else { return }
        guard hide || window.backgroundColor != .clear else { return }   // the phone window keeps them hidden
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(kind)?.isHidden = hide
        }
    }
    required init?(coder: NSCoder) { nil }

    private static func contentSize(for name: String) -> NSSize {
        if name == homeID { return NSSize(width: 1180, height: 760) }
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
    func tabLabel(_ name: String) -> String { TabStrip.fitted(tabTitle(name)) }

    func select(_ name: String) {
        guard tabs.contains(name) || (hasHome && name == Self.homeID) else { return }
        selected = name
        refresh()
    }

    func showHome() { select(Self.homeID) }

    /// Adds a tab (selected, unless `select` is false).
    func add(_ name: String, select picking: Bool = true) {
        if !tabs.contains(name) { tabs.append(name); closeWhenStopped = false }
        if picking { select(name) } else { refresh() }
    }

    /// View ▸ Show Next Tab / Previous Tab: Home first, then the tabs.
    func selectNext(_ step: Int) {
        let order = (hasHome ? [Self.homeID] : []) + tabs
        guard order.count > 1, let index = order.firstIndex(of: selected) else { return }
        select(order[(index + step + order.count) % order.count])
    }

    @objc private func newPicked(_ sender: Any?) { showHome(); homeModel.newVirtualMachine() }

    @objc private func tabPicked(_ sender: NSSegmentedControl) {
        let index = sender.selectedSegment
        guard tabs.indices.contains(index) else { refreshTabsItem(); return }
        select(tabs[index])
    }

    @objc private func homePicked(_ sender: Any?) { showHome() }

    /// Everything shown follows the library: the tabs (one per running virtual Mac), Home or the front tab's screen,
    /// the toolbar.
    func refresh() {
        // It shut down while the question was open: the question goes.
        if let sheet = slowStopSheet, let window, !tabs.contains(where: { library.state($0) == .stopping }) {
            slowStopSheet = nil
            window.endSheet(sheet.window)
        }
        guard let window else { return }
        // A tab is there while its virtual Mac runs (or is starting): once it has stopped, from here, inside macOS or
        // from the command line, its tab goes.
        for name in closing where !library.state(name).isOn { closing.remove(name) }
        tabs = tabs.filter { library.machine($0) != nil && (library.state($0).isOn || starting.contains($0)) }
        var seen = Set<String>()
        tabs = tabs.filter { seen.insert($0).inserted }
        // Every running virtual Mac has a tab: one started some other way (the command line) gets one in Home's window.
        if Self.home === self {
            for name in library.runningMachines.map(\.name) where Self.containing(name) == nil { tabs.append(name) }
        }
        if tabs.isEmpty, !hasHome || closeWhenStopped { window.close(); return }
        if !onHome, !tabs.contains(selected) { selected = hasHome ? Self.homeID : tabs[0] }
        refreshHomeItem()
        refreshTabsItem()
        refreshContent()
        refreshCameraStrip()
        refreshVMButtons()
        window.title = onHome ? "Home" : library.title(selected)
        refreshPhoneWindow()
    }

    /// An iPhone alone in its window (pulled out of Sparehost) is the phone itself, at its true size (IOSWindow.swift).
    private func refreshPhoneWindow() {
        let shown = onHome ? nil : library.phones[selected]
        applyPhoneWindow(phoneAlone != nil ? shown : nil, view: shown?.view, fullScreen: inFullScreen)
    }
    /// The iPhone alone in this window, running: the window is the phone.
    var phoneAlone: (any PhoneRuntime)? {
        guard !hasHome, tabs.count == 1, selected == tabs[0], let phone = library.phones[selected] else { return nil }
        return phone.stateName == "running" || phone.stateName == "starting" ? phone : nil
    }
    private var isPhoneAlone: Bool { phoneAlone != nil }
    /// The iPhone shown in this window, alone or in a tab: the View and Virtual Machine menus act on it.
    var phoneShown: (any PhoneRuntime)? { onHome ? nil : library.phones[selected] }

    /// The iPhone showed another model: the phone window takes its size.
    func deviceChanged(_ name: String) {
        refresh()
        if let window, window.backgroundColor == .clear { applyPhoneWindow(library.phones[name], view: library.phones[name]?.view, fullScreen: inFullScreen) }
    }

    /// The buttons act on a virtual Mac: they hide on Home, and a Windows or Ubuntu machine or an Android phone has only Sync clipboard.
    private func refreshVMButtons() {
        guard #available(macOS 15.0, *) else { return }
        let vmItems = Set(bar.trailingItemIdentifiers).subtracting([.space, .flexibleSpace])
        for item in window?.toolbar?.items ?? [] where vmItems.contains(item.itemIdentifier) {
            item.isHidden = onHome || library.phones[selected] is IOSRuntime
                || ((library.isWindows(selected) || library.machine(selected)?.isUbuntu == true || library.phones[selected] is AndroidRuntime) && item.itemIdentifier != WindowToolbar.clipboardItemID)
        }
        for item in window?.toolbar?.items ?? [] where item.itemIdentifier == Self.newItemID { item.isHidden = !onHome }
    }

    private func refreshHomeItem() {
        guard let homeItem else { return }
        homeItem.setSelected(onHome, at: 0)
    }

    private func refreshTabsItem() {
        guard let strip = tabStrip else { return }
        // Every tab the same width whatever its name ("VM1 – Shutting Down…" included): the row never changes width
        // when a name does, and scrolls when the tabs don't fit.
        fitTabStrip()
        strip.set(labels: tabs.map(tabLabel), names: tabs.map(tabTitle), selected: tabSelection)
        if #available(macOS 15.0, *) { tabsItem?.isHidden = tabs.isEmpty }
        // Drag-out and right-click go on the control AppKit makes for the group, once it is laid out.
        DispatchQueue.main.async { [weak self] in self?.gestures.attach() }
    }

    /// The picked tab's place in the group; none on Home. A window without Home and one tab shows the name only
    /// (Apple draws a lone selected segment dimmed).
    private var tabSelection: Int {
        guard let index = tabs.firstIndex(of: selected) else { return -1 }
        return hasHome || tabs.count > 1 ? index : -1
    }

    private func refreshContent() {
        if onHome {
            bar.retarget(view: nil, sharp: false, clipboard: nil, mic: nil, vmName: nil)
            show(homeView)
            homeModel.reload()
            return
        }
        let name = selected
        let state = library.state(name)
        if let runtime = library.runtimes[name] {
            starting.remove(name)
            show(runtime.view)
            showSetupBanner(FirstSetupJob.isRunning(name))
            bar.retarget(view: runtime.view, sharp: runtime.machine.displayScale == 2, clipboard: toggle(for: runtime),
                         mic: micToggle(for: runtime), camera: cameraToggle(for: runtime), vmName: name)
            return
        }
        if let phone = library.phones[name] {
            starting.remove(name)
            showSetupBanner(false)
            show(phone.view)
            bar.retarget(view: nil, sharp: false, clipboard: toggle(for: phone), mic: nil, vmName: name)
            return
        }
        if let windows = library.windows[name] {
            starting.remove(name)
            showSetupBanner(false)
            show(windows.view)
            bar.retarget(view: nil, sharp: false, clipboard: toggle(for: windows), mic: nil, vmName: name)
            return
        }
        bar.retarget(view: nil, sharp: false, clipboard: nil, mic: nil, vmName: name)
        stoppedModel.title = library.title(name)
        stoppedModel.system = library.machine(name)?.guest ?? .macOS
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
        case .starting where library.raising.contains(name):
            stoppedModel.detail = "Raising its storage first. It takes up to a minute."
            stoppedModel.button = "Stop"
            stoppedModel.action = { Task { @MainActor in try? await MachineLibrary.shared.requestStop(name) } }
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

    /// Set it up for me (1.0.3) runs in the tab; this says so, over the top of its screen, until it is done (1.1.0).
    /// It takes no clicks: the person can still click in the virtual Mac.
    private lazy var setupBanner: NSView = PassThroughHostingView(rootView: SetupBanner())
    private func showSetupBanner(_ on: Bool) {
        guard on else { setupBanner.removeFromSuperview(); return }
        guard setupBanner.superview !== container else { return }
        let size = setupBanner.fittingSize
        setupBanner.frame = NSRect(x: (container.bounds.width - size.width) / 2, y: container.bounds.height - size.height - 14,
                                   width: size.width, height: size.height)
        setupBanner.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
        container.addSubview(setupBanner, positioned: .above, relativeTo: nil)
    }

    // MARK: The camera's strip

    /// While a virtual Mac's camera is set up (1.1.6), a strip over the top of its screen says what step it is at and
    /// who acts, with Settings open or closed: Sparehost opens windows and clicks inside it then, and from 1.1.5 nothing
    /// on this window said why. The rules are CameraStrip's (TerminalMacCore).
    private static let stripHeight: CGFloat = 38
    private let cameraStripModel = CameraStripModel()
    private lazy var cameraStrip: NSView = NSHostingView(rootView: CameraStripView(model: cameraStripModel))
    /// Tabs whose camera was being set up at the last look, and until when "Camera is ready" shows on each.
    private var cameraInSetup: Set<String> = []
    private var cameraDoneUntil: [String: Date] = [:]
    /// The window was made taller for the strip, so the virtual Mac's screen keeps its size (a 2x one follows the window).
    private var grewForStrip = false

    private func refreshCameraStrip() {
        // Every tab is followed, so Ready is said for a set-up that ended while another tab was in front.
        for name in tabs {
            let view = CameraSetup.view(name)
            if CameraStrip.isSetup(view) { cameraInSetup.insert(name) }
            else if cameraInSetup.remove(name) != nil, view == .ready(running: true) {
                cameraDoneUntil[name] = Date().addingTimeInterval(8)
                DispatchQueue.main.asyncAfter(deadline: .now() + 8.2) { [weak self] in self?.refreshCameraStrip() }
            }
        }
        cameraInSetup.formIntersection(tabs)
        cameraDoneUntil = cameraDoneUntil.filter { $0.value > Date() }
        var strip: CameraStrip?
        if !onHome, library.runtimes[selected] != nil {
            strip = CameraStrip.from(CameraSetup.view(selected), machine: library.title(selected), justDone: cameraDoneUntil[selected] != nil)
        }
        guard let strip else {
            guard cameraStrip.superview != nil else { return }
            cameraStrip.removeFromSuperview()
            resizeForStrip(false)
            layoutContent()
            return
        }
        let name = selected
        cameraStripModel.stop = { CameraSetup.end(name) }
        cameraStripModel.tryAgain = { CameraSetup.begin(name) }
        if cameraStripModel.strip != strip { cameraStripModel.strip = strip }
        guard cameraStrip.superview !== container else { return }
        resizeForStrip(true)
        container.addSubview(cameraStrip, positioned: .above, relativeTo: nil)
        layoutContent()
    }

    /// Where Home or a virtual Mac's screen goes: all of the window, less the strip while it shows.
    private var contentFrame: NSRect {
        var frame = container.bounds
        if cameraStrip.superview === container { frame.size.height = max(0, frame.height - Self.stripHeight) }
        return frame
    }

    private func layoutContent() {
        if let content = container.subviews.first, content !== cameraStrip {
            content.frame = contentFrame
            content.autoresizingMask = [.width, .height]
        }
        guard cameraStrip.superview === container else { return }
        cameraStrip.frame = NSRect(x: 0, y: container.bounds.height - Self.stripHeight, width: container.bounds.width, height: Self.stripHeight)
        cameraStrip.autoresizingMask = [.width, .minYMargin]
    }

    /// The window grows downward by the strip's height when it comes and gives it back when it goes, where there is room;
    /// in full screen, or at the bottom of the screen, the virtual Mac's screen gets that much shorter instead.
    private func resizeForStrip(_ grow: Bool) {
        guard let window, grow != grewForStrip else { return }
        guard !window.styleMask.contains(.fullScreen) else { grewForStrip = false; return }
        var frame = window.frame
        let height = Self.stripHeight
        if grow, let screen = window.screen, frame.minY - height < screen.visibleFrame.minY { return }
        frame.origin.y += grow ? -height : height
        frame.size.height += grow ? height : -height
        // The screen inside keeps its height while the window changes, so a 2x virtual Mac's display isn't resized twice.
        let content = container.subviews.first { $0 !== cameraStrip }
        content?.autoresizingMask = [.width, .maxYMargin]
        window.setFrame(frame, display: true)
        content?.autoresizingMask = [.width, .height]
        grewForStrip = grow
    }

    private func show(_ view: NSView) {
        guard container.subviews.first !== view else { return }
        // A virtual Mac's view leaving the window goes backstage (1.0.2.3), so its screenshots stay current.
        for shown in container.subviews where shown !== cameraStrip {
            if let runtime = MachineLibrary.shared.runtimes.values.first(where: { $0.viewMade && $0.view === shown }) { runtime.leaveWindow() }
            else if let windows = library.windows.values.first(where: { $0.view === shown }) { windows.leaveWindow() }
            else if let phone = library.phones.values.first(where: { $0.view === shown }) { phone.leaveWindow() }
            else { shown.removeFromSuperview() }
        }
        view.frame = contentFrame
        view.autoresizingMask = [.width, .height]
        container.addSubview(view, positioned: .below, relativeTo: nil)   // under the camera's strip, when it shows
        if view is VZVirtualMachineView || view is WindowsScreenView { window?.makeFirstResponder(view) }
        if let phone = view as? IOSDeviceView { window?.makeFirstResponder(phone.screen) }
    }

    private func toggle(for runtime: MachineRuntime) -> ClipboardToggle? {
        guard let sync = runtime.clipboard else { return nil }
        // Ubuntu's own helper starts with its desktop: there is nothing for Sparehost to open.
        if runtime.machine.isUbuntu {
            return ClipboardToggle(isOn: { sync.on }, set: { sync.setOn($0) }, guestThere: { sync.otherSideThere }, mayOpen: { false }, system: .ubuntu)
        }
        let exchange = runtime.exchange
        return ClipboardToggle(isOn: { sync.on }, set: { sync.setOn($0) }, guestThere: { sync.otherSideThere },
                               // Opens Sparehost Companion, or waits for an older one to update itself (build 7: the direct line).
                               openGuest: { done in Task { @MainActor in
                                   switch await GuestSwitches.ready(exchange, note: { _ in }) {
                                   case .ready: done(.running, nil)
                                   case .notYet(let outcome): done(outcome, nil)
                                   case .failed: done(.failed, nil)
                                   }
                               } })
    }

    private func toggle(for windows: WindowsRuntime) -> ClipboardToggle? {
        guard let sync = windows.clipboard else { return nil }
        let exchange = windows.exchange, directory = windows.directory
        return ClipboardToggle(isOn: { sync.on }, set: { sync.setOn($0) }, guestThere: { sync.otherSideThere },
                               openGuest: { done in Task { @MainActor in
                                   if case .failed(let why) = await GuestSwitches.ready(exchange, note: { _ in }) { done(.failed, why) } else { done(.running, nil) }
                               } },
                               // Once it is in Windows it comes by itself, when someone signs in.
                               mayOpen: { !WindowsCompanionSetup.isIn(directory) }, system: .windows)
    }

    /// Android needs nothing inside the phone, so there is nothing to open. An iPhone has no Sync clipboard.
    private func toggle(for phone: PhoneRuntime) -> ClipboardToggle? {
        guard let sync = phone.clipboard else { return nil }
        return ClipboardToggle(isOn: { sync.on }, set: { sync.setOn($0) }, guestThere: { sync.otherSideThere }, mayOpen: { false }, system: .android)
    }

    /// Mute microphone (1.1.4.1): nil when it started without a microphone (the button dims).
    private func micToggle(for runtime: MachineRuntime) -> MicToggle? {
        // Muting goes through Sparehost Companion, which only a virtual Mac has: none for Ubuntu (button and menu item dim).
        guard runtime.hasMicrophone, !runtime.machine.isUbuntu else { return nil }
        return MicToggle(isMuted: { [weak runtime] in runtime?.micMuted ?? false },
                         set: { [weak runtime] muted, done in
                             guard let runtime else { done("It has stopped."); return }
                             Task { @MainActor in
                                 do { try await runtime.setMicMuted(muted); done(nil) }
                                 catch { done(error.localizedDescription) }
                             }
                         })
    }

    /// Share camera (1.1.5). Until its camera is set up, the button opens its settings instead, where Set Up Camera is.
    private func cameraToggle(for runtime: MachineRuntime) -> CameraToggle? {
        // Ubuntu has no camera yet.
        if runtime.machine.isUbuntu { return nil }
        let name = runtime.name
        return CameraToggle(isOn: { [weak runtime] in runtime?.camera?.share ?? false },
                            set: { [weak runtime] on, done in
                                guard let runtime else { done("It has stopped."); return }
                                Task { @MainActor in
                                    do { try await runtime.setCameraShared(on); done(nil) }
                                    catch { done(error.localizedDescription) }
                                }
                            },
                            status: { CameraSetup.sentence(name) },
                            isReady: { CameraSetup.finished(name) && CameraSetup.wanted(name) },
                            openSettings: { SettingsWindow.show(machine: name) })
    }

    // MARK: Start, close

    /// Starts a virtual Mac in a tab of this window (its tab opens now and goes again if it can't start).
    func start(_ name: String) {
        guard library.running(name) == nil, !starting.contains(name) else { return }
        closeWhenStopped = false   // something new runs here: an earlier close no longer applies
        starting.insert(name)
        if !tabs.contains(name) { tabs.append(name) }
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
    /// case it asks something first. On Home, ⌘W closes the window.
    func closeTab(_ name: String) {
        if name == Self.homeID { window?.performClose(nil); return }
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
        if tabs.isEmpty, !hasHome { window?.close() } else { refresh() }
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
        alert.messageText = titles.count == 1 ? "Shut down “\(titles[0])”?" : "Shut down \(titles.count) virtual machines?"
        alert.informativeText = "It shuts down by itself, as from its own menu. If it asks anything first, you'll see it in its tab."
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

    /// Machine ▸ Shut Down and Home's Shut Down: its tab goes once it has stopped.
    func shutDownKeepingTab(_ name: String) {
        guard library.running(name) != nil else { return }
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
        alert.informativeText = library.isWindows(name) ? "Windows may be finishing an update, or asking something. Answer it in the window, or turn it off. Turning it off loses anything unsaved inside it."
            : "macOS doesn't answer Shut Down while it's being set up or while it's asking something. Answer it in the window, or turn it off. Turning it off loses anything unsaved inside it."
        alert.addButton(withTitle: "Keep Waiting")
        alert.addButton(withTitle: "Turn Off")
        alert.buttons.last?.hasDestructiveAction = true
        slowStopSheet = alert
        stderr("\(name): shutdown is slow, asked the user")
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.slowStopSheet = nil
            if response == .alertSecondButtonReturn {
                Task { @MainActor in await MachineLibrary.shared.turnOff(name) }
            } else if response == .alertFirstButtonReturn {
                // Asked again after another minute.
                MachineLibrary.shared.running(name)?.stopDeadline = Date().addingTimeInterval(60)
            }
        }
    }

    func offerTurnOff(_ name: String, because error: Error, thenClose: Bool, onCancel: (() -> Void)? = nil) {
        guard let window else { onCancel?(); return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(library.title(name))” can't be asked to shut down right now"
        alert.informativeText = "It may still be starting or paused. Turning it off loses anything unsaved inside it.\n(\(error.localizedDescription))"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Turn Off")
        alert.buttons.last?.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn else {
                self?.closeWhenStopped = false   // the close was cancelled with it
                onCancel?()
                return
            }
            if thenClose { self?.closing.insert(name) }
            Task { @MainActor in await MachineLibrary.shared.turnOff(name) }
        }
    }

    // MARK: Moving tabs between windows

    /// Window ▸ Move Tab to New Window (and dragging a tab out): the tab's virtual Mac keeps running in its own window.
    func moveToNewWindow(_ name: String, topLeft: NSPoint? = nil) {
        guard tabs.contains(name), tabs.count > 1 || hasHome else { return }
        tabs.removeAll { $0 == name }
        if selected == name { selected = hasHome ? Self.homeID : tabs[0] }
        let other = MachineWindowController(tabs: [name])
        other.pulledOutAt = Date()
        if let topLeft { other.window?.setFrameTopLeftPoint(topLeft) }
        else if let frame = window?.frame { other.window?.setFrameTopLeftPoint(NSPoint(x: frame.minX + 40, y: frame.maxY - 40)) }
        refresh()
        other.showWindow(nil)
        // After a drag the mouse loop has just ended; the pulled-out window comes to the front then.
        DispatchQueue.main.async { other.window?.makeKeyAndOrderFront(nil) }
    }

    /// Window ▸ Merge All Windows: every tab comes into Home's window (or this one, if Home is closed).
    func mergeAll() {
        let target = Self.home ?? self
        for other in Self.all where other !== target {
            for name in other.tabs where !target.tabs.contains(name) { target.tabs.append(name) }
            other.tabs = []
            other.window?.close()
        }
        target.refresh()
        target.showWindow(nil)
    }

    // MARK: Toolbar

    nonisolated func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        MainActor.assumeIsolated {
            // A space keeps the house's capsule apart from the tabs'.
            (hasHome ? [Self.homeItemID, .space] : []) + [Self.tabsID, .flexibleSpace] + bar.trailingItemIdentifiers
                + (hasHome ? [Self.newItemID] : [])
        }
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
            let strip = TabStrip(target: self, action: #selector(tabPicked(_:)))
            let item = NSToolbarItem(itemIdentifier: id)
            item.view = strip
            item.label = "Virtual Machines"
            item.paletteLabel = "Tabs"
            item.autovalidates = false
            if #available(macOS 15.0, *) { item.isHidden = tabs.isEmpty }
            tabsItem = item
            tabStrip = strip
            fitTabStrip()
            strip.set(labels: tabs.map(tabLabel), names: tabs.map(tabTitle), selected: tabSelection)
            return item
        case Self.newItemID:
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Virtual Machine")
            item.label = "New Virtual Machine"
            item.paletteLabel = "New Virtual Machine"
            item.toolTip = "Make a new virtual machine"
            item.isBordered = true   // a toolbar button like the others: macOS 26 gives it the same glass
            item.target = self
            item.action = #selector(newPicked(_:))
            if #available(macOS 15.0, *) { item.isHidden = !onHome }
            return item
        case Self.homeItemID:
            let house = NSImage(systemSymbolName: "house.fill", accessibilityDescription: "Home")!
            let group = NSToolbarItemGroup(itemIdentifier: id, images: [house], selectionMode: .selectAny, labels: ["Home"],
                                           target: self, action: #selector(homePicked(_:)))
            group.label = "Home"
            group.paletteLabel = "Home"
            group.toolTip = "Home"
            group.autovalidates = false
            group.subitems.forEach { $0.autovalidates = false }
            group.setSelected(onHome, at: 0)
            homeItem = group
            return group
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

    /// The close button closes the window: its virtual Macs shut down first, then it goes. Sparehost stays open
    /// (the Dock icon brings Home back).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let on = tabs.filter { library.state($0).isOn && library.state($0) != .elsewhere && !closing.contains($0) }
        guard !on.isEmpty else {
            if closing.isEmpty { return true }
            closeWhenStopped = true
            return false   // still shutting down: the window goes when they have stopped
        }
        confirmShutDown(on) { [weak self] in
            guard let self else { return }
            tabs.removeAll { !on.contains($0) && !self.closing.contains($0) }
            closeWhenStopped = true
            shutDown(on)
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        Self.all.removeAll { $0 === self }
        gestures.detach()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let cameraObserver { NotificationCenter.default.removeObserver(cameraObserver) }
        cameraObserver = nil
        sheetObservers.forEach { NotificationCenter.default.removeObserver($0) }
        sheetObservers = []
        if hasHome { homeModel.closeSheets() }
    }

    func windowDidResize(_ notification: Notification) {
        fitTabStrip()
        // AppKit lays the title bar out again on a resize: the phone window's buttons go back to the frame's top.
        if window?.backgroundColor == .clear, let view = phoneAlone?.view { placePhoneLights(shown: view.frameShown) }
    }

    /// The tabs' row takes what the title bar leaves after the window's buttons, Home and the buttons at the right.
    private func fitTabStrip() {
        guard let strip = tabStrip, let window else { return }
        let shown: (NSToolbarItem) -> Bool = { item in if #available(macOS 15.0, *) { return !item.isHidden } else { return true } }
        let others = (window.toolbar?.items ?? []).filter { $0.itemIdentifier != Self.tabsID && shown($0) }
            .filter { ![.space, .flexibleSpace].contains($0.itemIdentifier) }
            .map { max($0.view?.fittingSize.width ?? 0, 36) + 12 }
            .reduce(0, +)
        strip.maxVisibleWidth = max(TabStrip.tabWidth, window.frame.width - 90 - others - 40)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let view = container.subviews.first, view is VZVirtualMachineView || view is WindowsScreenView { window?.makeFirstResponder(view) }
        if let phone = container.subviews.first as? IOSDeviceView { window?.makeFirstResponder(phone.screen) }
        WindowToolbar.applyFullScreenBar()   // the full-screen toolbar setting may have changed since it went full screen
        if window?.backgroundColor == .clear, let view = phoneAlone?.view { placePhoneLights(shown: view.frameShown) }
    }
    func windowDidResignKey(_ notification: Notification) {
        if window?.backgroundColor == .clear, let view = phoneAlone?.view { placePhoneLights(shown: view.frameShown) }
    }

    // In full screen the phone window is a window like any other (its size freed, its toolbar and buttons back), so
    // there is always a way out; leaving full screen makes it the phone again.
    func windowWillEnterFullScreen(_ notification: Notification) {
        inFullScreen = true
        refreshPhoneWindow()
    }
    // A tab pulled out of a full-screen window is opened full screen by macOS too (seen 2026-12-18). An iPhone pulled
    // out is meant to be the phone, so it leaves full screen at once; the Full Screen button still puts it there.
    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let opened = pulledOutAt, Date().timeIntervalSince(opened) < 5, isPhoneAlone, let window else { return }
        pulledOutAt = nil
        stderr("iPhone: pulled out of a full-screen window, so macOS made it full screen too; leaving it, to show the phone")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { window.toggleFullScreen(nil) }
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        inFullScreen = false
        // After the observer that shows the window buttons again (hideWindowButtons): the phone look hides them.
        DispatchQueue.main.async { [weak self] in self?.refreshPhoneWindow() }
    }

    // In full screen the toolbar stays on screen.
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        bar.fullScreenOptions(proposedOptions)
    }
}


/// A hosting view that lets every click through to what is under it.
final class PassThroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The note over a virtual Mac that Sparehost is setting up (Set it up for me).
struct SetupBanner: View {
    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Setting up this Mac for you…").font(.callout.weight(.medium))
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        // A material, not glass: it sits over content (the virtual Mac's screen), and stays readable on any picture.
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
        .padding(6)
        .fixedSize()
    }
}

/// What the camera's strip shows now, and its two buttons.
@MainActor
final class CameraStripModel: ObservableObject {
    @Published var strip: CameraStrip?
    var stop: () -> Void = {}
    var tryAgain: () -> Void = {}
}

/// The strip over a virtual Mac's screen while its camera is set up: blue while Sparehost works, orange when it waits for
/// the person or has stopped, green for a few seconds when the camera is ready.
struct CameraStripView: View {
    @ObservedObject var model: CameraStripModel
    var body: some View {
        if let strip = model.strip {
            HStack(spacing: 10) {
                Image(systemName: icon(strip.kind)).foregroundStyle(tint(strip.kind)).accessibilityHidden(true)
                Text(strip.title).fontWeight(.semibold).lineLimit(1).layoutPriority(2)
                Text(strip.detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).layoutPriority(1).help(strip.detail)
                Spacer(minLength: 8)
                if let fraction = strip.fraction { CameraBar(value: fraction, tint: .accentColor).frame(width: 120) }
                if strip.kind == .stopped { Button("Try Again") { model.tryAgain() } }
                if strip.kind != .done { Button("Stop") { model.stop() }.help("Turns the camera off. What is done so far is kept.") }
            }
            .font(.callout)
            .controlSize(.small)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(tint(strip.kind).opacity(0.16))
            .background(Color(nsColor: .windowBackgroundColor))
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Camera setup")
        }
    }
    private func icon(_ kind: CameraStrip.Kind) -> String {
        switch kind {
        case .working: return "video.fill"
        case .yourTurn: return "hand.raised.fill"
        case .stopped: return "exclamationmark.triangle.fill"
        case .done: return "checkmark.circle.fill"
        }
    }
    private func tint(_ kind: CameraStrip.Kind) -> Color {
        switch kind {
        case .working: return .accentColor
        case .yourTurn, .stopped: return .orange
        case .done: return .green
        }
    }
}
