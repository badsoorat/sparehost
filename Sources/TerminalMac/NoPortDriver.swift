// NoPortDriver.swift: drive a virtual Mac from the host with NO network listener (Phase 1b).
// Works for every macOS version. Apple's VNC server worked but listens on every network
// interface; these are the same private calls that server makes, called directly, so nothing listens at all.
//
// Uses private Virtualization.framework classes. Found and checked by runtime inspection on macOS 26.6.2 (25G83),
// 2026-12-10.
//
//   screen   VZGraphicsDisplay  -_takeScreenshotWithCompletionHandler:   v24@0:8@?16   block ^(id cgImage, NSError *error)
//   keys     _VZKeyboard        -sendKeyEvents:                          v24@0:8@16    NSArray<_VZKeyEvent *>
//            _VZKeyEvent        -initWithType:keyCode:                   @28@0:8q16S24 type 0 = down, 1 = up; keyCode = macOS kVK_* code
//   pointer  _VZScreenCoordinatePointingDevice -sendPointerEvents:      v24@0:8@16    NSArray<_VZScreenCoordinatePointerEvent *>
//            _VZScreenCoordinatePointerEvent -initWithLocation:pressedButtons:  @40@0:8{CGPoint=dd}16q32
//                                     location 0...1 with (0,0) at the TOP-left; buttons 1 = left, 2 = right, 4 = middle
//   scroll   _VZPointingDevice  -sendScrollWheelEvents:                  v24@0:8@16    NSArray<_VZScrollWheelEvent *>
//            _VZScrollWheelEvent -initWithScrollingDeltaX:scrollingDeltaY:acceleratedScrollingDeltaX:
//                                 acceleratedScrollingDeltaY:scrollPhase:momentumPhase:  @64@0:8d16d24d32d40Q48Q56
//   devices  VZVirtualMachine   -_keyboards, -_pointingDevices           @16@0:8       NSArray
//
// Rules found in the code:
// - Every call must be made on the VM's queue (the framework calls dispatch_assert_queue). Sparehost's VMs use the main queue.
// - The pointer device must be VZUSBScreenCoordinatePointingDeviceConfiguration (Sparehost's). A Mac trackpad config gives a
//   different device class and this driver refuses it.
// - scrollPhase must be 0, 1, 4, 8, 16 or 32 and momentumPhase 0, 1, 4 or 8, or the framework traps (crashes the app).
//   This driver always sends 0/0, like Apple's own VNC server does.
// - keyCode must be a macOS virtual key code up to 0xB2; anything unknown is dropped by the framework.

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ObjectiveC
import UniformTypeIdentifiers
import Virtualization

@objc protocol NPVirtualMachine: NSObjectProtocol {
    @objc(_keyboards) var npKeyboards: [AnyObject] { get }
    @objc(_pointingDevices) var npPointingDevices: [AnyObject] { get }
}

@objc protocol NPKeyboard: NSObjectProtocol {
    @objc(sendKeyEvents:) func npSend(keyEvents: [AnyObject])
}

@objc protocol NPKeyEvent: NSObjectProtocol {
    @objc(initWithType:keyCode:) init(npType: Int, keyCode: UInt16)
}

@objc protocol NPPointingDevice: NSObjectProtocol {
    @objc(sendPointerEvents:) func npSend(pointerEvents: [AnyObject])
    @objc(sendScrollWheelEvents:) func npSend(scrollWheelEvents: [AnyObject])
}

@objc protocol NPPointerEvent: NSObjectProtocol {
    @objc(initWithLocation:pressedButtons:) init(npLocation: CGPoint, pressedButtons: Int)
}

@objc protocol NPScrollWheelEvent: NSObjectProtocol {
    @objc(initWithScrollingDeltaX:scrollingDeltaY:acceleratedScrollingDeltaX:acceleratedScrollingDeltaY:scrollPhase:momentumPhase:)
    init(npDeltaX: Double, deltaY: Double, acceleratedX: Double, acceleratedY: Double, scrollPhase: UInt, momentumPhase: UInt)
}

@objc protocol NPDisplay: NSObjectProtocol {
    @objc(_takeScreenshotWithCompletionHandler:) func npTakeScreenshot(_ completion: @escaping (AnyObject?, NSError?) -> Void)
}

struct NoPortError: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}

