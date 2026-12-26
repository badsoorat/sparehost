import AppKit
import IOSurface
import QuartzCore
import TerminalMacCore

/// The live screen and touch of a simulated iPhone or iPad (update 10). Apple offers no supported way to show a simulator
/// inside another app or to touch it, so this uses parts of the person's own Xcode while it runs (CoreSimulator and
/// SimulatorKit), the way Expo's serve-sim and Facebook's idb do; it learns from serve-sim (Apache-2.0) and copies none of
/// it. Nothing of Apple's ships with Sparehost.
///
/// Every private part is looked up and checked before it is used: if a new Xcode moved one, the tab says so and shows
/// Apple's still picture instead of crashing. A crash while connecting is remembered (`trying`), so the next start doesn't
/// try again with the same Xcode until the person asks.
@MainActor
final class SimulatorLink {
    enum Problem: LocalizedError {
        case missing(String)
        var errorDescription: String? {
            if case let .missing(what) = self {
                return "This Xcode doesn't have what Sparehost needs to show the screen (\(what)). A newer Sparehost may fix it."
            }
            return nil
        }
    }

    private typealias Mouse = @convention(c) (UnsafePointer<CGPoint>, UnsafePointer<CGPoint>?, UInt32, Int32, CGFloat, CGFloat, UInt32) -> UnsafeMutableRawPointer?
    private typealias Key = @convention(c) (UInt32, UInt32) -> UnsafeMutableRawPointer?
    private typealias Arbitrary = @convention(c) (UInt32, UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
    private typealias Send = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer, ObjCBool, AnyObject?, AnyObject?) -> Void
    private typealias HIDInit = @convention(c) (AnyObject, Selector, AnyObject, AutoreleasingUnsafeMutablePointer<NSError?>) -> AnyObject?

    private struct Parts {
        var mouse: Mouse, key: Key, arbitrary: Arbitrary?, hidClass: AnyClass, context: NSObject
    }
    private static var parts: [String: Parts] = [:]

    private static func sel(_ s: String) -> Selector { NSSelectorFromString(s) }

    /// Loads Xcode's two frameworks once and checks every function and class this file calls.
    private static func load(_ developer: URL) throws -> Parts {
        if let p = parts[developer.path] { return p }
        let frameworks = ["/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator",
                          developer.deletingLastPathComponent().appendingPathComponent("SharedFrameworks/SimulatorKit.framework/SimulatorKit").path]
        for f in frameworks where dlopen(f, RTLD_NOW) == nil { throw Problem.missing(URL(fileURLWithPath: f).lastPathComponent) }
        let any = UnsafeMutableRawPointer(bitPattern: -2)
        guard let m = dlsym(any, "IndigoHIDMessageForMouseNSEvent") else { throw Problem.missing("touch") }
        guard let k = dlsym(any, "IndigoHIDMessageForKeyboardArbitrary") else { throw Problem.missing("keyboard") }
        guard let hid = NSClassFromString("_TtC12SimulatorKit24SimDeviceLegacyHIDClient"),
              class_getInstanceMethod(hid, sel("initWithDevice:error:")) != nil,
              class_getInstanceMethod(hid, sel("sendWithMessage:freeWhenDone:completionQueue:completion:")) != nil
        else { throw Problem.missing("input client") }
        guard let cls = NSClassFromString("SimServiceContext") as? NSObject.Type,
              cls.responds(to: sel("sharedServiceContextForDeveloperDir:error:")),
              let ctx = cls.perform(sel("sharedServiceContextForDeveloperDir:error:"), with: developer.path, with: nil)?.takeUnretainedValue() as? NSObject,
              ctx.responds(to: sel("deviceSetWithPath:error:"))
        else { throw Problem.missing("device service") }
        let p = Parts(mouse: unsafeBitCast(m, to: Mouse.self), key: unsafeBitCast(k, to: Key.self),
                      arbitrary: dlsym(any, "IndigoHIDMessageForHIDArbitrary").map { unsafeBitCast($0, to: Arbitrary.self) },
                      hidClass: hid, context: ctx)
        parts[developer.path] = p
        return p
    }

