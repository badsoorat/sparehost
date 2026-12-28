import AppKit
import TerminalMacCore

// A Windows machine's screen, keys and mouse, over QEMU's screen socket (RFBSession has the protocol). One connection does
// everything: the live view, agents' screenshots, the cards' pictures and all input. It stays on while the machine runs;
// while no tab shows it, it asks for a new picture only once a second.

/// The connection. Its session lives on its own queue; pictures come out as CGImages.
final class ScreenLink: @unchecked Sendable {
    private let queue = DispatchQueue(label: "sparehost.screen", qos: .userInteractive)
    private let session = RFBSession()
    private var link: SocketLink?
    private var latest: CGImage?
    private var quick = false
    private var updates = 0
    private var asking = false
    private var waiters: [(after: Int, CheckedContinuation<Void, Never>)] = []
    private var timer: DispatchSourceTimer?
    /// Both on the main queue.
    var onPicture: ((CGImage) -> Void)?
    var onCursor: ((RFBSession.Cursor) -> Void)?
    var log: (String) -> Void = { _ in }

    /// Connects once QEMU listens there.
    func connect(_ path: String) async throws {
        for _ in 0..<100 {
            let made = queue.sync { () -> Bool in
                link = SocketLink(path: path, queue: queue, onData: { [weak self] in self?.received($0) })
                return link != nil
            }
            if made {
                queue.async { [self] in
                    let timer = DispatchSource.makeTimerSource(queue: queue)
                    timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
                    var ticks = 0
                    timer.setEventHandler { [weak self] in
                        guard let self, session.width > 0 else { return }
                        ticks += 1
                        if quick { session.stayQuick() }
                        if !asking, quick || ticks % 5 == 0 { ask() }
                        flush()
                    }
                    timer.resume()
                    self.timer = timer
                }
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw Failure("The virtual machine's screen didn't answer.")
    }

    func close() { queue.async { [self] in end() } }
    private func end() {
        timer?.cancel(); timer = nil
        link?.close(); link = nil
        waiters.forEach { $0.1.resume() }
        waiters = []
    }

    /// True while a tab shows it: QEMU is asked for each new picture at once.
    func setQuick(_ on: Bool) { queue.async { [self] in quick = on; if on, !asking, session.width > 0 { ask(); flush() } } }

    private func ask(everything: Bool = false) { asking = true; session.requestUpdate(everything: everything) }
    private func flush() { link?.send(session.takeOutgoing()) }

    private func received(_ data: Data) {
        guard !data.isEmpty else { return end() }
        for event in session.receive(data) {
            switch event {
            case .ready: asking = true
            case .resized: break
            case .updated(let changed):
                asking = false
                updates += 1
                if changed { publish() }
                // QEMU's own size and key notes come as updates too, so a waiter counts only ones with a picture.
                if changed { let ready = waiters.filter { $0.after < updates }; waiters.removeAll { $0.after < updates }; ready.forEach { $0.1.resume() } }
                if quick { ask() }
            case .cursor(let cursor): DispatchQueue.main.async { [weak self] in self?.onCursor?(cursor) }
            case .failed(let why): log("screen: \(why)"); flush(); return end()
            }
        }
        flush()
    }

    private func publish() {
        let width = session.width, height = session.height
        guard let provider = CGDataProvider(data: Data(session.pixels) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return }
        latest = image
        DispatchQueue.main.async { [weak self] in self?.onPicture?(image) }
    }

    // MARK: Pictures

    /// The last picture, as it is.
    var picture: CGImage? { queue.sync { latest } }
    var size: (width: Int, height: Int) { queue.sync { (session.width, session.height) } }

    /// A picture taken now: QEMU sends the whole screen again (at most 2 seconds; then the last one).
    func freshPicture() async -> CGImage? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                guard link != nil, session.width > 0 else { continuation.resume(); return }
                let mark = updates
                waiters.append((mark, continuation))
                session.stayQuick()
                ask(everything: true)
                flush()
                queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, let index = waiters.firstIndex(where: { $0.after == mark }) else { return }
                    waiters.remove(at: index).1.resume()
                }
            }
        }
        return picture
    }

    // MARK: Input

    func pointer(x: Int, y: Int, buttons: UInt8) { queue.async { [self] in session.pointer(x: x, y: y, buttons: buttons); flush() } }
    func key(_ code: UInt8, down: Bool) { queue.async { [self] in session.key(code, down: down); flush() } }
    /// Whole presses, in one message: nothing on this Mac can hold a key down (KeyStrokes).
    func press(_ steps: [KeyStrokes.Step]) { queue.async { [self] in session.keys(steps); flush() } }
}

/// The live screen in a tab. Fits the window, keeps its shape, and takes the keys and the mouse while it is in front.
@MainActor
final class WindowsScreenView: NSView {
    private let link: ScreenLink
    private var imageSize = CGSize(width: 1440, height: 900)
    private var buttons: UInt8 = 0
    private var held: Set<UInt16> = []
    private var wheel: CGFloat = 0
    private var pointerShape: NSCursor?
    /// Until Windows hands over its pointer's shape, it draws the pointer itself, and the Mac's hides over the screen.
    private static let hidden = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    init(link: ScreenLink, size: NSSize) {
        self.link = link
        super.init(frame: NSRect(origin: .zero, size: size))
        wantsLayer = true
        layerContentsRedrawPolicy = .never   // its picture comes from outside, never from drawing
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.minificationFilter = .trilinear
        link.onPicture = { [weak self] image in MainActor.assumeIsolated { self?.show(image) } }
        link.onCursor = { [weak self] cursor in MainActor.assumeIsolated { self?.take(cursor) } }
        setAccessibilityRole(.image)
        setAccessibilityLabel("Windows screen")
    }
    required init?(coder: NSCoder) { nil }

