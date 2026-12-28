import AppKit
import CoreImage
import SwiftUI
import TerminalMacCore

// Home: every virtual Mac on this Mac as a card, like Figma's files (a gallery). Each
// card shows its last screen, its name, what it takes on disk and whether it runs. Opening one starts it in a tab.
// Any number can be kept (only disk space limits them); a Mac runs two at once, so starting a third asks which one to
// shut down, then starts it by itself. A virtual Mac being set up shows its progress on its card.
// Apple's own pieces only: a scrolling grid, SF Symbols, context menus, sheets, and Liquid Glass on macOS 26.

@MainActor
final class HomeModel: ObservableObject {
    struct Card: Identifiable, Equatable {
        let id: String
        let title: String
        let version: String?
        let state: MachineLibrary.State
        let size: String
        let thumbnail: URL?
        let thumbnailStamp: Date?
        let progress: Double?
        let progressNote: String?
        let failed: String?
        /// Started or made while two were running: it goes as soon as a place is free.
        var waiting = false
        /// Its system ("macOS", "Windows", "iOS", "Android" or "Ubuntu"), for the logo an Off card shows.
        var system = "macOS"
        var isRunning: Bool { state.isOn }
        var isOff: Bool { state == .stopped }
        var isPhone: Bool { system == "iOS" || system == "Android" }
    }

    enum Sort: String, CaseIterable { case lastUsed, name, size }

    @Published private(set) var cards: [Card] = []
    @Published private(set) var summary = ""
    @Published var selection: String?
    @Published var sort: Sort = Sort(rawValue: SparehostPrefs.defaults.string(forKey: "homeSort") ?? "") ?? .lastUsed {
        didSet { SparehostPrefs.defaults.set(sort.rawValue, forKey: "homeSort"); reload() }
    }
    weak var owner: MachineWindowController?
    /// True while the pointer is over the cards: the order holds still, and moves once the pointer leaves.
    var holdOrder = false { didSet { if !holdOrder, orderWaiting { reload() } } }
    private var orderWaiting = false
    private var observer: NSObjectProtocol?
    private var spaceTimer: Timer?
    private var measured = Date.distantPast
    private var sheets: [NSWindow] = []
    private var library: MachineLibrary { .shared }

