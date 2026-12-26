import AppKit
import SwiftUI
import TerminalMacCore

// The iPhone or iPad's own controls and its phone window (update 10).
//
// In a Sparehost window with other tabs it is a tab like any other, with a bar over the screen: the device menu, Home
// Screen, App Switcher, Lock, Screenshot. Pulled out on its own, the window becomes the phone, as in Apple's iPhone
// Mirroring (studied on a Mac with it, 2026-12-18): just the screen while the pointer is away; on the pointer, a dark frame
// fades in around it like the phone's body, with the window buttons, Home Screen and App Switcher on top, and Sparehost's
// own buttons after them. Nothing ever covers the screen. Three sizes, as Apple's: Smaller, Actual Size (the phone's true
// physical size), Larger. In full screen it is a window like any other: the bar at the top with Exit Full Screen.

@MainActor
final class IOSBarModel: ObservableObject {
    @Published var deviceName = ""
    @Published var phones: [IOSSimulator.Model] = []
    @Published var pads: [IOSSimulator.Model] = []
    @Published var made: Set<String> = []
    @Published var current = ""
    @Published var phoneWindow = false
    @Published var fullScreen = false
    @Published var keepOnTop = false
    @Published var percent = 100
    /// An Android phone: it has a Back button, and no other models to switch to.
    @Published var isAndroid = false
    @Published var isTablet = false
    var symbol: String {
        if isAndroid { return isTablet ? "rectangle.portrait" : SystemMark.androidSymbol }
        return deviceName.hasPrefix("iPad") ? "ipad" : "iphone"
    }
    var back: () -> Void = {}
    var pick: (String) -> Void = { _ in }
    var home: () -> Void = {}
    var appSwitcher: () -> Void = {}
    var spotlight: () -> Void = {}
    var lock: () -> Void = {}
    var screenshot: () -> Void = {}
    var toggleFullScreen: () -> Void = {}
    var setKeepOnTop: (Bool) -> Void = { _ in }
    var backIntoSparehost: () -> Void = {}
    /// Sync clipboard, on an Android phone: nil until it can be switched.
    var clipboardOn: () -> Bool? = { nil }
    var toggleClipboard: () -> Void = {}
    var openMenu: () -> Void = {}

    /// The device menu, for the frame's button and the Virtual Machine menu: the models made on this card, then new ones.
    func deviceMenu() -> NSMenu {
        let menu = NSMenu()
        let madeOnes = (phones + pads).filter { made.contains($0.identifier) }
        func add(_ m: IOSSimulator.Model) {
            let item = NSMenuItem(title: m.name, action: #selector(IOSMenuTarget.pick(_:)), keyEquivalent: "")
            item.target = IOSMenuTarget.shared
            item.representedObject = PickBox(model: self, id: m.identifier)
            item.state = m.identifier == current ? .on : .off
            menu.addItem(item)
        }
        if !madeOnes.isEmpty {
            menu.addItem(NSMenuItem.sectionHeader(title: "On This iPhone’s Card"))
            madeOnes.forEach(add)
        }
        for (title, list) in [("New iPhone", phones), ("New iPad", pads)] {
            let rest = list.filter { !made.contains($0.identifier) }
            guard !rest.isEmpty else { continue }
            menu.addItem(NSMenuItem.sectionHeader(title: title))
            rest.forEach(add)
        }
        openMenu()
        return menu
    }
}

@MainActor
final class PickBox: NSObject {
    weak var model: IOSBarModel?
    let id: String
    init(model: IOSBarModel, id: String) { self.model = model; self.id = id }
}

/// Target for menus built in code (the device menu and ⋯).
@MainActor
final class IOSMenuTarget: NSObject {
    static let shared = IOSMenuTarget()
    @objc func pick(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? PickBox else { return }
        box.model?.pick(box.id)
    }
    @objc func run(_ sender: NSMenuItem) { (sender.representedObject as? Action)?.run() }
    final class Action: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
    }
}

/// The bar in a tab, and in full screen.
struct IOSBar: View {
    @ObservedObject var model: IOSBarModel

