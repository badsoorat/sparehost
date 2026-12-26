import AppKit
import CoreImage
import TerminalMacCore
import ClipboardSync
import Darwin

/// One iOS machine running (update 10): a simulated iPhone or iPad from the person's own Xcode, kept in the machine's own
/// device set (machines/<name>/devices). It answers the same mailbox as the other machines, so `sparehost start`, `stop`,
/// `action` and the MCP tools work alike.
///
/// A machine is one iOS version and the devices made on it: switching the model (iPhone 17 → iPad mini) shuts the current
/// one down and starts that model's own device, made the first time. Each keeps its own apps and data.
@MainActor
final class IOSRuntime: RunningMachine {
    private(set) var machine: Machine
    var name: String { machine.name }
    let directory: URL
    let exchange: URL
    let log: (String) -> Void
    private let mailbox: Mailbox
    private var lock: Int32
    private var loop: Task<Void, Never>?
    private var state = "starting"
    private var finished = false
    private(set) var stopping = false
    private(set) var startedAt = Date()
    private(set) var link: SimulatorLink?
    private(set) var model: IOSSimulator.Model?
    private(set) var udid: String?
    private var developer: URL?
    private var runtimeID: String?
    private var switching = false
    private var lastCheck = Date()
    var stopDeadline: Date?
    var clipboard: ClipboardSync? { nil }
    var onStop: ((IOSRuntime, Error?) -> Void)?
    var onShow: (() -> Void)?
    var onHide: (() -> Void)?
    var onSlowStop: (() -> Void)?
    /// The device (and so the window's true size) changed.
    var onModel: (() -> Void)?

    private(set) lazy var screen: IOSScreenView = {
        let v = IOSScreenView(frame: NSRect(x: 0, y: 0, width: 400, height: 860))
        v.model = model
        return v
    }()
    /// The screen with its bar (IOSWindow.swift): what a tab or the phone window shows.
    private(set) lazy var view: IOSDeviceView = {
        let d = IOSDeviceView(screen: screen)
        let bar = d.bar, name = machine.name
        bar.pick = { [weak self] id in Task { @MainActor in await self?.switchTo(id) } }
        bar.home = { [weak self] in Task { @MainActor in await self?.home() } }
        bar.appSwitcher = { [weak self] in Task { @MainActor in await self?.appSwitcher() } }
        bar.spotlight = { [weak self] in Task { @MainActor in await self?.spotlight() } }
        bar.lock = { [weak self] in Task { @MainActor in await self?.lockScreen() } }
        bar.screenshot = { [weak self] in Task { @MainActor in
            if let url = await self?.saveScreenshot() { NSWorkspace.shared.activateFileViewerSelecting([url]) } else { NSSound.beep() }
        } }
        bar.toggleFullScreen = { [weak d] in d?.window?.toggleFullScreen(nil) }
        bar.setKeepOnTop = { [weak d] on in
            SparehostPrefs.set(on, vm: name, "keepOnTop")
            d?.window?.level = on ? .floating : .normal
            d?.bar.keepOnTop = on
        }
        bar.backIntoSparehost = { MachineWindowController.containing(name)?.mergeAll() }
        return d
    }()
    var screenView: NSView { view }

    /// Fills the device menu: every model this iOS runs, and which have been made.
    private func refreshBar() async {
        let (all, made) = await models()
        view.bar.phones = all.filter { !$0.isPad }
        view.bar.pads = all.filter(\.isPad)
        view.bar.made = made
        view.bar.current = model?.identifier ?? ""
        view.bar.deviceName = model?.name ?? machine.deviceName ?? "iPhone"
    }

    init(machine: Machine, directory: URL, log: @escaping (String) -> Void) throws {
        self.machine = machine
        self.directory = directory
        self.log = log
        exchange = directory.appendingPathComponent("exchange")
        lock = try RuntimeLock.take(directory)
        do {
            mailbox = try Mailbox(directory.appendingPathComponent("host-control"), create: true)
            _ = try Mailbox(exchange, create: true)
        } catch { close(lock); throw error }
    }
    deinit { if lock >= 0 { close(lock) } }

