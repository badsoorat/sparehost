// `sparehost settings`, `sparehost set`, `sparehost updates` and `sparehost installers` (1.0.2): every switch in
// Sparehost ▸ Settings, read and changed with no window, so an agent can do it for the user whatever is in full screen
// (so a user can find and change every setting by asking an agent).
//
// Who changes a setting: the process that owns it, so the change shows at once. When the app is open it does
// (app-control/, "set"); when a virtual Mac runs in its own `sparehost start` process, that process does
// (host-control/, "set"); otherwise the command writes the setting itself. The three switches that change the virtual
// Mac itself go straight to Sparehost Companion inside it (GuestSwitches).
import AppKit
import Darwin
import TerminalMacCore
import ClipboardSync

@MainActor
enum SettingsApply {
    /// The value Sparehost shows for a setting now ("on"/"off", "sharp"/"standard"); nil for the three switches inside
    /// the virtual Mac, which only its companion knows.
    static func current(_ setting: SettingInfo, machine: String?, store: Store) -> String? {
        switch SettingsCatalog.kept(setting, by: machine.flatMap { try? store.load($0) }?.guest).kind {
        case .pref(let key, let fallback):
            return SparehostPrefs.bool(vm: machine, key, default: fallback) ? "on" : "off"
        case .updater(let key):
            if let value = SparehostPrefs.defaults.object(forKey: key) as? Bool { return value ? "on" : "off" }
            return (appBundle.object(forInfoDictionaryKey: key) as? Bool ?? true) ? "on" : "off"
        case .screen:
            guard let machine, let loaded = try? store.load(machine) else { return nil }
            return loaded.displayScale == 2 ? "sharp" : "standard"
        case .memory:
            guard let machine, let loaded = try? store.load(machine) else { return nil }
            return "\(loaded.memoryGiB) GB"
        case .storage:
            guard let machine, let loaded = try? store.load(machine) else { return nil }
            return "\(loaded.diskGiB) GB"
        case .guest:
            return nil
        case .live:
            guard let machine, let runtime = MachineLibrary.shared.runtimes[machine] else { return nil }
            if setting.name == "share-camera" { return runtime.camera?.share == true ? "on" : "off" }
            return runtime.micMuted ? "on" : "off"
        }
    }