    var body: some View {
        HStack(spacing: 2) {
            if model.isAndroid { Label(model.deviceName, systemImage: model.symbol).padding(.leading, 4) } else {
            Menu {
                let madeOnes = (model.phones + model.pads).filter { model.made.contains($0.identifier) }
                if !madeOnes.isEmpty {
                    Section("On this iPhone's card") {
                        ForEach(madeOnes, id: \.identifier) { m in
                            Button { model.pick(m.identifier) } label: {
                                if m.identifier == model.current { Label(m.name, systemImage: "checkmark") } else { Text(m.name) }
                            }
                        }
                    }
                }
                Section("New iPhone") { models(model.phones.filter { !model.made.contains($0.identifier) }) }
                Section("New iPad") { models(model.pads.filter { !model.made.contains($0.identifier) }) }
            } label: {
                Label(model.deviceName, systemImage: model.symbol)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Show another iPhone or iPad. Each one keeps its own apps; the one you leave is shut down.")
            .simultaneousGesture(TapGesture().onEnded { model.openMenu() })
            }
            if model.percent < 100 {
                Text("\(model.percent)%").font(.caption).foregroundStyle(.secondary)
                    .help("Shown smaller than its true size: it doesn't fit this screen.")
            }
            Spacer(minLength: 8)
            if model.isAndroid {   // Android's own three, in its order
                button("arrowtriangle.left", "Back (⌘[)") { model.back() }
                button("circle", "Home Screen (⌘1)") { model.home() }
                button("square", "Recent Apps (⌘2)") { model.appSwitcher() }
            } else {
                button("circle.grid.3x3.fill", "Home Screen (⌘1)") { model.home() }
                button("iphone.app.switcher", "App Switcher (⌘2)") { model.appSwitcher() }
            }
            button("lock", "Lock (⌘L)") { model.lock() }
            button("camera", "Screenshot to the Desktop (⇧⌘S)") { model.screenshot() }
            if model.phoneWindow {
                button("arrow.down.right.and.arrow.up.left", "Exit Full Screen (⌃⌘F)") { model.toggleFullScreen() }
                button("rectangle.stack", "Back into Sparehost") { model.backIntoSparehost() }
            }
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(.borderless)
        .controlSize(.regular)
        .padding(.horizontal, 10)
        .frame(height: 34)
    }

    @ViewBuilder private func models(_ list: [IOSSimulator.Model]) -> some View {
        ForEach(list, id: \.identifier) { m in Button(m.name) { model.pick(m.identifier) } }
    }

    private func button(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 26, height: 24) }
            .help(help)
            .accessibilityLabel(help)
    }
}

/// A view that drags its window: the bar's empty space in a tab, and the phone window's frame.
class WindowDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

// MARK: - The phone window's frame

/// iPhone Mirroring's frame, measured on this Mac (2026-12-18): 8 points at the sides, 10 below, in a dark grey. The top
/// is 46 rather than Apple's 38, because Sparehost puts seven buttons there to Apple's two.
enum PhoneFrame {
    static let top: CGFloat = 46, side: CGFloat = 8, bottom: CGFloat = 10
    static let color = NSColor(srgbRed: 0.169, green: 0.173, blue: 0.184, alpha: 1)
    /// Where the window's own three buttons sit: as in iPhone Mirroring, centred in the top, 14 points in.
    static let lightsLeft: CGFloat = 14, lightsWidth: CGFloat = 60
    /// The top corners are a window's, as in iPhone Mirroring; only the bottom follows the phone's curve. With the phone's
    /// curve on top too, the corners cut into the buttons. iPhone Mirroring's top corners measure about 19 points, with
    /// Apple's smooth (continuous) curve rather than a circle's.
    static let topRadius: CGFloat = 19
    /// A frame button, and the gap at the right edge (matching the window buttons' 14 at the left, less the pill's padding).
    static let button = CGSize(width: 32, height: 28), rightInset: CGFloat = 10, dividerWidth: CGFloat = 9
    static func contentSize(screen: CGSize) -> CGSize { CGSize(width: screen.width + 2 * side, height: screen.height + top + bottom) }
}

