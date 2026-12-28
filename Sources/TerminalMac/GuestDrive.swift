import AppKit
import ImageIO
import UniformTypeIdentifiers
import Virtualization
import TerminalMacCore

// Phase 1b. `sparehost action …` and the MCP server's tools (screenshot, click, move, drag, scroll, type, key,
// status) keep their names, arguments and replies, so agents need no change. They now go to the Sparehost process that
// runs the virtual Mac (host-control/, action "drive"), which takes the screenshot and presses the keys itself with
// Apple's own calls (NoPortDriver): no helper inside the guest, no Screen Recording or Accessibility to allow there, no
// network port, and it works at the login screen and on every macOS version. Only when that process can't (an older
// Sparehost, or a macOS update that changed Apple's private calls) does the request go to the guest helper, as before.
//
// Coordinates are the guest's points, as the helper's were: a screenshot is point-sized, so its pixels are the
// coordinates the other actions take.

enum GuestActions {
    /// Sends one guest action; the reply is the same as the guest helper's. A screenshot is written to the virtual Mac's
    /// exchange folder as image-<request id>.png, where the helper wrote it.
    static func call(_ request: Request, store: Store, name: String) async throws -> Reply {
        try await call(request, directory: try store.directory(name), name: name)
    }
    static func call(_ request: Request, directory: URL, name: String) async throws -> Reply {
        var arguments = request.arguments
        arguments["verb"] = request.action
        arguments["requestID"] = request.id.uuidString
        let wrapped = Request(action: "drive", arguments: arguments, timeout: max(1, request.deadline.timeIntervalSinceNow))
        do {
            return try await Mailbox(directory.appendingPathComponent("host-control")).call(wrapped)
        } catch let error where fallsBack(error) {
            let helper = try Mailbox(directory.appendingPathComponent("exchange"))
            if ["screenshot", "snapshot"].contains(request.action) {
                // The helper picks a request up within a second when it runs; if it doesn't, neither way can take the
                // picture: say so plainly (ScreenshotRule) in about 3 seconds instead of a bare timeout.
                do { _ = try await helper.call(Request(action: "status", timeout: 3)) }
                catch let timeout as MailboxTimeout where !timeout.pickedUp { throw Failure(ScreenshotRule.unavailable(name)) }
            }
            return try await helper.call(request)
        }
    }

    /// How long to wait for `text` to be typed: Windows takes about 25 characters a second.
    static func typingTime(_ text: String) -> Double { max(30, 10 + Double(text.count) / 20) }

    /// Errors that mean "ask the guest helper instead": an older Sparehost runs this virtual Mac, the private calls
    /// changed, or the text has characters a US keyboard can't type.
    static func fallsBack(_ error: Error) -> Bool {
        let text = error.localizedDescription
        return text.hasPrefix(GuestDrive.unavailable) || text == "Unknown lifecycle action"
    }
}

@MainActor
enum GuestDrive {
    nonisolated static let unavailable = "direct input unavailable"