    /// Changes a setting in this process and makes it show at once (a running virtual Mac's clipboard, its window,
    /// the updater, the Settings window).
    static func apply(_ setting: SettingInfo, machine: String?, value: String, store: Store) throws {
        let on = value == "on"
        if let machine, let guest = (try? store.load(machine))?.guest, let why = SettingsCatalog.refusal(setting.name, guest) { throw Failure(why) }
        switch SettingsCatalog.kept(setting, by: machine.flatMap { try? store.load($0) }?.guest).kind {
        case .pref("camera", _):   // a virtual Mac's; an Android phone's has another key
            // The same as Set Up Camera (or Turn On) and Turn Off in its settings; live while it runs here.
            guard let machine else { throw Failure("camera belongs to a virtual Mac") }
            if on { CameraSetup.begin(machine) } else { CameraSetup.end(machine) }
            MachineWindowController.containing(machine)?.refresh()
        case .pref(let key, _):
            if key == "syncClipboard", let machine { ClipboardSwitch.set(on, machine: machine, tell: false) } else { SparehostPrefs.set(on, vm: machine, key) }
            if key == "fullScreenBar" { WindowToolbar.applyFullScreenBar(changed: true) }
            if let machine {
                MachineWindowController.containing(machine)?.refresh()
            }
        case .updater(let key):
            if setting.name == "install-updates", on, current(SettingsCatalog.all.first { $0.name == "check-updates" }!, machine: nil, store: store) == "off" {
                throw Failure("Turn check-updates on first: Sparehost installs updates only when it checks for them.")
            }
            if let updater = Updates.shared.updater {
                if key == "SUEnableAutomaticChecks" { updater.automaticallyChecksForUpdates = on }
                else { updater.automaticallyDownloadsUpdates = on }
            } else {
                SparehostPrefs.defaults.set(on, forKey: key)
            }
        case .screen:
            guard let machine else { throw Failure("screen belongs to a virtual Mac") }
            guard MachineLibrary.shared.runtimes[machine] == nil, !CLI.isRunning(try store.directory(machine)) else {
                throw Failure("Shut “\(machine)” down to change its screen; it applies the next time it starts.")
            }
            var loaded = try store.load(machine)
            loaded.scale = value == "sharp" ? 2 : 1
            try store.save(loaded)
            MachineLibrary.shared.reload()
        case .memory:
            guard let machine, let size = Int(value) else { throw Failure("memory belongs to a virtual machine") }
            let host = ProcessInfo.processInfo.physicalMemory
            let range = try store.load(machine).isAndroid ? AndroidEmulator.memoryRange(hostBytes: host) : ResourcePlan.memoryRange(hostMemoryBytes: host)
            guard range.contains(size) else {
                throw Failure("“\(machine)” can have \(range.lowerBound) to \(range.upperBound) GB on this Mac, which keeps 4 GB for itself.")
            }
            var loaded = try store.load(machine)
            guard loaded.installed else { throw Failure("“\(machine)” is still being set up. Change its memory when that's done.") }
            loaded.memoryGiB = size
            try store.save(loaded)
            MachineLibrary.shared.reload()
        case .storage:
            guard let machine, let size = Int(value) else { throw Failure("storage belongs to a virtual machine") }
            var loaded = try store.load(machine)
            guard loaded.installed else { throw Failure("“\(machine)” is still being set up. Change its storage when that's done.") }
            let directory = try store.directory(machine)
            if let why = loaded.isAndroid ? AndroidFolder(machine: directory).refusal(storage: size, current: loaded.diskGiB)
                : MachineStorage(directory: directory, guest: loaded.guest).refusal(storage: size, current: loaded.diskGiB) { throw Failure(why) }
            loaded.diskGiB = size
            try store.save(loaded)
            MachineLibrary.shared.reload()
        case .guest:
            throw Failure("\(setting.name) is changed inside the virtual Mac")
        case .live:
            throw Failure("\(setting.name) changes while it runs: sparehost set NAME \(setting.name) on|off")
        }
        NotificationCenter.default.post(name: MachineLibrary.changed, object: machine)
    }
}

extension CLI {
    // MARK: sparehost settings [NAME]