    init(owner: MachineWindowController) {
        self.owner = owner
        observer = NotificationCenter.default.addObserver(forName: MachineLibrary.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        // Sizes change while virtual Macs run and setups download.
        spaceTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload(measure: true) }
        }
    }

    func reload(measure: Bool = false) {
        if measure || Date().timeIntervalSince(measured) > 5 { library.measureSpace(); measured = Date() }
        let used = library.spaceUsed
        let entries = library.machines.map { HomeOrder.Entry(name: $0.name, title: $0.title, lastUsed: library.lastUsed($0.name), made: library.made($0.name)) }
        var names: [String]
        switch sort {
        case .lastUsed: names = HomeOrder.sorted(entries).map(\.name)
        case .name: names = entries.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }.map(\.name)
        case .size: names = entries.sorted { (used[$0.name] ?? 0) > (used[$1.name] ?? 0) }.map(\.name)
        }
        let current = cards.map(\.id)
        if holdOrder, Set(names) == Set(current) { orderWaiting = names != current; names = current } else { orderWaiting = false }
        cards = names.compactMap { name in
            guard let machine = library.machine(name) else { return nil }
            let job = library.installs[name]
            let thumbnail = library.thumbnailURL(name).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            let stamp = thumbnail.flatMap { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
            let failed = job?.failed
            return Card(id: name, title: machine.title, version: machine.versionTitle, state: library.state(name),
                        size: HomeSummary.gb(used[name] ?? 0), thumbnail: thumbnail, thumbnailStamp: stamp,
                        progress: failed == nil ? job?.progress.percent.map { $0 / 100 } : nil,
                        progressNote: failed == nil ? job.map { [$0.progress.status, $0.progress.amount].compactMap { $0 }.joined(separator: " · ") } : nil,
                        failed: failed, waiting: library.isWaiting(name), system: machine.isWindows ? "Windows" : machine.isIOS ? "iOS" : machine.isAndroid ? "Android" : machine.isUbuntu ? "Ubuntu" : "macOS")
        }
        let running = cards.filter { $0.state.isOn || ($0.state == .installing && $0.failed == nil) }.count
        summary = HomeSummary.line(count: library.machines.count, usedBytes: used.values.reduce(0, +), freeBytes: library.freeSpace,
                                   running: running)
        if let selection, !cards.contains(where: { $0.id == selection }) { self.selection = nil }
    }

    func statusLine(_ card: Card) -> String {
        let state: String
        if card.waiting { return ["Waiting for a free place", card.version].compactMap { $0 }.joined(separator: " · ") }
        switch card.state {
        case .running: state = "Running"
        case .starting: state = "Starting…"
        case .paused: state = "Paused"
        case .stopping: state = "Shutting Down…"
        case .elsewhere: state = "Running in another window"
        case .installing: state = card.failed != nil ? "Setup stopped" : "Setting up" + (card.progress.map { " · \(Int($0 * 100))%" } ?? "")
        case .notInstalled: state = "Not set up yet"
        case .stopped: state = "Off"
        }
        return [state, card.version].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Actions

    /// Double-click or Open: a running one shows its tab; an off one starts in a new tab.
    func open(_ name: String) {
        guard !library.isWaiting(name) else { return }
        switch library.state(name) {
        case .stopped: SparehostApp.shared.open(name, start: true, show: true)
        case .elsewhere: showElsewhere(name)
        case .notInstalled: NewMachineFlow.retry(name)
        case .installing: break
        default: SparehostApp.shared.open(name, start: false, show: true)
        }
    }

    /// Start: runs it and stays on Home, where its card goes Starting… then Running (Open also shows its tab).
    func start(_ name: String) {
        guard !library.isWaiting(name), library.state(name) == .stopped else { return }
        SparehostApp.shared.open(name, start: true, show: false)
    }

    func shutDown(_ name: String) {
        if let owner = MachineWindowController.containing(name) { owner.shutDownKeepingTab(name); return }
        Task { @MainActor in try? await library.requestStop(name) }
    }

    func rename(_ name: String) { MachineEditing.rename(name, on: owner?.window) }
    func delete(_ name: String) { MachineEditing.delete(name, on: owner?.window) }
    func showInFinder(_ name: String) {
        guard let directory = try? library.store.directory(name) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([directory])
    }
    func stopWaiting(_ name: String) { library.stopWaiting(name) }
    func stopSetup(_ name: String) { library.cancelInstall(name, remove: false) }
    func retrySetup(_ name: String) { library.retryInstall(name) }
    func removeSetup(_ name: String) { library.cancelInstall(name, remove: true) }

    private func showElsewhere(_ name: String) {
        Task { @MainActor in
            _ = try? await Mailbox(library.store.directory(name).appendingPathComponent("host-control")).call(Request(action: "show", timeout: 5))
        }
    }

    // MARK: Sheets over Home

    /// The New Virtual Machine form, as a sheet over Home.
    func newVirtualMachine() {
        guard let window = owner?.window, window.attachedSheet == nil else { owner?.window?.attachedSheet?.makeKey(); return }
        let model = NewMachineModel()
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: NewMachineView(model: model)))
        model.window = sheet
        model.onCancel = { [weak self] in self?.end(sheet) }
        model.onCreate = { [weak self] job in
            guard let self else { return }
            end(sheet)
            selection = job.name
            library.install(job)   // with two places taken, it asks which one to shut down first
        }
        model.onWindowsPage = { [weak self] use in
            guard let self else { return }
            end(sheet)
            getWindows(use)
        }
        present(sheet, on: window)
        Task { @MainActor in await model.load() }
    }

    /// Microsoft's own download page in a sheet over Home; `use` gets the link the person made there.
    func getWindows(_ use: @escaping (WindowsLink) -> Void) {
        guard let window = owner?.window else { return }
        if let existing = window.attachedSheet { window.endSheet(existing) }
        var sheet: NSWindow!
        let page = WindowsPage()
        page.onLink = { [weak self] link in self?.end(sheet); use(link) }
        sheet = NSWindow(contentViewController: NSHostingController(rootView: WindowsPageView(page: page, cancel: { [weak self] in self?.end(sheet) })))
        if let view = sheet.contentView { sheet.setContentSize(view.fittingSize) }
        sheet.preventsApplicationTerminationWhenModal = false   // Quit works with it open: nothing here can be lost
        present(sheet, on: window)
        page.load()
    }

    /// A virtual Mac's own settings: the Settings window, on it (1.1.6; a sheet here from 1.1.0 to 1.1.5).
    func settings(_ name: String) { SettingsWindow.show(machine: name) }

    /// Two are running: which one shuts down so `title` can start (or be set up)? Picking one shuts it down; the
    /// waiting one goes as soon as it has stopped, with no second click.
    func askToFree(starting title: String, name: String? = nil, job: InstallJob? = nil, show: Bool = true) {
        guard let window = owner?.window, let waiter = name ?? job?.name else { return }
        if let existing = window.attachedSheet { window.endSheet(existing) }
        // Windows machines don't count toward Apple's two, so shutting one down frees nothing.
        let on = library.machines.filter { $0.guest == .macOS }.map(\.name).filter { library.state($0).isOn }
        let running = on.filter { library.state($0) != .stopping }
        // Places held by something that will end by itself: a setup, or a virtual Mac already shutting down.
        let busy = on.filter { library.state($0) == .stopping }.map { FreeAPlaceView.Busy(title: library.title($0), detail: "Shutting down…") }
            + library.installs.values.filter { $0.isRunning && !$0.notMac }.map { FreeAPlaceView.Busy(title: $0.title, detail: "Setting up") }
        func wait() { if let name { library.startWhenFree(name, show: show) } else if let job { library.installWhenFree(job) } }
        // Nothing to pick: it waits from now and goes when one of them is done.
        if running.isEmpty { wait() }
        var sheet: NSWindow!
        let view = FreeAPlaceView(
            title: title,
            rows: running.map { name in
                FreeAPlaceView.Row(id: name, title: library.title(name), detail: statusLine(cards.first { $0.id == name } ?? placeholder(name)),
                                   thumbnail: library.thumbnailURL(name).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil })
            },
            busy: busy,
            shutDown: { [weak self] other in
                guard let self else { return }
                wait()
                end(sheet)
                Task { @MainActor in
                    do { try await self.library.requestStop(other) }
                    catch {
                        // It can't be asked (paused, or still starting): offer to turn it off; Cancel stops the wait.
                        if let owner = MachineWindowController.containing(other) {
                            owner.offerTurnOff(other, because: error, thenClose: true) { self.library.stopWaiting(waiter) }
                        } else {
                            self.library.stopWaiting(waiter)
                            self.tell("“\(self.library.title(other))” couldn't be asked to shut down", error.localizedDescription)
                        }
                    }
                }
            },
            cancel: { [weak self] in
                if running.isEmpty { self?.library.stopWaiting(waiter) }
                self?.end(sheet)
            },
            done: { [weak self] in self?.end(sheet) })
        sheet = NSWindow(contentViewController: NSHostingController(rootView: view))
        present(sheet, on: window)
    }

    private func tell(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = text
        if let window = owner?.window, window.attachedSheet == nil { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    private func placeholder(_ name: String) -> Card {
        Card(id: name, title: library.title(name), version: library.machine(name)?.versionTitle, state: library.state(name), size: "",
             thumbnail: nil, thumbnailStamp: nil, progress: nil, progressNote: nil, failed: nil)
    }

    private func present(_ sheet: NSWindow, on window: NSWindow) {
        sheets.append(sheet)
        window.beginSheet(sheet) { [weak self] _ in self?.sheets.removeAll { $0 === sheet } }
    }

    private func end(_ sheet: NSWindow) {
        sheet.sheetParent?.endSheet(sheet)
        sheets.removeAll { $0 === sheet }
    }

    func closeSheets() {
        for sheet in sheets { sheet.sheetParent?.endSheet(sheet) }
        sheets = []
        spaceTimer?.invalidate(); spaceTimer = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }
}

// MARK: - The view

// Look and feel after Apple's Human Interface Guidelines and its WWDC motion talks (1.1.0 redesign, board v2):
// the arrow pointer everywhere (hover states show what can be clicked), springs with no bounce, glass only on controls,
// and every animation that moves something turns off with Reduce Motion.
enum HomeMotion {
    static let hover = Animation.spring(response: 0.25, dampingFraction: 1)
    static let reorder = Animation.spring(response: 0.4, dampingFraction: 1)
}

struct HomeView: View {
    @ObservedObject var model: HomeModel
    @State private var width: CGFloat = 800
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let minimum: CGFloat = 236, spacing: CGFloat = 24, padding: CGFloat = 28

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .lastTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Virtual Machines").font(.title2.weight(.semibold))
                        Text(model.summary).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Spacer()
                    if model.cards.count > 1 { sortPicker }
                }
                grid
            }
            .padding(Self.padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { GeometryReader { proxy in Color.clear.onAppear { width = proxy.size.width }.onChange(of: proxy.size.width) { _, new in width = new } } }
        }
        .background { Color.clear.contentShape(Rectangle()).onTapGesture { model.selection = nil } }
        // The keyboard: arrows move the selection, Return opens, Space starts, ⌘⌫ moves to the Trash.
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.leftArrow) { move(-1) }
        .onKeyPress(.rightArrow) { move(1) }
        .onKeyPress(.upArrow) { move(-columns) }
        .onKeyPress(.downArrow) { move(columns) }
        .onKeyPress(.return) { act { model.open($0) } }
        .onKeyPress(.space) { act { model.start($0) } }
        .onKeyPress(keys: [.delete], phases: .down) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            return act { model.delete($0) }
        }
    }

    private var columns: Int { max(1, Int((width - Self.padding * 2 + Self.spacing) / (Self.minimum + Self.spacing))) }

    /// Moves the selection by `step` places (the New Virtual Mac tile is place 0, not selectable).
    private func move(_ step: Int) -> KeyPress.Result {
        let ids = model.cards.map(\.id)
        guard !ids.isEmpty else { return .ignored }
        guard let current = model.selection, let index = ids.firstIndex(of: current) else { model.selection = ids.first; return .handled }
        model.selection = ids[min(max(index + step, 0), ids.count - 1)]
        return .handled
    }

    private func act(_ action: (String) -> Void) -> KeyPress.Result {
        guard let selection = model.selection else { return .ignored }
        action(selection)
        return .handled
    }

    private var sortPicker: some View {
        HStack(spacing: 6) {
            Text("Sort By").font(.subheadline).foregroundStyle(.secondary)
            Picker("Sort By", selection: $model.sort) {
                Label("Last Used", systemImage: "clock").tag(HomeModel.Sort.lastUsed)
                Label("Name", systemImage: "textformat").tag(HomeModel.Sort.name)
                Label("Size", systemImage: "internaldrive").tag(HomeModel.Sort.size)
            }
            .pickerStyle(.menu).labelsHidden().fixedSize()
        }
    }

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.minimum, maximum: 330), spacing: Self.spacing, alignment: .top)],
                  alignment: .leading, spacing: 26) {
            NewCard { model.newVirtualMachine() }
            ForEach(model.cards) { card in
                HomeCard(card: card, status: model.statusLine(card), selected: model.selection == card.id, model: model)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        // While the pointer is over the cards, their order holds still (sizes and last-used times change underneath);
        // it moves to the new order once the pointer leaves.
        .onHover { model.holdOrder = $0 }
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : HomeMotion.reorder, value: model.cards.map(\.id))
    }
}

