import AppKit
import CryptoKit
import TerminalMacCore

// `sparehost create NAME --android [--version 14] [--device "Pixel 8"]`: an Android phone or tablet on Google's own Android
// Emulator, with Google Play (update 12). Downloads what is missing from Google first (the emulator, adb and that Android), each
// file checked against Google's list, then makes the phone. The app's New sheet runs the same command in a child process and
// shows its lines as progress; the phone's first start then shows in its tab.
//
// `sparehost adb NAME`: how other tools reach the phone.

extension CLI {
    static let androidOptions: Set<String> = ["version", "device", "display-name", "memory", "disk"]
    static let androidFlags: Set<String> = ["android"]

    func createAndroid(_ input: [String]) async throws {
        let args = try Arguments(input, flags: Self.androidFlags, options: Self.androidOptions)
        let name = try args.machineName()
        let device = try args.options["device"].map { wanted in
            guard let d = AndroidEmulator.device(wanted) else {
                throw Failure("No such device: \(wanted). Devices: \(AndroidEmulator.devices.map(\.name).joined(separator: ", ")).")
            }
            return d
        } ?? AndroidEmulator.devices[0]
        let host = ProcessInfo.processInfo
        let memory = try args.integer("memory", default: AndroidEmulator.memory(hostBytes: host.physicalMemory), range: AndroidEmulator.memoryRange(hostBytes: host.physicalMemory))
        let askedDisk = try args.options["disk"].map { _ in try args.integer("disk", default: 32, range: AndroidEmulator.minimumDiskGiB...256) }
        let directory = try store.directory(name)
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let setupLock = try FileLock(store.root.appendingPathComponent("setup-\(name).lock"))
        defer { withExtendedLifetime(setupLock) {} }
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("machine.json").path) {
            guard let partial = try? store.load(name), partial.isAndroid, !partial.installed else {
                throw Failure("“\(name)” already exists. Choose another name.")
            }
        }

        stderr("Finding Android…")
        let catalog = try await AndroidSDK.catalog()
        let choices = AndroidEmulator.versions(catalog, installed: AndroidSDK.isHere)
        let wanted = args.options["version"]
        guard let version = choices.first(where: { wanted == nil ? $0.api == AndroidEmulator.recommended : ($0.name == wanted || $0.api == wanted) })
                ?? (wanted == nil ? choices.first : nil) else {
            throw Failure("Google has no Android \(wanted ?? "") with Google Play for this Mac. Versions: \(choices.map(\.name).joined(separator: ", ")).")
        }
        guard AndroidSDK.terms(AndroidSDK.needed(version, catalog), catalog).isEmpty else {
            throw Failure("Google's terms for Android aren't agreed yet: in Sparehost, choose New Virtual Machine, then Android, read them and click Agree. Only a person can.")
        }
        let missing = AndroidSDK.missing(version, catalog)
        let bytes = missing.reduce(Int64(0)) { $0 + $1.file.bytes }
        let free = DiskSpace.empty(at: store.root), needs = AndroidEmulator.needs(download: bytes)
        guard free > needs else {
            throw Failure(String(format: "Not enough disk space for an Android phone: it needs %.0f GB, and %.0f GB is free.", Double(needs) / 1e9, Double(free) / 1e9))
        }
        if !missing.isEmpty { try await AndroidSDK.install(missing) }

        guard let fits = AndroidEmulator.diskGiB(freeBytes: DiskSpace.empty(at: store.root)) else {
            throw Failure("Not enough disk space left for the phone itself. Free at least 10 GB and try again; nothing downloads twice.")
        }
        let disk = askedDisk ?? fits
        let folder = AndroidFolder(machine: directory)
        let cores = min(4, max(2, host.activeProcessorCount / 2))
        let scale = max(1, Double(device.density) / 160)
        var machine = Machine(name: name, cpu: cores, memoryGiB: memory, diskGiB: disk, width: Int(Double(device.width) / scale),
                              height: Int(Double(device.height) / scale), displayName: args.options["display-name"],
                              osVersion: version.name, osBuild: version.api, os: .android, device: device.id, deviceName: device.name)
        try folder.write(device: device, version: version, memoryGiB: memory, cores: cores, diskGiB: disk)
        machine.installed = true
        try store.save(machine)
        stderr("Android is ready: \(device.name) on Android \(version.name) in “\(name)”.")
    }

    /// `sparehost adb NAME` says where adb is and what this phone is called; with arguments it runs adb on it.
    func adbCommand(_ input: [String]) async throws {
        guard let name = input.first, !name.hasPrefix("-") else { throw Failure("Usage: sparehost adb NAME [ADB ARGUMENTS…]") }
        try validateName(name)
        guard try store.load(name).isAndroid else { throw Failure("“\(name)” isn't an Android phone.") }
        guard runtimeIsLocked(try store.directory(name)) else { throw Failure("“\(name)” is off. Start it first: sparehost start \(name)") }
        let reply = try await host(name, action: "status")
        guard let serial = reply.values["serial"], let adb = reply.values["adb"] else { throw Failure("“\(name)” doesn't say how to reach it.") }
        let rest = Array(input.dropFirst())
        if rest.isEmpty {
            return try printJSON(["name": name, "state": reply.values["state"] ?? "", "adb": adb, "serial": serial])
        }
        // adb takes this process's place, so its output, its input and its exit code are adb's own.
        var words = ([adb, "-s", serial] + rest).map { strdup($0) } + [nil]
        execv(adb, &words)
        throw Failure("Couldn't run adb: \(String(cString: strerror(errno)))")
    }
}

