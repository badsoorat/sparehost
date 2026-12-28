// Sparehost ▸ Settings… (⌘,): General, Updates, Installers, and each virtual Mac's own switches. Three of those change
// the virtual Mac itself (Make it passwordless, Keep it unlocked, Keep it awake: GuestSwitches.swift), so the user never
// has to open a file in it. That work happens inside the virtual Mac, in Sparehost Companion; Sparehost opens the
// companion there by itself the first time it is needed (Companion.open), once it sees the logged-in desktop.
// Every switch here also has a command (`sparehost settings`, `sparehost set`: SettingsCommands.swift), so an agent can
// read and change them with no window.
import AppKit
import SwiftUI
import TerminalMacCore
import ImageIO
import ClipboardSync

// MARK: - Sparehost Companion, seen from Sparehost

@MainActor
enum Companion {
    static func box(_ exchange: URL) -> Mailbox? { try? Mailbox(exchange.appendingPathComponent(CompanionLink.folder), create: true) }

    /// The companion's answer, or nil when it isn't running in the virtual Mac.
    static func state(_ exchange: URL) async -> [String: String]? {
        guard let box = box(exchange) else { return nil }
        return try? await box.call(Request(action: "state", timeout: 5)).values   // 1.0.2 reads a few macOS settings
    }

    /// What Sparehost can see of the virtual Mac before it types there.
    enum Desktop: Equatable {
        /// A logged-in desktop: macOS's menu bar is on its screen.
        case showing
        /// Its screen shows no menu bar: the login or lock screen, Apple's setup screens, or a screen gone dark.
        case notShowing
        /// No picture of its screen yet (1.0.2.3: the window being off screen no longer matters).
        case unseen
    }

    /// Looks for a logged-in desktop (DesktopCheck: macOS's menu bar) in the picture of the virtual Mac's screen that
    /// Sparehost's screen view already holds, the same picture as `sparehost action NAME screenshot`. The bar takes a few
    /// seconds to appear after login, so it looks `looks` times, 1.5 seconds apart, before saying it isn't there.
    /// With no picture it doesn't type at all (a guest helper, where one is installed, takes the picture instead).
    static func desktop(_ machineDirectory: URL, looks: Int = 3) async -> Desktop {
        let name = machineDirectory.lastPathComponent
        for look in 0..<looks {
            if look > 0 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            let image: CGImage
            do { image = try await picture(machineDirectory, name: name) }
            catch {
                // Neither the window nor a guest helper could take it. Sparehost never types into a screen it can't see.
                return .unseen
            }
            if await Task.detached(operation: { DesktopCheck.showsDesktop(image) }).value { return .showing }
        }
        return .notShowing
    }

    /// The app in front of the virtual Mac (the menu bar's first word), or nil when its screen can't be seen.
    static func frontApp(_ machineDirectory: URL) async -> String? {
        guard let image = try? await picture(machineDirectory, name: machineDirectory.lastPathComponent) else { return nil }
        return await Task.detached(operation: { DesktopCheck.frontApp(DesktopCheck.menuBarWords(image)) }).value
    }

    /// Why it stopped typing. When the window left the screen meanwhile (the person looked at another window), that's
    /// `unseen`, not `interrupted`: it waits quietly and starts again once the screen shows, as at the start.
    private static func stopped(_ machineDirectory: URL, _ why: String) async -> Outcome {
        if (try? await picture(machineDirectory, name: machineDirectory.lastPathComponent)) == nil {
            stderr("companion: stopped typing: its window left the screen; it starts again once the screen shows")
            return .unseen
        }
        stderr("companion: stopped typing: \(why)")
        return .interrupted
    }

    /// Waits, at most `seconds`, until the virtual Mac's screen has stayed still for three looks 1.5 seconds apart.
    /// Just after login, apps that reopen take the keyboard as their windows appear, before the menu bar shows their
    /// name (Chrome, on 2026-12-12, got the command typed into its address bar while the bar still said Terminal).
    /// Returns true as soon as Sparehost Companion answers: once it's set to open at login, it starts by itself a few
    /// seconds after the desktop appears, and nothing needs typing.
    static func settle(_ machineDirectory: URL, seconds: Double = 30) async -> Bool {
        let name = machineDirectory.lastPathComponent
        let exchange = machineDirectory.appendingPathComponent("exchange")
        let until = Date().addingTimeInterval(seconds)
        var last: [UInt8]?
        var stillLooks = 0
        while Date() < until {
            if await state(exchange) != nil { return true }
            guard let image = try? await picture(machineDirectory, name: name) else { return false }
            let now = await Task.detached(operation: { DesktopCheck.thumbnail(image) }).value
            if let last, DesktopCheck.difference(last, now) < DesktopCheck.stillBelow { stillLooks += 1 } else { stillLooks = 0 }
            if stillLooks >= 2 { return await state(exchange) != nil }
            last = now
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        stderr("companion: the screen kept changing; going ahead")
        return await state(exchange) != nil
    }

    /// Waits up to `seconds` for Terminal to be the app in front (it takes a moment to open).
    static func terminalInFront(_ machineDirectory: URL, seconds: Double = 6) async -> Bool {
        let until = Date().addingTimeInterval(seconds)
        repeat {
            if await frontApp(machineDirectory) == "Terminal" { return true }
            try? await Task.sleep(nanoseconds: 500_000_000)
        } while Date() < until
        return false
    }

    /// The virtual Mac's screen as a picture, through the same way an agent's screenshot goes (GuestActions).
    private static func picture(_ machineDirectory: URL, name: String) async throws -> CGImage {
        let request = Request(action: "screenshot", timeout: 10)
        let imageName = "image-\(request.id.uuidString).png"
        let mailbox = try Mailbox(machineDirectory.appendingPathComponent("exchange"))
        defer { mailbox.remove(imageName) }
        let reply = try await GuestActions.call(request, directory: machineDirectory, name: name)
        guard reply.values["image"] == imageName, let png = try mailbox.read(imageName, limit: 64 * 1024 * 1024),
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure("No picture of its screen") }
        return image
    }

    /// `interrupted`: another app came to the front while it was opening (apps opening just after login do), so it
    /// stopped typing; trying again a little later works.
    enum Outcome: Equatable { case running, loginScreen, unseen, interrupted, failed }