struct HomeCard: View {
    let card: HomeModel.Card
    let status: String
    let selected: Bool
    @ObservedObject var model: HomeModel
    @State private var hover = false
    @State private var moreHover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var active

    /// The ⋯ and Start/Open show on hover and on the selected card; they always exist, so a menu opened from the ⋯
    /// stays open when the pointer leaves the card (1.1.0 fix: they used to be removed on leaving, closing the menu).
    private var controls: Bool { (hover || selected) && card.state != .installing }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardThumbnail(card: card, model: model)
                .background {
                    RoundedRectangle(cornerRadius: CardThumbnail.corner, style: .continuous).fill(.background)
                        .shadow(color: .black.opacity(0.12), radius: hover ? 2 : 1, y: hover ? 2 : 1)
                        .shadow(color: .black.opacity(hover ? 0.14 : 0.08), radius: hover ? 12 : 6, y: hover ? 8 : 4)
                }
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: CardThumbnail.corner + 4, style: .continuous)
                            .strokeBorder(active == .inactive ? Color.secondary : Color.accentColor, lineWidth: 3)
                            .padding(-5)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    // The whole circle is the button (1.1.1): its backing is part of the label and the label's shape is
                    // the circle. Before, only the three dots took the click and a press beside them hit the card.
                    Menu { CardMenu(card: card, model: model, hideUnavailable: false) } label: {
                        Image(systemName: "ellipsis").font(.system(size: 13, weight: .bold))
                            .frame(width: 28, height: 28)
                            .background { CardChipBackground(shape: Circle()) }
                            .overlay { Circle().fill(Color.primary.opacity(moreHover ? 0.12 : 0)) }
                            .contentShape(Circle())
                    }
                    .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                    .onHover { on in withAnimation(HomeMotion.hover) { moreHover = on } }
                    .fixedSize().padding(8)
                    .help("More")
                    .accessibilityHidden(true)
                    .opacity(controls ? 1 : 0)
                    .allowsHitTesting(controls)
                }
                .overlay(alignment: .bottomTrailing) {
                    Group {
                        if card.isOff { GlassButton(title: "Start", symbol: "play.fill") { model.start(card.id) } }
                        else if card.state == .notInstalled { GlassButton(title: "Set Up", symbol: "arrow.down.circle") { model.open(card.id) } }
                        else if card.state == .running { GlassButton(title: "Open", symbol: "macwindow") { model.open(card.id) } }
                    }
                    .padding(8)
                    .accessibilityHidden(true)
                    .opacity(controls && !card.waiting ? 1 : 0)
                    .allowsHitTesting(controls && !card.waiting)
                }
                .offset(y: hover && !reduceMotion ? -2 : 0)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline) {
                    Text(card.title).font(.headline).lineLimit(1)
                    Spacer(minLength: 6)
                    Text(card.size).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                }
                HStack(spacing: 5) {
                    StateMark(card: card)
                    Text(status).lineLimit(1).contentTransition(.opacity)
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 2).padding(.top, 9)
        }
        .contentShape(Rectangle())
        .onHover { on in withAnimation(HomeMotion.hover) { hover = on } }
        // One click selects at once; a double click opens, read from the click itself (no waiting for a second click).
        .onTapGesture {
            model.selection = card.id
            if NSApp.currentEvent?.clickCount == 2 { model.open(card.id) }
        }
        .contextMenu { CardMenu(card: card, model: model, hideUnavailable: true) }
        // One element for VoiceOver, whatever shows on hover: its name and state, with Open and Start as actions and
        // the card's menu on VoiceOver's own menu command (the hover buttons are hidden from it: they repeat these).
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(card.title), \(card.size), \(status)")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Open") { model.open(card.id) }
        .accessibilityAction(named: "Start") { model.start(card.id) }
        .help(card.title)
    }
}

