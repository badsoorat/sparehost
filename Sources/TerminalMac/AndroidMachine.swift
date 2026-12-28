import AppKit
import Darwin
import TerminalMacCore
import ClipboardSync

/// What the window, the menus and Home need from a phone, whoever's it is: an iPhone or iPad (IOSRuntime) or an Android phone
/// (AndroidRuntime).
@MainActor
protocol PhoneRuntime: RunningMachine {
    var model: IOSSimulator.Model? { get }
    var view: IOSDeviceView { get }
}
extension IOSRuntime: PhoneRuntime {}

/// One Android phone running (update 12): Google's emulator with no window of its own, its files in the machine's folder
/// (machines/<name>/avd). It answers the same mailbox as the other machines, so `sparehost start`, `stop`, `action` and the MCP
/// tools work alike; adb works beside them (`sparehost adb NAME` says how), for tools that drive any Android phone.
///
/// It starts and works with nobody there: no screen lock, the screen stays on, and it is shut down as a phone is, so apps, files
/// and sign-ins are kept.
@MainActor
final class AndroidRuntime: PhoneRuntime {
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
    private var process: Process?
    private var link: AndroidLink?
    /// Connections in a row that ended without one picture.
    private var noPicture = 0
    private var linking = false
    private(set) var port = 0
    private var control = 0
    let device: AndroidEmulator.Device
    var serial: String { AndroidEmulator.serial(port: port) }
    var stopDeadline: Date?
    /// Sync clipboard, from when Android is running.
    private(set) var phoneClipboard: AndroidClipboard?
    var clipboard: ClipboardSync? { phoneClipboard?.sync }
    var onStop: ((AndroidRuntime, Error?) -> Void)?
    var onShow: (() -> Void)?
    var onHide: (() -> Void)?
    var onSlowStop: (() -> Void)?

    /// The phone's shape, in the terms the phone view and window use.
    var model: IOSSimulator.Model? {
        let scale = Double(device.density) / 160
        return IOSSimulator.Model(identifier: device.id, name: device.name, isPad: device.isTablet,
                                  pixels: CGSize(width: device.width, height: device.height), scale: scale,
                                  pixelsPerInch: device.ppi, cornerRadius: device.corner / scale)
    }

    private(set) lazy var screen: IOSScreenView = {
        let v = IOSScreenView(frame: NSRect(x: 0, y: 0, width: 400, height: 860))
        v.model = model
        return v
    }()
    private(set) lazy var view: IOSDeviceView = {
        let d = IOSDeviceView(screen: screen)
        let bar = d.bar, name = machine.name
        bar.isAndroid = true
        bar.isTablet = device.isTablet
        bar.deviceName = device.name
        bar.current = device.id
        bar.back = { [weak self] in self?.press("GoBack") }
        bar.home = { [weak self] in self?.press("GoHome") }
        bar.appSwitcher = { [weak self] in self?.press("AppSwitch") }
        bar.lock = { [weak self] in self?.press("Power") }
        bar.screenshot = { [weak self] in if let url = self?.saveScreenshot() { NSWorkspace.shared.activateFileViewerSelecting([url]) } else { NSSound.beep() } }
        bar.toggleFullScreen = { [weak d] in d?.window?.toggleFullScreen(nil) }
        bar.setKeepOnTop = { [weak d] on in
            SparehostPrefs.set(on, vm: name, "keepOnTop")
            d?.window?.level = on ? .floating : .normal
            d?.bar.keepOnTop = on
        }
        bar.backIntoSparehost = { MachineWindowController.containing(name)?.mergeAll() }
        bar.clipboardOn = { [weak self] in self?.clipboard?.on }
        bar.toggleClipboard = { [weak self] in
            guard let sync = self?.clipboard else { return }
            sync.setOn(!sync.on)
            SparehostPrefs.set(sync.on, vm: name, "syncClipboard")
        }
        return d
    }()
    var screenView: NSView { view }

