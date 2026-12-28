import AppKit
import Virtualization
import TerminalMacCore
import ClipboardSync
import Darwin

// Each virtual Mac has its own settings, a card on Home and, while it runs, a tab. One Sparehost runs them all: the
// library knows every virtual Mac on this Mac (the folders in machines/, any number: only disk space limits them),
// runs up to two at once (Apple's limit for macOS guests; a setup counts, since installing runs one), and tells the
// windows and Home when one starts or stops.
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
    /// Apple runs at most two macOS virtual Macs at once on a Mac. Keeping more has no limit but disk space.
    static let maxRunning = RunLimit.maxRunningMacOS
    /// Posted on the main thread when a virtual Mac is added, removed, starts or stops. `object` is its name, or nil.
    static let changed = Notification.Name("SparehostLibraryChanged")

    enum State: Equatable {
        case notInstalled, stopped, starting, running, paused, stopping
        /// Being made: downloading or installing macOS (New Virtual Mac).
        case installing
        /// Running in another Sparehost process (started by `sparehost start` before the app opened).
        case elsewhere
        var isOn: Bool { ![.notInstalled, .stopped, .installing].contains(self) }
    }

    private(set) var store = Store()
    private(set) var tools = URL(fileURLWithPath: "/")
    /// true in the app opened from Finder; false in a `sparehost start` process that runs one virtual Mac.
    private(set) var isApp = false
    private(set) var machines: [Machine] = []
    private(set) var runtimes: [String: MachineRuntime] = [:]
    /// Windows machines running here, on QEMU (WindowsMachine.swift). `runtimes` holds what runs on Apple's framework: virtual
    /// Macs and, since 1.5.0, Ubuntu machines. Apple's limit of two and the camera are about the virtual Macs among them.
    private(set) var windows: [String: WindowsRuntime] = [:]
    /// iPhones and iPads running here, from Xcode's simulator (IOSMachine.swift, update 10).
    private(set) var phones: [String: any PhoneRuntime] = [:]
    /// A machine running in this process, macOS, Windows or iOS.
    func running(_ name: String) -> RunningMachine? { runtimes[name] ?? windows[name] ?? phones[name] }
    var runningMachines: [RunningMachine] {
        (Array(runtimes.values) as [RunningMachine] + Array(windows.values) + Array(phones.values)).sorted { $0.name < $1.name }
    }
    func isWindows(_ name: String) -> Bool { machine(name)?.isWindows == true }
    /// Windows or iOS: not a virtual Mac, so not counted toward Apple's limit of two.
    func notMac(_ name: String) -> Bool { machine(name).map { $0.guest != .macOS } ?? false }
    /// Machines being made (the New sheet): each card shows its progress.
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
        for job in waitingJobs where !found.contains(where: { $0.name == job.name }) { found.append(job.placeholder) }
        found.sort { ($0.name == "default" ? 0 : 1, $0.name) < ($1.name == "default" ? 0 : 1, $1.name) }
        let lockedElsewhere = Set(found.filter { running($0.name) == nil && !raising.contains($0.name) && ($0.installed || $0.guest == .macOS) && isLockedElsewhere($0.name) }.map(\.name))
        let changed = found.map(\.name) != machines.map(\.name) || lockedElsewhere != elsewhere
            || zip(found, machines).contains { $0.displayName != $1.displayName || $0.installed != $1.installed || $0.osVersion != $1.osVersion }
        let freedElsewhere = !elsewhere.subtracting(lockedElsewhere).isEmpty
        machines = found
        elsewhere = lockedElsewhere
        if changed { post(nil) }
        // One running in another Sparehost process has stopped: a virtual Mac waiting for a free place can go.
        if freedElsewhere, !waitingList.isEmpty { startWaiting() }
    }

    func machine(_ name: String) -> Machine? { machines.first { $0.name == name } }
    var installed: [Machine] { machines.filter(\.installed) }

    func state(_ name: String) -> State {
        if let running = running(name) { return running.libraryState }
        if elsewhere.contains(name) { return .elsewhere }
        if raising.contains(name) { return .starting }
        if installs[name] != nil { return .installing }
        return machine(name)?.installed == false ? .notInstalled : .stopped
    }

    /// Virtual Macs on, here or in another Sparehost process: Apple counts them all (Windows machines not).
    var onCount: Int { runtimes.values.filter { $0.machine.guest == .macOS }.count + elsewhere.subtracting(runtimes.keys).filter { !notMac($0) }.count }
    /// Setups running now: installing macOS runs a virtual Mac, so each counts toward Apple's two.
    var settingUpCount: Int { installs.values.filter { $0.isRunning && !$0.notMac }.count }
    /// Starts asked for but not running yet (SparehostApp.start runs them a moment later): each holds a place already.
    private var reserved: Set<String> = []
    func reserve(_ name: String) { reserved.insert(name) }
    func unreserve(_ name: String) { reserved.remove(name) }
    func isReserved(_ name: String) -> Bool { reserved.contains(name) }
    /// Room to start (or set up) one more; `name`'s own reservation doesn't count against it.
    func hasPlace(for name: String? = nil) -> Bool {
        if let name, notMac(name) { return true }
        let held = reserved.subtracting(runtimes.keys).subtracting(elsewhere).subtracting(name.map { [$0] } ?? []).filter { !notMac($0) }
        return RunLimit.canStart(running: onCount + held.count, settingUp: settingUpCount)
    }
    var canStartAnother: Bool { hasPlace() }

    /// The name a tab and card show: its own name if it was given one, else its macOS ("macOS Tahoe"), else its folder name.
    func title(_ name: String) -> String { machine(name)?.title ?? name }

    // MARK: Home: when each was last used, what it takes on disk, its last screen

    /// Set when it starts and when it stops; Home shows the most recent first.
    func lastUsed(_ name: String) -> Date? {
        let seconds = SparehostPrefs.defaults.double(forKey: SparehostPrefs.key(name, "lastUsed"))
        return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
    }
    private func markUsed(_ name: String) {
        SparehostPrefs.defaults.set(Date().timeIntervalSince1970, forKey: SparehostPrefs.key(name, "lastUsed"))
    }
    func made(_ name: String) -> Date? {
        (try? store.directory(name).resourceValues(forKeys: [.creationDateKey]))?.creationDate
    }

    /// Space each virtual Mac takes (its folder's size on disk), measured by `measureSpace`.
    private(set) var spaceUsed: [String: Int64] = [:]
    func measureSpace() {
        var sizes: [String: Int64] = [:]
        for machine in machines { if let directory = try? store.directory(machine.name) { sizes[machine.name] = DiskSpace.used(folder: directory) } }
        spaceUsed = sizes
    }
    var freeSpace: Int64 { DiskSpace.free(at: store.root) }

    /// machines/<name>/thumbnail.png: its screen, taken every minute while it runs and as it is asked to shut down.
    func thumbnailURL(_ name: String) -> URL? { try? store.directory(name).appendingPathComponent("thumbnail.png") }
    private var thumbnailTimer: Timer?

    /// Copies the picture its own screen view holds (ViewPicture, ScreenshotRule): since 1.0.2.3 that view gets the
    /// virtual Mac's frames in any window, backstage included, so a card stays current while Home is in front.
    /// Apple's screenshot call is never used (it stopped virtual Macs, 2026-12-11).
    func captureThumbnail(_ name: String) {
        guard let runtime = running(name), !runtime.stopping,
              phones[name].map({ $0.stateName == "running" }) ?? true,   // not a phone's starting logo
              let url = thumbnailURL(name), let image = runtime.cardPicture(),
              let data = Self.thumbnailPNG(image) else { return }
        do { try data.write(to: url, options: .atomic) } catch { runtime.log("thumbnail: \(error.localizedDescription)"); return }
        post(name)
    }

    /// 640 pixels wide is enough for a card, and keeps the file small.
    private static func thumbnailPNG(_ image: CGImage) -> Data? {
        let width = min(640, image.width)
        let height = max(1, Int(Double(image.height) * Double(width) / Double(max(image.width, 1))))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let small = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: small).representation(using: .png, properties: [:])
    }

    private func startThumbnailTimer() {
        guard thumbnailTimer == nil else { return }
        thumbnailTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for machine in self.runningMachines { self.captureThumbnail(machine.name) }
            }
        }
    }

    // MARK: Waiting for a free place

    /// Started (or set up) while two were running: each goes, in order, as soon as a place is free. Home shows them
    /// as waiting, with Stop Waiting.
    private struct Waiting { let name: String; let job: InstallJob?; var show = true }
    private var waitingList: [Waiting] = []
    func isWaiting(_ name: String) -> Bool { waitingList.contains { $0.name == name } }
    var waitingJobs: [InstallJob] { waitingList.compactMap(\.job) }
    /// `show` false: Start from Home, which runs it without leaving Home (Open shows its tab).
    func startWhenFree(_ name: String, show: Bool = true) {
        guard !isWaiting(name) else { return }
        waitingList.append(Waiting(name: name, job: nil, show: show)); post(name)
    }
    func installWhenFree(_ job: InstallJob) {
        guard !isWaiting(job.name) else { return }
        waitingList.append(Waiting(name: job.name, job: job)); reload(); post(job.name)
    }
    func stopWaiting(_ name: String) {
        guard isWaiting(name) else { return }
        waitingList.removeAll { $0.name == name }; reload(); post(name)
    }

    func startWaiting() {
        guard !quitting else { return }
        // A virtual Mac deleted (or already started some other way) while it waited no longer waits.
        waitingList.removeAll { $0.job == nil && (machine($0.name) == nil || state($0.name) != .stopped) }
        while hasPlace(), !waitingList.isEmpty {
            let next = waitingList.removeFirst()
            if let job = next.job {
                if installs[job.name] === job { retryInstall(job.name) } else { install(job) }
            } else {
                SparehostApp.shared.open(next.name, start: true, show: next.show)   // holds its place at once (reserve)
            }
            post(next.name)
        }
    }

    // MARK: Start and stop

    /// Machines whose disk is being made longer, just before they start (MachineStorage).
    private(set) var raising: Set<String> = []
    /// Asked to shut down meanwhile: they don't start after it.
    private var calledOff: Set<String> = []

    /// The machine as it starts: with its disk raised first, when Settings asked for more storage.
    private func raised(_ machine: Machine, _ directory: URL) async throws -> Machine {
        let storage = MachineStorage(directory: directory, guest: machine.guest)
        guard storage.isPending(machine) else { return machine }
        let log = VMLog.writer(for: directory, inApp: isApp)
        raising.insert(machine.name); reload(); post(machine.name)
        defer { raising.remove(machine.name); calledOff.remove(machine.name); post(machine.name) }
        do { try await storage.raise(machine, log: log) }
        catch let error as MachineStorage.NotRaised {
            var kept = try store.load(machine.name)
            kept.diskGiB = error.own
            try store.save(kept)
            reload()
            throw error
        }
        if calledOff.remove(machine.name) != nil { throw CancellationError() }
        return machine
    }

    func start(_ name: String) async throws {
        guard running(name) == nil, !raising.contains(name) else { return }
        let kind = (machine(name) ?? (try? store.load(name)))?.guest
        if kind == .windows { return try await startWindows(name) }
        if kind == .ios { return try await startIOS(name) }
        if kind == .android { return try await startAndroid(name) }
        // 1.1.4: macOS asks about the microphone once, before the first virtual Mac that hears it starts.
        if SparehostPrefs.bool(vm: name, "microphone", default: true), MicrophoneAccess.state == .notAsked {
            await MicrophoneAccess.settle()
            guard runtimes[name] == nil else { return }
        }
        reload()
        if elsewhere.contains(name) { throw Failure("“\(title(name))” is already running in another Sparehost window.") }
        guard hasPlace(for: name) else { throw TooMany() }
        let machine = try store.load(name)
        guard machine.installed else { throw Failure("“\(title(name))” isn't set up yet.") }
        let directory = try store.directory(name)
        let runtime = try await MachineRuntime(machine: raised(machine, directory), directory: directory, tools: tools,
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
        markUsed(name)
        startThumbnailTimer()
        // A first picture once it has had time to start up.
        Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: 20_000_000_000); self?.captureThumbnail(name) }
        if machine.guest == .macOS { learnVersion(name, runtime: runtime) }
    }

    private func startWindows(_ name: String) async throws {
        reload()
        if elsewhere.contains(name) { throw Failure("“\(title(name))” is already running in another Sparehost window.") }
        let machine = try store.load(name)
        guard machine.installed else { throw Failure("“\(title(name))” isn't set up yet.") }
        // As for a virtual Mac: macOS asks about the microphone once, before the first Windows that uses it starts. Whatever the
        // answer, Windows starts; without a yes it goes without it.
        if WindowsRuntime.wantsMicrophone(name), !WindowsRuntime.testSilence {
            await MicrophoneAccess.settle()
            guard windows[name] == nil else { return }   // started a second time while macOS was asking
        }
        let directory = try store.directory(name)
        let runtime = try await WindowsRuntime(machine: raised(machine, directory), directory: directory, log: VMLog.writer(for: directory, inApp: isApp))
        runtime.onStop = { [weak self] runtime, error in self?.didStop(runtime, error) }
        runtime.onShow = { [weak self] in self?.show(name) }
        runtime.onSlowStop = { MachineWindowController.containing(name)?.askAboutSlowStop(name) }
        runtime.onHide = { MachineWindowController.containing(name)?.window?.orderOut(nil); NSApp.hide(nil) }
        windows[name] = runtime
        post(name)
        do { try await runtime.start() }
        catch {
            if windows[name] === runtime { windows[name] = nil }
        if phones[name] === runtime { phones[name] = nil }
            post(name)
            throw error
        }
        post(name)
        markUsed(name)
        startThumbnailTimer()
        Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: 30_000_000_000); self?.captureThumbnail(name) }
    }

    private func startIOS(_ name: String) async throws {
        reload()
        if elsewhere.contains(name) { throw Failure("“\(title(name))” is already running in another Sparehost window.") }
        let machine = try store.load(name)
        guard machine.installed else { throw Failure("“\(title(name))” isn't set up yet.") }
        let directory = try store.directory(name)
        let runtime = try IOSRuntime(machine: machine, directory: directory, log: VMLog.writer(for: directory, inApp: isApp))
        runtime.onStop = { [weak self] runtime, error in self?.didStop(runtime, error) }
        runtime.onShow = { [weak self] in self?.show(name) }
        runtime.onSlowStop = { MachineWindowController.containing(name)?.askAboutSlowStop(name) }
        runtime.onHide = { MachineWindowController.containing(name)?.window?.orderOut(nil); NSApp.hide(nil) }
        runtime.onModel = { [weak self] in self?.reload(); MachineWindowController.containing(name)?.deviceChanged(name) }
        phones[name] = runtime
        post(name)
        do { try await runtime.start() }
        catch {
            if phones[name] === runtime { phones[name] = nil }
            post(name)
            throw error
        }
        post(name)
        markUsed(name)
        startThumbnailTimer()
        Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: 5_000_000_000); self?.captureThumbnail(name) }
    }

    private func startAndroid(_ name: String) async throws {
        reload()
        if elsewhere.contains(name) { throw Failure("“\(title(name))” is already running in another Sparehost window.") }
        let machine = try store.load(name)
        guard machine.installed else { throw Failure("“\(title(name))” isn't set up yet.") }
        // As for a virtual Mac: macOS asks about the microphone and the camera once, before the first phone that uses them starts.
        // Whatever the answer, the phone starts; without a yes it goes without them.
        if AndroidRuntime.wantsMicrophone(name) { await MicrophoneAccess.settle() }
        if AndroidRuntime.isOn("camera", name) { await CameraAccess.settle(limit: 15) }
        guard phones[name] == nil else { return }   // started a second time while macOS was asking
        let directory = try store.directory(name)
        let runtime = try AndroidRuntime(machine: machine, directory: directory, log: VMLog.writer(for: directory, inApp: isApp))
        runtime.onStop = { [weak self] runtime, error in self?.didStop(runtime, error) }
        runtime.onShow = { [weak self] in self?.show(name) }
        runtime.onSlowStop = { MachineWindowController.containing(name)?.askAboutSlowStop(name) }
        runtime.onHide = { MachineWindowController.containing(name)?.window?.orderOut(nil); NSApp.hide(nil) }
        phones[name] = runtime
        post(name)
        do { try await runtime.start() }
        catch {
            if phones[name] === runtime { phones[name] = nil }
            post(name)
            throw error
        }
        guard phones[name] === runtime else { return }   // shut down before it was up
        post(name)
        markUsed(name)
        startThumbnailTimer()
        Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: 5_000_000_000); self?.captureThumbnail(name) }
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
        if raising.contains(name) { calledOff.insert(name); return }
        if let runtime = running(name) {
            captureThumbnail(name)   // the screen as it was, for its card
            try runtime.requestStop()
            post(name)
        } else if elsewhere.contains(name) {
            _ = try await Mailbox(store.directory(name).appendingPathComponent("host-control"))
                .call(Request(action: "stop", arguments: ["force": "false"], timeout: 5))
        }
    }

    func turnOff(_ name: String) async {
        await running(name)?.turnOff()
    }

    private func didStop(_ runtime: RunningMachine, _ error: Error?) {
        let name = runtime.name
        if runtimes[name] === runtime { runtimes[name] = nil }
        if windows[name] === runtime { windows[name] = nil }
        if phones[name] === runtime { phones[name] = nil }
        guard isApp else { exit(error == nil ? 0 : 1) }   // `sparehost start`: the process ends with its virtual Mac
        markUsed(name)
        if runningMachines.isEmpty { thumbnailTimer?.invalidate(); thumbnailTimer = nil }
        post(name)
        if quitting {
            if runningMachines.isEmpty { NSApp.terminate(nil) }
            return
        }
        startWaiting()
        if let error {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "“\(title(name))” stopped unexpectedly"
            alert.informativeText = error.localizedDescription
            // Its tab has already gone: the sheet goes on Home, so the other virtual Mac's window keeps working.
            if let window = MachineWindowController.containing(name)?.window ?? MachineWindowController.home?.window, window.isVisible {
                alert.beginSheetModal(for: window)
            } else { alert.runModal() }
        }
    }

    private func show(_ name: String) {
        SparehostApp.shared.open(name, start: false, show: true)
    }

    // MARK: Making a virtual Mac

    /// Starts making a virtual Mac (New Virtual Mac). Its card on Home shows the progress; when it is done it starts.
    func install(_ job: InstallJob) {
        guard installs[job.name] == nil else { return }
        // Installing macOS runs it: with two places taken, Home asks which one to shut down first.
        guard job.notMac || canStartAnother else { SparehostApp.shared.askToFree(title: job.title, job: job); return }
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
                // It takes the place its setup held, before anything waiting.
                SparehostApp.shared.open(job.name, start: true, show: true)
                if !job.notMac, SparehostPrefs.bool(vm: job.name, "setUpForMe", default: false) { FirstSetupJob.run(job.name) }
            } else {
                post(job.name)
            }
            self.startWaiting()   // anything still waiting goes if a place is free (a failed setup frees one)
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
        if job.failed == WindowsDownload.linkExpired {
            SparehostApp.shared.newWindowsLink(for: job.title) { [weak self] link in
                job.use(link)
                SparehostPrefs.defaults.set(job.arguments, forKey: SparehostPrefs.key(name, "install"))
                self?.retryInstall(name)
            }
            return
        }
        guard job.notMac || canStartAnother else { SparehostApp.shared.askToFree(title: job.title, job: job); return }
        job.run(executable: executable, root: store.root)
        post(name)
    }

    var installing: [InstallJob] { installs.values.filter(\.isRunning) }

    // MARK: Errors

    struct TooMany: LocalizedError {
        var errorDescription: String? { "A Mac runs two virtual Macs at a time. Shut one down, then start this one." }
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
                guard let name = request.arguments["name"] else { throw Failure("No virtual machine named") }
                reload()
                guard machine(name)?.installed == true else { throw Failure("VM '\(name)' does not exist or isn't set up") }
                let start = request.arguments["start"] == "true"
                SparehostApp.shared.open(name, start: false, show: request.arguments["show"] == "true")
                if start, running(name) == nil, !elsewhere.contains(name) { try await self.start(name) }
                try box.respond(Reply(id: request.id, values: ["name": name, "state": running(name)?.stateName ?? (elsewhere.contains(name) ? "running" : "stopped"), "pid": String(getpid())]))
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
                guard installing.isEmpty else { throw Failure("A virtual machine is being set up; delete installers once it's done.") }
                let cache = InstallerCache(root: store.root)
                guard let item = cache.items().first(where: { $0.build == request.arguments["build"] }) else { throw Failure("No such installer") }
                try cache.remove(item)
                post(nil)
                try box.respond(Reply(id: request.id, values: ["deleted": item.build]))
            default: throw Failure("Unknown app action")
            }
        } catch { try? box.respond(Reply(id: request.id, error: error.localizedDescription)) }
    }

    // MARK: What starts again

    /// The virtual Macs that were on when Quit was chosen: they start again at the next launch, each in its tab.
    var restartOnLaunch: [String] {
        get { SparehostPrefs.defaults.stringArray(forKey: "restartOnLaunch") ?? [] }
        set { SparehostPrefs.defaults.set(newValue, forKey: "restartOnLaunch") }
    }

    private func post(_ name: String?) {
        NotificationCenter.default.post(name: Self.changed, object: name)
    }
}
