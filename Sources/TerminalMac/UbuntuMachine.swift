import AppKit
import Virtualization
import TerminalMacCore
import Darwin

// An Ubuntu machine (1.5.0). It runs on Apple's Virtualization framework like a virtual Mac, so it is a MachineRuntime
// too: the same screen view, the same typing and clicking for agents, the same window and toolbar. What differs is here:
// its hardware, how it is made (`sparehost create NAME --ubuntu`), and the line to Sparehost's helper inside it.
//
// Made from Canonical's ready-made disk for Arm64 (UbuntuImage), which its first start turns into a desktop by itself
// (UbuntuSetup): no installer to click through, so no window is needed and nothing is typed.

@MainActor
enum UbuntuMachines {
    static let disk = "disk.img", seed = "seed.img", variables = "efi-vars.bin", identity = "identity.bin", serial = "serial.log"

    /// Sparehost's helpers for it (linux-companion), beside the guest tools in the app. nil in a build without them.
    static func helpers(beside tools: URL?) -> URL? {
        guard let folder = tools?.deletingLastPathComponent().appendingPathComponent("linux-companion"),
              FileManager.default.fileExists(atPath: folder.appendingPathComponent(UbuntuAgentLine.file).path) else { return nil }
        return folder
    }

    static func configuration(_ machine: Machine, at directory: URL, tools: URL?, sound: Bool = true) throws -> VZVirtualMachineConfiguration {
        let config = VZVirtualMachineConfiguration()
        config.cpuCount = machine.cpu
        config.memorySize = UInt64(machine.memoryGiB) * 1024 * 1024 * 1024
        let platform = VZGenericPlatformConfiguration()
        guard let known = VZGenericMachineIdentifier(dataRepresentation: try Data(contentsOf: directory.appendingPathComponent(identity))) else {
            throw Failure("This machine's identity can't be read.")
        }
        platform.machineIdentifier = known
        // Machines inside it (Android Studio's emulator, Docker's, KVM): on the Macs and macOS that can.
        if #available(macOS 15.0, *), VZGenericPlatformConfiguration.isNestedVirtualizationSupported { platform.isNestedVirtualizationEnabled = true }
        config.platform = platform
        let loader = VZEFIBootLoader()
        loader.variableStore = VZEFIVariableStore(url: directory.appendingPathComponent(variables))
        config.bootLoader = loader
        // Linux writes through this Mac's cache and asks for what it needs on disk itself (the settings Apple's framework
        // is known to be safe with for Linux; the plain ones have damaged Linux disks).
        var disks = [VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(
            url: directory.appendingPathComponent(disk), readOnly: false, cachingMode: .cached, synchronizationMode: .fsync))]
        // The answers for its first start, only until it has had it.
        let answers = directory.appendingPathComponent(seed)
        if !machine.installed, FileManager.default.fileExists(atPath: answers.path) {
            disks.append(VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: answers, readOnly: true)))
        }
        config.storageDevices = disks
        let graphics = VZVirtioGraphicsDeviceConfiguration()
        graphics.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: machine.width * machine.displayScale, heightInPixels: machine.height * machine.displayScale)]
        config.graphicsDevices = [graphics]
        config.keyboards = [VZUSBKeyboardConfiguration()]
        config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        if machine.network {
            let network = VZVirtioNetworkDeviceConfiguration()
            network.attachment = VZNATNetworkDeviceAttachment()
            config.networkDevices = [network]
        }
        // The direct line: Sync clipboard and Sparehost's helper call this Mac on it.
        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        if sound {
            config.audioDevices = VirtualMachines.soundDevices(speakers: SparehostPrefs.bool(vm: machine.name, "sound", default: true),
                                                               microphone: SparehostPrefs.bool(vm: machine.name, "microphone", default: true))
        }
        if let helpers = helpers(beside: tools) {
            let shared = VZVirtioFileSystemDeviceConfiguration(tag: UbuntuSetup.shareTag)
            shared.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: helpers, readOnly: true))
            config.directorySharingDevices = [shared]
        }
        // Its serial line, into a file: the first start says how far it is there. Only while installing (no helpers yet):
        // later Ubuntu could write to that file without end and fill this Mac's disk.
        guard tools == nil else { try config.validate(); return config }
        let log = directory.appendingPathComponent(serial)
        try? FileManager.default.removeItem(at: log)
        guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw Failure("Cannot write its serial log") }
        let port = VZVirtioConsoleDeviceSerialPortConfiguration()
        port.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: try FileHandle(forWritingTo: log))
        config.serialPorts = [port]
        try config.validate()
        return config
    }
}