/// A frame button: white icon, Apple's light pill under the pointer.
@MainActor
final class FrameButton: NSButton {
    private var area: NSTrackingArea?
    var onPress: () -> Void = {}
    var chevron = false { didSet { needsLayout = true; chevronView.isHidden = !chevron } }
    private let chevronView = NSImageView()

    init(symbol: String, help: String) {
        super.init(frame: NSRect(origin: .zero, size: PhoneFrame.button))
        isBordered = false
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        setSymbol(symbol, help: help)
        contentTintColor = Self.rest
        wantsLayer = true
        layer?.cornerRadius = PhoneFrame.button.height / 2
        target = self
        action = #selector(pressed)
        chevronView.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .semibold))
        chevronView.contentTintColor = Self.rest
        chevronView.isHidden = true
        addSubview(chevronView)
    }
    required init?(coder: NSCoder) { fatalError() }

    func setSymbol(_ symbol: String, help: String) {
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        toolTip = help
        setAccessibilityLabel(help)
    }

    override func layout() {
        super.layout()
        chevronView.frame = NSRect(x: bounds.width - 13, y: (bounds.height - 10) / 2, width: 10, height: 10)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard chevron, let image else { return super.draw(dirtyRect) }
        // Drawn by hand to make room for the chevron, so it takes the tint itself (a template image draws black).
        let s = image.size, color = contentTintColor ?? .white
        let tinted = NSImage(size: s, flipped: false) { r in
            image.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: NSRect(x: 7, y: (bounds.height - s.height) / 2, width: s.width, height: s.height))
    }
    override var mouseDownCanMoveWindow: Bool { false }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }
    /// Icons rest slightly dimmed, as iPhone Mirroring's do, and come up to white with the pill.
    private static let rest = NSColor.white.withAlphaComponent(0.82)
    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        contentTintColor = .white
        chevronView.contentTintColor = .white
        needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = nil
        contentTintColor = Self.rest
        chevronView.contentTintColor = Self.rest
        needsDisplay = true
    }
    @objc private func pressed() { onPress() }
}

/// The dark frame around the phone, and its buttons.
@MainActor
final class PhoneFrameView: WindowDragView {
    private let bar: IOSBarModel
    private let device = FrameButton(symbol: "iphone", help: "Show another iPhone or iPad")
    private let homeScreen = FrameButton(symbol: "circle.grid.3x3.fill", help: "Home Screen (⌘1)")
    private let switcher = FrameButton(symbol: "iphone.app.switcher", help: "App Switcher (⌘2)")
    private let backKey = FrameButton(symbol: "arrowtriangle.left", help: "Back (⌘[)")
    private let lock = FrameButton(symbol: "lock", help: "Lock (⌘L)")
    private let shot = FrameButton(symbol: "camera", help: "Screenshot to the Desktop (⇧⌘S)")
    private let pin = FrameButton(symbol: "pin", help: "Keep on Top (⌥⌘T)")
    private let back = FrameButton(symbol: "rectangle.stack", help: "Back into Sparehost")
    private let more = FrameButton(symbol: "ellipsis", help: "More")
    private let divider = NSView()
    private let shape = CAShapeLayer()
    /// The bottom corners' curve: the phone's own, plus the frame's width.
    var bottomRadius: CGFloat = 60 { didSet { needsLayout = true } }