    init(machine: Machine, directory: URL, log: @escaping (String) -> Void) throws {
        self.machine = machine
        self.directory = directory
        self.log = log
        device = AndroidEmulator.device(machine.device) ?? AndroidEmulator.devices[0]
        exchange = directory.appendingPathComponent("exchange")
        lock = try RuntimeLock.take(directory)
        do {
            mailbox = try Mailbox(directory.appendingPathComponent("host-control"), create: true)
            _ = try Mailbox(exchange, create: true)
        } catch { close(lock); throw error }
    }
    deinit { if lock >= 0 { close(lock) } }

    // MARK: Start

    /// Its Microphone or Camera setting, by the setting's name.
    static func isOn(_ setting: String, _ name: String) -> Bool {
        guard let found = try? SettingsCatalog.named(setting, scope: .machine), case .pref(let key, let fallback) = SettingsCatalog.kept(found, by: .android).kind else { return false }
        return SparehostPrefs.bool(vm: name, key, default: fallback)
    }
    /// The microphone is only used with the sound on.
    static func wantsMicrophone(_ name: String) -> Bool { SparehostPrefs.bool(vm: name, "sound", default: true) && isOn("microphone", name) }

    /// This start's sound, microphone and camera. The last two only once macOS has said yes: the emulator reaching for them without
    /// it would bring macOS's question up later, with nobody there. The phone then starts without them.
    private func media() -> AndroidEmulator.Media {
        let microphone = Self.wantsMicrophone(name), camera = Self.isOn("camera", name)
        let hears = microphone && MicrophoneAccess.state == .allowed, sees = camera && CameraAccess.state == .allowed
        if microphone, !hears { log("Android: macOS doesn't let Sparehost use the microphone, so the phone starts without it.") }
        if camera, !sees { log("Android: macOS doesn't let Sparehost use the camera, so the phone starts without it.") }
        return AndroidEmulator.media(sound: SparehostPrefs.bool(vm: name, "sound", default: true), microphone: hears, camera: sees)
    }