/// The state before the status words: a green dot when running, an orange one when waiting, a small spinner while
/// starting or shutting down, nothing when off. The words say it too (never colour alone).
struct StateMark: View {
    let card: HomeModel.Card
    var body: some View {
        if card.waiting { Circle().fill(.orange).frame(width: 7, height: 7) }
        else if card.state == .running { Circle().fill(.green).frame(width: 7, height: 7) }
        else if card.state == .starting || card.state == .stopping { ProgressView().controlSize(.mini).frame(width: 10, height: 10) }
    }
}

/// A card's commands. The ⋯ menu dims what can't be used now; the right-click menu hides it (Apple's rule for
/// context menus). The menu bar's Virtual Mac menu has the same commands.
struct CardMenu: View {
    let card: HomeModel.Card
    @ObservedObject var model: HomeModel
    let hideUnavailable: Bool

    var body: some View {
        if card.waiting {
            Button("Stop Waiting", systemImage: "xmark") { model.stopWaiting(card.id) }
            Divider()
        }
        item("Open", "macwindow", enabled: card.state != .installing && !card.waiting) { model.open(card.id) }
        if card.isRunning, card.state != .elsewhere {
            item("Shut Down…", "power", enabled: card.state != .stopping) { model.shutDown(card.id) }
        } else {
            item("Start", "play", enabled: card.isOff && !card.waiting) { model.start(card.id) }
        }
        Divider()
        item("Rename…", "pencil", enabled: card.state != .installing) { model.rename(card.id) }
        item("Settings…", "gearshape", enabled: card.state != .installing && card.state != .notInstalled) { model.settings(card.id) }
        item("Show in Finder", "folder", enabled: true) { model.showInFinder(card.id) }
        Divider()
        item("Move to Trash…", "trash", enabled: !card.isRunning && card.state != .installing) { model.delete(card.id) }
    }