    // A crash while connecting: remembered with the Xcode version, so the next try waits for the person.
    static var trying: URL { Store().root.appendingPathComponent("ios-screen-trying") }
    static func crashedBefore(xcodeVersion: String) -> Bool {
        (try? String(contentsOf: trying, encoding: .utf8)) == xcodeVersion
    }
    static func forgetCrash() { try? FileManager.default.removeItem(at: trying) }

    private let p: Parts
    private let device: NSObject
    private var client: NSObject?
    private var descriptors: [NSObject] = []
    private var callbackIDs: [UUID] = []
    private let queue = DispatchQueue(label: "sparehost.ios.frames", qos: .userInteractive)
    private let inputQueue = DispatchQueue(label: "sparehost.ios.input", qos: .userInteractive)
    private var pending = false
    private(set) var surface: IOSurface?
    var onFrame: (() -> Void)?
    var log: (String) -> Void = { _ in }

    init(developer: URL, set: URL, udid: String, xcodeVersion: String) throws {
        try? xcodeVersion.write(to: Self.trying, atomically: true, encoding: .utf8)
        defer { Self.forgetCrash() }   // got this far without crashing; a failure below is an error, not a crash
        p = try Self.load(developer)
        guard let deviceSet = p.context.perform(Self.sel("deviceSetWithPath:error:"), with: set.path, with: nil)?.takeUnretainedValue() as? NSObject,
              let devices = deviceSet.value(forKey: "devices") as? [NSObject],
              let device = devices.first(where: { ($0.value(forKey: "UDID") as? NSUUID)?.uuidString == udid })
        else { throw Failure("The simulated device isn't in Sparehost's list any more.") }
        self.device = device
        try connectScreen()
        connectInput()
    }

    private func connectScreen() throws {
        guard device.responds(to: Self.sel("io")), let io = device.perform(Self.sel("io"))?.takeUnretainedValue() as? NSObject,
              io.responds(to: Self.sel("updateIOPorts")) else { throw Problem.missing("screen ports") }
        io.perform(Self.sel("updateIOPorts"))
        guard let ports = io.value(forKey: "deviceIOPorts") as? [NSObject] else { throw Problem.missing("screen ports") }
        let register = Self.sel("registerScreenCallbacksWithUUID:callbackQueue:frameCallback:surfacesChangedCallback:propertiesChangedCallback:")
        for port in ports where port.responds(to: Self.sel("portIdentifier")) && port.responds(to: Self.sel("descriptor")) {
            guard let id = port.perform(Self.sel("portIdentifier"))?.takeUnretainedValue(), "\(id)" == "com.apple.framebuffer.display",
                  let d = port.perform(Self.sel("descriptor"))?.takeUnretainedValue() as? NSObject,
                  d.responds(to: Self.sel("framebufferSurface")), d.responds(to: register) else { continue }
            descriptors.append(d)
            let uuid = UUID()
            callbackIDs.append(uuid)
            let changed: @convention(block) () -> Void = { [weak self] in self?.frameArrived(surfaces: true) }
            let frame: @convention(block) () -> Void = { [weak self] in self?.frameArrived(surfaces: false) }
            (d as AnyObject).registerScreen(uuid: uuid, callbackQueue: queue, frameCallback: frame, surfacesChangedCallback: changed, propertiesChangedCallback: {})
        }
        guard !descriptors.isEmpty else { throw Problem.missing("screen") }
        surface = pickSurface()
    }

    /// The device's own screen: the largest of its displays, leaving out the very wide ones (CarPlay and the like).
    private func pickSurface() -> IOSurface? {
        descriptors.compactMap { d -> IOSurface? in
            guard let o = d.perform(Self.sel("framebufferSurface"))?.takeUnretainedValue() else { return nil }
            return unsafeBitCast(o, to: IOSurface.self)
        }
        .filter { IOSurfaceGetWidth($0) < 5000 }
        .max { IOSurfaceGetWidth($0) * IOSurfaceGetHeight($0) < IOSurfaceGetWidth($1) * IOSurfaceGetHeight($1) }
    }