/// Checks that every private class and selector the driver needs exists. Returns the problems (empty = all present).
enum NoPortAPI {
    static let needs: [(cls: String, sel: String)] = [
        ("VZVirtualMachine", "_keyboards"),
        ("VZVirtualMachine", "_pointingDevices"),
        ("VZGraphicsDisplay", "_takeScreenshotWithCompletionHandler:"),
        ("_VZKeyboard", "sendKeyEvents:"),
        ("_VZKeyEvent", "initWithType:keyCode:"),
        ("_VZScreenCoordinatePointingDevice", "sendPointerEvents:"),
        ("_VZPointingDevice", "sendScrollWheelEvents:"),
        ("_VZScreenCoordinatePointerEvent", "initWithLocation:pressedButtons:"),
        ("_VZScrollWheelEvent", "initWithScrollingDeltaX:scrollingDeltaY:acceleratedScrollingDeltaX:acceleratedScrollingDeltaY:scrollPhase:momentumPhase:"),
    ]
    /// Type encodings seen on macOS 26.6.2. A mismatch means Apple changed the method; stop rather than guess.
    static let encodings: [String: String] = [
        "_keyboards": "@16@0:8",
        "_pointingDevices": "@16@0:8",
        "_takeScreenshotWithCompletionHandler:": "v24@0:8@?16",
        "sendKeyEvents:": "v24@0:8@16",
        "initWithType:keyCode:": "@28@0:8q16S24",
        "sendPointerEvents:": "v24@0:8@16",
        "sendScrollWheelEvents:": "v24@0:8@16",
        "initWithLocation:pressedButtons:": "@40@0:8{CGPoint=dd}16q32",
        "initWithScrollingDeltaX:scrollingDeltaY:acceleratedScrollingDeltaX:acceleratedScrollingDeltaY:scrollPhase:momentumPhase:": "@64@0:8d16d24d32d40Q48Q56",
    ]

    static func problems() -> [String] {
        var out: [String] = []
        for (name, sel) in needs {
            guard let cls = NSClassFromString(name) else { out.append("missing class \(name)"); continue }
            guard let method = class_getInstanceMethod(cls, NSSelectorFromString(sel)) else { out.append("missing -[\(name) \(sel)]"); continue }
            let enc = method_getTypeEncoding(method).map { String(cString: $0) } ?? "?"
            if let want = encodings[sel], want != enc { out.append("-[\(name) \(sel)] is \(enc), expected \(want)") }
        }
        return out
    }

    /// Adds the protocols above to the private classes so Swift can call them. Safe to call more than once.
    static func attach() throws {
        let problems = problems()
        guard problems.isEmpty else { throw NoPortError("private API changed: " + problems.joined(separator: "; ")) }
        let pairs: [(String, Protocol)] = [
            ("VZVirtualMachine", NPVirtualMachine.self), ("VZGraphicsDisplay", NPDisplay.self),
            ("_VZKeyboard", NPKeyboard.self), ("_VZKeyEvent", NPKeyEvent.self),
            ("_VZPointingDevice", NPPointingDevice.self), ("_VZScreenCoordinatePointerEvent", NPPointerEvent.self),
            ("_VZScrollWheelEvent", NPScrollWheelEvent.self),
        ]
        for (name, proto) in pairs { class_addProtocol(NSClassFromString(name)!, proto) }
    }
}

/// US-layout key codes (Carbon kVK_*). The guest turns codes into characters with ITS keyboard layout.
enum NoPortKeys {
    static let named: [String: UInt16] = [
        "return": 0x24, "enter": 0x24, "tab": 0x30, "space": 0x31, "delete": 0x33, "backspace": 0x33, "escape": 0x35, "esc": 0x35,
        "cmd": 0x37, "command": 0x37, "shift": 0x38, "capslock": 0x39, "option": 0x3A, "alt": 0x3A, "control": 0x3B, "ctrl": 0x3B,
        "rightcmd": 0x36, "rightshift": 0x3C, "rightoption": 0x3D, "rightcontrol": 0x3E, "fn": 0x3F,
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61, "f7": 0x62, "f8": 0x64, "f9": 0x65, "f10": 0x6D,
        "f11": 0x67, "f12": 0x6F, "home": 0x73, "pageup": 0x74, "forwarddelete": 0x75, "end": 0x77, "pagedown": 0x79,
        "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
    ]
    static let modifiers: Set<UInt16> = [0x37, 0x38, 0x3A, 0x3B, 0x36, 0x3C, 0x3D, 0x3E, 0x3F]
    private static let plain: [Character: UInt16] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07, "c": 0x08, "v": 0x09, "b": 0x0B,
        "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16,
        "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20, "[": 0x21,
        "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29, "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D,
        "m": 0x2E, ".": 0x2F, "`": 0x32, " ": 0x31, "\n": 0x24, "\t": 0x30,
    ]
    private static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0", "_": "-", "+": "=",
        "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    /// The key code for a character and whether Shift is needed, or nil if a US keyboard can't type it.
    static func code(for ch: Character) -> (UInt16, Bool)? {
        if let code = plain[ch] { return (code, false) }
        if let base = shifted[ch], let code = plain[base] { return (code, true) }
        if ch.isUppercase, let lower = ch.lowercased().first, let code = plain[lower] { return (code, true) }
        return nil
    }