    @ViewBuilder private func item(_ title: String, _ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        if enabled || !hideUnavailable { Button(title, systemImage: symbol, action: action).disabled(!enabled) }
    }
}

struct CardThumbnail: View {
    let card: HomeModel.Card
    var corner: CGFloat = CardThumbnail.corner
    var model: HomeModel?
    static let corner: CGFloat = 10
    @State private var image: NSImage?
    @State private var soft: NSImage?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // The Mac's own 16:10 shape, whatever the card's width (the picture is never cropped to a fixed height).
        Color.clear
            .aspectRatio(16 / 10, contentMode: .fit)
            .overlay {
                ZStack {
                    if card.isOff || (card.isPhone && card.state.isOn) {
                        // A phone's tall screen doesn't fill a wide card: its card shows the logo while it runs too.
                        OffFace(picture: card.isPhone ? (soft ?? image) : soft, system: card.system).transition(.opacity)
                    } else if let image {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).id(card.thumbnailStamp).transition(.opacity)
                    } else {
                        Rectangle().fill(.fill.tertiary)
                        if card.state != .installing {
                            Image(systemName: "desktopcomputer").font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
                        }
                    }
                    if card.state == .installing { setup }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay {
                // A hairline only where a shadow can't show the edge: dark mode, and a grey picture-less card.
                if scheme == .dark || image == nil || card.isOff {
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(scheme == .dark ? Color.white.opacity(0.08) : Color.primary.opacity(0.06), lineWidth: 0.5)
                }
            }
            .animation(.easeInOut(duration: 0.25), value: card.thumbnailStamp)
            .animation(.easeInOut(duration: 0.25), value: card.isOff)
            .task(id: card.thumbnailStamp) { image = await ThumbnailCache.image(card.thumbnail, stamp: card.thumbnailStamp) }
            .task(id: SoftKey(stamp: card.thumbnailStamp, off: card.isOff)) {
                if card.isOff || card.isPhone { soft = await ThumbnailCache.soft(card.thumbnail, stamp: card.thumbnailStamp) }
            }
    }

