import AppKit
import SwiftUI
import TerminalMacCore

// The iPhone or iPad's own controls and its phone window (update 10).
//
// In a Sparehost window with other tabs it is a tab like any other, with a bar over the screen: the device menu, Home,
// Lock, Screenshot. Pulled out on its own, the window becomes the phone, like iPhone Mirroring: at its true physical
// size (as a real one would look held against the screen), just the screen with its own rounded corners, no title bar,
// not stretchable; or full screen. The bar then shows only while the pointer is near the top, and the window is dragged
// by it.

@MainActor
final class IOSBarModel: ObservableObject {
    @Published var deviceName = ""
    @Published var phones: [IOSSimulator.Model] = []
    @Published var pads: [IOSSimulator.Model] = []
    @Published var made: Set<String> = []
    @Published var current = ""
    @Published var phoneWindow = false
    @Published var keepOnTop = false
    @Published var percent = 100
    var pick: (String) -> Void = { _ in }
    var home: () -> Void = {}
    var lock: () -> Void = {}
    var screenshot: () -> Void = {}
    var fullScreen: () -> Void = {}
    var setKeepOnTop: (Bool) -> Void = { _ in }
    var backIntoSparehost: () -> Void = {}
    var openMenu: () -> Void = {}
}

struct IOSBar: View {
    @ObservedObject var model: IOSBarModel

    var body: some View {
        HStack(spacing: 2) {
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
                Label(model.deviceName, systemImage: model.deviceName.hasPrefix("iPad") ? "ipad" : "iphone")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Show another iPhone or iPad. Each one keeps its own apps; the one you leave is shut down.")
            .simultaneousGesture(TapGesture().onEnded { model.openMenu() })
            if model.percent < 100 {
                Text("\(model.percent)%").font(.caption).foregroundStyle(.secondary)
                    .help("Shown smaller than its true size: it doesn't fit this screen.")
            }
            Spacer(minLength: 8)
            button("house", "Home") { model.home() }
            button("lock", "Lock") { model.lock() }
            button("camera", "Screenshot, saved to the Desktop") { model.screenshot() }
            if model.phoneWindow {
                button(model.keepOnTop ? "pin.fill" : "pin", model.keepOnTop ? "Keep on Top is on" : "Keep on Top") { model.setKeepOnTop(!model.keepOnTop) }
                button("arrow.up.left.and.arrow.down.right", "Full Screen") { model.fullScreen() }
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

/// A view that drags its window: the bar's empty space, in the phone window.
final class WindowDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

/// The iPhone's whole content: its screen and its bar.
@MainActor
final class IOSDeviceView: NSView {
    let screen: IOSScreenView
    let bar = IOSBarModel()
    private let barBack = WindowDragView()
    private lazy var barHost = NSHostingView(rootView: IOSBar(model: bar))
    private var tracking: NSTrackingArea?
    private var hideTimer: Timer?
    static let barHeight: CGFloat = 34

    /// On its own, as the phone: the bar floats and shows on hover; the corners outside the screen are see-through.
    var phoneWindow = false {
        didSet {
            bar.phoneWindow = phoneWindow
            screen.layer?.backgroundColor = phoneWindow && window?.styleMask.contains(.fullScreen) != true ? NSColor.clear.cgColor : NSColor.black.cgColor
            setBar(visible: !phoneWindow)
            needsLayout = true
        }
    }

    init(screen: IOSScreenView) {
        self.screen = screen
        super.init(frame: screen.frame)
        wantsLayer = true
        addSubview(screen)
        barBack.wantsLayer = true
        barBack.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.92).cgColor
        barBack.addSubview(barHost)
        addSubview(barBack)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let b = bounds, h = Self.barHeight
        barBack.frame = NSRect(x: 0, y: b.height - h, width: b.width, height: h)
        barHost.frame = barBack.bounds
        screen.frame = phoneWindow ? b : NSRect(x: 0, y: 0, width: b.width, height: max(0, b.height - h))
        barBack.layer?.cornerRadius = phoneWindow ? 10 : 0
        if phoneWindow { barBack.frame = barBack.frame.insetBy(dx: 10, dy: 0).offsetBy(dx: 0, dy: -10) ; barHost.frame = barBack.bounds }
    }

    // The bar on hover, in the phone window.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseMoved(with event: NSEvent) {
        guard phoneWindow else { return }
        let p = convert(event.locationInWindow, from: nil)
        if p.y > bounds.height - 70 { setBar(visible: true); hideTimer?.invalidate(); hideTimer = nil }
        else if !barBack.isHidden, hideTimer == nil {
            hideTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.setBar(visible: false); self?.hideTimer = nil }
            }
        }
    }
    override func mouseExited(with event: NSEvent) { if phoneWindow { setBar(visible: false) } }

    private func setBar(visible: Bool) {
        guard barBack.isHidden == visible else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            barBack.animator().alphaValue = visible ? 1 : 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.barBack.isHidden = !visible }
        }
        if visible { barBack.isHidden = false }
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

    /// The window as the phone at its true size, or back to a normal window.
    func applyPhoneWindow(_ phone: IOSRuntime?, view: IOSDeviceView?) {
        guard let window else { return }
        let isFull = window.styleMask.contains(.fullScreen)
        if let phone, let view, let model = phone.model {
            view.phoneWindow = true
            window.toolbar?.isVisible = false
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window.standardWindowButton(kind)?.isHidden = true }
            window.isOpaque = false
            window.backgroundColor = .clear
            window.isMovableByWindowBackground = false
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.level = SparehostPrefs.bool(vm: phone.name, "keepOnTop", default: false) ? .floating : .normal
            view.bar.keepOnTop = window.level == .floating
            guard !isFull, let screen = window.screen ?? NSScreen.main else { return }
            let free = screen.visibleFrame.size
            let size = IOSSimulator.trueSize(model, macPointsPerInch: Self.pointsPerInch(screen), fits: CGSize(width: free.width - 20, height: free.height - 10))
            view.bar.percent = size.percent
            window.contentMinSize = size.size
            window.contentMaxSize = size.size
            let top = window.frame.maxY
            window.setContentSize(size.size)
            var frame = window.frame
            frame.origin.y = min(top, screen.visibleFrame.maxY) - frame.height
            frame.origin.y = max(screen.visibleFrame.minY, frame.origin.y)
            window.setFrame(frame, display: true)
            window.contentView?.wantsLayer = true
            window.contentView?.layer?.cornerRadius = model.cornerRadius * model.scale * size.size.height / max(1, model.pixels.height)
            window.contentView?.layer?.masksToBounds = true
            window.invalidateShadow()
        } else {
            guard window.toolbar?.isVisible == false || window.backgroundColor == .clear else { return }
            view?.phoneWindow = false
            window.toolbar?.isVisible = true
            window.titlebarAppearsTransparent = false
            if !isFull { window.styleMask.remove(.fullSizeContentView) }
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window.standardWindowButton(kind)?.isHidden = false }
            window.isOpaque = true
            window.backgroundColor = .windowBackgroundColor
            window.level = .normal
            window.contentMinSize = NSSize(width: 480, height: 320)
            window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            window.contentView?.layer?.cornerRadius = 0
            window.invalidateShadow()
        }
    }
}
