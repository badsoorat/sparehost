import AppKit
import Virtualization
import TerminalMacCore
import ClipboardSync
import Darwin

// Each virtual Mac has its own settings and its own tab. Before 2.0 every virtual Mac ran in its own
// copy of the app. Tabs can only hold windows of one app, so one Sparehost now runs both virtual Macs: the library knows
// every virtual Mac on this Mac (the folders in machines/), runs up to two of them (Apple's limit for macOS guests;
// at most two in total), and tells the windows when one starts or stops.
//
// The same library runs inside a `sparehost start` process (`__run`, no Dock icon until a window is asked for). There
// it holds one virtual Mac and ends the process when that one stops, as before 2.0.

/// Sparehost's settings (domain io.github.badsoorat.sparehost). Per virtual Mac: vm.<name>.<key>. "default" takes the old app-wide
/// value of a key the first time (1.2 had one virtual Mac and one set of switches).
enum SparehostPrefs {
    /// SPAREHOST_DEFAULTS names another domain, so a test copy (SPAREHOST_HOME set too) never changes the real settings.
    static let defaults: UserDefaults = {
        let name = ProcessInfo.processInfo.environment["SPAREHOST_DEFAULTS"] ?? "io.github.badsoorat.sparehost"
        // Inside the app the domain is the app's own (asking for it by name only makes macOS print a warning).
        if name == Bundle.main.bundleIdentifier { return .standard }
        return UserDefaults(suiteName: name) ?? .standard
    }()

    static func key(_ vm: String?, _ key: String) -> String { vm.map { "vm.\($0).\(key)" } ?? key }

    static func bool(vm: String?, _ key: String, default fallback: Bool) -> Bool {
        let own = Self.key(vm, key)
        if let value = defaults.object(forKey: own) as? Bool { return value }
        if vm == "default", let old = defaults.object(forKey: key) as? Bool {
            defaults.set(old, forKey: own)   // copied once; the old key stays for 1.2
            return old
        }
        return fallback
    }
    static func set(_ value: Bool, vm: String?, _ key: String) { defaults.set(value, forKey: Self.key(vm, key)) }
}

/// A virtual Mac's own log: machines/<name>/runtime.log. In the app, two virtual Macs share one process, so each line
/// goes to its own file rather than to the process's standard error (which goes to sparehost.log there).
enum VMLog {
    static func writer(for directory: URL, inApp: Bool) -> (String) -> Void {
        guard inApp else { return { stderr($0) } }   // `sparehost start`: standard error already is runtime.log
        let url = directory.appendingPathComponent("runtime.log")
        return { message in
            let line = "\(Date()) \(message)\n"
            let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { stderr(message); return }
            _ = line.withCString { Darwin.write(fd, $0, strlen($0)) }
            close(fd)
        }
    }
}

@MainActor
final class MachineLibrary {
    static let shared = MachineLibrary()
    /// Apple runs at most two macOS virtual Macs at once on a Mac, so Sparehost keeps at most two in total.
    static let capacity = 2
    /// Posted on the main thread when a virtual Mac is added, removed, starts or stops. `object` is its name, or nil.
    static let changed = Notification.Name("SparehostLibraryChanged")

    /// A fresh install opens with two empty tabs, each leading the user to set one up.
    /// A tab with no virtual Mac yet has an ID starting with this ("+" is never in a folder name); it shows the
    /// New Virtual Mac form. There are as many as there is room for: capacity minus the virtual Macs that exist.
    static let slotPrefix = "+new-"
    static func isSlot(_ name: String) -> Bool { name.hasPrefix(slotPrefix) }
    static func newSlot() -> String { slotPrefix + UUID().uuidString.prefix(8).lowercased() }
    var freeSlots: Int { max(0, Self.capacity - machines.count) }

    enum State: Equatable {
        /// A tab with no virtual Mac yet: it shows the New Virtual Mac form.
        case empty
        case notInstalled, stopped, starting, running, paused, stopping
        /// Being made: downloading or installing macOS (New Virtual Mac).
        case installing
        /// Running in another Sparehost process (started by `sparehost start` before the app opened).
        case elsewhere
        var isOn: Bool { ![.empty, .notInstalled, .stopped, .installing].contains(self) }
    }