    /// Opens Sparehost Companion inside the virtual Mac, the way a person would, with Sparehost's own keyboard: Spotlight,
    /// Terminal, a new window (so nothing is typed into a program already running there), one `open` command, then that
    /// window closes. Nothing secret is typed. Then waits for the companion to answer. It types only once it has seen
    /// the logged-in desktop: at the login screen the keys would go into the password box and count as wrong passwords.
    /// Once open, the companion opens itself at every login (its login item), so this happens once per virtual Mac.
    @MainActor private static var opening: [String: Task<Outcome, Never>] = [:]

    /// `quitTerminal`: Terminal wasn't in use before (a new virtual Mac's first login, `sparehost setup`), so it quits
    /// when done: when it opens fresh it brings a window of its own besides the one typed in (a test VM, 2026-12-13).
    @MainActor static func open(_ exchange: URL, note: ((String) -> Void)? = nil, quitTerminal: Bool = false) async -> Outcome {
        if await state(exchange) != nil { return .running }
        // One at a time per virtual Mac: the window's switch and a command can both ask at once, and two sets of keys
        // typed together would garble the command. A second caller gets the first one's answer.
        let key = exchange.path
        if let running = opening[key] { return await running.value }
        let task = Task { @MainActor in await openOnce(exchange, note: note, quitTerminal: quitTerminal) }
        opening[key] = task
        let outcome = await task.value
        opening[key] = nil
        return outcome
    }

    /// The lines of text on the virtual Mac's screen, or nil with no picture.
    private static func screenText(_ machineDirectory: URL, name: String) async -> [String]? {
        guard let image = try? await picture(machineDirectory, name: name) else { return nil }
        return await Task.detached(operation: { DesktopCheck.allText(image) }).value
    }