    init(bar: IOSBarModel) {
        self.bar = bar
        super.init(frame: .zero)
        wantsLayer = true
        shape.fillColor = PhoneFrame.color.cgColor
        shape.strokeColor = NSColor.black.withAlphaComponent(0.6).cgColor
        shape.lineWidth = 0.5
        layer?.insertSublayer(shape, at: 0)
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        device.chevron = true
        device.onPress = { [weak self] in self?.popDeviceMenu() }
        backKey.onPress = { bar.back() }
        homeScreen.onPress = { bar.home() }
        switcher.onPress = { bar.appSwitcher() }
        lock.onPress = { bar.lock() }
        shot.onPress = { bar.screenshot() }
        pin.onPress = { bar.setKeepOnTop(!bar.keepOnTop) }
        back.onPress = { bar.backIntoSparehost() }
        more.onPress = { [weak self] in self?.popMore() }
        for v in [device, backKey, homeScreen, switcher, divider, lock, shot, pin, back, more] { addSubview(v) }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Too narrow for every button (Smaller): Sparehost's four go into ⋯.
    private var compact: Bool {
        // Android has its Back button in place of the device menu.
        let left = PhoneFrame.lightsLeft + PhoneFrame.lightsWidth + (bar.isAndroid ? 0 : 44) + 8
        let right = (bar.isAndroid ? 7 : 6) * PhoneFrame.button.width + PhoneFrame.dividerWidth
        return bounds.width - left - PhoneFrame.rightInset < right
    }

    /// The frame's outline: a window's smooth corners on top, the phone's at the bottom.
    private func outline(_ r: NSRect) -> CGPath {
        let t = min(PhoneFrame.topRadius, r.width / 4, r.height / 4), b = min(bottomRadius, r.width / 2, r.height / 2)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: r.minX + b, y: r.minY))
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.maxY), radius: b)
        Self.smoothCorner(p, at: CGPoint(x: r.maxX, y: r.maxY), from: CGVector(dx: 0, dy: -1), to: CGVector(dx: -1, dy: 0), radius: t)
        Self.smoothCorner(p, at: CGPoint(x: r.minX, y: r.maxY), from: CGVector(dx: 1, dy: 0), to: CGVector(dx: 0, dy: -1), radius: t)
        p.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY), radius: b)
        p.closeSubpath()
        return p
    }

    /// One corner in Apple's continuous curve, the shape SwiftUI's `.continuous` rounded rectangle draws (its points,
    /// taken from that shape). `from` points back along the edge coming in, `to` along the edge going out.
    private static func smoothCorner(_ p: CGMutablePath, at c: CGPoint, from a: CGVector, to b: CGVector, radius r: CGFloat) {
        func pt(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            CGPoint(x: c.x + (u * a.dx + v * b.dx) * r, y: c.y + (u * a.dy + v * b.dy) * r)
        }
        p.addLine(to: pt(1.52866495, 0))
        p.addCurve(to: pt(0.63149399, 0.07491140), control1: pt(1.08849001, 0), control2: pt(0.86840701, 0))
        p.addCurve(to: pt(0.07491140, 0.63149399), control1: pt(0.37282401, 0.16906001), control2: pt(0.16906001, 0.37282401))
        p.addCurve(to: pt(0, 1.52866495), control1: pt(0, 0.86840701), control2: pt(0, 1.08849001))
    }

    func refresh() {
        if bar.isAndroid {
            homeScreen.setSymbol("circle", help: "Home Screen (⌘1)")
            switcher.setSymbol("square", help: "Recent Apps (⌘2)")
        }
        device.setSymbol(bar.symbol, help: "\(bar.deviceName): show another iPhone or iPad")
        pin.setSymbol(bar.keepOnTop ? "pin.fill" : "pin", help: bar.keepOnTop ? "Keep on Top is on (⌥⌘T)" : "Keep on Top (⌥⌘T)")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        shape.frame = bounds
        shape.path = outline(bounds.insetBy(dx: 0.25, dy: 0.25))
        CATransaction.commit()
        let h = PhoneFrame.button.height, y = bounds.height - PhoneFrame.top + (PhoneFrame.top - h) / 2
        device.frame = NSRect(x: PhoneFrame.lightsLeft + PhoneFrame.lightsWidth, y: y, width: 44, height: h)
        device.isHidden = bar.isAndroid
        let keys: [NSView] = bar.isAndroid ? [backKey, homeScreen, switcher] : [homeScreen, switcher]
        let right: [NSView] = keys + (compact ? [more] : [divider, lock, shot, pin, back])
        for v in [backKey, homeScreen, switcher, divider, lock, shot, pin, back, more] { v.isHidden = !right.contains { $0 === v } }
        var x = bounds.width - PhoneFrame.rightInset
        for v in right.reversed() {
            let w = v === divider ? PhoneFrame.dividerWidth : PhoneFrame.button.width
            x -= w
            v.frame = v === divider ? NSRect(x: x + 4, y: y + 6, width: 1, height: h - 12) : NSRect(x: x, y: y, width: w, height: h)
        }
    }

    private func popDeviceMenu() {
        bar.deviceMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: device)
    }

    /// ⋯: everything Sparehost adds, when the frame is too narrow to show it.
    private func popMore() {
        let menu = NSMenu()
        func add(_ title: String, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, state: Bool = false, _ run: @escaping () -> Void) {
            let item = NSMenuItem(title: title, action: #selector(IOSMenuTarget.run(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = mods
            item.target = IOSMenuTarget.shared
            item.representedObject = IOSMenuTarget.Action(run)
            item.state = state ? .on : .off
            menu.addItem(item)
        }
        if !bar.isAndroid {
            let devices = NSMenuItem(title: bar.deviceName, action: nil, keyEquivalent: "")
            devices.submenu = bar.deviceMenu()
            menu.addItem(devices)
            menu.addItem(.separator())
        }
        add("Lock", "l") { [bar] in bar.lock() }
        add("Screenshot to Desktop", "s", [.command, .shift]) { [bar] in bar.screenshot() }
        add("Keep on Top", "t", [.command, .option], state: bar.keepOnTop) { [bar] in bar.setKeepOnTop(!bar.keepOnTop) }
        if let on = bar.clipboardOn() { add("Sync Clipboard", state: on) { [bar] in bar.toggleClipboard() } }
        add("Enter Full Screen", "f", [.command, .control]) { [bar] in bar.toggleFullScreen() }
        menu.addItem(.separator())
        add("Back into Sparehost") { [bar] in bar.backIntoSparehost() }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: more)
    }
}

