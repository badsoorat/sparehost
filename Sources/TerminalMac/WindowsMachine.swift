import AppKit
import TerminalMacCore
import ClipboardSync
import Darwin

/// What the windows, Home, the menus and Quit need from a machine running in this process, macOS or Windows.
@MainActor
protocol RunningMachine: AnyObject {
    var name: String { get }
    var machine: Machine { get }
    var directory: URL { get }
    var log: (String) -> Void { get }
    var stopping: Bool { get }
    var stopDeadline: Date? { get set }
    var stateName: String { get }
    var libraryState: MachineLibrary.State { get }
    /// Sync clipboard's end on this Mac.
    var clipboard: ClipboardSync? { get }
    /// Its live screen, one view for as long as it runs.
    var screenView: NSView { get }
    /// A tab is about to stop showing it.
    func leaveWindow()
    /// The picture for its card; nil before the first one.
    func cardPicture() -> CGImage?
    func requestStop() throws
    func turnOff() async
}

extension MachineRuntime: RunningMachine {
    var libraryState: MachineLibrary.State {
        if stopping { return .stopping }
        switch vm.state {
        case .starting, .resuming, .restoring: return .starting
        case .paused, .pausing, .saving: return .paused
        case .stopping: return .stopping
        case .stopped, .error: return .stopping   // reported by onStop in a moment
        default: return .running
        }
    }
    var screenView: NSView { view }
    func cardPicture() -> CGImage? { ScreenshotRule.direct(screen) ? ViewPicture.take(view) : nil }
}