    @MainActor private static func openOnce(_ exchange: URL, note: ((String) -> Void)?, quitTerminal: Bool) async -> Outcome {
        let machineDirectory = exchange.deletingLastPathComponent()
        let name = machineDirectory.lastPathComponent
        switch await desktop(machineDirectory) {
        case .showing: break
        case .notShowing: return .loginScreen
        case .unseen: return .unseen
        }
        // The keys go in with Sparehost's own keyboard (GuestActions: host-control, "drive"), which needs no permission
        // inside the virtual Mac; the helper types them only if that can't (its typing needs Accessibility there).
        func send(_ action: String, _ arguments: [String: String], pause: Double) async throws {
            _ = try await GuestActions.call(Request(action: action, arguments: arguments, timeout: 5), directory: machineDirectory, name: name)
            try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
        }
        let app = "\(CompanionLink.guestTools)/\(CompanionLink.appName)"
        do {
            if await settle(machineDirectory) {
                stderr("companion: running (it opened by itself)")
                return .running
            }
            stderr("companion: opening it in the virtual Mac")
            note?("Opening Sparehost Companion inside it… (a Terminal window opens and closes there)")
            // Spotlight opens Terminal. Just after login it can be slow to find it (its index still loading), so a
            // second go when Terminal isn't in front after the first. While it says "Indexing…", Spotlight can bring
            // Terminal to the front and still keep its own search box open with the keyboard (2026-12-12, a test VM
            // just restarted): two Escapes close it (the first empties it) before and after, and in a Terminal window
            // they do nothing.
            var inFront = false
            for _ in 0..<2 where !inFront {
                try await send("key", ["key": "escape"], pause: 0.3)
                try await send("key", ["key": "escape"], pause: 0.3)
                try await send("key", ["key": "cmd+space"], pause: 1.0)
                try await send("type", ["text": "Terminal"], pause: 2.0)
                try await send("key", ["key": "return"], pause: 1.0)
                inFront = await terminalInFront(machineDirectory, seconds: 8)
                try await send("key", ["key": "escape"], pause: 0.3)
                try await send("key", ["key": "escape"], pause: 0.5)
            }
            if await state(exchange) != nil { stderr("companion: running (it opened by itself)"); return .running }
            // Every key from here goes to Terminal only if Terminal is in front, as seen on the screen: on 2026-12-12
            // an app opening just after login (Chrome) took the front and got the command typed into its address bar.
            guard inFront else { return await stopped(machineDirectory, "Terminal isn't in front") }
            try await send("key", ["key": "cmd+n"], pause: 1.0)
            // A new window's shell takes a moment to start (longer when Terminal has just opened), and keys typed
            // before it does can be lost: wait while its title still names `login`, at most 15 seconds. With no
            // picture of the screen, a fixed wait.
            var waited = 0
            while waited < 30, let lines = await screenText(machineDirectory, name: name), DesktopCheck.shellStarting(lines) {
                waited += 1
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            try await Task.sleep(nanoseconds: waited == 0 ? 1_500_000_000 : 500_000_000)
            guard await terminalInFront(machineDirectory, seconds: 1) else { return await stopped(machineDirectory, "Terminal isn't in front") }
            // -g opens it behind, so Terminal stays in front. No `exit`: the window is closed below, once it has run.
            try await send("type", ["text": "open -g \"\(app)\" --args \(CompanionLink.quietFlag)"], pause: 0.8)
            // Return runs it, so it goes in only when the screen shows the command after a shell prompt: the keys went
            // into a Terminal window. Otherwise Escape takes the typed text back out of whatever had the keyboard (an
            // address bar reverts with it), and it stops.
            let lines = await screenText(machineDirectory, name: name) ?? []
            guard DesktopCheck.typedAfterPrompt(lines, marker: CompanionLink.appName), await frontApp(machineDirectory) == "Terminal" else {
                _ = try? await GuestActions.call(Request(action: "key", arguments: ["key": "escape"], timeout: 5), directory: machineDirectory, name: name)
                return await stopped(machineDirectory, "the command isn't in a Terminal window")
            }
            try await send("key", ["key": "return"], pause: 0.5)
        } catch {
            stderr("companion: the keys didn't go in: \(error.localizedDescription)")
            return .failed
        }
        for _ in 0..<40 {
            if await state(exchange) != nil {
                stderr("companion: running")
                // Close the Terminal window it was typed in (its shell is idle, so Terminal doesn't ask), but only if
                // Terminal is still the app in front: ⌘W must never close someone else's window.
                if await frontApp(machineDirectory) == "Terminal" {
                    _ = try? await GuestActions.call(Request(action: "key", arguments: ["key": quitTerminal ? "cmd+q" : "cmd+w"], timeout: 5), directory: machineDirectory, name: name)
                } else {
                    stderr("companion: left its Terminal window open (Terminal isn't in front, or its screen can't be seen)")
                }
                return .running
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        stderr("companion: did not answer after opening")
        return .failed
    }

    static let byHand = "In the virtual Mac, open Finder, choose Go ▸ Go to Folder, type /Volumes/My Shared Files/tools and open Sparehost Companion."

    /// What to tell the person when it can't be opened yet (the Settings window and `sparehost set` say the same).
    static func notYet(_ outcome: Outcome, title: String) -> String? {
        switch outcome {
        case .loginScreen: return "“\(title)” isn't at its desktop yet: it's locked, not logged in, or on Apple's setup screens. Get it to its desktop, then try again."
        case .unseen: return "Sparehost needs to see “\(title)” logged in once, to start its Companion there. Show its window with its desktop, then try again."
        case .interrupted: return "Another app came to the front in “\(title)” while Sparehost was opening its Companion there, so it stopped typing. Try again."
        case .running, .failed: return nil
        }
    }
}

// MARK: - The Settings window

// One Settings window (1.1.6, as up to 1.0.x): a list at the left with General, Sparehost's own settings, and every
// virtual Mac, whose own switches (vm.<name>.…) show at the right in Apple's grouped forms. From 1.1.0 to 1.1.5 a
// virtual Mac's were a sheet over its window, which covered its screen while the camera was set up. A list holds any
// number of virtual Macs, which 1.0's tab each could not. A switch that needs the virtual Mac running is dimmed with
// the reason, instead of an alert.

@MainActor
final class MachineSettingsModel: ObservableObject {
    let name: String
    @Published var title = ""
    @Published var version: String?
    @Published var isOn = false
    /// A Windows machine has Sync clipboard, two of the inside switches, Sound, Microphone and its sizes.
    @Published var isWindows = false
    @Published var isIOS = false
    @Published var isAndroid = false
    @Published var isUbuntu = false
    @Published var syncClipboard = false
    /// 1.1.4: this Mac's speakers and microphone, read when it starts.
    @Published var sound = true
    @Published var microphone = true
    @Published var microphoneRefused = false
    /// 1.1.5: a camera through OBS, set up by Sparehost with a button and a bar (CameraSetup, CameraRow).
    @Published var camera = CameraView.notSetUp(start: false, downloads: true)
    /// macOS doesn't let Sparehost use this Mac's camera, and this virtual Mac has one.
    @Published var cameraBlocked = false
    /// An Android phone's Camera: a plain switch, without OBS.
    @Published var androidCamera = false
    @Published var sharp = true
    @Published var memory = 4
    @Published var memoryChoices: [Int] = []
    @Published var recommendedMemory = 0
    @Published var isInstalled = true
    @Published var cores = ""
    /// Its storage: the sizes it can have; one, when it can't change (now, or any more).
    @Published var storage = 0
    @Published var storageChoices: [Int] = []
    @Published var storageNote = ""
    /// The three switches Sparehost Companion changes inside the virtual Mac (GuestSwitches), as it last said.
    @Published var guest = GuestSwitches.State()
    /// nil: it isn't running, or its companion can't be asked yet (guestNote says why).
    @Published var guestKnown = false
    @Published var guestNote = ""
    /// The switch being changed, and what happened last (one line per step), under that switch.
    @Published var working: GuestSwitches.Name?
    @Published var outcome: [GuestSwitches.Name: String] = [:]
    weak var window: NSWindow?
    private var library: MachineLibrary { .shared }

    init(name: String) { self.name = name; reload() }

    func reload() {
        guard let machine = library.machine(name) else { return }
        title = machine.title
        version = machine.versionTitle
        isWindows = machine.isWindows
        isIOS = machine.isIOS
        isAndroid = machine.isAndroid
        isUbuntu = machine.isUbuntu
        isOn = library.running(name) != nil
        syncClipboard = SparehostPrefs.bool(vm: name, "syncClipboard", default: false)
        sound = SparehostPrefs.bool(vm: name, "sound", default: true)
        microphone = SparehostPrefs.bool(vm: name, "microphone", default: true)
        microphoneRefused = MicrophoneAccess.state == .refused
        if isWindows { microphone = WindowsRuntime.microphoneIsOn(name) }
        if isAndroid {
            microphone = AndroidRuntime.isOn("microphone", name)
            androidCamera = AndroidRuntime.isOn("camera", name)
            cameraBlocked = CameraAccess.state == .refused
        }
        if !isWindows, !isUbuntu { reloadCamera() }
        sharp = machine.displayScale == 2
        let host = ProcessInfo.processInfo.physicalMemory
        isInstalled = machine.installed
        memory = machine.memoryGiB
        memoryChoices = ResourcePlan.memoryChoices(hostMemoryBytes: host, current: memory)
        recommendedMemory = ResourcePlan.recommendedMemory(machine.guest, major: machine.osVersion.flatMap { Int($0.split(separator: ".").first ?? "") }, hostMemoryBytes: host)
        cores = "\(machine.cpu)"
        storage = machine.diskGiB
        if !isAndroid, !isIOS, let directory = try? library.store.directory(name) {
            let own = MachineStorage(directory: directory, guest: machine.guest)
            storageChoices = own.choices(current: storage)
            storageNote = own.isPending(machine) ? "Applies the next time it starts." + (isWindows && !WindowsCompanionSetup.isIn(directory) ? " Sparehost then adds its Companion in Windows: leave the keyboard and mouse alone there for a minute." : "")
                : FileManager.default.fileExists(atPath: own.waiting.path) ? "Windows adds it to its drive C once it's at its desktop."
                : storageChoices.count > 1 ? "The most it can fill. It can be raised, not lowered."
                : own.layoutProblem ?? "The most it can fill. This Mac has too little free space to raise it."
        }
        if isAndroid {
            memoryChoices = AndroidEmulator.memoryChoices(hostBytes: host, current: memory)
            recommendedMemory = AndroidEmulator.memory(hostBytes: host)
            if let directory = try? library.store.directory(name) {
                let folder = AndroidFolder(machine: directory)
                storageChoices = folder.storageChoices(current: storage)
                storageNote = folder.hasAdded ? "Raised already: Android adds storage once."
                    : storage > folder.ownDiskGiB ?? storage ? "Applies the next time it starts. After that it can't change again."
                    : storageChoices.count > 1 ? "Can be raised once, and not lowered: Android can't give storage back."
                    : "This Mac has too little free space to raise it."
            }
        }
        if working == nil, !machine.isPhone { checkGuest() }
    }

    func setSyncClipboard(_ on: Bool) {
        ClipboardSwitch.set(on, machine: name)
        syncClipboard = on
        MachineWindowController.containing(name)?.refresh()
    }

    func setSound(_ on: Bool) {
        SparehostPrefs.set(on, vm: name, "sound")
        sound = on
    }

    /// Turning it on asks macOS about the microphone now, if it never has, so the box comes while the user is here.
    func setMicrophone(_ on: Bool) {
        SparehostPrefs.set(on, vm: name, "microphone")
        microphone = on
        guard on, MicrophoneAccess.state == .notAsked else { return }
        Task { @MainActor in
            await MicrophoneAccess.settle(limit: 600)
            microphoneRefused = MicrophoneAccess.state == .refused
        }
    }

    /// An Android phone's Camera. macOS is asked now if it never was, as for the microphone.
    func setAndroidCamera(_ on: Bool) {
        guard let setting = try? SettingsCatalog.named("camera", scope: .machine) else { return }
        do { try SettingsApply.apply(setting, machine: name, value: on ? "on" : "off", store: library.store) }
        catch { if let window { NSAlert(error: error).beginSheetModal(for: window) }; return }
        androidCamera = on
        guard on, CameraAccess.state == .notAsked else { return }
        Task { @MainActor in
            await CameraAccess.settle(limit: 600)
            cameraBlocked = CameraAccess.state == .refused
        }
    }

    /// Only the camera's row: the download moves it several times a second.
    func reloadCamera() {
        guard !isWindows, !isUbuntu, !isAndroid else { return }
        let now = CameraSetup.view(name)
        if now != camera { camera = now }
        let blocked = CameraSetup.wanted(name) && CameraAccess.state == .refused && !CameraAccess.testPattern
        if blocked != cameraBlocked { cameraBlocked = blocked }
    }

    func press(_ button: CameraButton) {
        stderr("settings: camera, \(button) (\(name))")
        switch button {
        case .setUp, .turnOn, .tryAgain: CameraSetup.begin(name)
        case .stop, .turnOff: CameraSetup.end(name)
        case .startAndSetUp:
            CameraSetup.begin(name)
            // Two run already: Sparehost's question about that shows on Home, which this window doesn't cover.
            SparehostApp.shared.open(name, start: true, show: !library.hasPlace(for: name))
        case .show:
            SparehostApp.shared.open(name, start: false, show: true)
        case .privacy: NSWorkspace.shared.open(CameraAccess.privacyPage)
        }
        reloadCamera()
    }
    /// Said under Sound and Microphone: a change applies when it starts.
    var soundNote: String { isOn ? "Applies the next time it starts." : "" }

    /// 2x (Retina) or 1x: applies at the next start, so only while it is off.
    func setSharp(_ on: Bool) {
        guard !isOn, var machine = try? library.store.load(name) else { return }
        machine.scale = on ? 2 : 1
        try? library.store.save(machine)
        library.reload()
        sharp = on
    }

    /// Read when it starts, so a change made while it runs waits for the next start.
    func setMemory(_ size: Int) {
        guard let setting = try? SettingsCatalog.named("memory", scope: .machine) else { return }
        do { try SettingsApply.apply(setting, machine: name, value: String(size), store: library.store) }
        catch { if let window { NSAlert(error: error).beginSheetModal(for: window) } }
        reload()
    }
    func setStorage(_ size: Int) {
        guard let setting = try? SettingsCatalog.named("storage", scope: .machine) else { return }
        do { try SettingsApply.apply(setting, machine: name, value: String(size), store: library.store) }
        catch { if let window { NSAlert(error: error).beginSheetModal(for: window) } }
        reload()
    }
    var memoryNote: String {
        [isOn ? "Applies the next time it starts." : nil, ResourcePlan.memoryCaution(memory, hostMemoryBytes: ProcessInfo.processInfo.physicalMemory)]
            .compactMap { $0 }.joined(separator: " ")
    }

    /// The switches show what the virtual Mac really is: its companion is asked.
    func checkGuest() {
        if FirstSetupJob.isRunning(name) {
            guestKnown = false
            guestNote = "Sparehost is setting up “\(title)”. When it's done it is passwordless and stays awake by itself; nothing to do here."
            return
        }
        guard let runtime = library.running(name) else {
            guestKnown = false
            guestNote = "Start “\(title)” to change these."
            return
        }
        let exchange = runtime.directory.appendingPathComponent("exchange")
        Task { @MainActor in
            if let state = await GuestSwitches.state(exchange) {
                guest = state
                guestKnown = true
                guestNote = ""
            } else if isUbuntu {
                guestKnown = false
                guestNote = "Ubuntu is still starting."
            } else if isWindows {
                guestKnown = false
                guestNote = WindowsGuest(exchange)?.isIn == true ? "Windows is still starting." : "Sparehost can't see these in Windows yet. Turning one on first adds Sparehost Companion there (once, about a minute)."
            } else {
                // Not running yet: say what turning one on will do, from what its screen shows (one look, no waiting).
                guestKnown = false
                switch await Companion.desktop(runtime.directory, looks: 1) {
                case .showing: guestNote = "Turning one on opens Sparehost Companion inside it first (once)."
                case .notShowing: guestNote = "“\(title)” isn't at its desktop yet (locked, not logged in, or on Apple's setup screens). Get it there to change these."
                case .unseen: guestNote = "Turning one on opens Sparehost Companion inside it first (once), while its window shows its desktop."
                }
            }
        }
    }

    /// What a switch says under its title.
    func note(_ switchName: GuestSwitches.Name) -> String {
        if working == switchName, let text = outcome[switchName] { return text }
        if let text = outcome[switchName] { return text }
        // Why they can't change now is said once, under the group (1.1.0), not under every switch.
        return (guestKnown && guest.isOn(switchName) ? "On. " : "") + GuestSwitches.detail(switchName, guestKnown ? guest : nil, windows: isWindows, ubuntu: isUbuntu)
    }

    /// Keep it unlocked is only for a virtual Mac that has a password.
    func canChange(_ switchName: GuestSwitches.Name) -> Bool {
        guard isOn, working == nil, !FirstSetupJob.isRunning(name) else { return false }
        if switchName == .unlocked, guestKnown, !guest.hasPassword { return false }
        return true
    }

    /// Turns one of the three on or off. The work happens inside the virtual Mac, in Sparehost Companion; a password is
    /// asked only when it has one (and a new one when passwordless turns off).
    func set(_ switchName: GuestSwitches.Name, _ turnOn: Bool) {
        guard let runtime = library.running(name), working == nil else { return }
        let exchange = runtime.directory.appendingPathComponent("exchange")
        working = switchName
        outcome[switchName] = isWindows ? "Checking Windows…" : isUbuntu ? "Checking Ubuntu…" : "Checking the virtual Mac…"
        Task { @MainActor in
            defer { working = nil }
            let state: GuestSwitches.State
            switch await GuestSwitches.ready(exchange, note: { self.outcome[switchName] = $0 }) {
            case .ready(let ready): state = ready
            case .notYet(let why): outcome[switchName] = Companion.notYet(why, title: title) ?? "Not changed."; return
            case .failed(let why): outcome[switchName] = isWindows || isUbuntu ? why : why + " Then try again."; return
            }
            guest = state; guestKnown = true
            do {
                let needs = try GuestSwitches.needs(switchName, on: turnOn, state)
                var password = ""
                // A setup that stopped after making the account kept its temporary password: used, never asked.
                let kept = SetupPassword(store: library.store, name: name)
                if needs.current, let setupPassword = kept.read() {
                    password = setupPassword
                } else if needs.current {
                    outcome[switchName] = "Type its password."
                    guard let typed = await askPassword(switchName, turnOn: turnOn) else { outcome[switchName] = nil; checkGuest(); return }
                    password = typed
                }
                var newPassword = ""
                if needs.new {
                    outcome[switchName] = "Choose its new password."
                    guard let typed = await askNewPassword() else { outcome[switchName] = nil; checkGuest(); return }
                    newPassword = typed
                }
                outcome[switchName] = isWindows ? "Changing it inside Windows…" : isUbuntu ? "Changing it inside Ubuntu…" : "Changing it inside the virtual Mac…"
                let (after, steps) = try await GuestSwitches.change(switchName, on: turnOn, exchange: exchange, password: password, newPassword: newPassword)
                guest = after
                if after.passwordless || !after.hasPassword { kept.delete() }
                outcome[switchName] = ([after.isOn(switchName) ? "On." : "Off."] + steps).joined(separator: "\n")
                runtime.log("settings: \(switchName.rawValue) \(after.isOn(switchName) ? "on" : "off") (\(steps.filter { $0.hasPrefix("!") }.count) to look at)")
            } catch {
                outcome[switchName] = "Not changed: \(error.localizedDescription)"
                runtime.log("settings: \(switchName.rawValue) not changed: \(error.localizedDescription)")
            }
        }
    }

    /// macOS's own sheet with a password field. The password goes to the companion once and is not kept. A blank one
    /// is allowed (it may have none).
    private func askPassword(_ switchName: GuestSwitches.Name, turnOn: Bool) async -> String? {
        guard let window else { return nil }
        let alert = NSAlert()
        alert.messageText = "\(GuestSwitches.title(switchName)): “\(title)”"
        alert.informativeText = "Type the \(isWindows ? "Windows" : isUbuntu ? "Ubuntu" : "virtual Mac's") password. Sparehost uses it once to make the change and doesn't keep it."
        alert.addButton(withTitle: turnOn ? "Turn On" : "Turn Off")
        alert.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.placeholderString = "Password"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        return await withCheckedContinuation { done in
            alert.beginSheetModal(for: window) { response in
                done.resume(returning: response == .alertFirstButtonReturn ? field.stringValue : nil)
            }
        }
    }

    /// Passwordless off gives it a password again: typed twice, not blank.
    private func askNewPassword() async -> String? {
        guard let window else { return nil }
        var problem = ""
        while true {
            let alert = NSAlert()
            alert.messageText = "A new password for “\(title)”"
            alert.informativeText = (problem.isEmpty ? "" : problem + "\n\n") + (isWindows ? "Turning passwordless off gives Windows this password, and it asks for it when it starts." : "Turning passwordless off gives the virtual Mac this password, its login keychain's too.") + " Sparehost doesn't keep it."
            alert.addButton(withTitle: "Turn Off")
            alert.addButton(withTitle: "Cancel")
            let first = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 22))
            first.placeholderString = "New password"
            let second = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
            second.placeholderString = "Again"
            let stack = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 52))
            stack.addSubview(first); stack.addSubview(second)
            first.nextKeyView = second
            alert.accessoryView = stack
            alert.window.initialFirstResponder = first
            let typed: (String, String)? = await withCheckedContinuation { done in
                alert.beginSheetModal(for: window) { response in
                    done.resume(returning: response == .alertFirstButtonReturn ? (first.stringValue, second.stringValue) : nil)
                }
            }
            guard let typed else { return nil }
            if typed.0.isEmpty { problem = "The new password can't be blank."; continue }
            if typed.0 != typed.1 { problem = "The two didn't match."; continue }
            return typed.0
        }
    }
}