    /// "cmd+shift+3", "escape", "a", "0x31" → modifier codes and the main key code.
    static func parse(_ spec: String) throws -> (mods: [UInt16], key: UInt16) {
        var codes: [UInt16] = []
        for part in spec.lowercased().split(separator: "+").map(String.init) {
            if let c = named[part] { codes.append(c) }
            else if part.hasPrefix("0x"), let c = UInt16(part.dropFirst(2), radix: 16) { codes.append(c) }
            else if part.count == 1, let (c, _) = code(for: Character(part)) { codes.append(c) }
            else { throw NoPortError("unknown key '\(part)'") }
        }
        guard let key = codes.last else { throw NoPortError("empty key") }
        return (Array(codes.dropLast()), key)
    }
}

/// Screenshots, keys, clicks and scrolling for one running VZVirtualMachine, without any network listener.
/// Must be used on the VM's queue; written for Sparehost, whose VMs run on the main queue.
@MainActor
final class NoPortDriver {
    enum Button: Int { case left = 1, right = 2, middle = 4 }

    let vm: VZVirtualMachine
    let display: VZGraphicsDisplay
    private let keyboard: NPKeyboard
    private let pointer: NPPointingDevice
    private let KeyEvent: NPKeyEvent.Type
    private let PointerEvent: NPPointerEvent.Type
    private let ScrollEvent: NPScrollWheelEvent.Type
    /// Pause between input events. Sparehost's own toolbar keys use 20 ms.
    var gap: Duration = .milliseconds(20)
    private var pressed = 0
    private var location = CGPoint(x: 0.5, y: 0.5)

    init(vm: VZVirtualMachine, graphicsDevice: Int = 0, display: Int = 0) throws {
        try NoPortAPI.attach()
        guard let machine = (vm as AnyObject) as? NPVirtualMachine else { throw NoPortError("VZVirtualMachine has no _keyboards") }
        guard let keyboard = machine.npKeyboards.lazy.compactMap({ $0 as? NPKeyboard }).first else {
            throw NoPortError("this VM has no keyboard (add VZUSBKeyboardConfiguration)")
        }
        let screenPointer: AnyClass = NSClassFromString("_VZScreenCoordinatePointingDevice")!
        guard let pointer = machine.npPointingDevices.first(where: { $0.isKind(of: screenPointer) }) as? NPPointingDevice else {
            throw NoPortError("this VM has no screen-coordinate pointer (add VZUSBScreenCoordinatePointingDeviceConfiguration)")
        }
        guard vm.graphicsDevices.indices.contains(graphicsDevice), vm.graphicsDevices[graphicsDevice].displays.indices.contains(display) else {
            throw NoPortError("this VM has no graphics display \(graphicsDevice).\(display)")
        }
        guard let KeyEvent = NSClassFromString("_VZKeyEvent") as? NPKeyEvent.Type,
              let PointerEvent = NSClassFromString("_VZScreenCoordinatePointerEvent") as? NPPointerEvent.Type,
              let ScrollEvent = NSClassFromString("_VZScrollWheelEvent") as? NPScrollWheelEvent.Type else {
            throw NoPortError("could not use the private event classes")
        }
        self.vm = vm
        self.display = vm.graphicsDevices[graphicsDevice].displays[display]
        self.keyboard = keyboard
        self.pointer = pointer
        self.KeyEvent = KeyEvent
        self.PointerEvent = PointerEvent
        self.ScrollEvent = ScrollEvent
    }

    /// The display size in pixels, the same size the screenshots have.
    var sizeInPixels: CGSize { display.sizeInPixels }

    // MARK: Screen

