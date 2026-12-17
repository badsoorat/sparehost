import AppKit
import TerminalMacCore

// `sparehost create NAME --windows`: Windows 11 installed with no window and nobody clicking (WindowsSetup says how). The app's
// New sheet runs the same command in a child process and shows its lines as progress.

extension CLI {
    static let windowsOptions: Set<String> = ["iso", "iso-url", "sha256", "cpus", "memory", "disk", "width", "height", "display-name"]
    static let windowsFlags: Set<String> = ["windows", "offline", "fit", "keep-installer", "manual"]

    func createWindows(_ input: [String]) async throws {
        let args = try Arguments(input, flags: Self.windowsFlags, options: Self.windowsOptions)
        let name = try args.machineName()
        _ = try WindowsEngine.folder()
        guard args.options["iso"] != nil || args.options["iso-url"] != nil else {
            throw Failure("Provide --iso /path/to/Windows.iso: Windows 11 for Arm64, from \(WindowsDownload.page.absoluteString)")
        }
        let directory = try store.directory(name)
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let setupLock = try FileLock(store.root.appendingPathComponent("setup-\(name).lock"))
        defer { withExtendedLifetime(setupLock) {} }
        if FileManager.default.fileExists(atPath: directory.path) {
            // Only an unfinished Windows of this name is made again, from the start.
            guard let partial = try? store.load(name), partial.isWindows, !partial.installed else {
                throw Failure("“\(name)” already exists. Choose another name.")
            }
        }
        let host = ProcessInfo.processInfo
        let plan = ResourcePlan.windows(hostMemoryBytes: host.physicalMemory, hostCores: host.activeProcessorCount, otherVMsMemoryGiB: 0, freeDiskBytes: 0, downloadBytes: 0)
        let cpu = try args.integer("cpus", default: plan.cores, range: ResourcePlan.windowsMinimumCores...max(2, min(64, host.activeProcessorCount)))
        let memory = try args.integer("memory", default: plan.memoryGiB, range: ResourcePlan.windowsMinimumMemoryGiB...max(4, Int(host.physicalMemory / 1_073_741_824)))
        let disk = try args.integer("disk", default: ResourcePlan.virtualDiskGiB, range: 64...2048)
        let width = try args.integer("width", default: 1440, range: 800...3840)
        let height = try args.integer("height", default: 900, range: 600...2160)

        // An unfinished try's disk goes before the new one is made, so its space counts as free.
        let left = WindowsInstaller.allocated(directory.appendingPathComponent(QEMUCommand.disk))

        // The disc: the person's own file, or Microsoft's download.
        let disc: URL
        if let path = args.options["iso"] {
            disc = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: disc.path) else { throw Failure("There is no file at \(disc.path)") }
            stderr("Checking the Windows disc…")
        } else {
            guard let url = URL(string: args.options["iso-url"] ?? ""), WindowsDownload.isDisc(url) else {
                throw Failure("Sparehost only downloads Windows from Microsoft's own servers.")
            }
            // What is already here needs no more room: the disc or a part of it.
            let file = InstallerCache.discName(WindowsDownload.name(for: url))
            let here = InstallerCache(root: store.root).items().first { $0.file.lastPathComponent == file }
            let download = here?.complete == true ? 0 : max(0, WindowsDownload.typicalBytes - (here?.bytes ?? 0))
            if let refusal = ResourcePlan.diskRefusal(freeDiskBytes: DiskSpace.free(at: store.root) + left, downloadBytes: download, minimum: ResourcePlan.windowsHeadroomGiB) { throw Failure(refusal) }
            let sums = (args.options["sha256"] ?? "").split(separator: ",").map { $0.uppercased() }
            disc = try await windowsDisc(url, sums: sums)
        }
        let image = try WindowsImage.disc(disc)
        guard let edition = image.preferred else { throw Failure("This disc has no Windows to install.") }
        if let refusal = ResourcePlan.diskRefusal(freeDiskBytes: DiskSpace.free(at: store.root) + left, downloadBytes: 0, minimum: ResourcePlan.windowsHeadroomGiB) { throw Failure(refusal) }