struct MachinePane: View {
    @ObservedObject var model: MachineSettingsModel
    var body: some View {
        if model.isIOS {
            Form {
                Section {
                    LabeledContent("Device", value: MachineLibrary.shared.machine(model.name)?.deviceName ?? "iPhone")
                    LabeledContent("System", value: model.version ?? "iOS")
                } footer: {
                    Text("Apple's simulator, from Xcode. Switch the device with the menu in its window. Each device keeps its own apps.").groupNote()
                }
            }.formStyle(.grouped)
        } else if model.isAndroid {
            Form {
                Section {
                    LabeledContent("Device", value: MachineLibrary.shared.machine(model.name)?.deviceName ?? "Android phone")
                    LabeledContent("System", value: model.version ?? "Android")
                } footer: {
                    Text("Google's Android Emulator. No lock screen, and its screen stays on, so it is always ready.").groupNote()
                }
                Section {
                    clipboard("Copy text on this Mac or the phone, paste it on the other. Pictures and files don't cross.")
                    Toggle(isOn: Binding(get: { model.sound }, set: { model.setSound($0) })) {
                        Text("Sound")
                        Text("Plays through this Mac's speakers. " + model.soundNote)
                    }
                    Toggle(isOn: Binding(get: { model.microphone }, set: { model.setMicrophone($0) })) {
                        Text("Microphone")
                        Text("Apps on the phone hear this Mac's microphone. " + (model.microphone && !model.sound ? "Needs Sound on. " : "") + model.soundNote)
                    }
                    // Still owed: a live proof that the picture reaches the phone (AndroidEmulator.media says why it may not).
                    Toggle(isOn: Binding(get: { model.androidCamera }, set: { model.setAndroidCamera($0) })) {
                        Text("Camera")
                        Text("Apps on the phone see this Mac's camera. " + model.soundNote)
                    }
                } footer: {
                    VStack(alignment: .leading) {
                        if model.microphone, model.microphoneRefused {
                            refused("macOS doesn't let Sparehost use the microphone, so the phone hears nothing.", symbol: "mic.slash", page: MicrophoneAccess.privacyPage)
                        }
                        if model.androidCamera, model.cameraBlocked {
                            refused("macOS doesn't let Sparehost use the camera, so the phone doesn't see it.", symbol: "video.slash", page: CameraAccess.privacyPage)
                        }
                    }
                }
                sizes
            }
            .formStyle(.grouped)
            .toggleStyle(.switch)
            .scrollBounceBehavior(.basedOnSize)
        } else if model.isWindows { windows } else if model.isUbuntu { ubuntu } else { mac }
    }