    func settingsCommand(_ input: [String]) async throws {
        let args = try Arguments(input)
        guard args.positionals.count <= 1 else { throw Failure("Usage: sparehost settings [NAME]") }
        var out: [String: String] = [:]
        guard let name = args.positionals.first else {
            for setting in SettingsCatalog.all where setting.scope == .app {
                out[setting.name] = SettingsApply.current(setting, machine: nil, store: store)
            }
            let machines = ((try? FileManager.default.contentsOfDirectory(atPath: store.root.appendingPathComponent("machines").path)) ?? [])
                .filter { (try? store.load($0)) != nil }.sorted()
            out["virtual-machines"] = machines.joined(separator: ", ")
            out["virtual-macs"] = out["virtual-machines"]   // its name until 1.2.0, for scripts that read it
            out["version"] = appBundle.object(forInfoDictionaryKey: "SparehostVersion") as? String ?? "dev"
            out["hint"] = "sparehost settings NAME lists a virtual machine's; sparehost set SETTING on|off changes one; sparehost installers lists kept installers."
            try printJSON(out); return
        }
        try validateName(name)
        let machine = try store.load(name)
        let running = runtimeIsLocked(try store.directory(name))
        out["name"] = name
        out["title"] = machine.title
        out["running"] = String(running)
        out["memory"] = "\(machine.memoryGiB) GB"
        out["cores"] = String(machine.cpu)
        out["disk"] = "up to \(machine.diskGiB) GB"
        out["os"] = machine.guest.rawValue
        for setting in SettingsCatalog.machine(machine.guest) where setting.kind != .guest && setting.kind != .live {
            out[setting.name] = SettingsApply.current(setting, machine: name, store: store)
        }
        if machine.isPhone { try printJSON(out); return }
        if machine.isWindows {
            let state = running ? await GuestSwitches.state(try store.directory(name).appendingPathComponent("exchange")) : nil
            let isIn = WindowsCompanionSetup.isIn(try store.directory(name))
            for switchName in GuestSwitches.onWindows {
                out[switchName.rawValue] = state.map { $0.isOn(switchName) ? "on" : "off" }
                    ?? (running ? (isIn ? "unknown: Windows is still starting" : "unknown: Sparehost Companion isn't running in Windows yet (sparehost set adds it)") : "unknown: start it first (sparehost start \(name))")
            }
            if let state { out["has-password"] = String(state.hasPassword) }
            try printJSON(out); return
        }
        if machine.isUbuntu {
            let state = running ? await GuestSwitches.state(try store.directory(name).appendingPathComponent("exchange")) : nil
            for switchName in GuestSwitches.onUbuntu {
                out[switchName.rawValue] = state.map { $0.isOn(switchName) ? "on" : "off" }
                    ?? (running ? "unknown: Ubuntu is still starting" : "unknown: start it first (sparehost start \(name))")
            }
            if let state { out["has-password"] = String(state.hasPassword) }
            try printJSON(out); return
        }
        let guestNames = GuestSwitches.Name.allCases.map(\.rawValue)
        out["mute"] = "off"   // every start begins with the microphone on
        out["share-camera"] = "off"   // and with this Mac's camera not shared
        if running, let status = try? await Mailbox(try store.directory(name).appendingPathComponent("host-control"))
            .call(Request(action: "status", timeout: 3)), let summary = status.values["camera"] {
            out["share-camera"] = status.values["shareCamera"] == "true" ? "on" : "off"
            out["camera-state"] = summary
        }
        if !running {
            out["camera-state"] = CameraSetup.sentence(name)
            for key in guestNames { out[key] = "unknown: start it first (sparehost start \(name))" }
        } else if let state = await GuestSwitches.state(try store.directory(name).appendingPathComponent("exchange")) {
            for switchName in GuestSwitches.Name.allCases { out[switchName.rawValue] = state.isOn(switchName) ? "on" : "off" }
            out["mute"] = state.micMuted ? "on" : "off"
            out["has-password"] = String(state.hasPassword)
            if !state.hasPassword { out["unlocked"] = "unavailable: it has no password, so there's nothing to unlock" }
            if state.build < GuestSwitches.neededBuild { out["companion"] = "updating itself (build \(state.build))" }
        } else {
            for key in guestNames { out[key] = "unknown: Sparehost Companion isn't running in it yet (sparehost set opens it)" }
        }
        try printJSON(out)
    }

    // MARK: sparehost set [NAME] SETTING VALUE