    /// A virtual Mac being made: its progress, and Stop or Try Again.
    @ViewBuilder private var setup: some View {
        VStack(spacing: 8) {
            if let failed = card.failed {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 22)).foregroundStyle(.secondary)
                Text(failed).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(2).padding(.horizontal, 10)
                if let model {
                    HStack {
                        Button("Remove") { model.removeSetup(card.id) }
                        Button("Try Again") { model.retrySetup(card.id) }
                    }.controlSize(.small)
                }
            } else {
                Image(systemName: "arrow.down.circle").font(.system(size: 24)).foregroundStyle(.secondary)
                if let progress = card.progress { ProgressView(value: progress).frame(width: 160) } else { ProgressView().controlSize(.small) }
                if let note = card.progressNote, !note.isEmpty {
                    Text(note).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).padding(.horizontal, 8)
                }
                if let model { Button("Stop") { model.stopSetup(card.id) }.controlSize(.small) }
            }
        }
    }
}

/// Liquid Glass on macOS 26, a material before it: only for the controls that sit on a card's picture (Apple keeps
/// glass for controls, not content).
struct CardChipBackground<S: Shape>: View {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var solid
    var body: some View {
        if solid { shape.fill(.background).overlay { shape.stroke(Color.primary.opacity(0.2), lineWidth: 0.5) } }
        else if #available(macOS 26.0, *) { Color.clear.glassEffect(.regular.interactive(), in: shape) }
        else { shape.fill(.regularMaterial) }
    }
}

/// A card's Start, Open or Set Up, drawn like the ⋯ above it. The system's glass button style came out without its words when
/// it faded in on hover (until 1.4.1); here the words sit on the glass themselves.
struct GlassButton: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary)
                .padding(.horizontal, 12).frame(height: 28)
                .background { CardChipBackground(shape: Capsule()) }
                .overlay { Capsule().fill(Color.primary.opacity(hover ? 0.12 : 0)) }
                .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .onHover { on in withAnimation(HomeMotion.hover) { hover = on } }
    }
}

/// Press feedback for Sparehost's own buttons: shows the moment the mouse goes down; no shrink with Reduce Motion.
struct PressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .brightness(configuration.isPressed ? -0.04 : 0)
            .animation(.spring(response: configuration.isPressed ? 0.12 : 0.3, dampingFraction: 1), value: configuration.isPressed)
    }
}

/// The first place in the grid: a plain tile (no dashes, no glass) that makes a new virtual Mac. The toolbar's +
/// and File ▸ New Virtual Mac… (⌘N) do the same.
struct NewCard: View {
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: CardThumbnail.corner, style: .continuous)
                .fill(hover ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(.fill.quaternary))
                .aspectRatio(16 / 10, contentMode: .fit)
                .overlay {
                    VStack(spacing: 8) {
                        Image(systemName: "plus").font(.system(size: 22, weight: .regular))
                            .foregroundStyle(hover ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                        Text("New Virtual Machine").font(.headline).foregroundStyle(.primary.opacity(0.8))
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .onHover { on in withAnimation(HomeMotion.hover) { hover = on } }
        .help("Make a new virtual machine")
        .accessibilityLabel("New Virtual Machine")
    }
}

/// Card pictures: small copies (about the card's size at 2x) made off the main thread, kept per change of the file.
@MainActor
enum ThumbnailCache {
    private static var images: [String: (stamp: Date?, image: NSImage)] = [:]
    static func image(_ url: URL?, stamp: Date?) async -> NSImage? {
        guard let url else { return nil }
        if let cached = images[url.path], cached.stamp == stamp { return cached.image }
        guard let image = await Task.detached(priority: .userInitiated, operation: { small(url) }).value else { return nil }
        images[url.path] = (stamp, image)
        return image
    }

    private static var softImages: [String: (stamp: Date?, image: NSImage)] = [:]
    /// The picture softened (blurred, a little less colour) for an Off card's face, made once per picture, off the main
    /// thread: a blur drawn live on every card would cost on each hover and scroll.
    static func soft(_ url: URL?, stamp: Date?) async -> NSImage? {
        guard let url else { return nil }
        if let cached = softImages[url.path], cached.stamp == stamp { return cached.image }
        guard let image = await Task.detached(priority: .utility, operation: { blurred(url) }).value else { return nil }
        softImages[url.path] = (stamp, image)
        return image
    }

    nonisolated private static func blurred(_ url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                      kCGImageSourceThumbnailMaxPixelSize: 360,
                                                                      kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        let input = CIImage(cgImage: cg)
        let output = input.clampedToExtent()
            .applyingGaussianBlur(sigma: Double(cg.width) / 40)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.8])
            .cropped(to: input.extent)
        guard let result = CIContext().createCGImage(output, from: input.extent) else { return nil }
        return NSImage(cgImage: result, size: NSSize(width: cg.width / 2, height: cg.height / 2))
    }

    /// For the shut-down box's small pictures: the cached copy if there is one.
    static func cached(_ url: URL?) -> NSImage? { url.flatMap { images[$0.path]?.image } }

    nonisolated private static func small(_ url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                      kCGImageSourceThumbnailMaxPixelSize: 720,
                                                                      kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
    }
}