    /// An Android phone's or a Windows machine's: macOS said no, and where to change that.
    private func refused(_ text: String, symbol: String, page: URL) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Label(text, systemImage: symbol).font(.callout).foregroundStyle(.secondary)
            Spacer()
            Button("Open Privacy Settings") { NSWorkspace.shared.open(page) }
        }
    }

    /// An Ubuntu machine's: Sync clipboard, two of the inside switches, Sound, Microphone and its sizes.
    private var ubuntu: some View {
        Form {
            Section {
                clipboard("Copy on this Mac or in Ubuntu, paste in the other. Text and pictures.")
                inside(GuestSwitches.onUbuntu)
            } footer: {
                insideNote
            }
            Section {
                Toggle(isOn: Binding(get: { model.sound }, set: { model.setSound($0) })) {
                    Text("Sound")
                    Text("Plays through this Mac's speakers. " + model.soundNote)
                }
                Toggle(isOn: Binding(get: { model.microphone }, set: { model.setMicrophone($0) })) {
                    Text("Microphone")
                    Text("Hears this Mac's microphone, for meetings and dictation. " + model.soundNote)
                }
            } footer: {
                if model.microphone, model.microphoneRefused {
                    HStack(alignment: .firstTextBaseline) {
                        Label("macOS doesn't let Sparehost use the microphone, so Ubuntu hears nothing.", systemImage: "mic.slash")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Privacy Settings") { NSWorkspace.shared.open(MicrophoneAccess.privacyPage) }
                    }
                }
            }
            sizes
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .scrollBounceBehavior(.basedOnSize)
    }

    /// A Windows machine's: Sync clipboard, two of the inside switches, Sound, Microphone and its sizes.
    private var windows: some View {
        Form {
            Section {
                clipboard("Copy on this Mac or in Windows, paste in the other.")
                inside(GuestSwitches.onWindows)
            } footer: {
                insideNote
            }
            Section {
                Toggle(isOn: Binding(get: { model.sound }, set: { model.setSound($0) })) {
                    Text("Sound")
                    Text("Plays through this Mac's speakers. " + model.soundNote)
                }
                Toggle(isOn: Binding(get: { model.microphone }, set: { model.setMicrophone($0) })) {
                    Text("Microphone")
                    Text("Apps in Windows hear this Mac's microphone. " + (model.microphone && !model.sound ? "Needs Sound on. " : "") + model.soundNote)
                }
            } footer: {
                if model.microphone, model.microphoneRefused {
                    refused("macOS doesn't let Sparehost use the microphone, so Windows hears nothing.", symbol: "mic.slash", page: MicrophoneAccess.privacyPage)
                }
            }
            sizes
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func clipboard(_ detail: String) -> some View {
        Toggle(isOn: Binding(get: { model.syncClipboard }, set: { model.setSyncClipboard($0) })) {
            Text("Sync clipboard")
            Text(detail)
        }
    }

    /// The switches Sparehost Companion changes inside it.
    private func inside(_ names: [GuestSwitches.Name]) -> some View {
        ForEach(names, id: \.self) { switchName in
            Toggle(isOn: Binding(get: { model.guest.isOn(switchName) }, set: { model.set(switchName, $0) })) {
                Text(GuestSwitches.title(switchName))
                Text(model.note(switchName))
            }
            .disabled(!model.canChange(switchName))
        }
    }
    @ViewBuilder private var insideNote: some View {
        if !model.guestKnown, !model.guestNote.isEmpty {
            Label(model.guestNote, systemImage: "info.circle").font(.callout).groupNote()
        }
    }

    private var sizes: some View {
        Section {
            Picker(selection: Binding(get: { model.memory }, set: { model.setMemory($0) })) {
                ForEach(model.memoryChoices, id: \.self) { size in
                    Text("\(size) GB" + (size == model.recommendedMemory ? " (recommended)" : "")).tag(size)
                }
            } label: {
                Text("Memory")
                if !model.memoryNote.isEmpty { Text(model.memoryNote) }
            }
            .disabled(!model.isInstalled)
            Picker(selection: Binding(get: { model.storage }, set: { model.setStorage($0) })) {
                ForEach(model.storageChoices, id: \.self) { Text("\($0) GB").tag($0) }
            } label: {
                Text("Storage")
                if !model.storageNote.isEmpty { Text(model.storageNote) }
            }
            .disabled(!model.isInstalled || model.storageChoices.count < 2)
            LabeledContent("Cores", value: model.cores)
        } footer: {
            Text("Sparehost chose the cores for \(model.version ?? "its macOS") when it was made.").groupNote()
        }
    }

    private var mac: some View {
        Form {
            Section {
                clipboard("Copy on this Mac or the virtual Mac, paste on the other.")
                inside(GuestSwitches.Name.allCases)
            } footer: {
                insideNote
            }
            Section {
                Toggle(isOn: Binding(get: { model.sound }, set: { model.setSound($0) })) {
                    Text("Sound")
                    Text("Plays through this Mac's speakers. " + (CameraSetup.wanted(model.name) && !model.sound ? "Camera keeps its speakers on: OBS needs them. " : "") + model.soundNote)
                }
                Toggle(isOn: Binding(get: { model.microphone }, set: { model.setMicrophone($0) })) {
                    Text("Microphone")
                    Text("Hears this Mac's microphone, for meetings and dictation. To mute it while it runs, use the microphone button in its window's toolbar. " + model.soundNote)
                }
                CameraRow(view: model.camera, machine: model.title, press: model.press)
                if model.cameraBlocked { CameraBlockedRow(press: model.press) }
            } footer: {
                if model.microphone, model.microphoneRefused {
                    HStack(alignment: .firstTextBaseline) {
                        Label("macOS doesn't let Sparehost use the microphone, so virtual Macs hear nothing.", systemImage: "mic.slash")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Privacy Settings") { NSWorkspace.shared.open(MicrophoneAccess.privacyPage) }
                    }
                }
            }
            Section {
                Picker(selection: Binding(get: { model.sharp }, set: { model.setSharp($0) })) {
                    Label("Sharp (Retina)", systemImage: "sparkles").tag(true)
                    Label("Standard", systemImage: "rectangle").tag(false)
                } label: {
                    Text("Screen")
                    Text(model.isOn ? "Shut it down to change this." : "Applies the next time it starts.")
                }
                .disabled(model.isOn)
            }
            sizes
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .scrollBounceBehavior(.basedOnSize)
    }
}

@MainActor
final class GeneralSettingsModel: ObservableObject {
    @Published var keepBar = SparehostPrefs.defaults.object(forKey: "fullScreenBar") == nil || SparehostPrefs.defaults.bool(forKey: "fullScreenBar")
    @Published var askBeforeShutDown = SparehostPrefs.bool(vm: nil, "askBeforeShutDown", default: true)
    @Published var installers: [InstallerCache.Item] = []
    @Published var settingUp = false
    @Published var command = SparehostCommand.status
    weak var window: NSWindow?

    // MARK: Updates (Sparkle; see Updates.swift)

    @Published var autoCheck = false
    @Published var autoInstall = false
    @Published var lastChecked = ""
    var hasUpdater: Bool { Updates.shared.updater != nil }
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"

    func reloadUpdates() {
        guard let updater = Updates.shared.updater else { return }
        autoCheck = updater.automaticallyChecksForUpdates
        autoInstall = updater.automaticallyDownloadsUpdates
        lastChecked = updater.lastUpdateCheckDate.map {
            "Last checked " + $0.formatted(date: .abbreviated, time: .shortened) + "."
        } ?? "Not checked yet."
    }
    func setAutoCheck(_ on: Bool) { Updates.shared.updater?.automaticallyChecksForUpdates = on; reloadUpdates() }
    func setAutoInstall(_ on: Bool) { Updates.shared.updater?.automaticallyDownloadsUpdates = on; reloadUpdates() }

    // MARK: The sparehost command (added by itself on start)

    static func detail(_ status: SparehostCommand.Status) -> String {
        switch status {
        case .installed: return "sparehost is ready in ~/.local/bin. Scripts and AI agents use it to drive your virtual machines."
        case .notInstalled: return "sparehost isn't installed. Scripts and AI agents use it to drive your virtual machines."
        case .otherCopy: return "sparehost runs another copy of Sparehost."
        case .someoneElses: return "~/.local/bin/sparehost is a different file, so Sparehost leaves it alone."
        case .notFromHere: return "Move Sparehost to Applications to add sparehost: this copy runs from a disk image or Downloads."
        }
    }

    func installCommand() { change { try SparehostCommand.install() } }
    func removeCommand() { change { try SparehostCommand.remove() } }

    private func change(_ act: () throws -> Void) {
        do { try act() } catch {
            let failed = NSAlert()
            failed.messageText = "The sparehost command didn't change"
            failed.informativeText = error.localizedDescription
            if let window { failed.beginSheetModal(for: window) } else { failed.runModal() }
        }
        command = SparehostCommand.status
    }
    func reloadSwitches() {
        keepBar = SparehostPrefs.bool(vm: nil, "fullScreenBar", default: true)
        askBeforeShutDown = SparehostPrefs.bool(vm: nil, "askBeforeShutDown", default: true)
        reloadUpdates()
    }
    func setKeepBar(_ on: Bool) {
        SparehostPrefs.defaults.set(on, forKey: "fullScreenBar")
        keepBar = on
        WindowToolbar.applyFullScreenBar(changed: true)   // shows at once in a window already in full screen
    }
    func setAsk(_ on: Bool) { SparehostPrefs.set(on, vm: nil, "askBeforeShutDown"); askBeforeShutDown = on }

    // MARK: Installers (the user can delete a kept installer)

    private var cache: InstallerCache { InstallerCache(root: MachineLibrary.shared.store.root) }

    func reloadInstallers() {
        installers = cache.items()
        settingUp = !MachineLibrary.shared.installing.isEmpty
    }

    var installersFooter: String {
        if installers.isEmpty {
            return "None kept. Sparehost deletes an installer once it has installed, unless you choose to keep it when you make a virtual machine."
        }
        let total = ByteCountFormatter.string(fromByteCount: installers.reduce(0) { $0 + $1.bytes }, countStyle: .file)
        return "They use \(total). A kept installer skips the download when you make another one; deleted ones download again when needed."
            + (settingUp ? " Delete is off while a virtual machine is being set up." : "")
    }

    static func detail(_ item: InstallerCache.Item) -> String {
        let size = ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
        return item.complete ? (item.isWindows ? "\(item.build) · \(size)" : "Build \(item.build) · \(size)") : "Partly downloaded · \(size) so far"
    }

    func showInFinder(_ item: InstallerCache.Item) {
        if item.complete { NSWorkspace.shared.activateFileViewerSelecting([item.file]) }
        else { NSWorkspace.shared.open(cache.folder) }
    }

    /// Deleted for good after one confirmation: the point is to free the space, and Apple has it to download again.
    func delete(_ item: InstallerCache.Item) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = item.complete ? "Delete the \(item.title) installer?" : "Delete the partly downloaded \(item.title) installer?"
        alert.informativeText = "This frees \(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)) now; it doesn't go to the Trash. "
            + (item.complete ? "If you need it again, it downloads from \(item.isWindows ? "Microsoft" : "Apple")." : "A setup that was stopped will start its download again.")
        let delete = alert.addButton(withTitle: "Delete")
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        let act: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            do { try self.cache.remove(item) } catch {
                let failed = NSAlert()
                failed.messageText = "The installer couldn't be deleted"
                failed.informativeText = error.localizedDescription
                failed.runModal()
            }
            self.reloadInstallers()
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: act) } else { act(alert.runModal()) }
    }
}