/// The iPhone's whole content: its screen, and its bar (in a tab or full screen) or its frame (as the phone).
@MainActor
final class IOSDeviceView: NSView {
    let screen: IOSScreenView
    let bar = IOSBarModel()
    private let barBack = WindowDragView()
    private lazy var barHost = NSHostingView(rootView: IOSBar(model: bar))
    private(set) lazy var phoneFrame = PhoneFrameView(bar: bar)
    private var tracking: NSTrackingArea?
    private var hideTimer: Timer?
    static let barHeight: CGFloat = 34
    /// The frame came or went: the window's own buttons follow it (MachineWindowController).
    var onFrameShown: (Bool) -> Void = { _ in }
    private(set) var frameShown = false

    /// On its own, as the phone: the frame shows on hover; outside the screen the window is see-through.
    var phoneWindow = false { didSet { if phoneWindow != oldValue { restyle() } } }
    /// On its own and in full screen: the bar stays at the top, below the Mac's toolbar, as in a tab.
    var fullScreen = false { didSet { if fullScreen != oldValue { restyle() } } }
    /// The phone look: alone, and not in full screen.
    private var floats: Bool { phoneWindow && !fullScreen }

    private func restyle() {
        bar.phoneWindow = phoneWindow
        bar.fullScreen = fullScreen
        screen.layer?.backgroundColor = floats ? NSColor.clear.cgColor : NSColor.black.cgColor
        barBack.isHidden = floats
        phoneFrame.isHidden = !floats
        setFrame(shown: false, animated: false)
        needsLayout = true
    }