/// machines/<name>/runtime.lock: held for as long as anything uses the machine's disk.
enum RuntimeLock {
    static func take(_ directory: URL) throws -> Int32 {
        let lock = open(directory.appendingPathComponent("runtime.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Failure("Cannot open VM lock") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { close(lock); throw Failure("VM is already running") }
        return lock
    }
}

/// One Windows virtual machine running in this process: its QEMU (WindowsEngine), its screen (WindowsScreen) and the same
/// mailbox the command line and agents use for a macOS one, so `sparehost start`, `action`, `stop` and the MCP tools work alike.
@MainActor
final class WindowsRuntime: RunningMachine {
    let machine: Machine
    var name: String { machine.name }
    let directory: URL
    let exchange: URL
    let log: (String) -> Void
    let screen = ScreenLink()
    private let mailbox: Mailbox
    private let engine: QEMUProcess
    private let line = WindowsLine()
    private(set) var clipboard: ClipboardSync?
    private var clipboardLine: WindowsClipboardLine?
    private var updating: Task<[String: String], Error>?
    private var adding: Task<Void, Error>?
    private var takingStorage = false
    private var lock: Int32
    private var loop: Task<Void, Never>?
    private var input: Task<Void, Never>?
    private var state = "starting"
    private var finished = false
    private(set) var stopping = false
    private(set) var startedAt = Date()
    var stopDeadline: Date?
    var onStop: ((WindowsRuntime, Error?) -> Void)?
    var onShow: (() -> Void)?
    var onHide: (() -> Void)?
    var onSlowStop: (() -> Void)?

    private(set) lazy var view = WindowsScreenView(link: screen, size: NSSize(width: machine.width, height: machine.height))
    var screenView: NSView { view }

    init(machine: Machine, directory: URL, log: @escaping (String) -> Void) throws {
        self.machine = machine
        self.directory = directory
        self.log = log
        exchange = directory.appendingPathComponent("exchange")
        lock = try RuntimeLock.take(directory)
        do {
            mailbox = try Mailbox(directory.appendingPathComponent("host-control"), create: true)
            _ = try Mailbox(exchange, create: true)
            engine = try QEMUProcess(machine: machine, directory: directory, mode: .run,
                                     sound: SparehostPrefs.bool(vm: machine.name, "sound", default: true),
                                     microphone: Self.microphone(machine.name, log: log), lock: lock)
        } catch { close(lock); throw error }
        screen.log = log
    }
    deinit { if lock >= 0 { close(lock) } }

    /// Its Microphone setting. The microphone is only used with the sound on.
    static func microphoneIsOn(_ name: String) -> Bool {
        guard let found = try? SettingsCatalog.named("microphone", scope: .machine), case .pref(let key, let fallback) = SettingsCatalog.kept(found, by: .windows).kind else { return false }
        return SparehostPrefs.bool(vm: name, key, default: fallback)
    }
    static func wantsMicrophone(_ name: String) -> Bool { SparehostPrefs.bool(vm: name, "sound", default: true) && microphoneIsOn(name) }
    /// Tests only (SPAREHOST_MIC_TEST=none): Windows gets a microphone that hears silence, and this Mac's is never touched, so
    /// macOS doesn't ask about it.
    nonisolated static var testSilence: Bool { ProcessInfo.processInfo.environment["SPAREHOST_MIC_TEST"] == "none" }
    /// This start's microphone: this Mac's only once macOS has said yes. QEMU reaching for it without that would bring macOS's
    /// question up later, with nobody there.
    private static func microphone(_ name: String, log: (String) -> Void) -> QEMUCommand.Microphone {
        guard wantsMicrophone(name) else { return .off }
        if testSilence {
            log("Windows: its microphone hears silence (SPAREHOST_MIC_TEST=none), not this Mac's microphone.")
            return .silence
        }
        if MicrophoneAccess.state == .allowed { return .mac }
        log("Windows: macOS doesn't let Sparehost use the microphone, so Windows starts without it.")
        return .off
    }

    func start() async throws {
        do {
            let line = self.line
            engine.onCompanion = { [weak self, directory, name] open in
                line.portChanged(open: open)
                guard open else { return }
                Task { @MainActor in
                    guard let state = try? await line.ask("state", timeout: 30) else { return }   // the firmware, not the Companion
                    FileManager.default.createFile(atPath: WindowsCompanionSetup.mark(directory).path, contents: nil, attributes: [.posixPermissions: 0o600])
                    NotificationCenter.default.post(name: MachineLibrary.changed, object: name)   // Settings shows its switches
                    // One from before an update of Sparehost: replaced at once, as a virtual Mac's Companion does by itself.
                    guard let self else { return }
                    if Int(state["build"] ?? "") ?? 0 < WindowsCompanionLine.build {
                        do { _ = try await self.updateCompanion() } catch { return self.log("companion: not updated: \(error.localizedDescription)") }
                    }
                    await self.takeStorage()
                }
            }
            engine.onClipboard = { [weak self] open in if !open { Task { @MainActor in self?.clipboard?.dropLine() } } }
            try await engine.start()
            line.connect(engine.linePath)
            engine.onExit = { [weak self] in Task { @MainActor in self?.finish() } }
            guard engine.isRunning else { throw engine.endError ?? Failure("The Windows engine stopped.") }
            try await screen.connect(engine.screenPath)
        } catch {
            engine.onExit = nil
            if engine.isRunning { await engine.quit() }
            finished = true
            state = "stopped"
            if lock >= 0 { close(lock); lock = -1 }
            throw error
        }
        state = "running"
        startedAt = Date()
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(WindowsCompanionSetup.image))   // left when the power was cut while adding it
        _ = view   // takes the pictures from the first one, shown or not
        log("VM '\(machine.name)' is running (Windows, QEMU PID \(engine.pid)).")
        startClipboard()
        // Raised storage and Sync clipboard need the Companion inside; one that was never there comes in now, once Windows is
        // at its desktop, whether or not a window shows it.
        if FileManager.default.fileExists(atPath: storage.waiting.path) || clipboard?.on == true, !WindowsCompanionSetup.isIn(directory) {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, state == "running", !stopping else { return }
                let raised = FileManager.default.fileExists(atPath: storage.waiting.path)
                guard raised || clipboard?.on == true else { return }
                do { try await addCompanion() } catch {
                    if raised { log("storage: Windows takes it at a later start: \(error.localizedDescription)") }
                    if clipboard?.on == true { log("clipboard: not shared yet: \(error.localizedDescription)") }
                }
            }
        }
        loop = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                do { 
                    for request in try mailbox.requests() {
                        // Changes inside Windows take a while, and nothing waits for them (adding the Companion takes its own turn).
                        if request.action == "companion" { Task { @MainActor [weak self] in await self?.handle(request) }; continue }
                        // Typing can take minutes. Agents' mouse and keys wait for each other, and nothing else waits for them.
                        guard request.action == "drive", !["status", "screenshot", "snapshot"].contains(request.arguments["verb"] ?? "") else { await handle(request); continue }
                        let before = input
                        input = Task { @MainActor [weak self] in
                            await before?.value
                            if request.deadline > Date() { await self?.handle(request) }
                        }
                    }
                }
                catch { log(error.localizedDescription) }
                if let stopDeadline, Date() > stopDeadline {
                    log("Guest shutdown is taking longer than 60 seconds. Use stop --force if needed.")
                    self.stopDeadline = nil
                    onSlowStop?()
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    /// Sync clipboard: the same code as a virtual Mac's, over this machine's own line.
    private func startClipboard() {
        let sync = ClipboardSync(side: .host, log: log)
        sync.kinds = WindowsClipboard.kinds
        sync.forgetful = true
        clipboard = sync
        sync.run()
        if SparehostPrefs.bool(vm: machine.name, "syncClipboard", default: false) { sync.setOn(true) }
        clipboardLine = WindowsClipboardLine(path: engine.clipboardPath) { fd, done in
            Task { @MainActor [weak self] in if let sync = self?.clipboard { sync.attach(fd: fd, close: done) } else { done() } }
        }
    }

    var stateName: String { finished ? "stopped" : stopping ? "stopping" : state }
    var libraryState: MachineLibrary.State {
        if stopping || finished { return .stopping }
        return state == "starting" ? .starting : state == "paused" ? .paused : .running
    }
    func leaveWindow() { view.removeFromSuperview() }
    func cardPicture() -> CGImage? { screen.picture }

    /// The power button, as on a PC: Windows shuts itself down.
    func requestStop() throws {
        guard !stopping else { return }
        guard state == "running" else { throw Failure("It is \(state).") }
        stopping = true
        stopDeadline = Date().addingTimeInterval(60)
        log("Asked Windows to shut down.")
        Task { do { try await engine.send("system_powerdown") } catch { log("stop: \(error.localizedDescription)") } }
    }

    /// Cuts the power: anything unsaved inside it is lost.
    func turnOff() async {
        log("Turning the virtual machine off.")
        await engine.quit()
        finish()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        stopping = false
        stopDeadline = nil
        loop?.cancel(); loop = nil
        screen.close()
        line.close()
        clipboardLine?.stop(); clipboardLine = nil
        clipboard?.setOn(false); clipboard?.stop(); clipboard = nil
        if lock >= 0 { close(lock); lock = -1 }
        let error = engine.endError
        log(error.map { "The virtual machine stopped: \($0.localizedDescription)" } ?? "Windows shut down.")
        onStop?(self, error)
    }

    /// Sparehost Companion inside Windows: what it says, bringing it in, replacing an older one, and its two switches.
    private func companion(_ arguments: [String: String]) async throws -> [String: String] {
        guard state == "running", !stopping else { throw Failure("It is \(stateName).") }
        switch arguments["verb"] ?? "" {
        case "state": return try await line.ask("state", timeout: 8)
        case "add": try await addCompanion(); return [:]
        case "update": return try await updateCompanion()
        case let verb where ["passwordless", "awake"].contains(verb):
            let values = try await line.ask(verb, arguments, timeout: 55)
            log("companion: \(verb) \(values[verb] == "true" ? "on" : "off")")
            return values
        case let verb: throw Failure("Unknown companion action: \(verb)")
        }
    }

    /// Brings the Companion in. It types, so it takes its turn among the agents' mouse and keys. Asked twice, it is still once.
    private func addCompanion() async throws {
        if let adding { return try await adding.value }
        let before = input
        let task = Task { @MainActor in
            await before?.value
            guard state == "running", !stopping else { throw Failure("It is \(stateName).") }
            try await WindowsCompanionSetup.run(on: self, engine: engine, line: line)
        }
        adding = task
        input = Task { _ = try? await task.value }
        defer { adding = nil }
        try await task.value
    }

    /// Sync clipboard was turned on while it runs: brings the Companion in if it isn't there, and waits until it shares the
    /// clipboard. nil once it does (or the switch is off again); otherwise why not, in plain words.
    func shareClipboard() async -> String? {
        if !line.isOpen { do { try await addCompanion() } catch { return error.localizedDescription } }
        for _ in 0..<40 {
            guard let clipboard, clipboard.on, !clipboard.otherSideThere else { return nil }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return "Windows isn't at its desktop: nobody is signed in there yet. Sign in to Windows, and Sync clipboard starts by itself."
    }

    private var storage: MachineStorage { MachineStorage(directory: directory, guest: .windows) }
    /// After its disk was raised: Windows adds the new room to its drive C, while it runs. Tried at every start until it's done.
    private func takeStorage() async {
        guard !takingStorage, let text = try? String(contentsOf: storage.waiting, encoding: .utf8), let size = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        takingStorage = true
        defer { takingStorage = false }
        do {
            let values = try await line.ask("storage", timeout: 120)
            // Its drive C is the disk without Windows' two small start-up parts.
            guard let bytes = Int64(values["drive"] ?? ""), bytes > Int64(size - 1) << 30 else { throw Failure("Windows' drive C didn't grow. \(values["steps"] ?? "")") }
            try? FileManager.default.removeItem(at: storage.waiting)
            log("storage: Windows' drive C has \(bytes >> 30) GB")
        } catch { log("storage: Windows hasn't taken it yet: \(error.localizedDescription)") }
    }

    /// Sends the newest Companion over the line and waits for it to answer. Asked twice, it is still one update.
    private func updateCompanion() async throws -> [String: String] {
        if let updating { return try await updating.value }
        let line = line, log = log
        let task = Task { @MainActor in
            _ = try await line.ask("update", ["source": WindowsCompanionSetup.source().base64EncodedString()], timeout: 60)
            for _ in 0..<60 {
                try await Task.sleep(nanoseconds: 500_000_000)
                if line.isOpen, let now = try? await line.ask("state", timeout: 8), Int(now["build"] ?? "") ?? 0 >= WindowsCompanionLine.build {
                    log("companion: updated to build \(WindowsCompanionLine.build)")
                    return now
                }
            }
            throw Failure("Sparehost Companion in Windows didn't start again. Restart Windows, then try again.")
        }
        updating = task
        defer { updating = nil }
        return try await task.value
    }

    private func handle(_ request: Request) async {
        do {
            var values: [String: String] = [:]
            switch request.action {
            case "status": values = ["name": machine.name, "state": stateName, "pid": String(getpid()), "os": GuestOS.windows.rawValue]
            case "show": onShow?()
            case "hide": onHide?()
            case "drive": values = try await WindowsDrive.run(request, on: self)
            case "companion": values = try await companion(request.arguments)
            case "set":
                let setting = try SettingsCatalog.named(request.arguments["setting"] ?? "", scope: .machine)
                try SettingsApply.apply(setting, machine: machine.name, value: request.arguments["value"] ?? "", store: MachineLibrary.shared.store)
            case "mute", "share-camera": throw Failure(SettingsCatalog.macOnly(request.action))
            case "pause": try await engine.send("stop"); state = "paused"
            case "resume": try await engine.send("cont"); state = "running"
            case "stop":
                if request.arguments["force"] == "true" {
                    try mailbox.respond(Reply(id: request.id, values: ["state": "stopped"]))
                    await turnOff()
                    return
                }
                guard !stopping else { throw Failure("Shutdown is already in progress") }
                try requestStop()
                values["state"] = "shutdown-requested"
            default: throw Failure("Unknown lifecycle action")
            }
            if ["pause", "resume"].contains(request.action) { NotificationCenter.default.post(name: MachineLibrary.changed, object: name) }
            try mailbox.respond(Reply(id: request.id, values: values))
        } catch { try? mailbox.respond(Reply(id: request.id, error: error.localizedDescription)) }
    }
}

// MARK: - Agents' actions

/// `sparehost action NAME …` and the MCP tools on a Windows machine: the same verbs, arguments and replies as GuestDrive's.
@MainActor
enum WindowsDrive {
    private static let left: UInt8 = 1, right: UInt8 = 4, up: UInt8 = 8, down: UInt8 = 16

    static func run(_ request: Request, on runtime: WindowsRuntime) async throws -> [String: String] {
        let arguments = request.arguments, screen = runtime.screen
        guard runtime.stateName == "running" || runtime.stateName == "stopping" else { throw Failure("It is \(runtime.stateName).") }
        let scale = runtime.machine.displayScale
        let size = screen.size
        guard size.width > 0 else { throw Failure("Its screen has no picture yet. Try again in a few seconds.") }
        let points = (width: size.width / scale, height: size.height / scale)

        func number(_ key: String, _ range: ClosedRange<Int>) throws -> Int {
            guard let raw = arguments[key], let value = Int(raw), range.contains(value) else { throw Failure("Invalid \(key); expected \(range)") }
            return value
        }
        func point(_ x: String = "x", _ y: String = "y") throws -> (x: Int, y: Int) {
            (try number(x, 0...max(0, points.width - 1)) * scale + scale / 2, try number(y, 0...max(0, points.height - 1)) * scale + scale / 2)
        }
        func pause(_ milliseconds: UInt64) async { try? await Task.sleep(nanoseconds: milliseconds * 1_000_000) }

        switch arguments["verb"] ?? "" {
        case "status":
            return ["driver": "direct", "os": GuestOS.windows.rawValue, "width": String(points.width), "height": String(points.height),
                    "screenRecording": "true", "accessibility": "true", "version": sparehostVersion]
        case "screenshot", "snapshot":
            guard let id = arguments["requestID"], UUID(uuidString: id) != nil else { throw Failure("Missing request id") }
            guard let image = await screen.freshPicture() else { throw Failure("Its screen has no picture yet. Try again in a few seconds.") }
            let target = CGSize(width: image.width / scale, height: image.height / scale)
            let sized = scale == 1 ? image : (GuestDrive.resize(image, to: target) ?? image)
            guard let png = GuestDrive.pngData(sized) else { throw Failure("Cannot encode the screenshot") }
            let name = "image-\(id).png"
            try Mailbox(runtime.exchange).write(png, named: name)
            return ["image": name, "width": String(sized.width), "height": String(sized.height)]
        case "click":
            let at = try point(), button = arguments["button"] == "right" ? right : left
            screen.pointer(x: at.x, y: at.y, buttons: 0)
            await pause(40)
            for _ in 0..<(arguments["double"] == "true" ? 2 : 1) {
                screen.pointer(x: at.x, y: at.y, buttons: button)
                await pause(40)
                screen.pointer(x: at.x, y: at.y, buttons: 0)
                await pause(60)
            }
        case "move":
            let at = try point()
            screen.pointer(x: at.x, y: at.y, buttons: 0)
        case "drag":
            let start = try point(), end = try point("x2", "y2")
            let steps = max(4, min(30, Int(hypot(Double(end.x - start.x), Double(end.y - start.y)) / Double(12 * scale))))
            screen.pointer(x: start.x, y: start.y, buttons: 0)
            await pause(40)
            for step in 0...steps {
                screen.pointer(x: start.x + (end.x - start.x) * step / steps, y: start.y + (end.y - start.y) * step / steps, buttons: left)
                await pause(15)
            }
            screen.pointer(x: end.x, y: end.y, buttons: 0)
        case "scroll":
            let at = arguments["x"] != nil ? try point() : (x: size.width / 2, y: size.height / 2)
            let dy = try number("dy", -1000...1000)
            if arguments["dx"] != nil, try number("dx", -1000...1000) != 0 { throw Failure("A Windows machine scrolls up and down only (dy).") }
            screen.pointer(x: at.x, y: at.y, buttons: 0)
            for _ in 0..<GuestDrive.notches(abs(dy)) {
                screen.pointer(x: at.x, y: at.y, buttons: dy < 0 ? down : up)
                screen.pointer(x: at.x, y: at.y, buttons: 0)
                await pause(20)
            }
        case "type":
            guard let text = arguments["text"], text.utf8.count <= 32768 else { throw Failure("Provide text (maximum 32 KiB)") }
            let keys = try text.map { character -> (UInt8, Bool) in
                guard let (code, shift) = NoPortKeys.code(for: character), let key = PCKeys.code(mac: code) else {
                    throw Failure("“\(character)” isn't on a US keyboard, which is how Sparehost types into Windows. Nothing was typed.")
                }
                return (key, shift)
            }
            // One character at a time with a short rest: Windows' first minutes are busy, and faster keys were lost (2026-12-15).
            // Each goes down and up in one message: were this Mac busy between the two, Windows would repeat the letter.
            let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Typing into Windows")
            defer { ProcessInfo.processInfo.endActivity(awake) }
            for (key, shift) in keys {
                guard runtime.stateName == "running" || runtime.stateName == "stopping" else { throw Failure("It is \(runtime.stateName); the text isn't all typed.") }
                let steps = KeyStrokes.character(key, shift: shift)
                screen.press(steps)
                await pause(KeyStrokes.rest(after: steps))
            }
        case "key":
            let steps = KeyStrokes.chord(try keys(arguments["key"] ?? ""))
            screen.press(steps)
            await pause(KeyStrokes.rest(after: steps, each: 20))
        case let verb: throw Failure("Unknown guest action: \(verb)")
        }
        return [:]
    }

    /// "win+r", "ctrl+alt+delete", "win", "alt+f4": the modifiers in order, then the key. "cmd" is the Windows key too.
    static func keys(_ chord: String) throws -> [UInt8] {
        let parts = chord.lowercased().split(separator: "+").map(String.init)
        guard !parts.isEmpty else { throw Failure("Unknown key: \(chord). Example: win+r, return, ctrl+a") }
        return try parts.map { part in
            switch part {
            case "win", "windows", "super", "meta", "cmd", "command": return 0xDB
            case "ctrl", "control": return 0x1D
            case "alt", "option": return 0x38
            case "shift": return 0x2A
            case "insert": return 0xD2
            case "menu", "apps": return 0xDD
            default:
                guard let mac = GuestRuntime.keys[part], let key = PCKeys.code(mac: UInt16(mac)) else {
                    throw Failure("Unknown key: \(chord). Example: win+r, return, ctrl+a")
                }
                return key
            }
        }
    }
}