/// The kinds of one copied item that cross to Ubuntu, in the Mac's names: text, or else a picture.
enum UbuntuClipboard {
    static func kinds(of types: [String]) -> [String] {
        func first(_ wanted: [String]) -> [String] { wanted.first(where: types.contains).map { [$0] } ?? [] }
        let text = first(["public.utf8-plain-text", "public.url"])
        return text.isEmpty ? first(["public.png", "public.tiff", "public.jpeg"]) : text
    }
}

/// The line to Sparehost's helper inside a running Ubuntu (linux-companion/sparehost-agent.py): the helper calls this Mac
/// on the machine's socket device, and answers one question at a time.
final class UbuntuHelper: @unchecked Sendable {
    private let queue = DispatchQueue(label: "sparehost.ubuntu.helper")
    private let gate = NSLock()
    private var descriptor: Int32 = -1
    private var hangUp: (() -> Void)?

    /// Whether the helper is on the line now.
    var isThere: Bool { gate.withLock { descriptor >= 0 } }

    /// A new connection from the helper; it replaces an earlier one.
    func attach(fd: Int32, close: @escaping () -> Void) {
        // The other end is the machine: when it hangs up, a write must fail, not end Sparehost (SIGPIPE).
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let old: (() -> Void)? = gate.withLock {
            let before = hangUp
            descriptor = fd; hangUp = close
            return before
        }
        old?()
    }

    func stop() {
        let old: (() -> Void)? = gate.withLock {
            let before = hangUp
            descriptor = -1; hangUp = nil
            return before
        }
        old?()
    }

    /// Asks, and waits for the answer to this question.
    func ask(_ what: String, _ values: [String: String] = [:], timeout: TimeInterval = 20) async throws -> [String: String] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in continuation.resume(with: Result { try exchange(what, values, timeout: timeout) }) }
        }
    }

    private func exchange(_ what: String, _ values: [String: String], timeout: TimeInterval) throws -> [String: String] {
        // Its own handle on the line for this one question: a new call from the helper closes the old line meanwhile
        // (attach), and this question must never be written to whatever got that number next.
        let (line, fd): (Int32, Int32) = gate.withLock { (descriptor, descriptor >= 0 ? dup(descriptor) : -1) }
        let gone = Failure("Sparehost's helper inside it isn't answering yet. Ubuntu may still be starting: try again in a few seconds.")
        guard fd >= 0 else { throw gone }
        defer { close(fd) }
        func drop(_: Int32) { self.drop(line) }
        let id = UUID().uuidString
        let question = WindowsCompanionLine.ask(what, values, id: id)
        var sent = 0
        while sent < question.count {
            let n = question.withUnsafeBytes { write(fd, $0.baseAddress! + sent, $0.count - sent) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { drop(fd); throw gone }
            sent += n
        }
        var pending = Data()
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            while let end = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<end]
                pending = Data(pending[pending.index(after: end)...])
                if let answer = WindowsCompanionLine.answer(Data(line)), answer.id == id { return try answer.result.get() }
            }
            let left = deadline.timeIntervalSinceNow
            guard left > 0, pending.count < 1 << 20 else { drop(fd); throw Failure("Sparehost's helper inside it took too long to answer.") }
            var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, Int32(min(left, 1) * 1000)) >= 0 else { drop(fd); throw gone }
            guard waiting.revents != 0 else { continue }
            var bytes = [UInt8](repeating: 0, count: 65536)
            let count = read(fd, &bytes, bytes.count)
            guard count > 0 else { drop(fd); throw gone }
            pending.append(contentsOf: bytes[0..<count])
        }
    }

    /// The line went quiet or closed: the helper calls again by itself.
    private func drop(_ fd: Int32) {
        let old: (() -> Void)? = gate.withLock {
            guard descriptor == fd else { return nil }
            let before = hangUp
            descriptor = -1; hangUp = nil
            return before
        }
        old?()
    }
}

/// What the Settings window and `sparehost set` ask of a running Ubuntu: through the process that runs it (host-control),
/// so both work the same whether it runs in the app or in its own `sparehost start`.
@MainActor
struct UbuntuGuest {
    private let directory: URL