    func setCommand(_ input: [String]) async throws {
        let args = try Arguments(input)
        let (machine, setting, value) = try SettingsCatalog.parseSet(args.positionals)
        if let machine, let why = SettingsCatalog.refusal(setting.name, try store.load(machine).guest) { throw Failure(why) }
        if setting.kind == .live, let machine {
            // Mute microphone, Share camera: the process running the virtual Mac does it (the microphone through
            // Sparehost Companion inside).
            let directory = try store.directory(machine)
            guard runtimeIsLocked(directory) else {
                throw Failure(setting.name == "share-camera"
                              ? "“\(machine)” is off. Share camera works while it runs, once its camera is set up."
                              : "“\(machine)” is off. It starts with its microphone on; mute works while it runs.")
            }
            let reply = try await Mailbox(directory.appendingPathComponent("host-control"))
                .call(Request(action: setting.name, arguments: ["on": value], timeout: 650))
            try printJSON(["name": machine, "setting": setting.name, "value": reply.values[setting.name] ?? value])
            return
        }
        if setting.kind == .guest, let machine {
            try await setGuest(GuestSwitches.Name(rawValue: setting.name)!, on: value == "on", machine: machine)
            return
        }
        let request = Request(action: "set", arguments: ["setting": setting.name, "value": value].merging(machine.map { ["name": $0] } ?? [:]) { $1 }, timeout: 15)
        if MachineLibrary.appIsRunning(store.root) {
            _ = try await Mailbox(MachineLibrary.appControlURL(store.root)).call(request)
        } else if let machine, runtimeIsLocked(try store.directory(machine)) {
            _ = try await Mailbox(store.directory(machine).appendingPathComponent("host-control")).call(request)
        } else {
            try SettingsApply.apply(setting, machine: machine, value: value, store: store)
        }
        var out = ["setting": setting.name, "value": SettingsApply.current(setting, machine: machine, store: store) ?? value]
        if let machine { out["name"] = machine }
        if [.screen, .memory, .storage].contains(setting.kind) { out["note"] = "Applies the next time it starts." }
        if setting.kind == .memory, let caution = Int(value).flatMap({ ResourcePlan.memoryCaution($0, hostMemoryBytes: ProcessInfo.processInfo.physicalMemory) }) {
            out["note"]! += " " + caution
        }
        let isAndroid = try machine.map { try store.load($0).isAndroid } ?? false
        if isAndroid, ["microphone", "camera"].contains(setting.name) {
            out["note"] = "Applies the next time it starts."
            if setting.name == "microphone", value == "on", !SparehostPrefs.bool(vm: machine, "sound", default: true) { out["note"]! += " It needs Sound on too." }
        }
        if setting.name == "microphone", let machine, try store.load(machine).isWindows {
            out["note"] = "Applies the next time it starts."
            if value == "on", !SparehostPrefs.bool(vm: machine, "sound", default: true) { out["note"]! += " It needs Sound on too." }
        }
        if setting.name == "camera", value == "on", !isAndroid, let machine {
            out["note"] = runtimeIsLocked(try store.directory(machine))
                ? "It sets itself up now; camera-state in sparehost settings \(machine) says how far it is."
                : "It sets itself up the next time it starts (sparehost start \(machine)). The first time, Sparehost downloads OBS (210 MB)."
        }
        // Windows' Companion comes in now if it isn't there: say how that goes, since no window may be showing it.
        if setting.name == "clipboard", value == "on", let machine, try store.load(machine).isWindows, runtimeIsLocked(try store.directory(machine)),
           case .failed(let why) = await GuestSwitches.ready(try store.directory(machine).appendingPathComponent("exchange"), note: { stderr($0) }) {
            out["note"] = "Sync clipboard is on, but the clipboard isn't shared with Windows yet. \(why)"
        }
        try printJSON(out)
    }

