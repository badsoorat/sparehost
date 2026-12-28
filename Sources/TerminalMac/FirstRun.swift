import AppKit
import Virtualization
import TerminalMacCore
import CryptoKit

extension CLI {
    func up(_ input: [String]) async throws {
        // --image-url/--build/--sha1 install a version picked in New Virtual Mac (an Apple download only),
        // --display-name names its tab, --fit raises --memory/--cpus to the image's minimum instead of refusing.
        // --keep-installer keeps the downloaded macOS installer after setup (else it is deleted).
        let args = try Arguments(input, flags: ["plan", "no-view", "detach", "offline", "install-only", "fit", "keep-installer"],
                                 options: ["ipsw", "cpus", "memory", "disk", "width", "height", "timeout", "protocol", "image-url", "build", "sha1", "display-name"])
        let name = try args.machineName(default: store.defaultName)
        let directory = try store.directory(name)
        let existing = FileManager.default.fileExists(atPath: directory.appendingPathComponent("machine.json").path) ? try store.load(name) : nil
        if existing?.isIOS == true {
            throw Failure("“\(name)” is an iPhone or iPad: sparehost start \(name) runs it.")
        }
        if existing?.isAndroid == true { throw Failure("“\(name)” is an Android phone: sparehost start \(name) runs it.") }
        if existing?.isUbuntu == true {
            throw Failure("“\(name)” is an Ubuntu machine: sparehost start \(name) runs it" + (existing?.installed == true ? "." : ", once sparehost create \(name) --ubuntu has installed it."))
        }
        guard existing?.isWindows != true else {
            throw Failure("“\(name)” is a Windows machine: sparehost start \(name) runs it" + (existing?.installed == true ? "." : ", once sparehost create \(name) --windows --iso PATH has installed it."))
        }
        let plan = SetupPlan(name: name, machine: existing, hasLocalImage: args.options["ipsw"] != nil)
        if args.flags.contains("plan") {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(plan), as: UTF8.self)); return
        }
        // Fail before any download or disk creation if host/package support is missing.
        guard VZVirtualMachine.isSupported else { throw Failure("This Mac cannot start a virtual Mac. It needs a Mac with Apple silicon and a signed Sparehost build.") }
        guard FileManager.default.fileExists(atPath: toolsURL.appendingPathComponent("TerminalMacGuest.app").path) else { throw Failure("The installation is incomplete: bundled guest tools are missing. Reinstall the terminal-mac package.") }
        let timeout = try args.integer("timeout", default: 1800, range: 1...7200)
        // Validate resource input before starting a potentially large download.
        _ = try args.integer("cpus", default: 4, range: 1...VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        _ = try args.integer("memory", default: 4, range: 1...Int(VZVirtualMachineConfiguration.maximumAllowedMemorySize / 1_073_741_824))
        _ = try args.integer("disk", default: 64, range: 32...2048)
        _ = try args.integer("width", default: 1280, range: 800...3840)
        _ = try args.integer("height", default: 800, range: 600...2160)
        if let graphics = args.options["protocol"], !["kitty", "iterm"].contains(graphics) { throw Failure("--protocol must be kitty or iterm") }
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var setupLock: FileLock? = try FileLock(store.root.appendingPathComponent("setup-\(name).lock"))
        defer { withExtendedLifetime(setupLock) {} }
        // Re-read after acquiring the installation lock.
        let machine = FileManager.default.fileExists(atPath: directory.appendingPathComponent("machine.json").path) ? try store.load(name) : nil
        if machine?.installed != true {
            guard !runtimeIsLocked(directory) else { throw Failure("An incomplete VM is running. Stop it before retrying installation.") }
            let image: URL
            if let local = args.options["ipsw"] { image = URL(fileURLWithPath: (local as NSString).expandingTildeInPath) }
            else if let address = args.options["image-url"], let url = URL(string: address), let build = args.options["build"] {
                image = try await cachedRestoreImage(url: url, build: build, sha1: args.options["sha1"])
            }
            else { image = try await cachedRestoreImage() }
            var createInput = [name, "--ipsw", image.path]
            for key in ["cpus", "memory", "disk", "width", "height", "display-name"] {
                if let value = args.options[key] { createInput += ["--\(key)", value] }
            }
            if args.flags.contains("offline") { createInput += ["--offline"] }
            if args.flags.contains("fit") { createInput += ["--fit"] }
            try await VirtualMachines.create(Arguments(createInput, flags: ["offline", "fit"], options: ["ipsw", "cpus", "memory", "disk", "width", "height", "display-name"]), store: store, retryIncomplete: true)
            // macOS is installed: the installer Sparehost downloaded goes, unless the user chose to keep it. A file the
            // user picked (--ipsw) is theirs and stays.
            let cache = InstallerCache(root: store.root)
            if args.options["ipsw"] == nil, !args.flags.contains("keep-installer"), otherSetupRunning(than: name) {
                // Another virtual Mac is being set up and may be installing from this same file.
                stderr("Kept the macOS installer for now: another virtual machine is being set up. Sparehost ▸ Settings ▸ General ▸ Installers can delete it.")
            } else if args.options["ipsw"] == nil, !args.flags.contains("keep-installer"),
               image.deletingLastPathComponent().resolvingSymlinksInPath().path == cache.folder.resolvingSymlinksInPath().path,
               let item = cache.items().first(where: { $0.file.lastPathComponent == image.lastPathComponent }) {
                do {
                    try cache.remove(item)
                    stderr("Deleted the macOS installer (\(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))); it was only needed to install.")
                } catch { stderr("Couldn't delete the macOS installer: \(error.localizedDescription)") }
            } else if args.options["ipsw"] == nil {
                stderr("Kept the macOS installer. Sparehost ▸ Settings ▸ General ▸ Installers can delete it.")
            }
        } else if !Set(args.options.keys).intersection(["ipsw", "cpus", "memory", "disk", "width", "height", "image-url", "build", "sha1", "display-name"]).isEmpty || args.flags.contains("offline") {
            throw Failure("This VM already exists. Creation options only apply to a new VM; run sparehost up \(name) without them.")
        }
        // the setup window runs only the download and install here, then starts the VM in its own process.
        if args.flags.contains("install-only") { stderr("macOS is installed in '\(name)'."); return }
        try await run(["start", name], quietStartup: true)
        let lifecycle = try await host(name, action: "status", timeout: 30)
        if lifecycle.values["state"] == "paused" { _ = try await host(name, action: "resume") }
        setupLock = nil
        if args.flags.contains("detach") {
            stderr("VM started. Run 'sparehost up \(name)' to finish setup or open its desktop.")
            try printJSON(["name": name, "state": "started", "setup": "not-checked"])
            return
        }
        let mailbox = try Mailbox(directory.appendingPathComponent("exchange"))
        var values = try? await mailbox.call(Request(action: "status", timeout: 2)).values
        var readiness = GuestReadiness(values)
        var showedSetup = false
        // After first-time setup, the terminal viewer handles a guest at its login screen itself.
        let inline = !args.flags.contains("no-view") && (TerminalViewer.supportsCurrentTerminal || args.options["protocol"] != nil)
        if readiness != .ready, inline, FileManager.default.fileExists(atPath: TerminalViewer.readyMarker(directory).path) {
            try await TerminalViewer(directory: directory, machine: store.load(name), graphics: args.options["protocol"], readOnly: false).run()
            return
        }
        if readiness != .ready {
            _ = try await host(name, action: "show")
            showedSetup = true
            stderr("""
            Finish first-time setup in the virtual Mac window:
              1. Complete macOS setup and sign in to its desktop.
              2. Open Finder → /Volumes/My Shared Files/tools → TerminalMacGuest.app.
                 It installs itself in the guest and registers for future guest logins.
              3. Use its two buttons to allow Screen Recording and Accessibility.
            Waiting for the virtual Mac to be ready. You can rerun this command later.
            """)
        }
        let deadline = Date().addingTimeInterval(Double(timeout))
        var lastReadiness = readiness
        while readiness != .ready && Date() < deadline {
            try Task.checkCancellation()
            values = try? await mailbox.call(Request(action: "status", timeout: 2)).values
            readiness = GuestReadiness(values)
            if readiness != lastReadiness && readiness != .ready {
                stderr(readiness == .permissions ? "Guest helper connected. Waiting for its privacy approvals…" : "Waiting for the guest helper…")
                lastReadiness = readiness
            }
            if readiness != .ready { try await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        guard readiness == .ready else { throw Failure("Setup is still pending. The VM is running; rerun 'sparehost up \(name)' when ready.") }
        stderr("Your virtual Mac is ready.")
        FileManager.default.createFile(atPath: TerminalViewer.readyMarker(directory).path, contents: nil, attributes: [.posixPermissions: 0o600])
        if args.flags.contains("no-view") {
            if showedSetup { _ = try await host(name, action: "hide") }
            try printJSON(values ?? [:]); return
        }
        if !TerminalViewer.supportsCurrentTerminal && args.options["protocol"] == nil {
            _ = try await host(name, action: "show")
            stderr("Opened the native desktop. For inline viewing use Ghostty, Kitty or iTerm2. Agent actions work from this terminal.")
            return
        }
        if showedSetup { _ = try await host(name, action: "hide") }
        try await TerminalViewer(directory: directory, machine: store.load(name), graphics: args.options["protocol"], readOnly: false).run()
    }

    /// A version picked in New Virtual Mac: downloaded from Apple's own servers only, its checksum checked when the list
    /// gave one, then opened by Apple's framework to make sure this Mac can run it. A bad file is deleted.
    private func cachedRestoreImage(url: URL, build: String, sha1: String?) async throws -> URL {
        guard RestoreCatalog.isAppleDownload(url) else { throw Failure("Sparehost only downloads macOS from Apple's own servers.") }
        guard build.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else { throw Failure("Unexpected macOS build name") }
        let cache = store.root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = try await downloadLock(build: build)
        defer { withExtendedLifetime(lock) {} }
        let destination = cache.appendingPathComponent("macOS-\(build).ipsw")
        if FileManager.default.fileExists(atPath: destination.path) {
            if let cached = try? await VZMacOSRestoreImage.image(from: destination), cached.buildVersion == build, cached.mostFeaturefulSupportedConfiguration != nil {
                stderr("Using the cached macOS restore image."); return destination
            }
            stderr("The cached restore image is invalid; downloading a fresh copy.")
            try FileManager.default.removeItem(at: destination)
        }
        stderr("Downloading macOS \(build) from Apple…")
        let result = try await RestoreDownload(destination: destination).run(from: url)
        if let sha1, !sha1.isEmpty {
            stderr("Checking the download…")
            guard try FileChecksum.sha1(result) == sha1.lowercased() else {
                try? FileManager.default.removeItem(at: result)
                throw Failure("The download didn't match Apple's checksum, so it was deleted. Try again.")
            }
        }
        let verified = try await VZMacOSRestoreImage.image(from: result)
        guard verified.buildVersion == build, verified.mostFeaturefulSupportedConfiguration != nil else {
            let version = verified.operatingSystemVersion
            try? FileManager.default.removeItem(at: result)
            throw Failure("This Mac can't run macOS \(version.majorVersion).\(version.minorVersion). The download was deleted.")
        }
        return result
    }

    /// One download per macOS build at a time (two tabs can set up at once). A second setup of the same macOS waits
    /// for the first one's download, then uses the finished file.
    private func downloadLock(build: String) async throws -> FileLock {
        let url = InstallerCache(root: store.root).downloadLock(build: build)
        var waiting = false
        while true {
            if let lock = try FileLock.attempt(url) { return lock }
            if !waiting { stderr("Waiting for the other setup's download of this macOS…"); waiting = true }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    /// True while another `up` holds its setup lock (each setup holds `setup-<name>.lock` until it ends).
    func otherSetupRunning(than name: String) -> Bool {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: store.root.path) else { return false }
        return files.contains { file in
            guard file.hasPrefix("setup-"), file.hasSuffix(".lock"), file != "setup-\(name).lock" else { return false }
            let fd = open(store.root.appendingPathComponent(file).path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
            return true
        }
    }

    private func cachedRestoreImage() async throws -> URL {
        let cache = store.root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        stderr("Checking Apple's compatible macOS restore image…")
        let image = try await VZMacOSRestoreImage.latestSupported
        guard image.buildVersion.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil,
              image.url.scheme == "https" else { throw Failure("Unexpected Apple restore-image metadata") }
        let lock = try await downloadLock(build: image.buildVersion)
        defer { withExtendedLifetime(lock) {} }
        let destination = cache.appendingPathComponent("macOS-\(image.buildVersion).ipsw")
        if FileManager.default.fileExists(atPath: destination.path) {
            if let cached = try? await VZMacOSRestoreImage.image(from: destination), cached.buildVersion == image.buildVersion, cached.mostFeaturefulSupportedConfiguration != nil {
                stderr("Using the cached macOS restore image."); return destination
            }
            stderr("The cached restore image is invalid; downloading a fresh copy.")
            try FileManager.default.removeItem(at: destination)
        }
        stderr("First run downloads macOS directly from Apple (several GB), then installs it locally. Future launches reuse this VM.")
        let download = RestoreDownload(destination: destination)
        let result = try await download.run(from: image.url)
        let verified = try await VZMacOSRestoreImage.image(from: result)
        guard verified.buildVersion == image.buildVersion, verified.mostFeaturefulSupportedConfiguration != nil else { throw Failure("Downloaded restore image is not compatible with this Mac") }
        return result
    }
}

/// SHA-1 of a large file, read in 8 MB pieces (a restore image is 14-17 GB). Only to compare with the checksum Apple's
/// download list gives; Apple's framework still checks the image itself.
enum FileChecksum {
    static func sha1(_ url: URL) throws -> String { try sum(url, Insecure.SHA1()) }
    static func sha256(_ url: URL) throws -> String { try sum(url, SHA256()) }

    private static func sum<H: HashFunction>(_ url: URL, _ empty: H) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = empty
        while let chunk = try handle.read(upToCount: 8 * 1024 * 1024), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