    var deviceSet: URL { IOSXcode.deviceSet(directory) }

    func start() async throws {
        do {
            guard let dev = IOSXcode.developerDir() else { throw Failure("Xcode isn't on this Mac any more. iPhones and iPads need it: get it from the App Store, then start this again.") }
            developer = dev
            guard let version = machine.osVersion, let rt = await IOSXcode.runtimeID(dev, version: version) else {
                throw Failure("iOS \(machine.osVersion ?? "") isn't on this Mac any more. Make a new iPhone with New, which downloads it again.")
            }
            runtimeID = rt
            try await bringUp(modelID: machine.device)
        } catch {
            finished = true
            state = "stopped"
            link?.close(); link = nil
            if lock >= 0 { close(lock); lock = -1 }
            throw error
        }
        loop = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                do { for request in try mailbox.requests() { Task { @MainActor [weak self] in await self?.handle(request) } } }
                catch { log(error.localizedDescription) }
                if Date().timeIntervalSince(lastCheck) > 5, !switching, !stopping { lastCheck = Date(); await checkStillOn() }
                if let stopDeadline, Date() > stopDeadline {
                    log("The simulator is taking long to shut down.")
                    self.stopDeadline = nil
                    onSlowStop?()
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    /// Makes (first time) and starts the device for a model, waits for its Home Screen, and connects the screen.
    private func bringUp(modelID: String?) async throws {
        guard let dev = developer, let rt = runtimeID else { return }
        state = "starting"
        let models = await IOSXcode.models(dev, runtimeID: rt)
        guard let chosen = models.first(where: { $0.identifier == modelID }) ?? models.first(where: { !$0.isPad }) ?? models.first
        else { throw Failure("Xcode lists no iPhone or iPad for iOS \(machine.osVersion ?? "").") }
        model = chosen
        screen.model = chosen
        view.bar.deviceName = chosen.name
        view.bar.current = chosen.identifier
        if machine.device != chosen.identifier || machine.deviceName != chosen.name {
            machine.device = chosen.identifier; machine.deviceName = chosen.name
            try? MachineLibrary.shared.store.save(machine)
        }
        onModel?()
        let first = await IOSXcode.devices(dev, set: deviceSet).first(where: { $0.type == chosen.identifier }) == nil
        screen.status = first ? "Starting \(chosen.name) for the first time. This takes about a minute."
                            : "Starting \(chosen.name)…"
        let device = try await IOSXcode.device(dev, set: deviceSet, model: chosen.identifier, name: chosen.name, runtime: rt)
        udid = device.udid
        log("iOS: starting \(chosen.name) (\(device.udid)) on iOS \(machine.osVersion ?? "?").")
        // Found in testing (2026-12-18): a first start can drop once. Try twice before giving up.
        var lastError = ""
        for attempt in 1...2 {
            let boot = await IOSXcode.simctl(dev, set: deviceSet, ["boot", device.udid])
            if boot.status != 0, !boot.output.contains("current state: Booted") { lastError = boot.output; continue }
            let status = await IOSXcode.simctl(dev, set: deviceSet, ["bootstatus", device.udid, "-b"])
            if status.status == 0, await waitForHomeScreen(dev, udid: device.udid) { lastError = ""; break }
            lastError = status.output
            log("iOS: start \(attempt) didn't finish: \(status.output.suffix(200))")
            _ = await IOSXcode.simctl(dev, set: deviceSet, ["shutdown", device.udid])
        }
        guard lastError.isEmpty else { throw Failure("\(chosen.name) didn't start: \(lastError.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))") }
        try connectScreen(dev, udid: device.udid)
        state = "running"
        startedAt = Date()
        screen.status = nil
        await refreshBar()
        log("iOS: \(chosen.name) is running.")
        NotificationCenter.default.post(name: MachineLibrary.changed, object: name)
    }

    /// Apple says "finished" while the Apple logo still shows: wait for SpringBoard (the Home Screen), then a few seconds more.
    private func waitForHomeScreen(_ dev: URL, udid: String) async -> Bool {
        for _ in 0..<240 {
            let r = await IOSXcode.simctl(dev, set: deviceSet, ["spawn", udid, "launchctl", "list"])
            if r.status == 0, r.output.contains("com.apple.SpringBoard") {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return await isOn(dev, udid: udid)
            }
            if !(await isOn(dev, udid: udid)) { return false }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return false
    }

    private func isOn(_ dev: URL, udid: String) async -> Bool {
        await IOSXcode.devices(dev, set: deviceSet).first(where: { $0.udid == udid })?.state == "Booted"
    }

    private func connectScreen(_ dev: URL, udid: String) throws {
        link?.close()
        let xcodeVersion = IOSXcode.xcode().map(IOSXcode.version(of:)) ?? "?"
        if SimulatorLink.crashedBefore(xcodeVersion: xcodeVersion) {
            screen.status = "Sparehost stopped while connecting to this screen last time, with Xcode \(xcodeVersion). Restart it to try again."
            SimulatorLink.forgetCrash()
            return
        }
        do {
            let l = try SimulatorLink(developer: dev, set: deviceSet, udid: udid, xcodeVersion: xcodeVersion)
            l.log = log
            link = l
            screen.link = l
        } catch {
            log("iOS: no live screen: \(error.localizedDescription)")
            screen.status = error.localizedDescription
        }
    }

    /// The device turned off by itself (iOS crashed, or someone stopped it with simctl): the machine stops too.
    private func checkStillOn() async {
        guard state == "running", let dev = developer, let udid else { return }
        if !(await isOn(dev, udid: udid)) {
            log("iOS: the device turned off by itself.")
            finish()
        }
    }

    // MARK: Switching models

    /// The device menu: shows another model, made the first time. The one left is shut down (its apps and data stay).
    func switchTo(_ modelID: String) async {
        guard !switching, state == "running", modelID != model?.identifier, let dev = developer else { return }
        switching = true
        defer { switching = false }
        link?.close(); link = nil; screen.link = nil
        if let udid { _ = await IOSXcode.simctl(dev, set: deviceSet, ["shutdown", udid]) }
        do { try await bringUp(modelID: modelID) }
        catch {
            log("iOS: switching failed: \(error.localizedDescription)")
            screen.status = error.localizedDescription
            let alert = NSAlert()
            alert.messageText = "Couldn't switch the device"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            finish()
        }
    }

    /// The models this iOS can show, for the device menu, and which of them have been made.
    func models() async -> (all: [IOSSimulator.Model], made: Set<String>) {
        guard let dev = developer else { return ([], []) }
        async let all = IOSXcode.models(dev, runtimeID: runtimeID)
        async let made = IOSXcode.devices(dev, set: deviceSet)
        return (await all, Set(await made.map(\.type)))
    }

    // MARK: Buttons

    func home() async { await link?.home() }
    func appSwitcher() async { await link?.appSwitcher() }
    func spotlight() async { await link?.spotlight() }
    func lockScreen() async { await link?.lock() }

    /// Saves a screenshot to the Desktop, as the Simulator does.
    func saveScreenshot() async -> URL? {
        guard let dev = developer, let udid else { return nil }
        let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
            .appendingPathComponent("\(machine.deviceName ?? "iPhone") \(stamp.string(from: Date())).png")
        let r = await IOSXcode.simctl(dev, set: deviceSet, ["io", udid, "screenshot", url.path])
        return r.status == 0 ? url : nil
    }

    // MARK: RunningMachine

    var stateName: String { finished ? "stopped" : stopping ? "stopping" : state }
    var libraryState: MachineLibrary.State {
        if stopping || finished { return .stopping }
        return state == "starting" ? .starting : .running
    }
    func leaveWindow() { view.removeFromSuperview() }
    func cardPicture() -> CGImage? { link?.picture() }

    /// Shuts the device down, as its side button and "slide to power off" would.
    func requestStop() throws {
        guard !stopping, !finished else { return }
        stopping = true
        stopDeadline = Date().addingTimeInterval(60)
        log("iOS: shutting down.")
        Task { @MainActor in
            if let dev = developer, let udid { _ = await IOSXcode.simctl(dev, set: deviceSet, ["shutdown", udid]) }
            finish()
        }
    }

    func turnOff() async {
        if let dev = developer, let udid { _ = await IOSXcode.simctl(dev, set: deviceSet, ["shutdown", udid]) }
        finish()
    }

    private func finish(_ error: Error? = nil) {
        guard !finished else { return }
        finished = true
        stopping = false
        stopDeadline = nil
        loop?.cancel(); loop = nil
        link?.close(); link = nil
        screen.link = nil
        if lock >= 0 { close(lock); lock = -1 }
        log("iOS: stopped.")
        onStop?(self, error)
    }

    // MARK: Mailbox

    private func handle(_ request: Request) async {
        do {
            var values: [String: String] = [:]
            switch request.action {
            case "status": values = ["name": machine.name, "state": stateName, "pid": String(getpid()), "os": GuestOS.ios.rawValue,
                                     "device": machine.deviceName ?? ""]
            case "show": onShow?()
            case "hide": onHide?()
            case "drive": values = try await IOSDrive.run(request, on: self)
            case "device":
                if let id = request.arguments["device"], !id.isEmpty {
                    let (all, _) = await models()
                    guard let m = all.first(where: { $0.identifier == id || $0.name.lowercased() == id.lowercased() }) else {
                        throw Failure("No device called \(id) for iOS \(machine.osVersion ?? ""). Ask with no name for the list.")
                    }
                    await switchTo(m.identifier)
                }
                let (all, made) = await models()
                values = ["device": machine.deviceName ?? "", "devices": all.map { made.contains($0.identifier) ? "\($0.name) (made)" : $0.name }.joined(separator: ", ")]
            case "set", "mute", "share-camera", "pause", "resume": throw Failure("An iPhone or iPad in Sparehost doesn't have that setting.")
            case "stop":
                if request.arguments["force"] == "true" {
                    try mailbox.respond(Reply(id: request.id, values: ["state": "stopped"]))
                    await turnOff()
                    return
                }
                try requestStop()
                values["state"] = "shutdown-requested"
            default: throw Failure("Unknown lifecycle action")
            }
            try mailbox.respond(Reply(id: request.id, values: values))
        } catch { try? mailbox.respond(Reply(id: request.id, error: error.localizedDescription)) }
    }

    fileprivate var liveLink: SimulatorLink? { link }
}

// MARK: - Agents' actions

/// `sparehost action NAME …` and the MCP tools on an iPhone or iPad: the same verbs as on the other machines. Coordinates
/// are the screenshot's pixels at the device's point size (as for a Mac: points). `click` is a tap, `drag` a swipe,
/// `scroll` a finger drag; `key home` is the Home gesture.
@MainActor
enum IOSDrive {
    static func run(_ request: Request, on runtime: IOSRuntime) async throws -> [String: String] {
        let arguments = request.arguments
        guard runtime.stateName == "running", let link = runtime.liveLink, let model = runtime.model else {
            throw Failure("It is \(runtime.stateName).")
        }
        let scale = max(1, model.scale)
        let points = (width: Int(model.pixels.width / scale), height: Int(model.pixels.height / scale))
        func number(_ key: String, _ range: ClosedRange<Int>) throws -> Int {
            guard let raw = arguments[key], let value = Int(raw), range.contains(value) else { throw Failure("Invalid \(key); expected \(range)") }
            return value
        }
        func point(_ x: String = "x", _ y: String = "y") throws -> CGPoint {
            CGPoint(x: (Double(try number(x, 0...points.width - 1)) + 0.5) / Double(points.width),
                    y: (Double(try number(y, 0...points.height - 1)) + 0.5) / Double(points.height))
        }
        func pause(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
        func swipe(_ a: CGPoint, _ b: CGPoint, ms: Double = 300) async {
            let n = max(4, Int(ms / 16))
            link.touch(a, .down)
            for i in 1...n {
                let t = Double(i) / Double(n)
                link.touch(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), .move)
                await pause(16)
            }
            link.touch(b, .up)
        }
        func press(_ usage: UInt32, shift: Bool = false) async {
            if shift { link.key(IOSSimulator.hidShift, down: true); await pause(10) }
            link.key(usage, down: true); await pause(15); link.key(usage, down: false); await pause(15)
            if shift { link.key(IOSSimulator.hidShift, down: false); await pause(10) }
        }

        switch arguments["verb"] ?? "" {
        case "status":
            return ["driver": "simulator", "os": GuestOS.ios.rawValue, "device": model.name, "width": String(points.width),
                    "height": String(points.height), "screenRecording": "true", "accessibility": "true", "version": sparehostVersion]
        case "screenshot", "snapshot":
            guard let id = arguments["requestID"], UUID(uuidString: id) != nil else { throw Failure("Missing request id") }
            guard let image = link.picture() else { throw Failure("Its screen has no picture yet. Try again in a few seconds.") }
            let sized = GuestDrive.resize(image, to: CGSize(width: points.width, height: points.height)) ?? image
            guard let png = GuestDrive.pngData(sized) else { throw Failure("Cannot encode the screenshot") }
            let name = "image-\(id).png"
            try Mailbox(runtime.exchange).write(png, named: name)
            return ["image": name, "width": String(sized.width), "height": String(sized.height)]
        case "click":
            let at = try point()
            if arguments["button"] == "right" {   // touch and hold
                link.touch(at, .down); await pause(800); link.touch(at, .up)
            } else {
                for _ in 0..<(arguments["double"] == "true" ? 2 : 1) { link.touch(at, .down); await pause(60); link.touch(at, .up); await pause(80) }
            }
        case "move": throw Failure("An iPhone has no pointer to move. Use click (a tap) or drag (a swipe).")
        case "drag": await swipe(try point(), try point("x2", "y2"))
        case "scroll":
            let at = arguments["x"] != nil ? try point() : CGPoint(x: 0.5, y: 0.5)
            let dy = Double(try number("dy", -1000...1000)), dx = Double(arguments["dx"].flatMap(Int.init) ?? 0)
            // A finger moves the page the other way: scrolling down (dy > 0) is a swipe up. 10 points a notch.
            let to = CGPoint(x: at.x - dx * 10 / Double(points.width), y: at.y - dy * 10 / Double(points.height))
            await swipe(at, CGPoint(x: min(0.98, max(0.02, to.x)), y: min(0.97, max(0.03, to.y))), ms: 400)
        case "type":
            guard let text = arguments["text"], text.utf8.count <= 32768 else { throw Failure("Provide text (maximum 32 KiB)") }
            let keys = try text.map { c -> (UInt32, Bool) in
                guard let (code, shift) = NoPortKeys.code(for: c), let usage = IOSSimulator.hid(mac: code) else {
                    throw Failure("“\(c)” isn't on a US keyboard, which is how Sparehost types into an iPhone. Nothing was typed.")
                }
                return (usage, shift)
            }
            for (usage, shift) in keys {
                guard runtime.stateName == "running" else { throw Failure("It is \(runtime.stateName); the text isn't all typed.") }
                await press(usage, shift: shift)
            }
        case "key":
            let chord = (arguments["key"] ?? "").lowercased()
            if chord == "home" { await link.home(); return [:] }
            if chord == "lock" { await link.lock(); return [:] }
            let parts = chord.split(separator: "+").map(String.init)
            let codes = try parts.map { part -> UInt32 in
                switch part {
                case "cmd", "command": return 0xE3
                case "ctrl", "control": return 0xE0
                case "alt", "option": return 0xE2
                case "shift": return 0xE1
                default:
                    guard let mac = GuestRuntime.keys[part], let usage = IOSSimulator.hid(mac: UInt16(mac)) else {
                        throw Failure("Unknown key: \(chord). Example: return, cmd+a, home, lock")
                    }
                    return usage
                }
            }
            guard !codes.isEmpty else { throw Failure("Unknown key: \(chord). Example: return, cmd+a, home, lock") }
            for c in codes { link.key(c, down: true); await pause(20) }
            for c in codes.reversed() { link.key(c, down: false); await pause(20) }
        case let verb: throw Failure("Unknown guest action: \(verb)")
        }
        return [:]
    }
}