    /// nil for any other kind. `exchange`: the machine's exchange folder, as GuestSwitches uses for all.
    init?(_ exchange: URL) {
        directory = exchange.deletingLastPathComponent()
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("machine.json")),
              let machine = try? JSONDecoder().decode(Machine.self, from: data), machine.isUbuntu else { return nil }
    }

    private func call(_ verb: String, _ values: [String: String] = [:], timeout: TimeInterval) async throws -> [String: String] {
        let directory = directory
        return try await withThrowingTaskGroup(of: [String: String].self) { group in
            group.addTask {
                try await Mailbox(directory.appendingPathComponent("host-control"))
                    .call(Request(action: "companion", arguments: values.merging(["verb": verb]) { $1 }, timeout: timeout)).values
            }
            group.addTask {   // turned off meanwhile: nobody is left to answer
                while await CLI.isRunning(directory) { try await Task.sleep(nanoseconds: 1_000_000_000) }
                throw Failure("It was shut down meanwhile. Start it, then try again.")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// nil: Ubuntu is still starting.
    func state() async -> [String: String]? { try? await call("state", timeout: 10) }

    /// The helper starts with Ubuntu, from the folder this Mac shares: there is nothing to add, only to wait for.
    func ready(note: (String) -> Void) async -> GuestSwitches.Readiness {
        for attempt in 0..<30 {
            if let values = await state() { return .ready(GuestSwitches.State(ubuntu: values)) }
            if attempt == 0 { note("Waiting for Ubuntu to finish starting…") }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        return .failed("Sparehost's helper inside this Ubuntu doesn't answer. Restart it, then try again.")
    }

    func change(_ name: GuestSwitches.Name, on: Bool, newPassword: String) async throws -> [String: String] {
        try await call(name.rawValue, ["on": String(on), "newPassword": newPassword], timeout: 60)
    }
}

// MARK: Making one

extension CLI {
    static let ubuntuOptions: Set<String> = ["version", "image", "cpus", "memory", "disk", "width", "height", "display-name"]
    static let ubuntuFlags: Set<String> = ["ubuntu", "offline", "keep-installer"]

    /// `sparehost create NAME --ubuntu`: Canonical's disk downloaded and checked, then Ubuntu's first start, with no window.
    /// The app's New sheet runs the same command in a child process and shows its lines as progress.
    func createUbuntu(_ input: [String]) async throws {
        let args = try Arguments(input, flags: Self.ubuntuFlags, options: Self.ubuntuOptions)
        let name = try args.machineName()
        guard VZVirtualMachine.isSupported else { throw Failure("Virtualization is unavailable. Use an Apple silicon Mac and the signed build.") }
        guard !args.flags.contains("offline") else { throw Failure("Ubuntu's first start downloads its desktop, so it needs the internet.") }
        let release = try UbuntuDownload.release(args.options["version"])
        let directory = try store.directory(name)
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let setupLock = try FileLock(store.root.appendingPathComponent("setup-\(name).lock"))
        defer { withExtendedLifetime(setupLock) {} }
        if FileManager.default.fileExists(atPath: directory.path) {
            // Only an unfinished Ubuntu of this name is made again, from the start.
            guard let partial = try? store.load(name), partial.isUbuntu, !partial.installed else {
                throw Failure("“\(name)” already exists. Choose another name.")
            }
            guard !runtimeIsLocked(directory) else { throw Self.settingUp(name) }
        }
        let host = ProcessInfo.processInfo
        let plan = ResourcePlan.ubuntu(hostMemoryBytes: host.physicalMemory, hostCores: host.activeProcessorCount, otherVMsMemoryGiB: 0, freeDiskBytes: 0, downloadBytes: 0)
        let cpu = try args.integer("cpus", default: plan.cores, range: ResourcePlan.ubuntuMinimumCores...max(2, min(VZVirtualMachineConfiguration.maximumAllowedCPUCount, host.activeProcessorCount)))
        let memory = try args.integer("memory", default: plan.memoryGiB, range: ResourcePlan.ubuntuMinimumMemoryGiB...max(4, Int(host.physicalMemory / 1_073_741_824)))
        let disk = try args.integer("disk", default: ResourcePlan.virtualDiskGiB, range: DiskGrowth.minimumUbuntuGiB...2048)
        let width = try args.integer("width", default: 1440, range: 800...3840)
        let height = try args.integer("height", default: 900, range: 600...2160)
        // An unfinished try's disk goes before the new one is made, so its space counts as free.
        let left = Int64(DiskSpace.used(folder: directory))

        // The disk: the person's own file, or Canonical's download.
        let image: URL
        var downloaded: URL?
        if let path = args.options["image"] {
            image = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: image.path) else { throw Failure("There is no file at \(image.path)") }
            if let refusal = ResourcePlan.diskRefusal(freeDiskBytes: DiskSpace.free(at: store.root) + left, downloadBytes: 0, minimum: ResourcePlan.ubuntuHeadroomGiB) { throw Failure(refusal) }
        } else {
            stderr("Finding Ubuntu \(release.version) at Canonical…")
            let sum = try await ubuntuChecksum(release)
            let file = InstallerCache.ubuntuName(UbuntuDownload.cacheName(release, checksum: sum))
            let here = InstallerCache(root: store.root).items().first { $0.file.lastPathComponent == file }
            let download = here?.complete == true ? 0 : max(0, release.typicalBytes - (here?.bytes ?? 0))
            if let refusal = ResourcePlan.diskRefusal(freeDiskBytes: DiskSpace.free(at: store.root) + left, downloadBytes: download, minimum: ResourcePlan.ubuntuHeadroomGiB) { throw Failure(refusal) }
            image = try await ubuntuDisk(release, sum: sum, named: file)
            downloaded = image
        }

        let machine = Machine(name: name, cpu: cpu, memoryGiB: memory, diskGiB: disk, width: width, height: height, network: true,
                              scale: 1, displayName: args.options["display-name"], osVersion: release.version, os: .ubuntu)
        let setup = UbuntuSetup(account: UbuntuSetup.account(for: name), fullName: args.options["display-name"] ?? name,
                                hostname: UbuntuSetup.hostname(for: name), timeZone: TimeZone.current.identifier)
        stderr("Installing Ubuntu \(release.version) in “\(name)”: \(cpu) cores, \(memory) GB memory.")
        let installer = UbuntuInstaller(machine: machine, directory: directory, image: image, setup: setup, store: store)
        try await installer.run()

        // The disk Sparehost downloaded goes, as a macOS installer does, unless the person chose to keep it.
        if let downloaded, !args.flags.contains("keep-installer") {
            let cache = InstallerCache(root: store.root)
            if otherSetupRunning(than: name) { stderr("Kept Canonical's disk for now: another setup is running.") }
            else if let item = cache.items().first(where: { $0.file.lastPathComponent == downloaded.lastPathComponent }) {
                do { try cache.remove(item); stderr("Deleted Canonical's disk; it was only needed to install.") }
                catch { stderr("Couldn't delete Canonical's disk: \(error.localizedDescription)") }
            }
        }
        stderr("Ubuntu is installed in '\(name)'.")
    }

    /// The SHA-256 sum Canonical lists for this release's disk, from Canonical's own server.
    private func ubuntuChecksum(_ release: UbuntuRelease) async throws -> String {
        let unreachable = Failure("Canonical's server didn't answer. Check this Mac's internet connection, then try again.")
        var request = URLRequest(url: release.sums, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("Sparehost", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { throw unreachable }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, let from = http.url, UbuntuDownload.isCanonicals(from) else { throw unreachable }
        guard let sum = UbuntuDownload.checksum(for: release.fileName, in: String(decoding: data, as: UTF8.self)) else {
            throw Failure("Canonical's list has no \(release.title) for Arm64 now. Try again later.")
        }
        return sum
    }

    /// Canonical's disk, downloaded (or continued) into the cache and checked against Canonical's sum.
    private func ubuntuDisk(_ release: UbuntuRelease, sum: String, named file: String) async throws -> URL {
        let cache = InstallerCache(root: store.root)
        try FileManager.default.createDirectory(at: cache.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let build = UbuntuDownload.cacheName(release, checksum: sum)
        var lock: FileLock?, waiting = false
        while true {
            lock = try FileLock.attempt(cache.downloadLock(build: build))
            if lock != nil { break }
            if !waiting { stderr("Waiting for the other setup's download of Ubuntu…"); waiting = true }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        defer { withExtendedLifetime(lock) {} }
        let destination = cache.folder.appendingPathComponent(file)
        if FileManager.default.fileExists(atPath: destination.path) {
            stderr("Checking the Ubuntu disk…")
            if (try? FileChecksum.sha256(destination).lowercased()) == sum { stderr("Using the cached Ubuntu disk."); return destination }
            try FileManager.default.removeItem(at: destination)
        }
        stderr("Downloading Ubuntu from Canonical…")
        // Checked before it gets its final name, so a stop half way never leaves an unchecked disk that looks ready.
        let download = RestoreDownload(destination: destination, label: "Ubuntu", item: "Ubuntu disk", allows: UbuntuDownload.isCanonicals) { file in
            stderr("Checking the Ubuntu disk…")
            guard try FileChecksum.sha256(file).lowercased() == sum else {
                throw Failure("The download didn't match Canonical's checksum, so it was deleted. Try again.")
            }
        }
        _ = try await download.run(from: release.image)
        return destination
    }
}

/// Makes the machine's folder from Canonical's disk, then runs Ubuntu's first start with no window until it says it is ready.
@MainActor
final class UbuntuInstaller: NSObject, VZVirtualMachineDelegate {
    private var machine: Machine
    private let directory: URL
    private let image: URL
    private let setup: UbuntuSetup
    private let store: Store
    private var stopped = false
    private var stopError: Error?

    /// No step of the first start is quiet for this long (the longest, the browser's own download, takes minutes).
    private static let patience: TimeInterval = 25 * 60

    init(machine: Machine, directory: URL, image: URL, setup: UbuntuSetup, store: Store) {
        self.machine = machine; self.directory = directory; self.image = image; self.setup = setup; self.store = store
    }

    private func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

    func run() async throws {
        let fm = FileManager.default
        try? fm.removeItem(at: directory)   // an unfinished try of the same name (checked by the caller)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try Mailbox(directory.appendingPathComponent("exchange"), create: true)
        try store.save(machine)
        let lock = try RuntimeLock.take(directory)
        defer { close(lock) }

        // Canonical's disk, unpacked into the machine's own (which takes only what is used), then made as long as asked.
        let (from, to) = (image, file(UbuntuMachines.disk))
        do {
            let most = UInt64(machine.diskGiB) * 1_073_741_824
            try await Task.detached { try Qcow2Image.convert(from: from, to: to, limit: most) }.value
            let size = (try fm.attributesOfItem(atPath: to.path)[.size] as? UInt64) ?? 0
            let wanted = UInt64(machine.diskGiB) * 1_073_741_824
            guard size > 0, size <= wanted else { throw Failure("Canonical's disk is larger than the \(machine.diskGiB) GB asked for.") }
            let handle = try FileHandle(forWritingTo: to)
            try handle.truncate(atOffset: wanted)
            try handle.close()
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: to.path)
        } catch let failure as Failure { throw failure }
        catch { throw Failure("Canonical's disk couldn't be unpacked: \(error.localizedDescription)") }

        try VZGenericMachineIdentifier().dataRepresentation.write(to: file(UbuntuMachines.identity))
        _ = try VZEFIVariableStore(creatingVariableStoreAt: file(UbuntuMachines.variables))
        try FATImage.make(setup.files(instance: "sparehost-\(UUID().uuidString.lowercased())"), label: UbuntuSetup.diskLabel, megabytes: 34)
            .write(to: file(UbuntuMachines.seed))

        let vm = VZVirtualMachine(configuration: try UbuntuMachines.configuration(machine, at: directory, tools: nil, sound: false))
        vm.delegate = self
        try await vm.start()
        stderr("Installing Ubuntu: 0%")
        var shown = 0, lastChange = Date(), readyAt: Date?, version: String?
        while !stopped {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let text = String(decoding: (try? Data(contentsOf: file(UbuntuMachines.serial))) ?? Data(), as: UTF8.self)
            let progress = UbuntuSetup.progress(in: text)
            if let failure = progress.failure {
                try? await vm.stop()
                throw Failure(failure.isEmpty ? "Ubuntu's first start didn't finish." : failure)
            }
            if Int(progress.percent) > shown {
                shown = Int(progress.percent); lastChange = Date()
                stderr("Installing Ubuntu: \(min(shown, 99))%")
            }
            if let ready = progress.readyVersion {
                // It turns itself off next; a minute is plenty.
                version = ready.isEmpty ? nil : ready
                if readyAt == nil { readyAt = Date() }
                if let readyAt, Date().timeIntervalSince(readyAt) > 90 { try? await vm.stop(); break }
            } else if Date().timeIntervalSince(lastChange) > Self.patience {
                try? await vm.stop()
                throw Failure("Ubuntu's first start made no progress for \(Int(Self.patience / 60)) minutes, so it was stopped. Check this Mac's internet connection, then try again.")
            }
        }
        guard readyAt != nil else {
            throw Failure(stopError.map { "Ubuntu stopped during its first start: \($0.localizedDescription)" } ?? "Ubuntu turned itself off before its first start finished. Try again.")
        }
        machine.installed = true
        if let version { machine.osVersion = version }
        try store.save(machine)
        try? fm.removeItem(at: file(UbuntuMachines.seed))
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        Task { @MainActor in self.stopped = true }
    }
    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        Task { @MainActor in self.stopError = error; self.stopped = true }
    }
}
