import AppKit

// Dragging a tab out of the title bar, its right-click menu, and the × that closes it, so both tabs can be detached
// and seen in two windows, and closed where they are. The tabs are Apple's own toolbar item group, which draws a
// segmented control; this adds the gestures and the × to that control without replacing it, so it keeps Apple's look.
// The × shows at a tab's right edge while the pointer is over the tab.
// Merging back is Window ▸ Merge All Windows, as in Safari and Finder.

@MainActor
final class TabGestures: NSObject, NSMenuDelegate {
    private weak var owner: MachineWindowController?
    private weak var control: NSSegmentedControl?
    private var monitor: Any?
    private var menuTab: String?
    /// The × and the title bar it tracks the pointer over. The title bar stays while AppKit remakes the tabs' control
    /// (it does when tabs come and go, a moment after the change), so the control is looked up again when it is stale.
    private var mark: NSView?
    private weak var tracked: NSView?
    private var trackingArea: NSTrackingArea?

    init(owner: MachineWindowController) { self.owner = owner }

    /// Finds the tabs' control in the title bar (made by AppKit when the toolbar lays out). The segmented control tracks
    /// the mouse in its own loop, which no gesture recognizer sees, so presses on it are watched before it gets them.
    func attach() {
        guard let window = owner?.window, let bar = window.standardWindowButton(.closeButton)?.superview?.superview else { return }
        control = tabsControl(in: bar)
        if control == nil, ProcessInfo.processInfo.environment["SPAREHOST_DEBUG_TABS"] == "1" { stderr("tabs: no control in\n" + Self.tree(bar, depth: 0)) }
        hideMark()
        if tracked !== bar {
            if let trackingArea { tracked?.removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            bar.addTrackingArea(area)
            tracked = bar
            trackingArea = area
        }
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            let used = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return used ? nil : event
        }
    }