struct GeneralPane: View {
    @ObservedObject var model: GeneralSettingsModel
    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { model.keepBar }, set: { model.setKeepBar($0) })) {
                    Text("Keep toolbar in full screen")
                    Text("The buttons stay visible when the window fills the screen.")
                }
                Toggle(isOn: Binding(get: { model.askBeforeShutDown }, set: { model.setAsk($0) })) {
                    Text("Ask before closing a tab")
                    Text("Closing a tab shuts its virtual machine down.")
                }
                if let status = model.command {
                    LabeledContent {
                        switch status {
                        case .installed: Button("Remove") { model.removeCommand() }
                        case .notInstalled: Button("Install") { model.installCommand() }
                        case .otherCopy: Button("Use This Copy") { model.installCommand() }
                        case .someoneElses, .notFromHere: EmptyView()
                        }
                    } label: {
                        Text("Terminal command")
                        Text(GeneralSettingsModel.detail(status))
                    }
                }
            }
            if model.hasUpdater {
                Section {
                    Toggle(isOn: Binding(get: { model.autoCheck }, set: { model.setAutoCheck($0) })) {
                        Text("Check for updates automatically")
                        Text("Once a day, from Sparehost's releases on GitHub.")
                    }
                    Toggle(isOn: Binding(get: { model.autoInstall }, set: { model.setAutoInstall($0) })) {
                        Text("Install updates automatically")
                        Text("Downloaded quietly, installed when you quit Sparehost.")
                    }
                    .disabled(!model.autoCheck)
                    LabeledContent {
                        Button("Check Now") { Updates.shared.checkForUpdates(nil) }
                    } label: {
                        Text("Sparehost \(model.version)")
                        Text(model.lastChecked)
                    }
                } header: {
                    Text("Updates")
                }
            }
            Section {
                ForEach(model.installers) { item in
                    LabeledContent {
                        HStack(spacing: 8) {
                            Button("Show in Finder") { model.showInFinder(item) }
                            Button("Delete…") { model.delete(item) }.disabled(model.settingUp)
                        }
                    } label: {
                        Text(item.title)
                        Text(GeneralSettingsModel.detail(item))
                    }
                }
            } header: {
                Text("Installers")
            } footer: {
                Text(model.installersFooter).groupNote()
            }
        }
        .onAppear { model.reloadInstallers(); model.command = SparehostCommand.status; model.reloadUpdates() }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// What the list at the left of Settings holds.