    init(screen: IOSScreenView) {
        self.screen = screen
        super.init(frame: screen.frame)
        wantsLayer = true
        phoneFrame.isHidden = true
        phoneFrame.alphaValue = 0
        addSubview(phoneFrame)
        addSubview(screen)
        barBack.wantsLayer = true
        colorBar()
        barBack.addSubview(barHost)
        addSubview(barBack)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// A layer keeps the color it was given, so the bar gets it again when the Mac goes light or dark.
    private func colorBar() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            barBack.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.92).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        colorBar()
    }

    override func layout() {
        super.layout()
        // In full screen the window keeps its full-size content from the phone look: stay clear of the toolbar.
        let top = fullScreen ? safeAreaInsets.top : 0
        let b = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - top)), h = Self.barHeight
        if floats {
            phoneFrame.frame = bounds
            screen.frame = NSRect(x: PhoneFrame.side, y: PhoneFrame.bottom, width: max(0, bounds.width - 2 * PhoneFrame.side),
                                  height: max(0, bounds.height - PhoneFrame.top - PhoneFrame.bottom))
        } else {
            barBack.frame = NSRect(x: 0, y: b.height - h, width: b.width, height: h)
            barHost.frame = barBack.bounds
            screen.frame = NSRect(x: 0, y: 0, width: b.width, height: max(0, b.height - h))
        }
    }

    // The frame on hover, in the phone window: near the top of the phone, or anywhere on the frame itself.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseMoved(with event: NSEvent) {
        guard floats else { return }
        let p = convert(event.locationInWindow, from: nil)
        let onFrame = !screen.frame.insetBy(dx: 1, dy: 1).contains(p)
        if onFrame || p.y > bounds.height - PhoneFrame.top - 70 {
            hideTimer?.invalidate(); hideTimer = nil
            setFrame(shown: true, animated: true)
        } else if frameShown, hideTimer == nil {
            hideTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.setFrame(shown: false, animated: true); self?.hideTimer = nil }
            }
        }
    }
    override func mouseExited(with event: NSEvent) {
        guard floats else { return }
        hideTimer?.invalidate(); hideTimer = nil
        setFrame(shown: false, animated: true)
    }

    func setFrame(shown: Bool, animated: Bool) {
        let show = shown && floats
        guard show != frameShown || !animated else { return }
        frameShown = show
        if show { phoneFrame.refresh() }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                phoneFrame.animator().alphaValue = show ? 1 : 0
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated { self?.onFrameShown(self?.frameShown ?? false) }
            }
        } else {
            phoneFrame.alphaValue = show ? 1 : 0
        }
        onFrameShown(show)
    }
}

// MARK: - The phone window