    func start() async throws {
        loop = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                do { for request in try mailbox.requests() { Task { @MainActor [weak self] in await self?.handle(request) } } }
                catch { log(error.localizedDescription) }
                if let stopDeadline, Date() > stopDeadline {
                    log("Android is taking long to shut down.")
                    self.stopDeadline = nil
                    onSlowStop?()
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        do { try await bringUp() }
        catch {
            endEmulator()
            if stopping { return finish() }   // shut down while it was still starting: not a failure
            finished = true
            state = "stopped"
            loop?.cancel(); loop = nil
            link?.close(); link = nil
            if lock >= 0 { close(lock); lock = -1 }
            throw error
        }
    }

    private func bringUp() async throws {
        let folder = AndroidFolder(machine: directory)
        guard FileManager.default.isExecutableFile(atPath: AndroidSDK.emulator.path), FileManager.default.isExecutableFile(atPath: AndroidSDK.adb.path) else {
            throw Failure("Google's Android tools aren't on this Mac any more. Make a new Android phone with New, which downloads them again; then this one starts too.")
        }
        guard let config = try? String(contentsOf: folder.config, encoding: .utf8) else { throw Failure("This phone's settings file is missing.") }
        let image = AndroidEmulator.values(config)["image.sysdir.1"] ?? ""
        guard FileManager.default.fileExists(atPath: AndroidSDK.root.appendingPathComponent(image).appendingPathComponent("system.img").path) else {
            throw Failure("\(machine.versionTitle ?? "Its Android") isn't on this Mac any more. Make a new phone with that Android, which downloads it again; then this one starts too.")
        }
        var changes = ["hw.ramSize": String(machine.memoryGiB * 1024), "hw.cpu.ncore": String(machine.cpu)]
        if FileManager.default.fileExists(atPath: folder.avd.appendingPathComponent("userdata-qemu.img").path) {
            screen.status = "Starting \(device.name)…"
            // More storage was chosen since its last start.
            if !folder.hasAdded, let own = folder.ownDiskGiB, machine.diskGiB > own {
                if AndroidEmulator.fitsRaised(machine.diskGiB, own: own, freeBytes: DiskSpace.empty(at: directory)) { try await folder.addStorage(machine.diskGiB - own) }
                else { log("Android: this Mac has too little free space for \(machine.diskGiB) GB of storage now. The phone starts with the \(own) GB it has.") }
            }
        } else {
            screen.status = "Setting up \(machine.versionTitle ?? "Android") on \(device.name). The first start takes about a minute."
            // Its storage is made now: smaller if the Mac's disk filled up since the phone was made.
            guard let fits = AndroidEmulator.diskGiB(freeBytes: DiskSpace.empty(at: directory)) else {
                throw Failure("Not enough disk space for its first start. Free at least 10 GB on this Mac and try again.")
            }
            if fits < machine.diskGiB {
                machine.diskGiB = fits
                try MachineLibrary.shared.store.save(machine)
            }
            changes["disk.dataPartition.size"] = "\(machine.diskGiB)G"
        }
        await endLeftover(folder)
        guard let port = AndroidEmulator.port(kept: folder.port, others: AndroidFolder.otherPorts(MachineLibrary.shared.store, but: name),
                                              isFree: { AndroidSDK.isFree($0) && AndroidSDK.isFree($0 + 1) }),
              let control = AndroidSDK.anyFreePort() else { throw Failure("Too many Android phones are running on this Mac.") }
        self.port = port
        self.control = control
        folder.keep(port: port)
        try folder.pointer(api: machine.osBuild ?? "")
        let media = media()   // read once, so the file and the arguments say the same
        changes.merge(media.config) { $1 }
        try AndroidEmulator.changing(config, changes)
            .write(to: folder.config, atomically: true, encoding: .utf8)
        await AndroidSDK.startServer()
        try launch(folder, media)
        log("Android: starting \(device.name) on \(machine.versionTitle ?? "Android") as \(serial).")
        // Up to four minutes: a first start prepares its storage and apps.
        let limit = Date().addingTimeInterval(240)
        while true {
            guard !stopping else { throw Failure("Android was shut down while it was starting.") }
            guard process?.isRunning == true else { throw Failure("Android didn't start. \(lastWords(folder))") }
            guard Date() < limit else { throw Failure("Android is taking too long to start. Try again; if it stays like this, make a new phone.") }
            if link == nil { connect(folder) }
            if await AndroidSDK.adb(serial, ["shell", "getprop", "sys.boot_completed"], seconds: 5).text == "1" { break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        await keepAwake()
        guard !stopping else { throw Failure("Android was shut down while it was starting.") }
        state = "running"
        startedAt = Date()
        noPicture = 0
        if link?.surface == nil { screen.status = Self.connecting }
        if link == nil { connect(folder) }   // it broke in the last second of starting, when nothing else tries again
        log("Android: \(device.name) is running as \(serial).")
        phoneClipboard = AndroidClipboard(port: control, token: AndroidSDK.controlToken(port: control), log: log)
        if SparehostPrefs.bool(vm: name, "syncClipboard", default: false) { clipboard?.setOn(true) }
        NotificationCenter.default.post(name: MachineLibrary.changed, object: name)
        let serial = serial, log = log
        Task { @MainActor in await folder.joinStorage(serial, log: log) }
    }

    private func launch(_ folder: AndroidFolder, _ media: AndroidEmulator.Media) throws {
        let p = Process()
        p.executableURL = AndroidSDK.emulator
        let arguments = ["-avd", AndroidEmulator.avd, "-ports", "\(port),\(port + 1)", "-no-window", "-no-snapshot", "-gpu", "host",
                         "-grpc", String(control), "-grpc-use-token", "-no-metrics", "-no-location-ui", "-crash-report-mode", "never"]
        p.arguments = arguments + media.arguments + folder.addedArguments
        var env = AndroidSDK.environment()
        env["ANDROID_AVD_HOME"] = folder.home.path
        p.environment = env
        let output = directory.appendingPathComponent("emulator.log")
        FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: output)
        p.standardOutput = handle; p.standardError = handle; p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { [weak self] _ in
            try? handle.close()
            Task { @MainActor in self?.emulatorEnded() }
        }
        try p.run()
        process = p
    }

    /// The emulator says its own reason in its log; the last such line helps more than "it stopped".
    private func lastWords(_ folder: AndroidFolder) -> String {
        let text = (try? String(contentsOf: directory.appendingPathComponent("emulator.log"), encoding: .utf8)) ?? ""
        let line = text.split(whereSeparator: \.isNewline).last { $0.contains("FATAL") || $0.contains("ERROR") }.map(String.init) ?? ""
        return line.replacingOccurrences(of: #"^(FATAL|ERROR)\s*\|\s*"#, with: "", options: .regularExpression)
    }

    /// Sparehost ended without shutting this phone down (it crashed): its emulator is still there and holds the phone's disk.
    private func endLeftover(_ folder: AndroidFolder) async {
        // The emulator's own lock on this phone names its process.
        guard let pid = (try? String(contentsOf: folder.avd.appendingPathComponent("hardware-qemu.ini.lock"), encoding: .utf8)).flatMap({ Int32($0.prefix { $0.isNumber }) }),   // a zero byte follows it
              pid > 1, kill(pid, 0) == 0 else { return }
        var buffer = [CChar](repeating: 0, count: 4096)   // the same number may be some other program by now
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0, String(cString: buffer).hasPrefix(AndroidSDK.root.appendingPathComponent("emulator").resolvingSymlinksInPath().path + "/") else { return }
        log("Android: an earlier start of this phone is still there; shutting it down first.")
        if let old = folder.port { _ = await AndroidSDK.adb(AndroidEmulator.serial(port: old), ["shell", "reboot", "-p"], seconds: 5) }
        for i in 0..<60 where kill(pid, 0) == 0 {
            if i == 30 { kill(pid, SIGTERM) }
            if i == 50 { kill(pid, SIGKILL) }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    private static let connecting = "Android is on. Connecting to its screen…"

    /// The screen, as soon as the emulator answers: the person sees Android starting. What is happening stays written there
    /// until the first picture is: a black screen says nothing.
    private func connect(_ folder: AndroidFolder) {
        guard !AndroidSDK.isFree(control) else { return }
        guard let token = AndroidSDK.controlToken(port: control), let l = AndroidLink(port: control, token: token, width: device.width, height: device.height, shared: AndroidSDK.temporary.appendingPathComponent("sparehost-\(serial).screen")) else { return }
        link = l
        l.onLive = { [weak self] in self?.screen.status = nil; self?.noPicture = 0 }
        l.onClosed = { [weak self, weak l] in
            guard let self, self.link === l else { return }
            if l?.surface == nil { self.noPicture += 1 }
            self.link = nil
            self.screen.link = nil
            if self.state == "running", !self.stopping { self.screen.status = self.noPicture < 5 ? Self.connecting : "Android is on, but its screen doesn't answer. Shut it down and start it again." }
            if self.noPicture == 5 { self.log("Android: no picture from the emulator. \(self.lastWords(folder))") }
            // The line broke while the emulator runs on: a new one a second later.
            guard self.process?.isRunning == true, !self.finished, !self.stopping, !self.linking else { return }
            self.linking = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self.linking = false
                if self.link == nil, self.process?.isRunning == true, !self.finished, self.state == "running" { self.connect(folder) }
            }
        }
        screen.link = l
    }

    /// No lock screen, and the screen never turns off by itself: agents and timed jobs find the phone ready.
    private func keepAwake() async {
        let script = "locksettings set-disabled true; svc power stayon true; settings put system screen_off_timeout 2147483647; input keyevent 224; wm dismiss-keyguard"
        let r = await AndroidSDK.adb(serial, ["shell", script], seconds: 20)
        if r.status != 0 { log("Android: couldn't turn the lock screen off (\(r.status)).") }
    }

    // MARK: Buttons

    private func press(_ key: String) { Task { @MainActor in await link?.named(key) } }

    func saveScreenshot() -> URL? {
        guard let picture = link?.picture(), let png = GuestDrive.pngData(picture) else { return nil }
        let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
            .appendingPathComponent("\(device.name) \(stamp.string(from: Date())).png")
        do { try png.write(to: url); return url } catch { return nil }
    }

    // MARK: RunningMachine

    var stateName: String { finished ? "stopped" : stopping ? "stopping" : state }
    var libraryState: MachineLibrary.State {
        if stopping || finished { return .stopping }
        return state == "starting" ? .starting : .running
    }
    func leaveWindow() { view.removeFromSuperview() }
    func cardPicture() -> CGImage? { link?.picture() }

    /// Shuts the phone down as its own power menu does, so everything is saved.
    func requestStop() throws {
        guard !stopping, !finished else { return }
        stopping = true
        stopDeadline = Date().addingTimeInterval(60)
        log("Android: shutting down.")
        Task { @MainActor in
            if state == "running" { _ = await AndroidSDK.adb(serial, ["shell", "reboot", "-p"], seconds: 10) } else { endEmulator() }
        }
    }

    func turnOff() async {
        stopping = true
        endEmulator()
        for _ in 0..<100 where process?.isRunning == true { try? await Task.sleep(nanoseconds: 100_000_000) }
        if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
        finish()
    }

    private func endEmulator() { if let process, process.isRunning { process.terminate() } }

    private func emulatorEnded() {
        guard !finished, state == "running" || stopping else { return }   // while starting, bringUp says why
        finish(stopping ? nil : Failure("Android turned off by itself."))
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
        phoneClipboard?.stop(); phoneClipboard = nil
        log("Android: stopped.")
        onStop?(self, error)
    }

    // MARK: Mailbox

    private func handle(_ request: Request) async {
        do {
            var values: [String: String] = [:]
            switch request.action {
            case "status": values = ["name": machine.name, "state": stateName, "pid": String(getpid()), "os": GuestOS.android.rawValue,
                                     "device": device.name, "serial": serial, "adb": AndroidSDK.adb.path]
            case "show": onShow?()
            case "hide": onHide?()
            case "drive": values = try await AndroidDrive.run(request, on: self)
            case "set":
                let setting = try SettingsCatalog.named(request.arguments["setting"] ?? "", scope: .machine)
                try SettingsApply.apply(setting, machine: machine.name, value: request.arguments["value"] ?? "", store: MachineLibrary.shared.store)
            case "device", "mute", "share-camera", "pause", "resume": throw Failure("An Android phone in Sparehost doesn't have that setting.")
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

    fileprivate var liveLink: AndroidLink? { link }
}

// MARK: - Agents' actions

/// `sparehost action NAME …` and the MCP tools on an Android phone: the same verbs as on an iPhone. Coordinates are the
/// screenshot's pixels, which are the phone's own, the same ones adb and Phone Harness use.
@MainActor
enum AndroidDrive {
    static func run(_ request: Request, on runtime: AndroidRuntime) async throws -> [String: String] {
        let arguments = request.arguments
        guard runtime.stateName == "running" else { throw Failure("It is \(runtime.stateName).") }
        guard let link = runtime.liveLink else { throw Failure("Its screen isn't connected yet. Try again in a few seconds.") }
        let size = link.pixels
        func number(_ key: String, _ range: ClosedRange<Int>) throws -> Int {
            guard let raw = arguments[key], let value = Int(raw), range.contains(value) else { throw Failure("Invalid \(key); expected \(range)") }
            return value
        }
        func point(_ x: String = "x", _ y: String = "y") throws -> CGPoint {
            CGPoint(x: Double(try number(x, 0...size.width - 1)) / Double(size.width - 1), y: Double(try number(y, 0...size.height - 1)) / Double(size.height - 1))
        }
        func pause(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
        /// `hold`: the finger rests before it lifts, so the page stops there instead of coasting on.
        func swipe(_ a: CGPoint, _ b: CGPoint, ms: Double = 300, hold: UInt64 = 0) async {
            let n = max(4, Int(ms / 16))
            link.touch(a, .down)
            for i in 1...n {
                let t = Double(i) / Double(n)
                link.touch(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), .move)
                await pause(16)
            }
            if hold > 0 { await pause(hold); link.touch(b, .move) }
            link.touch(b, .up)
        }

        switch arguments["verb"] ?? "" {
        case "status":
            return ["driver": "emulator", "os": GuestOS.android.rawValue, "device": runtime.device.name, "width": String(size.width), "height": String(size.height),
                    "serial": runtime.serial, "adb": AndroidSDK.adb.path, "screenRecording": "true", "accessibility": "true", "version": sparehostVersion]
        case "screenshot", "snapshot":
            guard let id = arguments["requestID"], UUID(uuidString: id) != nil else { throw Failure("Missing request id") }
            guard let image = link.picture(), let png = GuestDrive.pngData(image) else { throw Failure("Its screen has no picture yet. Try again in a few seconds.") }
            let name = "image-\(id).png"
            try Mailbox(runtime.exchange).write(png, named: name)
            return ["image": name, "width": String(image.width), "height": String(image.height)]
        case "click":
            let at = try point()
            if arguments["button"] == "right" {   // touch and hold
                link.touch(at, .down); await pause(800); link.touch(at, .up)
            } else {
                for _ in 0..<(arguments["double"] == "true" ? 2 : 1) { link.touch(at, .down); await pause(60); link.touch(at, .up); await pause(80) }
            }
        case "move": throw Failure("A phone has no pointer to move. Use click (a tap) or drag (a swipe).")
        case "drag": await swipe(try point(), try point("x2", "y2"))
        case "scroll":
            let at = arguments["x"] != nil ? try point() : CGPoint(x: 0.5, y: 0.5)
            let dy = Double(try number("dy", -1000...1000)), dx = Double(arguments["dx"].flatMap(Int.init) ?? 0)
            // As on the other machines: negative dy scrolls the content down, which is a finger moving up.
            let to = CGPoint(x: at.x + dx * 2 / Double(size.width), y: at.y + dy * 2 / Double(size.height))
            await swipe(at, CGPoint(x: min(0.9, max(0.1, to.x)), y: min(0.9, max(0.1, to.y))), ms: 400, hold: 120)
        case "type":
            guard let text = arguments["text"], !text.isEmpty, text.utf8.count <= 32768 else { throw Failure("Provide text (maximum 32 KiB)") }
            if text.utf8.count <= 1000, text.unicodeScalars.allSatisfy({ (0x20..<0x7F).contains($0.value) || $0 == "\n" || $0 == "\t" }) {
                // Five letters at a time: the phone's keyboard line holds 64 events, a capital letter is eight, and a piece that
                // doesn't fit is dropped whole.
                var rest = Substring(text)
                while !rest.isEmpty {
                    link.type(String(rest.prefix(5)))
                    rest = rest.dropFirst(5)
                    await pause(50)
                }
            } else {   // é, emoji, Hindi…, or a long text: through the phone's clipboard
                await runtime.phoneClipboard?.put(text)
                await pause(300)
                guard await AndroidSDK.adb(runtime.serial, ["shell", "input", "keyevent", "279"]).status == 0 else { throw Failure("Couldn't paste the text. Nothing was typed.") }
            }
        case "key":
            let key = (arguments["key"] ?? "").lowercased()
            let names = ["home": "GoHome", "back": "GoBack", "recents": "AppSwitch", "apps": "AppSwitch", "lock": "Power", "power": "Power"]
            if let name = names[key] { await link.named(name); return [:] }
            guard let code = AndroidEmulator.keys[key] else {
                throw Failure("Unknown key: \(key). Keys: \(AndroidEmulator.keys.keys.sorted().joined(separator: ", "))")
            }
            guard await AndroidSDK.adb(runtime.serial, ["shell", "input", "keyevent", String(code)]).status == 0 else { throw Failure("The phone didn't take the key.") }
        case let verb: throw Failure("Unknown guest action: \(verb)")
        }
        return [:]
    }
}