    /// The display's current frame, straight from the VM process (no view, window or port needed).
    func screenshot() async throws -> CGImage {
        guard let shooter = (display as AnyObject) as? NPDisplay else { throw NoPortError("display has no screenshot method") }
        return try await withCheckedThrowingContinuation { (done: CheckedContinuation<CGImage, Error>) in
            shooter.npTakeScreenshot { object, error in
                if let error { done.resume(throwing: error); return }
                guard let object else { done.resume(throwing: NoPortError("screenshot returned nothing")); return }
                if CFGetTypeID(object) == CGImage.typeID { done.resume(returning: object as! CGImage); return }
                if let image = object as? NSImage, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    done.resume(returning: cg); return
                }
                done.resume(throwing: NoPortError("screenshot returned \(Swift.type(of: object))"))
            }
        }
    }

    // MARK: Keyboard

    func key(_ code: UInt16, down: Bool) {
        keyboard.npSend(keyEvents: [KeyEvent.init(npType: down ? 0 : 1, keyCode: code)])
    }

    /// Presses a key with modifiers held, the way a real keyboard sends it: modifiers down, key down/up, modifiers up.
    func press(_ code: UInt16, modifiers: [UInt16] = []) async {
        for m in modifiers { key(m, down: true); await pause() }
        key(code, down: true); await pause()
        key(code, down: false); await pause()
        for m in modifiers.reversed() { key(m, down: false); await pause() }
    }

    /// "cmd+space", "escape", "cmd+shift+3". ⌘ is plain kVK_Command (0x37) here, not VNC's Alt keysym.
    func press(_ spec: String) async throws {
        let (mods, key) = try NoPortKeys.parse(spec)
        await press(key, modifiers: mods)
    }

    /// Types text on a US layout. Throws before sending anything if a character can't be typed.
    func type(_ text: String) async throws {
        let codes = try text.map { ch -> (UInt16, Bool) in
            guard let c = NoPortKeys.code(for: ch) else { throw NoPortError("can't type '\(ch)' on a US layout") }
            return c
        }
        let normal = gap
        gap = .milliseconds(8)   // typing: about as fast as a quick typist's keyboard, so long text fits a 15 s timeout
        defer { gap = normal }
        for (code, shift) in codes { await press(code, modifiers: shift ? [0x38] : []) }
    }

    /// Whether every character can be typed on a US layout (else the guest helper types it, as Unicode).
    static func canType(_ text: String) -> Bool { text.allSatisfy { NoPortKeys.code(for: $0) != nil } }

    // MARK: Pointer (pixel coordinates, top-left origin, same as the screenshot)

    private func normalized(_ pixel: CGPoint) -> CGPoint {
        let size = sizeInPixels
        guard size.width > 0, size.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: min(max(pixel.x / size.width, 0), 1), y: min(max(pixel.y / size.height, 0), 1))
    }

    private func sendPointer() {
        pointer.npSend(pointerEvents: [PointerEvent.init(npLocation: location, pressedButtons: pressed)])
    }

    func move(to pixel: CGPoint) async {
        location = normalized(pixel)
        sendPointer(); await pause()
    }

    func button(_ button: Button, down: Bool) async {
        if down { pressed |= button.rawValue } else { pressed &= ~button.rawValue }
        sendPointer(); await pause()
    }

    func click(at pixel: CGPoint, button: Button = .left, count: Int = 1) async {
        await move(to: pixel)
        for _ in 0..<max(count, 1) {
            await self.button(button, down: true)
            await self.button(button, down: false)
        }
    }

    func drag(from start: CGPoint, to end: CGPoint, steps: Int = 12) async {
        await move(to: start)
        await button(.left, down: true)
        for i in 1...max(steps, 1) {
            let t = CGFloat(i) / CGFloat(max(steps, 1))
            await move(to: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
        }
        await button(.left, down: false)
    }

    /// Mouse-wheel notches at the current pointer position. One notch = what Apple's VNC server sends per wheel click
    /// (delta 10, accelerated delta 1). Positive dy = VNC wheel button 4 ("up"), which scrolled Finder's content down in
    /// the 2026-12-10 VNC test (the guest has natural scrolling on).
    func scroll(dy: Int, dx: Int = 0) async {
        let steps = max(abs(dy), abs(dx))
        guard steps > 0 else { return }
        for i in 0..<steps {
            let sy = i < abs(dy) ? Double(dy.signum()) : 0
            let sx = i < abs(dx) ? Double(dx.signum()) : 0
            let event = ScrollEvent.init(npDeltaX: sx * 10, deltaY: sy * 10, acceleratedX: sx, acceleratedY: sy, scrollPhase: 0, momentumPhase: 0)
            pointer.npSend(scrollWheelEvents: [event])
            await pause()
        }
    }

    /// Lets go of every button and modifier, e.g. after an aborted script.
    func releaseAll() async {
        if pressed != 0 { pressed = 0; sendPointer() }
        for m in NoPortKeys.modifiers { key(m, down: false) }
        await pause()
    }

    private func pause() async { try? await Task.sleep(for: gap) }
}