    /// Called on the frame queue; tells the view once per screen refresh at most.
    nonisolated private func frameArrived(surfaces: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if surfaces || self.surface == nil { self.surface = self.pickSurface() }
            guard !self.pending else { return }
            self.pending = true
            DispatchQueue.main.async { self.pending = false; self.onFrame?() }
        }
    }

    private func connectInput() {
        var error: NSError?
        let s = Self.sel("initWithDevice:error:")
        guard let imp = class_getMethodImplementation(p.hidClass, s),
              let c = unsafeBitCast(imp, to: HIDInit.self)(Self.allocate(p.hidClass), s, device, &error) as? NSObject
        else { log("iOS: no touch: \(error?.localizedDescription ?? "?")"); return }
        client = c
    }

    var canTouch: Bool { client != nil }

    private static func allocate(_ cls: AnyClass) -> AnyObject { cls.alloc() }

    private func send(_ message: UnsafeMutableRawPointer?) {
        guard let message, let client else { return }
        let s = Self.sel("sendWithMessage:freeWhenDone:completionQueue:completion:")
        guard let imp = class_getMethodImplementation(object_getClass(client)!, s) else { return }
        let done: @convention(block) (NSError?) -> Void = { _ in }
        unsafeBitCast(imp, to: Send.self)(client, s, message, true, inputQueue, done as AnyObject)
    }

    /// A finger at `point` (0–1 across and down the device's own upright screen). `edge` 3 is the bottom edge: a swipe from
    /// there is Home.
    enum Phase { case down, move, up }
    func touch(_ point: CGPoint, _ phase: Phase, edge: UInt32 = 0) {
        var at = CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
        send(p.mouse(&at, nil, 0x32, phase == .up ? 2 : 1, 1, 1, edge))
    }

    func key(_ usage: UInt32, down: Bool) { send(p.key(usage, down ? 1 : 2)) }

    /// Home: a swipe up from the bottom edge, as on an iPhone without a Home button (Apple's Home press is ignored since Xcode 26).
    func home() async {
        let steps = 12
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            touch(CGPoint(x: 0.5, y: 0.995 - 0.445 * t), .move, edge: 3)
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
        touch(CGPoint(x: 0.5, y: 0.55), .up, edge: 3)
    }

    /// The App Switcher: the same swipe up from the bottom edge, stopped halfway and held, as on an iPhone without a Home
    /// button.
    func appSwitcher() async {
        // Timing tried on iOS 27.3 (2026-12-18): a quicker swipe (0.4 s) went Home; 0.75 s up to 60% and 0.8 s still opens it.
        let steps = 30
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            touch(CGPoint(x: 0.5, y: 0.995 - 0.395 * t), .move, edge: 3)
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        for _ in 0..<16 {   // the pause that tells iOS to open the switcher rather than go Home
            touch(CGPoint(x: 0.5, y: 0.6), .move, edge: 3)
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        touch(CGPoint(x: 0.5, y: 0.6), .up, edge: 3)
    }

    /// Spotlight: Command-Space on the device's keyboard, as on an iPhone with a keyboard attached.
    func spotlight() async {
        key(0xE3, down: true)
        try? await Task.sleep(nanoseconds: 30_000_000)
        key(0x2C, down: true); key(0x2C, down: false)
        try? await Task.sleep(nanoseconds: 30_000_000)
        key(0xE3, down: false)
    }

    /// The side (power) button: locks the screen, or wakes it.
    func lock() async {
        guard let arbitrary = p.arbitrary else { return }
        send(arbitrary(0x32, 0x0C, 0x30, 1))
        try? await Task.sleep(nanoseconds: 120_000_000)
        send(arbitrary(0x32, 0x0C, 0x30, 2))
    }

    /// The screen as a picture, for cards and agents.
    func picture() -> CGImage? {
        guard let surface else { return nil }
        let image = CIImage(ioSurface: surface)
        return CIContext(options: [.useSoftwareRenderer: false]).createCGImage(image, from: image.extent)
    }

    func close() {
        let unregister = Self.sel("unregisterScreenCallbacksWithUUID:")
        for (d, id) in zip(descriptors, callbackIDs) where d.responds(to: unregister) { d.perform(unregister, with: id) }
        descriptors = []; callbackIDs = []; client = nil; surface = nil; onFrame = nil
    }
}