extension MachineWindowController {
    /// The Mac screen's points per inch, from its real size (CGDisplayScreenSize), for the true-size window.
    static func pointsPerInch(_ screen: NSScreen) -> Double {
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return 110 }
        let mm = CGDisplayScreenSize(id)
        guard mm.width > 10 else { return 110 }
        return screen.frame.width / (mm.width / 25.4)
    }

    /// The phone window's size step, kept per phone: -1 Smaller, 0 Actual Size, 1 Larger (View menu).
    static func phoneSizeStep(_ name: String) -> Int {
        SparehostPrefs.defaults.integer(forKey: SparehostPrefs.key(name, "phoneSize"))
    }
    static func setPhoneSizeStep(_ name: String, _ step: Int) {
        SparehostPrefs.defaults.set(max(-1, min(1, step)), forKey: SparehostPrefs.key(name, "phoneSize"))
    }

    /// The phone's screen at `step` on this window's screen, or nil when that size doesn't fit.
    func phoneScreenSize(_ phone: any PhoneRuntime, step: Int) -> (size: CGSize, percent: Int)? {
        guard let model = phone.model, let screen = window?.screen ?? NSScreen.main else { return nil }
        let free = screen.visibleFrame.size
        let fits = CGSize(width: free.width - 20 - 2 * PhoneFrame.side, height: free.height - 10 - PhoneFrame.top - PhoneFrame.bottom)
        let actual = IOSSimulator.trueSize(model, macPointsPerInch: Self.pointsPerInch(screen), fits: fits)
        guard let size = IOSSimulator.phoneSize(actual.size, step: step, fits: fits) else { return nil }
        return (size, actual.percent)
    }

    /// Where the window's own three buttons sit in the phone window: centred in the frame's top, as iPhone
    /// Mirroring has them (the title bar's own height is less). They show only with the frame.
    func placePhoneLights(shown: Bool) {
        guard let window, let close = window.standardWindowButton(.closeButton), let container = close.superview?.superview else { return }
        var f = container.frame
        if f.height != PhoneFrame.top || f.maxY != window.frame.height {
            f.size.height = PhoneFrame.top
            f.origin.y = window.frame.height - PhoneFrame.top
            container.frame = f
        }
        for (i, kind) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
            guard let b = window.standardWindowButton(kind) else { continue }
            b.isHidden = false
            b.setFrameOrigin(NSPoint(x: PhoneFrame.lightsLeft + CGFloat(i) * 20, y: ((close.superview?.frame.height ?? PhoneFrame.top) - b.frame.height) / 2))
            b.alphaValue = shown ? 1 : 0
        }
    }

    /// The window as the phone, or back to a normal window. `phone`: the iPhone alone in this window; `view`: the iPhone
    /// shown here, alone or not. In full screen the window looks like any other (IOSDeviceView).
    func applyPhoneWindow(_ phone: (any PhoneRuntime)?, view: IOSDeviceView?, fullScreen: Bool) {
        guard let window else { return }
        let isFull = window.styleMask.contains(.fullScreen)
        view?.phoneWindow = phone != nil
        view?.fullScreen = phone != nil && fullScreen
        if let phone, let view, let model = phone.model, !fullScreen {
            window.toolbar?.isVisible = false
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.isMovableByWindowBackground = false
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.level = SparehostPrefs.bool(vm: phone.name, "keepOnTop", default: false) ? .floating : .normal
            view.bar.keepOnTop = window.level == .floating
            view.onFrameShown = { [weak self, weak window] shown in
                self?.placePhoneLights(shown: shown)
                window?.invalidateShadow()
            }
            let step = Self.phoneSizeStep(phone.name)
            guard let (screenSize, percent) = phoneScreenSize(phone, step: step) ?? phoneScreenSize(phone, step: 0) else { return }
            view.bar.percent = step == 0 ? percent : 100
            let size = PhoneFrame.contentSize(screen: screenSize)
            window.contentMinSize = size
            window.contentMaxSize = size
            let top = window.frame.maxY
            window.setContentSize(size)
            if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                var frame = window.frame
                frame.origin.y = max(visible.minY, min(top, visible.maxY) - frame.height)
                frame.origin.x = max(visible.minX, min(frame.origin.x, visible.maxX - frame.width))
                window.setFrame(frame, display: true)
            }
            let screenRadius = model.cornerRadius * model.scale * screenSize.height / max(1, model.pixels.height)
            // The frame draws its own outline and the screen rounds itself: the window itself is not clipped.
            view.phoneFrame.bottomRadius = screenRadius + PhoneFrame.side
            window.contentView?.wantsLayer = true
            window.contentView?.layer?.cornerRadius = 0
            placePhoneLights(shown: view.frameShown)
            window.invalidateShadow()
        } else {
            guard window.toolbar?.isVisible == false || window.backgroundColor == .clear else { return }
            window.toolbar?.isVisible = true
            window.titlebarAppearsTransparent = false
            if !isFull && !fullScreen { window.styleMask.remove(.fullSizeContentView) }   // never mid-way into full screen
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(kind)?.isHidden = false
                window.standardWindowButton(kind)?.alphaValue = 1
            }
            window.isOpaque = true
            window.backgroundColor = .windowBackgroundColor
            window.level = .normal
            window.contentMinSize = NSSize(width: 480, height: 320)
            window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            window.contentView?.layer?.cornerRadius = 0
            window.invalidateShadow()
        }
    }

    /// View ▸ Larger, Actual Size, Smaller for the phone window. False when that size isn't possible here.
    func canSetPhoneSize(_ step: Int) -> Bool {
        guard let phone = phoneAlone, window?.styleMask.contains(.fullScreen) == false else { return false }
        return Self.phoneSizeStep(phone.name) != step && phoneScreenSize(phone, step: step) != nil
    }
    func setPhoneSize(_ step: Int) {
        guard let phone = phoneAlone, canSetPhoneSize(step) else { return }
        Self.setPhoneSizeStep(phone.name, step)
        applyPhoneWindow(phone, view: phone.view, fullScreen: false)
    }
}