    private func show(_ image: CGImage) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer?.contents = image
        CATransaction.commit()
        let size = CGSize(width: image.width, height: image.height)
        if size != imageSize { imageSize = size; window?.invalidateCursorRects(for: self) }
    }

    // MARK: Where things are

    private var shown: CGRect {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }
    private func place(_ event: NSEvent) -> (Int, Int) {
        let at = convert(event.locationInWindow, from: nil), shown = shown
        let x = (at.x - shown.minX) / shown.width * imageSize.width, y = (shown.maxY - at.y) / shown.height * imageSize.height
        return (Int(x.clamped(0, imageSize.width - 1)), Int(y.clamped(0, imageSize.height - 1)))
    }

    // MARK: The mouse

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func resetCursorRects() { addCursorRect(shown, cursor: pointerShape ?? Self.hidden) }
    private func take(_ cursor: RFBSession.Cursor) {
        if cursor.width == 0 || cursor.height == 0 { pointerShape = nil }
        else if let provider = CGDataProvider(data: Data(cursor.pixels) as CFData),
                let image = CGImage(width: cursor.width, height: cursor.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: cursor.width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            pointerShape = NSCursor(image: NSImage(cgImage: image, size: NSSize(width: cursor.width, height: cursor.height)),
                                    hotSpot: NSPoint(x: min(cursor.hotX, cursor.width - 1), y: min(cursor.hotY, cursor.height - 1)))
        }
        window?.invalidateCursorRects(for: self)
    }

    private func move(_ event: NSEvent) { let (x, y) = place(event); link.pointer(x: x, y: y, buttons: buttons) }
    private func button(_ bit: UInt8, _ down: Bool, _ event: NSEvent) {
        if down { buttons |= bit } else { buttons &= ~bit }
        move(event)
    }
    override func mouseMoved(with event: NSEvent) { move(event) }
    override func mouseDragged(with event: NSEvent) { move(event) }
    override func rightMouseDragged(with event: NSEvent) { move(event) }
    override func otherMouseDragged(with event: NSEvent) { move(event) }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self); button(1, true, event) }
    override func mouseUp(with event: NSEvent) { button(1, false, event) }
    override func rightMouseDown(with event: NSEvent) { window?.makeFirstResponder(self); button(4, true, event) }
    override func rightMouseUp(with event: NSEvent) { button(4, false, event) }
    override func otherMouseDown(with event: NSEvent) { button(2, true, event) }
    override func otherMouseUp(with event: NSEvent) { button(2, false, event) }
    override func scrollWheel(with event: NSEvent) {
        // A trackpad moves by points, a wheel by lines; Windows takes notches.
        wheel += event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 30 : 1)
        let notches = Int(wheel)
        guard notches != 0 else { return }
        wheel -= CGFloat(notches)
        let (x, y) = place(event)
        for _ in 0..<min(abs(notches), 20) {
            link.pointer(x: x, y: y, buttons: buttons | (notches > 0 ? 8 : 16))
            link.pointer(x: x, y: y, buttons: buttons)
        }
    }

    // MARK: The keyboard

    private func send(_ code: UInt16, _ down: Bool) {
        guard let pc = PCKeys.code(mac: code) else { return }
        if down { held.insert(code) } else { held.remove(code) }
        link.key(pc, down: down)
    }
    override func keyDown(with event: NSEvent) { if !event.isARepeat { send(event.keyCode, true) } }   // Windows repeats a held key itself
    override func keyUp(with event: NSEvent) { send(event.keyCode, false) }
    /// With Command held, macOS reports no key up, so the key goes down and up at once. Command is the Windows key.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self, event.modifierFlags.contains(.command) else { return false }
        if !event.isARepeat { send(event.keyCode, true); send(event.keyCode, false) }
        return true
    }
    override func flagsChanged(with event: NSEvent) {
        let flags: [UInt16: NSEvent.ModifierFlags] = [0x37: .command, 0x36: .command, 0x38: .shift, 0x3C: .shift, 0x3A: .option, 0x3D: .option, 0x3B: .control, 0x3E: .control]
        if event.keyCode == 0x39 { send(0x39, true); send(0x39, false); return }   // Caps Lock switches at each press
        guard let flag = flags[event.keyCode] else { return }
        // A letter already down as Command goes down or up may never report its own key up.
        if flag == .command { for code in held where flags[code] == nil { send(code, false) } }
        send(event.keyCode, event.modifierFlags.contains(flag) && !held.contains(event.keyCode))
    }
    /// Keys still down when the window loses the keyboard would stay down inside Windows.
    func releaseKeys() { for code in held { send(code, false) }; held = [] }
    override func resignFirstResponder() -> Bool { releaseKeys(); return super.resignFirstResponder() }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        releaseKeys()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardLeft), name: NSWindow.didResignKeyNotification, object: newWindow)
        }
    }
    @objc private func keyboardLeft() { releaseKeys() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); link.setQuick(window != nil) }
}

private extension CGFloat {
    func clamped(_ low: CGFloat, _ high: CGFloat) -> CGFloat { Swift.min(Swift.max(self, low), Swift.max(high, low)) }
}