extension AndroidSDK {
    /// Everything this Android needs, here or not.
    static func needed(_ version: AndroidEmulator.Version, _ catalog: AndroidEmulator.Catalog) -> [AndroidEmulator.Package] {
        [catalog.package("platform-tools"), catalog.package("emulator"), version.package].compactMap { $0 }
    }

    /// Downloads and unpacks Google's packages, one bar for all of them ("Downloading Android: 12% (0.2 / 2.0 GB)"). Each file is
    /// checked against its size and checksum in Google's list before it is unpacked, and a package goes to its place only whole.
    static func install(_ packages: [AndroidEmulator.Package]) async throws {
        let files = FileManager.default
        let work = root.appendingPathComponent(".sparehost")
        try files.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // One at a time: another setup may be getting the same files.
        var lock = try FileLock.attempt(work.appendingPathComponent("lock"))
        if lock == nil { stderr("Waiting for the other setup's download of Android…") }
        while lock == nil {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            lock = try FileLock.attempt(work.appendingPathComponent("lock"))
        }
        defer { withExtendedLifetime(lock) {} }
        let left = packages.filter { !isHere($0) }
        let total = left.reduce(Int64(0)) { $0 + $1.file.bytes }
        var before: Int64 = 0
        for package in left {
            guard AndroidEmulator.isGoogles(package.file.url) else { throw Failure("Google's list names another site, so Sparehost stopped.") }
            let start = before
            let last = PercentBox()
            let download = RestoreDownload(destination: work.appendingPathComponent(package.file.sha1 + ".zip"), label: "Google file", item: "Android file",
                                           prints: false, allows: AndroidEmulator.isGoogles, check: { url in
                guard RestoreDownload.size(url) == package.file.bytes, try sha1(url) == package.file.sha1 else {
                    throw Failure("A file from Google wasn't what its list says, so Sparehost deleted it. Try again.")
                }
            }, onProgress: { done, _ in
                let all = start + done, percent = Int(Double(all) / Double(max(1, total)) * 100)
                guard last.isNew(percent) else { return }
                stderr(String(format: "Downloading Android: %d%% (%.1f / %.1f GB)", percent, Double(all) / 1e9, Double(total) / 1e9))
            })
            let zip = try await download.run(from: package.file.url)
            before += package.file.bytes
            stderr("Installing Android…")
            defer { try? files.removeItem(at: zip) }
            try await unpack(zip, package, in: work)
        }
    }

    private static func unpack(_ zip: URL, _ package: AndroidEmulator.Package, in work: URL) async throws {
        let files = FileManager.default
        let fresh = work.appendingPathComponent("unpack-\(UUID().uuidString)")
        defer { try? files.removeItem(at: fresh) }
        let r = await run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", zip.path, fresh.path], seconds: 900)
        guard r.status == 0 else { throw Failure("Unpacking Android failed. Check the free disk space and try again.") }
        // Google's files hold one folder: "emulator", "platform-tools", "arm64-v8a".
        let top = package.path.split(separator: ";").last.map(String.init) ?? package.path
        let whole = fresh.appendingPathComponent(top), place = folder(package)
        guard files.fileExists(atPath: whole.appendingPathComponent("source.properties").path) else { throw Failure("Google's file didn't hold what it should. Try again later.") }
        try files.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
        if files.fileExists(atPath: place.path) {
            // Something unfinished is there, not a package of Google's: kept beside it, never deleted.
            try files.moveItem(at: place, to: place.deletingLastPathComponent().appendingPathComponent("\(top)-old-\(Int(Date().timeIntervalSince1970))"))
        }
        try files.moveItem(at: whole, to: place)
    }

    private static func sha1(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = Insecure.SHA1()
        while let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private final class PercentBox: @unchecked Sendable {
        private var last = -1
        private let gate = NSLock()
        func isNew(_ percent: Int) -> Bool { gate.lock(); defer { gate.unlock() }; if percent == last { return false }; last = percent; return true }
    }
}