@objc private protocol ScreenCallbacks {
    @objc(registerScreenCallbacksWithUUID:callbackQueue:frameCallback:surfacesChangedCallback:propertiesChangedCallback:)
    func registerScreen(uuid: UUID, callbackQueue: DispatchQueue, frameCallback: @convention(block) @escaping () -> Void,
                        surfacesChangedCallback: @convention(block) @escaping () -> Void,
                        propertiesChangedCallback: @convention(block) @escaping () -> Void)
}

/// The iPhone or iPad in a tab or its own window: the live screen, upright and fitted, with the device's own rounded
/// corners; the Mac's pointer is a finger and its keyboard types into it. Before the screen is live it says what is happening.
@MainActor
final class IOSScreenView: NSView {
    private let screenLayer = CALayer()
    private let note = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    var link: (any PhoneLink)? {
        didSet {
            link?.onFrame = { [weak self] in self?.showFrame() }
            showFrame()
        }
    }
    /// The model's screen in pixels and corner radius in its points, for the shape; from Xcode.
    var model: IOSSimulator.Model? { didSet { needsLayout = true } }
    var status: String? { didSet { updateNote() } }
    private var flags: NSEvent.ModifierFlags = []
    private var scrolling: CGPoint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        screenLayer.contentsGravity = .resize
        screenLayer.masksToBounds = true
        screenLayer.backgroundColor = NSColor(white: 0.08, alpha: 1).cgColor
        layer?.addSublayer(screenLayer)
        note.textColor = .secondaryLabelColor
        note.alignment = .center
        note.font = .systemFont(ofSize: 13)
        note.maximumNumberOfLines = 3
        note.lineBreakMode = .byWordWrapping
        note.translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(note); addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor), spinner.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -16),
            note.centerXAnchor.constraint(equalTo: centerXAnchor), note.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 10),
            note.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.8),
        ])
        updateNote()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func updateNote() {
        note.stringValue = status ?? ""
        note.isHidden = status == nil
        spinner.isHidden = status == nil
        if status == nil { spinner.stopAnimation(nil) } else { spinner.startAnimation(nil) }
    }

    /// The device's screen size in pixels: the live picture's, else the model's.
    private var pixels: CGSize {
        if let s = link?.surface { return CGSize(width: IOSurfaceGetWidth(s), height: IOSurfaceGetHeight(s)) }
        return model?.pixels ?? CGSize(width: 1206, height: 2622)
    }

    /// Where the screen sits: as big as fits, its shape kept, centred.
    var screenRect: CGRect {
        let px = pixels, b = bounds
        guard px.width > 0, px.height > 0, b.width > 0, b.height > 0 else { return .zero }
        let k = min(b.width / px.width, b.height / px.height)
        let size = CGSize(width: (px.width * k).rounded(), height: (px.height * k).rounded())
        return CGRect(x: ((b.width - size.width) / 2).rounded(), y: ((b.height - size.height) / 2).rounded(), width: size.width, height: size.height)
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let r = screenRect
        screenLayer.frame = r
        if let model, model.pixels.height > 0 {
            screenLayer.cornerRadius = model.cornerRadius * model.scale * r.height / model.pixels.height
        } else { screenLayer.cornerRadius = r.width * 0.12 }
        CATransaction.commit()
    }

    private func showFrame() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let s = link?.surface {
            if screenLayer.contents as AnyObject? !== s { screenLayer.contents = s; needsLayout = true }
            let changed = NSSelectorFromString("setContentsChanged")
            if screenLayer.responds(to: changed) { screenLayer.perform(changed) } else { screenLayer.contents = nil; screenLayer.contents = s }
        } else { screenLayer.contents = nil }
        CATransaction.commit()
    }

    // MARK: Touch

    private func place(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil), r = screenRect
        guard r.width > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: (p.x - r.minX) / r.width, y: 1 - (p.y - r.minY) / r.height)
    }
    private var downEdge: UInt32 = 0
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let at = place(event)
        guard (0...1).contains(at.x), (0...1).contains(at.y) else { return }
        downEdge = at.y > 0.97 ? 3 : 0
        link?.touch(at, .down, edge: downEdge)
    }
    override func mouseDragged(with event: NSEvent) { link?.touch(place(event), .move, edge: downEdge) }
    override func mouseUp(with event: NSEvent) { link?.touch(place(event), .up, edge: downEdge); downEdge = 0 }

    /// Two-finger scrolling on the trackpad becomes a finger dragging the page, as iOS ignores scroll events.
    override func scrollWheel(with event: NSEvent) {
        guard let link, screenRect.width > 0 else { return }
        let dx = event.scrollingDeltaX / screenRect.width * (event.hasPreciseScrollingDeltas ? 1 : 12)
        let dy = event.scrollingDeltaY / screenRect.height * (event.hasPreciseScrollingDeltas ? 1 : 12)
        if event.phase == .began || (event.phase.isEmpty && event.momentumPhase.isEmpty && scrolling == nil) {
            let start = place(event)
            scrolling = start
            link.touch(start, .down)
        }
        guard var at = scrolling else { return }
        if !event.momentumPhase.isEmpty { return }
        at.x += dx; at.y += dy
        at.x = min(0.98, max(0.02, at.x)); at.y = min(0.97, max(0.03, at.y))
        scrolling = at
        link.touch(at, .move)
        if event.phase == .ended || event.phase == .cancelled || event.phase.isEmpty {
            link.touch(at, .up); scrolling = nil
        }
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        guard let usage = IOSSimulator.hid(mac: event.keyCode) else { return }
        link?.key(usage, down: true)
    }
    override func keyUp(with event: NSEvent) {
        guard let usage = IOSSimulator.hid(mac: event.keyCode) else { return }
        link?.key(usage, down: false)
    }
    override func flagsChanged(with event: NSEvent) {
        let now = event.modifierFlags.intersection([.shift, .control, .option, .command, .capsLock])
        for (flag, usage) in [(NSEvent.ModifierFlags.shift, UInt32(0xE1)), (.control, 0xE0), (.option, 0xE2), (.command, 0xE3)]
        where now.contains(flag) != flags.contains(flag) { link?.key(usage, down: now.contains(flag)) }
        if now.contains(.capsLock) != flags.contains(.capsLock) { link?.key(0x39, down: true); link?.key(0x39, down: false) }
        flags = now
    }
    /// Command-key shortcuts go to the iPad (Command-C, Command-V…) while it has the keyboard, except Sparehost's own window
    /// keys (Command-W, Command-Q, Command-Tab are the Mac's).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown,
              let chars = event.charactersIgnoringModifiers?.lowercased(), !["w", "q", "h", "m", ",", "`", "f"].contains(chars),
              !Self.phoneKeys(event),
              let usage = IOSSimulator.hid(mac: event.keyCode) else { return super.performKeyEquivalent(with: event) }
        link?.key(usage, down: true); link?.key(usage, down: false)
        return true
    }
    /// The phone's own menu keys (View and Virtual Machine): Command-1, 2, 3 (Home Screen, App Switcher, Spotlight), Command-+,
    /// 0, − (sizes), Command-L (Lock, as in Apple's Simulator), Shift-Command-S (Screenshot), Option-Command-T (Keep on Top).
    static func phoneKeys(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let c = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command || mods == [.command, .shift] { if ["1", "2", "3", "0", "=", "+", "-", "l"].contains(c) { return true } }
        if mods == [.command, .shift], c == "s" { return true }
        if mods == .command, c == "[" { return true }   // Back, on an Android phone
        if mods == [.command, .option], c == "t" || c == "†" { return true }
        return false
    }
    override func resignFirstResponder() -> Bool {
        for (flag, usage) in [(NSEvent.ModifierFlags.shift, UInt32(0xE1)), (.control, 0xE0), (.option, 0xE2), (.command, 0xE3)] where flags.contains(flag) {
            link?.key(usage, down: false)
        }
        flags = []
        return super.resignFirstResponder()
    }
}