    private(set) var store = Store()
    private(set) var tools = URL(fileURLWithPath: "/")
    /// true in the app opened from Finder; false in a `sparehost start` process that runs one virtual Mac.
    private(set) var isApp = false
    private(set) var machines: [Machine] = []
    private(set) var runtimes: [String: MachineRuntime] = [:]
    /// Virtual Macs being made (New Virtual Mac): each tab shows its progress.
    private(set) var installs: [String: InstallJob] = [:]
    var executable = URL(fileURLWithPath: "/")
    /// Quit was chosen: the app ends when the last virtual Mac has shut down.
    var quitting = false
    private var elsewhere: Set<String> = []
    private var appLock: Int32 = -1
    private var appControl: Task<Void, Never>?
    private var watcher: Timer?

    func configure(store: Store, tools: URL, isApp: Bool, executable: URL? = nil) {
        if let executable { self.executable = executable }
        self.store = store
        self.tools = tools
        self.isApp = isApp
    }

    // MARK: The virtual Macs on this Mac

    /// Reads machines/: every folder with a machine.json, "default" first, then by name.
    func reload() {
        let folder = store.root.appendingPathComponent("machines")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var found = names.compactMap { try? store.load($0) }
        // A virtual Mac being made has no folder until its download finishes: it shows from the start.
        for job in installs.values where !found.contains(where: { $0.name == job.name }) { found.append(job.placeholder) }
        found.sort { ($0.name == "default" ? 0 : 1, $0.name) < ($1.name == "default" ? 0 : 1, $1.name) }
        let lockedElsewhere = Set(found.map(\.name).filter { runtimes[$0] == nil && isLockedElsewhere($0) })
        let changed = found.map(\.name) != machines.map(\.name) || lockedElsewhere != elsewhere
            || zip(found, machines).contains { $0.displayName != $1.displayName || $0.installed != $1.installed || $0.osVersion != $1.osVersion }
        machines = found
        elsewhere = lockedElsewhere
        if changed { post(nil) }
    }

    func machine(_ name: String) -> Machine? { machines.first { $0.name == name } }
    var installed: [Machine] { machines.filter(\.installed) }

    func state(_ name: String) -> State {
        if Self.isSlot(name) { return .empty }
        if let runtime = runtimes[name] {
            if runtime.stopping { return .stopping }
            switch runtime.vm.state {
            case .starting, .resuming, .restoring: return .starting
            case .paused, .pausing, .saving: return .paused
            case .stopping: return .stopping
            case .stopped, .error: return .stopping   // reported by onStop in a moment
            default: return .running
            }
        }
        if elsewhere.contains(name) { return .elsewhere }
        if installs[name] != nil { return .installing }
        return machine(name)?.installed == false ? .notInstalled : .stopped
    }

    /// Virtual Macs on, here or in another Sparehost process: Apple counts them all.
    var onCount: Int { runtimes.count + elsewhere.subtracting(runtimes.keys).count }

    /// The name a tab shows: its own name if it was given one, else its macOS ("macOS Tahoe"), else its folder name.
    func title(_ name: String) -> String {
        if Self.isSlot(name) { return MachineWindowController.slotTitle(name) }
        return machine(name)?.title ?? name
    }

    // MARK: Start and stop

    func start(_ name: String) async throws {
        guard runtimes[name] == nil else { return }
        reload()
        if elsewhere.contains(name) { throw Failure("“\(title(name))” is already running in another Sparehost window.") }
        guard onCount < Self.capacity else { throw TooMany() }
        let machine = try store.load(name)
        guard machine.installed else { throw Failure("“\(title(name))” isn't set up yet.") }
        let directory = try store.directory(name)
        let runtime = try MachineRuntime(machine: machine, directory: directory, tools: tools,
                                         log: VMLog.writer(for: directory, inApp: isApp))
        runtime.onStop = { [weak self] runtime, error in self?.didStop(runtime, error) }
        runtime.onShow = { [weak self] in self?.show(name) }
        runtime.onSlowStop = { MachineWindowController.containing(name)?.askAboutSlowStop(name) }
        runtime.onHide = { MachineWindowController.containing(name)?.window?.orderOut(nil); NSApp.hide(nil) }
        runtimes[name] = runtime
        post(name)
        do { try await runtime.start() }
        catch {
            if runtimes[name] === runtime { runtimes[name] = nil }
            post(name)
            if Self.isLimitError(error) { throw TooMany() }
            throw error
        }
        post(name)
        learnVersion(name, runtime: runtime)
    }