/// An Off card's face: its own last screen, softened and dimmed, under its system's logo alone, so a Mac and a Windows
/// machine tell apart at a glance (the name and version stay in the line under the card). One that never
/// showed a screen gets our own dark-blue fill under the same logo.
struct OffFace: View {
    let picture: NSImage?
    var system = "macOS"
    static let fill = LinearGradient(colors: [Color(red: 0.16, green: 0.22, blue: 0.36), Color(red: 0.10, green: 0.12, blue: 0.20)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing)

    var body: some View {
        GeometryReader { box in
            let width = box.size.width
            ZStack {
                if let picture {
                    Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill)
                        .frame(width: width, height: box.size.height).clipped()
                    Color.black.opacity(0.5)
                } else {
                    Self.fill
                }
                logo(max(30, width * 0.19))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
                    .accessibilityHidden(true)   // the card's own words already say the system
            }
        }
    }

    /// The Apple logo carries its system's name under it ("macOS" or "iOS"), so a virtual Mac and an iPhone tell apart at a glance; Windows' own logo says enough.
    @ViewBuilder private func logo(_ size: CGFloat) -> some View {
        if system == "Windows" {
            WindowsLogo().frame(width: size * 0.84, height: size * 0.84)   // solid squares look bigger than the apple
        } else {
            VStack(spacing: size * 0.12) {
                if system == "Android" {
                    AndroidRobot().frame(width: size * 1.1, height: size * 0.72)   // a wide head: this looks as big as the apple
                } else if system == "Ubuntu" {
                    Image(systemName: LinuxMark.symbol).font(.system(size: size * 0.8))   // a wide window: this looks as big as the apple
                } else {
                    Image(systemName: "apple.logo").font(.system(size: size * 0.9))
                }
                Text(system).font(.system(size: max(12, size * 0.36), weight: .semibold))
            }
        }
    }
}

/// Windows' four panes. SF Symbols has no such symbol, so it is drawn here.
struct WindowsLogo: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height), gap = side * 0.05, pane = (side - gap) / 2
        var path = Path()
        for x in [0, pane + gap] {
            for y in [0, pane + gap] { path.addRect(CGRect(x: rect.midX - side / 2 + x, y: rect.midY - side / 2 + y, width: pane, height: pane)) }
        }
        return path
    }
}

/// Ubuntu's mark here: a terminal window, the plain sign for a Linux desktop. It is not Ubuntu's own logo, which is
/// Canonical's and needs their permission; the word "Ubuntu" beside it names the system.
enum LinuxMark {
    static let symbol = "terminal.fill"
}

/// The Android robot's head, in one color. Modified from work created and shared by Google and used under the Creative
/// Commons 3.0 Attribution License; the Read Me carries the credit line Google asks for.
struct AndroidRobot: Shape {
    func path(in rect: CGRect) -> Path { Path(Self.head(in: rect)) }

    /// Drawn on a 22 by 12.6 field with the y axis down; `flipped` false turns it over for AppKit's upward y.
    static func head(in rect: CGRect, flipped: Bool = true) -> CGPath {
        let dome = CGMutablePath()
        dome.move(to: CGPoint(x: 0, y: 12.6))
        dome.addArc(center: .zero, radius: 1, startAngle: .pi, endAngle: 0, clockwise: false,
                    transform: CGAffineTransform(translationX: 11, y: 12.6).scaledBy(x: 11, y: 10))
        dome.closeSubpath()
        var shape: CGPath = dome
        for side in [-1.0, 1.0] {
            let antenna = CGMutablePath()
            antenna.move(to: CGPoint(x: 11 + side * 5, y: 4))
            antenna.addLine(to: CGPoint(x: 11 + side * 6.9, y: 0.65))
            shape = shape.union(antenna.copy(strokingWithWidth: 1.3, lineCap: .round, lineJoin: .round, miterLimit: 10))
        }
        for side in [-1.0, 1.0] {
            shape = shape.subtracting(CGPath(ellipseIn: CGRect(x: 11 + side * 5 - 1.25, y: 7.35, width: 2.5, height: 2.5), transform: nil))
        }
        let scale = min(rect.width / 22, rect.height / 12.6)
        var place = CGAffineTransform(translationX: rect.midX, y: rect.midY).scaledBy(x: scale, y: flipped ? scale : -scale).translatedBy(x: -11, y: -6.3)
        return shape.copy(using: &place) ?? shape
    }
}