    /// Runs one action on a virtual Mac running in this process.
    static func run(_ request: Request, on runtime: MachineRuntime) async throws -> [String: String] {
        let arguments = request.arguments
        let verb = arguments["verb"] ?? ""
        let driver: NoPortDriver
        do { driver = try runtime.driver() } catch { throw Failure("\(unavailable): \(error)") }
        let scale = CGFloat(runtime.machine.displayScale)
        let pixels = driver.sizeInPixels
        let points = CGSize(width: (pixels.width / scale).rounded(), height: (pixels.height / scale).rounded())

        func number(_ key: String, _ range: ClosedRange<Int>) throws -> Int {
            guard let raw = arguments[key], let value = Int(raw), range.contains(value) else { throw Failure("Invalid \(key); expected \(range)") }
            return value
        }
        func point(_ x: String = "x", _ y: String = "y") throws -> CGPoint {
            let px = try number(x, 0...max(0, Int(points.width) - 1)), py = try number(y, 0...max(0, Int(points.height) - 1))
            return CGPoint(x: (CGFloat(px) + 0.5) * scale, y: (CGFloat(py) + 0.5) * scale)
        }

        switch verb {
        case "status":
            return ["driver": "direct", "width": String(Int(points.width)), "height": String(Int(points.height)),
                    "screenRecording": "true", "accessibility": "true", "version": sparehostVersion]
        case "screenshot", "snapshot":
            guard let id = arguments["requestID"], UUID(uuidString: id) != nil else { throw Failure("Missing request id") }
            // The picture Sparehost's own screen view holds, wherever it is: on screen, off screen, or backstage
            // (1.0.2.3; ViewPicture: Apple's screenshot call is never used). Before the first frame the guest helper
            // takes it (GuestActions), or the agent is told why it can't.
            guard let image = await runtime.livePicture() else {
                // Ubuntu has no helper of the Mac kind to ask instead: say it at once.
                if runtime.machine.isUbuntu { throw Failure("“\(runtime.name)” has no picture yet: its screen is still starting. Try again in a few seconds.") }
                throw Failure("\(unavailable): its screen view (\(runtime.screen.rawValue)) has no picture yet")
            }
            let sized = scale == 1 ? image : (resize(image, to: points) ?? image)
            guard let png = pngData(sized) else { throw Failure("Cannot encode the screenshot") }
            let name = "image-\(id).png"
            try Mailbox(runtime.exchange).write(png, named: name)
            return ["image": name, "width": String(sized.width), "height": String(sized.height)]
        case "click":
            let at = try point()
            let button: NoPortDriver.Button = arguments["button"] == "right" ? .right : .left
            // Ubuntu takes two clicks 20 ms apart as one (seen 2026-12-29: 4 of 4 double-clicks did nothing); a short rest
            // between them makes it a double-click.
            await driver.click(at: at, button: button, count: arguments["double"] == "true" ? 2 : 1,
                               rest: runtime.machine.isUbuntu ? .milliseconds(120) : .zero)
        case "move":
            await driver.move(to: try point())
        case "drag":
            let start = try point(), end = try point("x2", "y2")
            let steps = max(2, min(30, Int(hypot(end.x - start.x, end.y - start.y) / (12 * scale))))
            await driver.drag(from: start, to: end, steps: steps)
        case "scroll":
            if arguments["x"] != nil { await driver.move(to: try point()) }
            let dy = try number("dy", -1000...1000)
            let dx = arguments["dx"] == nil ? 0 : try number("dx", -1000...1000)
            // The helper scrolled by pixels (negative dy: further down the page); one wheel notch is about 40.
            // A virtual Mac scrolls the "natural" way, so the wheel is turned over for it. Ubuntu doesn't: there the
            // wheel goes as it is (seen 2026-12-29: with the Mac's sign, negative dy scrolled up).
            // One notch moves Ubuntu about a third of a line (seen: 10 notches, 3 lines), so it gets six for each.
            let turn = runtime.machine.isUbuntu ? 6 : -1
            await driver.scroll(dy: notches(dy) * turn, dx: notches(dx) * turn)
        case "type":
            guard let text = arguments["text"], text.utf8.count <= 32768 else { throw Failure("Provide text (maximum 32 KiB)") }
            guard NoPortDriver.canType(text) else {
                // A virtual Mac's helper can type these; Ubuntu has no such helper, so say it at once, before any key.
                if runtime.machine.isUbuntu { throw Failure("Ubuntu takes only what a US keyboard can type. Nothing was typed.") }
                throw Failure("\(unavailable): the text has characters a US keyboard can't type")
            }
            try await driver.type(text)
        case "key":
            let (modifiers, key) = try parse(arguments["key"] ?? "")
            await driver.press(key, modifiers: modifiers)
        default:
            throw Failure("Unknown guest action: \(verb)")
        }
        return [:]
    }

    /// The helper's key names and modifiers ("cmd+space", "delete" is forward delete, "backspace" deletes left).
    static func parse(_ chord: String) throws -> (modifiers: [UInt16], key: UInt16) {
        let parts = chord.lowercased().split(separator: "+").map(String.init)
        // Command by itself is a key press too: in Ubuntu it is the Super key, which opens Activities.
        if parts == ["cmd"] || parts == ["command"] || parts == ["super"] || parts == ["win"] { return ([], 0x37) }
        guard let last = parts.last, let key = GuestRuntime.keys[last] else { throw Failure("Unknown key: \(chord). Example: cmd+space, return, ctrl+a") }
        let modifiers = try parts.dropLast().map { modifier -> UInt16 in
            switch modifier {
            case "cmd", "command", "super", "win": return 0x37
            case "ctrl", "control": return 0x3B
            case "alt", "option": return 0x3A
            case "shift": return 0x38
            default: throw Failure("Unknown modifier: \(modifier)")
            }
        }
        return (modifiers, UInt16(key))
    }

    static func notches(_ pixels: Int) -> Int {
        guard pixels != 0 else { return 0 }
        return pixels.signum() * max(1, Int((Double(abs(pixels)) / 40).rounded()))
    }

    static func resize(_ image: CGImage, to size: CGSize) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        return context.makeImage()
    }

    static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