    /// Virtual Macs made before 2.0 (like "default") don't say which macOS they run, and a macOS update inside changes it:
    /// Sparehost Companion tells it once the virtual Mac is up and someone is logged in, so the tab reads "macOS Tahoe".
    private func learnVersion(_ name: String, runtime: MachineRuntime) {
        Task { @MainActor [weak self] in
            for _ in 0..<120 {   // checks every 5 s for 10 minutes: start-up and a login
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, self.runtimes[name] === runtime else { return }
                guard let values = await Companion.state(runtime.exchange) else { continue }
                guard let version = values[CompanionLink.osVersionKey], !version.isEmpty,
                      var machine = try? self.store.load(name) else { return }   // a Companion older than 2.0 doesn't say
                let build = values[CompanionLink.osBuildKey]
                guard machine.osVersion != version || machine.osBuild != build else { return }
                machine.osVersion = version
                machine.osBuild = build
                do { try self.store.save(machine) } catch { runtime.log("learn version: \(error.localizedDescription)"); return }
                self.reload()
                self.post(name)
                return
            }
        }
    }

    /// Asks the guest to shut down. A virtual Mac running in another Sparehost process is asked through its mailbox.
    func requestStop(_ name: String) async throws {
        if let runtime = runtimes[name] {
            try runtime.requestStop()
            post(name)
        } else if elsewhere.contains(name) {
            _ = try await Mailbox(store.directory(name).appendingPathComponent("host-control"))
                .call(Request(action: "stop", arguments: ["force": "false"], timeout: 5))
        }
    }

    func turnOff(_ name: String) async {
        await runtimes[name]?.turnOff()
    }

    private func didStop(_ runtime: MachineRuntime, _ error: Error?) {
        let name = runtime.name
        if runtimes[name] === runtime { runtimes[name] = nil }
        guard isApp else { exit(error == nil ? 0 : 1) }   // `sparehost start`: the process ends with its virtual Mac
        post(name)
        if quitting {
            if runtimes.isEmpty { NSApp.terminate(nil) }
            return
        }
        if let error {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "“\(title(name))” stopped unexpectedly"
            alert.informativeText = error.localizedDescription
            if let window = MachineWindowController.containing(name)?.window { alert.beginSheetModal(for: window) }
            else { alert.runModal() }
        }
    }

    private func show(_ name: String) {
        SparehostApp.shared.open(name, start: false, show: true)
    }

    // MARK: Making a virtual Mac

    /// Starts making a virtual Mac (New Virtual Mac). Its tab shows the progress; when it is done it starts.
    func install(_ job: InstallJob) {
        guard installs[job.name] == nil else { return }
        installs[job.name] = job
        SparehostPrefs.defaults.set(job.arguments, forKey: SparehostPrefs.key(job.name, "install"))
        job.onChange = { [weak self] in self?.post(job.name) }
        job.onFinish = { [weak self] ok in
            guard let self else { return }
            if ok {
                installs[job.name] = nil
                SparehostPrefs.defaults.removeObject(forKey: SparehostPrefs.key(job.name, "install"))
                // `up` already deleted the installer, unless the user chose to keep it (--keep-installer).
                reload()
                post(job.name)
                SparehostApp.shared.open(job.name, start: true, show: true)
                if SparehostPrefs.bool(vm: job.name, "setUpForMe", default: false) { FirstSetupJob.run(job.name) }
            } else {
                post(job.name)
            }
        }
        reload()
        job.run(executable: executable, root: store.root)
        post(job.name)
    }

    /// Stops making it. What is already downloaded stays, so Try Again picks up where it stopped.
    func cancelInstall(_ name: String, remove: Bool) {
        guard let job = installs[name] else { return }
        if job.isRunning { job.cancel() }
        if remove {
            installs[name] = nil
            // A stopped download is deleted (a setup still running deletes its own as it stops).
            if !job.isRunning { InstallerCache(root: store.root).removeStoppedDownloads() }
            reload(); post(name)
        }
    }

    func retryInstall(_ name: String) {
        guard let job = installs[name], !job.isRunning else { return }
        job.run(executable: executable, root: store.root)
        post(name)
    }

    var installing: [InstallJob] { installs.values.filter(\.isRunning) }

    // MARK: Errors

    struct TooMany: LocalizedError {
        var errorDescription: String? { "This Mac can run two virtual Macs at a time. Shut one down, then start this one." }
    }
    /// Apple's own error when a third macOS virtual Mac starts: VZErrorDomain code 6, "virtual machine limit exceeded".
    static func isLimitError(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == VZErrorDomain && error.code == 6
    }

    // MARK: Another Sparehost process

    private func isLockedElsewhere(_ name: String) -> Bool {
        guard let directory = try? store.directory(name) else { return false }
        return CLI.isRunning(directory)
    }