enum SettingsPlace: Hashable {
    case general
    case machine(String)
}

@MainActor
final class SettingsModel: ObservableObject {
    struct Row: Identifiable, Equatable {
        let name: String
        let title: String
        let isOn: Bool
        var system: GuestOS = .macOS
        var id: String { name }
    }
    @Published var place: SettingsPlace = .general { didSet { if place != oldValue { placeChanged() } } }
    @Published var rows: [Row] = []
    let general = GeneralSettingsModel()
    /// The chosen virtual Mac's switches; made when it is chosen, so its companion is asked then and not for every one.
    @Published private(set) var machine: MachineSettingsModel?
    weak var window: NSWindow? { didSet { general.window = window; machine?.window = window } }
    private var library: MachineLibrary { .shared }

    func reload() {
        let now = library.machines.map { Row(name: $0.name, title: $0.title, isOn: library.state($0.name).isOn, system: $0.guest) }
        if now != rows { rows = now }
        // Its virtual Mac was moved to the Trash while its settings showed.
        if case .machine(let name) = place, library.machine(name) == nil { place = .general }
        general.reloadInstallers()   // a setup that finishes deletes or keeps its installer
        general.reloadSwitches()     // `sparehost set` may have changed one (SettingsCommands.swift)
        machine?.reload()
        retitle()
    }