        let machine = Machine(name: name, cpu: cpu, memoryGiB: memory, diskGiB: disk, width: width, height: height, network: !args.flags.contains("offline"),
                              scale: 1, displayName: args.options["display-name"], osVersion: "11", osBuild: image.build, os: .windows)
        let setup = WindowsSetup(imageIndex: edition.index, language: image.language ?? "en-US",
                                 account: args.flags.contains("manual") ? nil : WindowsSetup.account(for: name),
                                 computerName: WindowsSetup.computerName(for: name), timeZone: WindowsSetup.timeZone(for: TimeZone.current.identifier))
        stderr("Installing \(edition.name) \(image.build ?? "") (\(setup.language)) in “\(name)”: \(cpu) cores, \(memory) GB memory.")
        try await WindowsInstaller(machine: machine, directory: directory, disc: disc, setup: setup, store: store).run()

        // The disc Sparehost downloaded goes, as a macOS installer does, unless the person chose to keep it.
        if args.options["iso"] == nil, !args.flags.contains("keep-installer") {
            let cache = InstallerCache(root: store.root)
            if otherSetupRunning(than: name) { stderr("Kept the Windows disc for now: another setup is running.") }
            else if let item = cache.items().first(where: { $0.file.lastPathComponent == disc.lastPathComponent }) {
                do { try cache.remove(item); stderr("Deleted the Windows disc; it was only needed to install.") }
                catch { stderr("Couldn't delete the Windows disc: \(error.localizedDescription)") }
            }
        }
        stderr("Windows is installed in '\(name)'.")
    }

    /// Microsoft's disc, downloaded (or continued) into the cache and checked against the sums its page lists.
    private func windowsDisc(_ url: URL, sums: [String]) async throws -> URL {
        let cache = InstallerCache(root: store.root)
        try FileManager.default.createDirectory(at: cache.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = WindowsDownload.name(for: url)
        var lock: FileLock?, waiting = false
        while true {
            lock = try FileLock.attempt(cache.downloadLock(build: name))
            if lock != nil { break }
            if !waiting { stderr("Waiting for the other setup's download of Windows…"); waiting = true }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        defer { withExtendedLifetime(lock) {} }
        let destination = cache.folder.appendingPathComponent(InstallerCache.discName(name))
        if FileManager.default.fileExists(atPath: destination.path) {
            if (try? WindowsImage.disc(destination)) != nil { stderr("Using the cached Windows disc."); return destination }
            try FileManager.default.removeItem(at: destination)
        }
        stderr("Downloading Windows from Microsoft…")
        // Checked before it gets its final name, so a stop half way never leaves an unchecked disc that looks ready.
        let download = RestoreDownload(destination: destination, label: "Windows", item: "Windows disc", allows: WindowsDownload.isMicrosofts) { file in
            // The page may list no sums one day; the disc is still read before use, and it came from Microsoft over a secure connection.
            guard !sums.isEmpty else { stderr("Microsoft's page listed no checksums; the disc's own contents are checked instead."); return }
            stderr("Checking the Windows disc…")
            guard sums.contains(try FileChecksum.sha256(file).uppercased()) else {
                throw Failure("The download didn't match any checksum on Microsoft's page, so it was deleted. Try again.")
            }
        }
        do { _ = try await download.run(from: url) }
        catch {
            if let refusal = download.refusal, (400...499).contains(refusal) { throw Failure(WindowsDownload.linkExpired) }
            throw error
        }
        return destination
    }
}

/// Installs Windows into a new machine folder: Setup from the disc, then Windows' first start.
@MainActor
final class WindowsInstaller {
    private var machine: Machine
    private let directory: URL
    private let disc: URL
    private let setup: WindowsSetup
    private let store: Store
    private var lastPercent = -1

    /// What the disk holds after each part (measured 2026-12-15), for the progress line.
    private static let copiedBytes = 9.2e9, readyBytes = 11.2e9

    init(machine: Machine, directory: URL, disc: URL, setup: WindowsSetup, store: Store) {
        self.machine = machine; self.directory = directory; self.disc = disc; self.setup = setup; self.store = store
    }

    private func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

    func run() async throws {
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Installing Windows")
        defer { ProcessInfo.processInfo.endActivity(awake) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = try RuntimeLock.take(directory)
        defer { close(lock) }
        try store.save(machine)
        for name in [QEMUCommand.disk, QEMUCommand.firmwareNotes, QEMUCommand.answers, QEMUCommand.serial] { try? FileManager.default.removeItem(at: file(name)) }
        guard FileManager.default.createFile(atPath: file(QEMUCommand.disk).path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw Failure("Cannot create the virtual disk") }
        let disk = try FileHandle(forWritingTo: file(QEMUCommand.disk))
        try disk.truncate(atOffset: UInt64(machine.diskGiB) * 1_073_741_824)
        try disk.close()
        let answers = try FATImage.make(setup.files(drivers: WindowsEngine.drivers(), companion: WindowsCompanionSetup.files()), label: WindowsSetup.diskLabel)
        try answers.write(to: file(QEMUCommand.answers))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(QEMUCommand.answers).path)

        report(0)
        try await part(.install(disc: disc.path), lock: lock, from: 0, to: 70, bytes: (0, Self.copiedBytes), limit: 3600)
        switch note() {
        case .copied: break
        case .failed(let step): throw Failure("Windows Setup stopped while \(step). Try again.")
        default: throw Failure("Windows Setup stopped before it finished. Try again.")
        }
        if setup.account != nil {
            try await part(.firstStart, lock: lock, from: 70, to: 99, bytes: (Self.copiedBytes, Self.readyBytes), limit: 5400)
            switch note() {
            case .ready: break
            case .failed(let step): throw Failure("Windows stopped while \(step). Try again.")
            default: throw Failure("Windows' first start stopped before it finished. Try again.")
            }
        }
        if let said = try? Data(contentsOf: file(QEMUCommand.answers), options: .mappedIfSafe), WindowsCompanionLine.note(in: said) == .added {
            FileManager.default.createFile(atPath: WindowsCompanionSetup.mark(directory).path, contents: nil, attributes: [.posixPermissions: 0o600])
        } else if setup.account != nil { stderr("Windows is ready, but without Sparehost Companion; Settings adds it when a switch needs it.") }
        machine.installed = true
        try store.save(machine)
        for name in [QEMUCommand.answers, QEMUCommand.serial] { try? FileManager.default.removeItem(at: file(name)) }
        report(100)
    }

    /// Runs the machine once, until Windows turns it off. Nothing changing on its disk for 20 minutes means it is stuck.
    private func part(_ mode: QEMUCommand.Mode, lock: Int32, from: Double, to: Double, bytes: (Double, Double), limit: TimeInterval) async throws {
        let engine = try QEMUProcess(machine: machine, directory: directory, mode: mode, sound: false, lock: lock)
        try await engine.start()
        let began = Date()
        var size: Int64 = 0, grewAt = Date(), asked = mode == .firstStart
        while engine.isRunning {
            try await Task.sleep(nanoseconds: 500_000_000)
            if !asked {
                let said = (try? Data(contentsOf: file(QEMUCommand.serial))) ?? Data()
                if said.range(of: Data((WindowsSetup.started + "\r").utf8)) != nil || said.range(of: Data((WindowsSetup.started + "\n").utf8)) != nil {
                    asked = true
                    // The disc waits 5 seconds for "Press any key to boot from CD or DVD".
                    for _ in 0..<16 where engine.isRunning { await engine.press("spc"); try await Task.sleep(nanoseconds: 500_000_000) }
                } else if Date().timeIntervalSince(began) > 180 {
                    await engine.quit()
                    throw Failure("The Windows disc didn't start. Try again, or download it again.")
                }
            }
            let now = Self.allocated(file(QEMUCommand.disk))
            if now != size { size = now; grewAt = Date() }
            let share = min(1, max(0, (Double(now) - bytes.0) / (bytes.1 - bytes.0)))
            report(from + (to - from) * share)
            if Date().timeIntervalSince(grewAt) > 1200 || Date().timeIntervalSince(began) > limit {
                let picture = await Self.screen(engine)
                await engine.quit()
                if let picture { try? picture.write(to: file("setup-stuck.png")) }
                throw Failure("Windows Setup stopped making progress, so Sparehost ended it. Try again.")
            }
        }
        await engine.waitForExit()
        if let error = engine.endError { throw error }
    }

    /// Where it got stuck, for the machine's folder.
    private static func screen(_ engine: QEMUProcess) async -> Data? {
        let link = ScreenLink()
        guard (try? await link.connect(engine.screenPath)) != nil else { return nil }
        defer { link.close() }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        return await link.freshPicture().flatMap { GuestDrive.pngData($0) }
    }

    private func note() -> WindowsSetup.Note {
        (try? Data(contentsOf: file(QEMUCommand.answers), options: .mappedIfSafe)).map(WindowsSetup.note(in:)) ?? .none
    }

    private func report(_ percent: Double) {
        guard Int(percent) > lastPercent else { return }
        lastPercent = Int(percent)
        stderr("Installing Windows: \(lastPercent)%")
    }

    static func allocated(_ url: URL) -> Int64 {
        var info = stat()
        return stat(url.path, &info) == 0 ? Int64(info.st_blocks) * 512 : 0
    }
}