    // MARK: The app: one at a time, and the command line's way in

    /// app.lock: held while the app runs, so `sparehost start` knows to ask it (app-control/) instead of starting a second
    /// process, and a second copy of the app opened from Finder hands over to this one.
    func claimApp() -> Bool {
        try? FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(Self.appLockURL(store.root).path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return false }
        appLock = fd
        return true
    }
    static func appLockURL(_ root: URL) -> URL { root.appendingPathComponent("app.lock") }
    static func appControlURL(_ root: URL) -> URL { root.appendingPathComponent("app-control") }
    nonisolated static func appIsRunning(_ root: URL) -> Bool {
        let fd = open(root.appendingPathComponent("app.lock").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return true
    }

    /// Requests from `sparehost start` and from a second copy of the app: open (name, start, show) and activate; from
    /// `sparehost set`, `updates --check` and `installers delete` (1.0.2): set, refresh-settings, check-updates, delete-installer.
    func listen() {
        guard let box = try? Mailbox(Self.appControlURL(store.root), create: true) else { stderr("app-control: cannot open the mailbox"); return }
        appControl = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                for request in (try? box.requests()) ?? [] { await self.handleApp(request, box) }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        // Folders added or removed by the command line, and virtual Macs other processes start or stop.
        watcher = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    private func handleApp(_ request: Request, _ box: Mailbox) async {
        do {
            switch request.action {
            case "activate":
                SparehostApp.shared.showSomeWindow()
                try box.respond(Reply(id: request.id, values: ["state": "active"]))
            case "open":
                guard let name = request.arguments["name"] else { throw Failure("No virtual Mac named") }
                reload()
                guard machine(name)?.installed == true else { throw Failure("VM '\(name)' does not exist or isn't set up") }
                let start = request.arguments["start"] == "true"
                SparehostApp.shared.open(name, start: false, show: request.arguments["show"] == "true")
                if start, runtimes[name] == nil, !elsewhere.contains(name) { try await self.start(name) }
                try box.respond(Reply(id: request.id, values: ["name": name, "state": runtimes[name]?.stateName ?? (elsewhere.contains(name) ? "running" : "stopped"), "pid": String(getpid())]))
            case "set":
                // `sparehost set` while the app is open: the app changes it, so it shows at once (SettingsCommands.swift).
                let name = request.arguments["name"]
                let setting = try SettingsCatalog.named(request.arguments["setting"] ?? "", scope: name == nil ? .app : .machine)
                try SettingsApply.apply(setting, machine: name, value: request.arguments["value"] ?? "", store: store)
                try box.respond(Reply(id: request.id, values: ["value": request.arguments["value"] ?? ""]))
            case "refresh-settings":
                post(request.arguments["name"])
                try box.respond(Reply(id: request.id))
            case "check-updates":
                guard Updates.shared.updater != nil else { throw Failure("Updates are off in this copy of Sparehost") }
                Updates.shared.checkForUpdates(nil)
                try box.respond(Reply(id: request.id, values: ["checking": "true"]))
            case "delete-installer":
                guard installing.isEmpty else { throw Failure("A virtual Mac is being set up; delete installers once it's done.") }
                let cache = InstallerCache(root: store.root)
                guard let item = cache.items().first(where: { $0.build == request.arguments["build"] }) else { throw Failure("No such installer") }
                try cache.remove(item)
                post(nil)
                try box.respond(Reply(id: request.id, values: ["deleted": item.build]))
            default: throw Failure("Unknown app action")
            }
        } catch { try? box.respond(Reply(id: request.id, error: error.localizedDescription)) }
    }

    // MARK: Windows remember their tabs

    /// The tabs of each window, saved on every change, and the virtual Macs that were on when Quit was chosen.
    var savedWindows: [[String]] {
        get { SparehostPrefs.defaults.array(forKey: "windows") as? [[String]] ?? [] }
        set { SparehostPrefs.defaults.set(newValue, forKey: "windows") }
    }
    var hasSavedWindows: Bool { SparehostPrefs.defaults.object(forKey: "windows") != nil }
    var restartOnLaunch: [String] {
        get { SparehostPrefs.defaults.stringArray(forKey: "restartOnLaunch") ?? [] }
        set { SparehostPrefs.defaults.set(newValue, forKey: "restartOnLaunch") }
    }

    private func post(_ name: String?) {
        NotificationCenter.default.post(name: Self.changed, object: name)
    }
}