    private func placeChanged() {
        if case .machine(let name) = place {
            if machine?.name != name {
                machine = MachineSettingsModel(name: name)
                machine?.window = window
            }
        } else {
            machine = nil
        }
        retitle()
    }

    /// The window's title follows what is chosen, as in System Settings.
    private func retitle() {
        switch place {
        case .general: window?.title = "General"
        case .machine(let name): window?.title = library.title(name)
        }
    }
}

private extension View {
    /// A note under a group: grey, and starting at the left like the rows above it (a form's footer can sit at the right).
    func groupNote() -> some View {
        foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        // The standard split view: macOS 26 draws its sidebar as floating glass. Always shown, always the same width.
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: Binding<SettingsPlace?>(get: { model.place }, set: { if let place = $0 { model.place = place } })) {
                Label("General", systemImage: "gearshape").tag(SettingsPlace.general)
                Section("Virtual Machines") {
                    ForEach(model.rows) { row in
                        HStack(spacing: 8) {
                            // Its system's mark, as on its card: same-named machines of different systems tell apart.
                            Label { Text(row.title).lineLimit(1) } icon: { SystemMark(system: row.system, size: 15, compact: true).foregroundStyle(.tint) }
                            Spacer(minLength: 4)
                            if row.isOn {
                                Circle().fill(.green).frame(width: 7, height: 7).accessibilityHidden(true)
                            }
                        }
                        .tag(SettingsPlace.machine(row.name))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(row.title)
                        .accessibilityValue(row.isOn ? "On" : "Off")
                        .help(row.isOn ? "“\(row.title)” is on" : "“\(row.title)” is off")
                    }
                }
            }
            .listStyle(.sidebar)
            .frame(minWidth: 210)
            .navigationSplitViewColumnWidth(min: 210, ideal: 210, max: 210)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                if let machine = model.machine {
                    MachinePane(model: machine).id(machine.name)
                } else {
                    GeneralPane(model: model.general)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 760, maxWidth: 760, minHeight: 420, idealHeight: 600, maxHeight: .infinity)
    }
}

@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    private static var current: SettingsWindow?
    private let window: NSWindow
    private let model = SettingsModel()
    private var observers: [NSObjectProtocol] = []

    /// ⌘, opens it on General; Settings… on a virtual Mac's card, tab or menu, and its camera button before its camera
    /// is set up, open it on that virtual Mac. A window of its own: the virtual Mac's screen stays in view beside it.
    static func show(machine: String? = nil) {
        let opening = current == nil
        if opening { current = SettingsWindow() }
        guard let current else { return }
        current.model.reload()
        if let machine, MachineLibrary.shared.machine(machine) != nil { current.model.place = .machine(machine) }
        else if opening { current.model.place = .general }
        current.model.reload()
        current.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private override init() {
        let host = NSHostingController(rootView: SettingsView(model: model))
        window = NSWindow(contentViewController: host)
        super.init()
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = "General"
        // An empty toolbar gives the title bar the height the sidebar's glass needs around the window's buttons.
        window.toolbar = NSToolbar(identifier: "Settings")
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 760, height: 600))
        window.center()
        model.window = window
        observers.append(NotificationCenter.default.addObserver(forName: MachineLibrary.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.reload() }
        })
        // The camera's download moves its bar; nothing else here changes with it.
        observers.append(NotificationCenter.default.addObserver(forName: CameraSetup.movedNote, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.machine?.reloadCamera() }
        })
    }

    func windowWillClose(_ notification: Notification) {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        SettingsWindow.current = nil
    }
}