    /// Passwordless, unlocked, awake: Sparehost Companion changes them inside the running virtual Mac. A password is
    /// asked only when it has one, and only on a real terminal (GuestSwitches.readSecret).
    private func setGuest(_ switchName: GuestSwitches.Name, on: Bool, machine: String) async throws {
        let directory = try store.directory(machine)
        guard runtimeIsLocked(directory) else { throw Failure("“\(machine)” is off. Start it first: sparehost start \(machine)") }
        let exchange = directory.appendingPathComponent("exchange")
        let state: GuestSwitches.State
        switch await GuestSwitches.ready(exchange, note: { stderr($0) }) {
        case .ready(let ready): state = ready
        case .notYet(.unseen):
            throw Failure("Sparehost Companion isn't running in “\(machine)” yet, and Sparehost has no picture of its screen yet to check it's logged in (it is probably still starting). Try again in a few seconds. After that the Companion opens by itself at every login.")
        case .notYet(.interrupted):
            throw Failure("Another app came to the front in “\(machine)” while Sparehost was opening its Companion there, so it stopped typing. Try again in a few seconds.")
        case .notYet:
            throw Failure("“\(machine)” isn't at its desktop yet: it's locked, not logged in, or on Apple's setup screens. Ask the user to get it to its desktop, then try again. Sparehost Companion then opens by itself.")
        case .failed(let why): throw Failure(why)
        }
        let command = "sparehost set \(machine) \(switchName.rawValue) \(on ? "on" : "off")"
        let needs = try GuestSwitches.needs(switchName, on: on, state)
        var password = ""
        var newPassword = ""
        if needs.current { password = try GuestSwitches.readSecret("Password of “\(machine)” (not kept): ", retry: command) }
        if needs.new {
            newPassword = try GuestSwitches.readSecret("New password for “\(machine)”: ", retry: command)
            guard !newPassword.isEmpty else { throw Failure("The new password can't be blank.") }
            guard try GuestSwitches.readSecret("Again: ", retry: command) == newPassword else { throw Failure("The two didn't match. Nothing was changed.") }
        }
        stderr("Changing it inside “\(machine)”…")
        let (after, steps) = try await GuestSwitches.change(switchName, on: on, exchange: exchange, password: password, newPassword: newPassword)
        password = ""; newPassword = ""
        if MachineLibrary.appIsRunning(store.root) {
            _ = try? await Mailbox(MachineLibrary.appControlURL(store.root)).call(Request(action: "refresh-settings", timeout: 5))
        }
        try printJSON(["name": machine, "setting": switchName.rawValue, "value": after.isOn(switchName) ? "on" : "off",
                       "steps": steps.joined(separator: "\n")])
    }

    // MARK: sparehost updates [--check]

    func updatesCommand(_ input: [String]) async throws {
        let args = try Arguments(input, flags: ["check"])
        guard args.positionals.isEmpty else { throw Failure("Usage: sparehost updates [--check]") }
        if args.flags.contains("check") {
            guard MachineLibrary.appIsRunning(store.root) else { throw Failure("Open Sparehost first: it checks for updates in its own window.") }
            _ = try await Mailbox(MachineLibrary.appControlURL(store.root)).call(Request(action: "check-updates", timeout: 10))
            try printJSON(["checking": "true", "note": "Sparehost shows what it finds in its own window."])
            return
        }
        var out = ["version": appBundle.object(forInfoDictionaryKey: "SparehostVersion") as? String ?? "dev"]
        for name in ["check-updates", "install-updates"] {
            out[name] = SettingsApply.current(try SettingsCatalog.named(name, scope: .app), machine: nil, store: store)
        }
        if let last = SparehostPrefs.defaults.object(forKey: "SULastCheckTime") as? Date {
            out["last-checked"] = ISO8601DateFormatter().string(from: last)
        }
        try printJSON(out)
    }

    // MARK: sparehost installers [delete BUILD --yes]

    func installersCommand(_ input: [String]) async throws {
        let args = try Arguments(input, flags: ["yes"])
        let cache = InstallerCache(root: store.root)
        switch args.positionals.first {
        case nil:
            let list = cache.items().map { item -> [String: Any] in
                ["build": item.build, "title": item.title, "complete": item.complete, "bytes": item.bytes, "file": item.file.path]
            }
            let data = try JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            print(String(decoding: data, as: UTF8.self))
        case "delete":
            guard args.positionals.count == 2 else { throw Failure("Usage: sparehost installers delete BUILD --yes") }
            let build = args.positionals[1]
            guard let item = cache.items().first(where: { $0.build == build }) else { throw Failure("No kept installer with build \(build). sparehost installers lists them.") }
            guard args.flags.contains("yes") else {
                throw Failure("This deletes the \(item.title) installer for good (\(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)); it doesn't go to the Trash). Ask the user, then add --yes.")
            }
            if MachineLibrary.appIsRunning(store.root) {
                _ = try await Mailbox(MachineLibrary.appControlURL(store.root)).call(Request(action: "delete-installer", arguments: ["build": build], timeout: 30))
            } else {
                try cache.remove(item)
            }
            try printJSON(["deleted": build, "freed": ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)])
        default:
            throw Failure("Usage: sparehost installers [delete BUILD --yes]")
        }
    }
}