    func detach() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let trackingArea { tracked?.removeTrackingArea(trackingArea) }
        trackingArea = nil
        hideMark()
    }

    /// True when the press was on a tab and has been handled here.
    private func handle(_ event: NSEvent) -> Bool {
        refindIfStale()
        guard let control, let owner, event.window === control.window, !control.isHiddenOrHasHiddenAncestor else { return false }
        let point = control.convert(event.locationInWindow, from: nil)
        guard control.bounds.contains(point), let name = tab(at: point) else { return false }
        hideMark()
        // The ×: closes the tab (a running virtual Mac is asked to shut down first, as with File ▸ Close Tab).
        if event.type == .leftMouseDown, !event.modifierFlags.contains(.control), let index = owner.tabs.firstIndex(of: name),
           let rects = Optional(segmentRects()), rects.indices.contains(index), Self.closeRect(in: rects[index]).insetBy(dx: -3, dy: -3).contains(point) {
            owner.closeTab(name)
            return true
        }
        if event.type == .rightMouseDown || event.modifierFlags.contains(.control) {
            let menu = NSMenu()
            menu.delegate = self
            menuTab = name
            fill(menu, for: name)
            NSMenu.popUpContextMenu(menu, with: event, for: control)
            return true
        }
        guard owner.tabs.count > 1 || owner.hasHome else { return false }
        // A press picks the tab at once, as in Safari; pulling it out of the title bar makes it its own window.
        owner.select(name)
        guard let window = control.window else { return true }
        let start = event.locationInWindow
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: .infinity, mode: .eventTracking) { next, stop in
            guard let next else { stop.pointee = true; return }
            if next.type == .leftMouseUp { stop.pointee = true; return }
            let moved = NSPoint(x: next.locationInWindow.x - start.x, y: next.locationInWindow.y - start.y)
            if abs(moved.y) > 22 || abs(moved.x) > control.bounds.width {
                stop.pointee = true
                let mouse = NSEvent.mouseLocation
                owner.moveToNewWindow(name, topLeft: NSPoint(x: mouse.x - 120, y: mouse.y + 14))
            }
        }
        return true
    }

    private static func tree(_ view: NSView, depth: Int) -> String {
        String(repeating: "  ", count: depth) + "\(type(of: view))\n" + view.subviews.map { tree($0, depth: depth + 1) }.joined()
    }

    /// The tabs' control, known by its tabs' names: a count alone also matches the one-button screen toggle when one
    /// tab is left.
    private func tabsControl(in bar: NSView) -> NSSegmentedControl? {
        guard let owner else { return nil }
        let names = owner.tabs.map(owner.tabLabel)
        return Self.segmented(in: bar) { control in
            control.segmentCount == names.count && (0..<names.count).allSatisfy { control.label(forSegment: $0) == names[$0] }
        }
    }

    private static func segmented(in view: NSView, where matches: (NSSegmentedControl) -> Bool) -> NSSegmentedControl? {
        if let control = view as? NSSegmentedControl, matches(control) { return control }
        for child in view.subviews { if let found = segmented(in: child, where: matches) { return found } }
        return nil
    }

    /// The tab under a point in the control.
    private func tab(at point: NSPoint) -> String? {
        guard let tabs = owner?.tabs, !tabs.isEmpty else { return nil }
        let rects = segmentRects()
        guard let index = rects.firstIndex(where: { $0.insetBy(dx: -2, dy: -4).contains(point) }) else { return nil }
        return tabs.indices.contains(index) ? tabs[index] : nil
    }

    /// Each tab's frame in the control, from the segments' own frames (accessibility), else equal widths.
    private func segmentRects() -> [NSRect] {
        guard let control, let window = control.window, let tabs = owner?.tabs, !tabs.isEmpty else { return [] }
        let frames = (control.accessibilityChildren() ?? []).compactMap { ($0 as? NSAccessibilityElementProtocol)?.accessibilityFrame() }
        if frames.count == tabs.count {
            return frames.map { control.convert(window.convertFromScreen($0), from: nil) }
        }
        let width = control.bounds.width / CGFloat(tabs.count)
        return tabs.indices.map { NSRect(x: CGFloat($0) * width, y: 0, width: width, height: control.bounds.height) }
    }

    // MARK: The ×

    /// Where the × sits in a tab: at its right edge, in the room the label's trailing em space leaves.
    private static func closeRect(in tab: NSRect) -> NSRect {
        NSRect(x: tab.maxX - 23, y: tab.midY - 8, width: 16, height: 16)
    }

    @objc(mouseEntered:) func mouseEntered(_ event: NSEvent) { showMark(for: event) }
    @objc(mouseMoved:) func mouseMoved(_ event: NSEvent) { showMark(for: event) }
    @objc(mouseExited:) func mouseExited(_ event: NSEvent) { hideMark() }

    private func showMark(for event: NSEvent) {
        refindIfStale()
        guard let control, let holder = control.superview, event.window === control.window else { return hideMark() }
        let point = control.convert(event.locationInWindow, from: nil)
        let rects = segmentRects()
        guard let index = rects.firstIndex(where: { $0.contains(point) }) else { return hideMark() }
        let spot = Self.closeRect(in: rects[index])
        let view = mark ?? makeMark()
        mark = view
        if view.superview !== holder { holder.addSubview(view, positioned: .above, relativeTo: control) }
        view.frame = control.convert(spot, to: holder)
        view.isHidden = false
        // Over the × itself: a soft circle behind it, as on Safari's tabs.
        let over = spot.insetBy(dx: -3, dy: -3).contains(point)
        view.layer?.backgroundColor = over ? NSColor.labelColor.withAlphaComponent(0.14).cgColor : NSColor.clear.cgColor
    }

    private func hideMark() { mark?.isHidden = true }

    /// The control AppKit made for the tabs is replaced when tabs come and go: find the current one.
    private func refindIfStale() {
        guard let owner else { return }
        if let control, control.window != nil, control.segmentCount == owner.tabs.count,
           control.label(forSegment: 0) == owner.tabs.first.map(owner.tabLabel) { return }
        guard let bar = tracked else { return }
        control = tabsControl(in: bar)
    }

    private func makeMark() -> NSView {
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        box.wantsLayer = true
        box.layer?.cornerRadius = 8
        box.setAccessibilityElement(false)   // File ▸ Close Tab and the right-click menu are the accessible ways
        let image = NSImageView(frame: box.bounds)
        image.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .bold))
        image.contentTintColor = .secondaryLabelColor
        image.imageScaling = .scaleNone
        image.setAccessibilityElement(false)
        box.addSubview(image)
        return box
    }

    // MARK: Right-click menu

    private func fill(_ menu: NSMenu, for name: String) {
        guard let owner else { return }
        let library = MachineLibrary.shared
        let title = library.title(name)
        func add(_ text: String, _ action: Selector, symbol: String, enabled: Bool = true) {
            let item = NSMenuItem(title: text, action: enabled ? action : nil, keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(item)
        }
        add("Move Tab to New Window", #selector(moveOut), symbol: "macwindow.badge.plus", enabled: owner.tabs.count > 1 || owner.hasHome)
        menu.addItem(.separator())
        if library.state(name).isOn { add("Shut Down “\(title)”…", #selector(shutDown), symbol: "power") }
        else { add("Start “\(title)”", #selector(start), symbol: "play", enabled: library.state(name) == .stopped) }
        add("Settings for “\(title)”…", #selector(settings), symbol: "gearshape")
        add("Rename…", #selector(rename), symbol: "pencil")
        menu.addItem(.separator())
        add("Close Tab", #selector(closeTab), symbol: "xmark")
    }

    @objc private func moveOut() { if let menuTab { owner?.moveToNewWindow(menuTab) } }
    @objc private func start() { if let menuTab { owner?.select(menuTab); owner?.start(menuTab) } }
    @objc private func shutDown() { if let menuTab { owner?.select(menuTab); owner?.shutDownKeepingTab(menuTab) } }
    @objc private func settings() {
        guard let menuTab, let window = owner?.window, window.attachedSheet == nil else { return }
        MachineSettingsSheet.show(menuTab, on: window)
    }
    @objc private func rename() { if let menuTab, let window = owner?.window { MachineEditing.rename(menuTab, on: window) } }
    @objc private func closeTab() { if let menuTab { owner?.closeTab(menuTab) } }
}