/// The one mark for a machine's system wherever a machine appears, so it reads the same as its card: Apple's logo for
/// macOS and iOS where the system's name is beside it, Windows' four panes, the Android robot, a terminal window for
/// Ubuntu, and an iPhone where there is no room for a name (the Settings list, the Window menu).
struct SystemMark: View {
    let system: GuestOS
    var size: CGFloat = 16
    /// No name beside it: an iPhone shows as an iPhone, not as a second Apple logo.
    var compact = false

    var body: some View {
        Group {
            switch system {
            case .windows: WindowsLogo().frame(width: size * 0.78, height: size * 0.78)   // squares look bigger than the apple
            case .android: AndroidRobot()
            case .ubuntu: Image(systemName: LinuxMark.symbol).font(.system(size: size * 0.78))   // a wide window, like the robot's head
            case .ios where compact: Image(systemName: "iphone").font(.system(size: size * 0.9))
            default: Image(systemName: "apple.logo").font(.system(size: size * 0.9))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// A plain phone: an Android phone as a device, beside its model's name over its screen.
    static let androidSymbol = NSImage(systemSymbolName: "smartphone", accessibilityDescription: nil) != nil ? "smartphone" : "candybarphone"

    /// The same mark as a menu item's image (a template, so the menu tints it).
    static func menuImage(_ system: GuestOS) -> NSImage? {
        switch system {
        case .macOS: return NSImage(systemSymbolName: "apple.logo", accessibilityDescription: nil)
        case .ios: return NSImage(systemSymbolName: "iphone", accessibilityDescription: nil)
        case .android:
            let image = NSImage(size: NSSize(width: 16, height: 14), flipped: false) { rect in
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                context.addPath(AndroidRobot.head(in: rect, flipped: false))
                context.setFillColor(.black)
                context.fillPath()
                return true
            }
            image.isTemplate = true
            return image
        case .ubuntu:
            return NSImage(systemSymbolName: LinuxMark.symbol, accessibilityDescription: nil)
        case .windows:
            let image = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
                NSColor.black.setFill()
                let side = rect.width * 0.8, gap = side * 0.05, pane = (side - gap) / 2
                let x0 = rect.midX - side / 2, y0 = rect.midY - side / 2
                for x in [0, pane + gap] { for y in [0, pane + gap] { NSRect(x: x0 + x, y: y0 + y, width: pane, height: pane).fill() } }
                return true
            }
            image.isTemplate = true
            return image
        }
    }
}

private struct SoftKey: Hashable { let stamp: Date?; let off: Bool }

// MARK: - Two are running: shut one down

struct FreeAPlaceView: View {
    struct Row: Identifiable { let id: String; let title: String; let detail: String; let thumbnail: URL? }
    struct Busy: Hashable { let title: String; let detail: String }
    let title: String
    let rows: [Row]
    let busy: [Busy]
    let shutDown: (String) -> Void
    let cancel: () -> Void
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
            // Short, Apple style: the title says what to do; the list says what is running (1.1.0 redesign).
            Text(rows.isEmpty ? "“\(title)” Starts When One of These Is Done" : "Shut Down a Virtual Mac to Start “\(title)”")
                .font(.headline).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { Divider().padding(.leading, 76) }
                    HStack(spacing: 12) {
                        thumbnail(row.thumbnail)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.title).fontWeight(.medium)
                            Text(row.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Shut Down") { shutDown(row.id) }.controlSize(.large)
                    }
                    .padding(10)
                }
                ForEach(busy, id: \.self) { item in
                    if !rows.isEmpty || item != busy.first { Divider().padding(.leading, 76) }
                    HStack(spacing: 12) {
                        thumbnail(nil)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title).fontWeight(.medium)
                            Text(item.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(10)
                }
            }
            .background(.fill.quinary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction).controlSize(.large)
                if rows.isEmpty { Button("Keep Waiting", action: done).keyboardShortcut(.defaultAction).controlSize(.large) }
            }
        }
        .padding(20)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func thumbnail(_ url: URL?) -> some View {
        Group {
            if let image = ThumbnailCache.cached(url) ?? url.flatMap({ NSImage(contentsOf: $0) }) { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
            else { Rectangle().fill(.fill.tertiary).overlay { Image(systemName: "desktopcomputer").foregroundStyle(.secondary) } }
        }
        .frame(width: 54, height: 34)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.primary.opacity(0.12)) }
    }
}
