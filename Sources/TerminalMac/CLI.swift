import AppKit
import Virtualization
import TerminalMacCore
import Darwin

@MainActor
final class CLI {
    let store = Store()
    var guest: GuestRuntime?
    var executableURL: URL {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .standardizedFileURL.resolvingSymlinksInPath()
    }
    var toolsURL: URL {
        executableURL
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/guest-tools")
    }
    func run(_ input: [String], quietStartup: Bool = false) async throws {
        let command = input.first ?? (Bundle.main.bundleIdentifier == "dev.terminal-mac.guest" ? "guest" : (isatty(STDIN_FILENO) == 1 ? "up" : "help"))
        let tail = Array(input.dropFirst())
        switch command {
        case "help", "--help", "-h": print(Self.help)
        case "--version", "version": print("sparehost \(appBundle.object(forInfoDictionaryKey: "SparehostVersion") as? String ?? "dev") (terminal-mac \(appVersion) base)")
        case "up": try await up(tail)
        case "setup": try await setupCommand(tail)
        case "doctor":
            _ = try Arguments(tail)
            try printJSON(["architecture": "arm64", "virtualizationSupported": String(VZVirtualMachine.isSupported),
                           "macOS": ProcessInfo.processInfo.operatingSystemVersionString, "dataDirectory": store.root.path,
                           "guestToolsBundled": String(FileManager.default.fileExists(atPath: toolsURL.appendingPathComponent("TerminalMacGuest.app").path))])
        case "image":
            let args = try Arguments(tail, options: ["output"])
            guard args.positionals.isEmpty else { throw Failure("Usage: sparehost image [--output /path/to/restore.ipsw]") }
            let image = try await VZMacOSRestoreImage.latestSupported
            guard let output = args.options["output"] else {
                try printJSON(["url": image.url.absoluteString, "build": image.buildVersion, "version": "\(image.operatingSystemVersion.majorVersion).\(image.operatingSystemVersion.minorVersion).\(image.operatingSystemVersion.patchVersion)"])
                return
            }
            let destination = URL(fileURLWithPath: (output as NSString).expandingTildeInPath)
            guard !FileManager.default.fileExists(atPath: destination.path) else { throw Failure("Output already exists; it will not be overwritten") }
            stderr("Downloading macOS from Apple. Restore images are several gigabytes; this may take a while…")
            let (temporary, response) = try await URLSession.shared.download(from: image.url)
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("Apple restore-image download failed") }
            try FileManager.default.moveItem(at: temporary, to: destination)
            print(destination.path)
        case "create" where tail.contains("--windows"): try await createWindows(tail)
        case "create" where tail.contains("--ios"): try await createIOS(tail)
        case "create" where tail.contains("--android"): try await createAndroid(tail)
        case "create" where tail.contains("--ubuntu"): try await createUbuntu(tail)
        case "adb": try await adbCommand(tail)
        case "create":
            let args = try Arguments(tail, flags: ["offline", "standard", "fit"], options: ["ipsw", "cpus", "memory", "disk", "width", "height", "display-name"])
            try await VirtualMachines.create(args, store: store)
        case "ls", "list":
            _ = try Arguments(tail)
            let directory = store.root.appendingPathComponent("machines")
            let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            let machines = urls.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { try? store.load($0.lastPathComponent) }
            // Each with the space it takes on disk (its disk image is sparse: this is what it really uses).
            var list: [Any] = []
            for machine in machines {
                guard var entry = try JSONSerialization.jsonObject(with: JSONEncoder().encode(machine)) as? [String: Any] else { continue }
                entry["os"] = machine.guest.rawValue
                if let folder = try? store.directory(machine.name) { entry["spaceUsedBytes"] = DiskSpace.used(folder: folder) }
                list.append(entry)
            }
            print(String(decoding: try JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
        case "start":
            let args = try Arguments(tail, flags: ["window"])
            let name = try args.machineName(default: store.defaultName)
            let machine = try store.load(name)
            if !machine.installed, runtimeIsLocked(try store.directory(machine.name)) { throw Self.settingUp(machine.name) }
            guard machine.installed else { throw Failure("Installation did not complete. See the VM directory and README recovery instructions.") }
            let directory = try store.directory(name)
            let show = args.flags.contains("window")
            if !runtimeIsLocked(directory), MachineLibrary.appIsRunning(store.root) {
                // the app is open, so the virtual Mac starts there, in a tab (app-control/).
                let reply = try await Mailbox(MachineLibrary.appControlURL(store.root))
                    .call(Request(action: "open", arguments: ["name": name, "start": "true", "show": String(show)], timeout: 60))
                if !quietStartup { try printJSON(reply.values) }
                return
            }
            if runtimeIsLocked(directory) {
                if args.flags.contains("window") { _ = try await host(name, action: "show") }
                if !quietStartup { try printJSON(["name": name, "state": "already-running"]) }; return
            }
            guard machine.guest != .macOS || FileManager.default.fileExists(atPath: toolsURL.appendingPathComponent("TerminalMacGuest.app").path) else { throw Failure("Guest tools are missing. Build Sparehost with ./build.sh and open dist.noindex/Sparehost.app.") }
            let log = directory.appendingPathComponent("runtime.log")
            if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
            let logHandle = try FileHandle(forWritingTo: log)
            try logHandle.seekToEnd()
            defer { try? logHandle.close() }
            let process = Process()
            process.executableURL = executableURL
            process.arguments = ["__run", name]
            var environment = ProcessInfo.processInfo.environment; environment["SPAREHOST_HOME"] = store.root.path
            process.environment = environment
            process.standardOutput = logHandle; process.standardError = logHandle; process.standardInput = FileHandle.nullDevice
            try process.run()
            // A host mailbox responds only after VZ has booted successfully.
            _ = try Mailbox(directory.appendingPathComponent("host-control"), create: true)
            do {
                // Raising its storage comes first, and can take a minute.
                let storage = MachineStorage(directory: directory, guest: machine.guest)
                while [.macOS, .windows, .ubuntu].contains(machine.guest), process.isRunning, storage.isPending((try? store.load(name)) ?? machine) { try await Task.sleep(nanoseconds: 250_000_000) }
                let reply = try await host(name, action: "status", timeout: 30)
                if show { _ = try? await host(name, action: "show") }
                if !quietStartup { try printJSON(reply.values) }
            } catch {
                throw Failure("VM did not become ready: \(error.localizedDescription). Details: \(log.path)")
            }
        case "__run":
            let args = try Arguments(tail, flags: ["window"])
            let name = try args.machineName(default: store.defaultName)
            let machine = try store.load(name)
            guard machine.installed else { throw Failure("VM installation is incomplete") }
            // One virtual Mac, no window until `sparehost show`; the process ends when it stops (MachineLibrary).
            MachineLibrary.shared.configure(store: store, tools: toolsURL, isApp: false)
            MachineLibrary.shared.reload()
            try await MachineLibrary.shared.start(name)
            if args.flags.contains("window") { SparehostApp.shared.open(name, start: false, show: true) }
            // Keep the app event loop and runtime alive until guest shutdown.
            while true { try await Task.sleep(nanoseconds: 1_000_000_000) }
        case "status", "show", "hide", "pause", "resume", "stop":
            let args = try Arguments(tail, flags: command == "stop" ? ["force"] : [])
            let name = try args.machineName(default: store.defaultName)
            _ = try store.load(name)
            if command == "status", !runtimeIsLocked(try store.directory(name)) {
                try printJSON(["name": name, "state": "stopped"]); return
            }
            let reply = try await host(name, action: command, arguments: ["force": String(args.flags.contains("force"))])
            try printJSON(reply.values)
        case "display":
            let args = try Arguments(tail, flags: ["hidpi", "standard"])
            let name = try args.machineName(default: store.defaultName)
            var machine = try store.load(name)
            guard machine.guest == .macOS else { throw Failure("display is only for a virtual Mac; this machine's screen is \(machine.width)×\(machine.height).") }
            guard args.flags.count == 1 else { throw Failure("Usage: sparehost display [NAME] --hidpi|--standard") }
            guard !runtimeIsLocked(try store.directory(name)) else { throw Failure("Stop the VM first: sparehost stop \(name). The display mode applies at the next boot.") }
            machine.scale = args.flags.contains("hidpi") ? 2 : 1
            try store.save(machine)
            try printJSON(["name": name, "display": "\(machine.width)×\(machine.height) points at \(machine.displayScale)x"])
        case "action": try await action(tail)
        case "settings": try await settingsCommand(tail)
        case "set": try await setCommand(tail)
        case "updates": try await updatesCommand(tail)
        case "installers": try await installersCommand(tail)
        case "mcp":
            let args = try Arguments(tail, flags: ["config"])
            let name = try args.machineName(default: store.defaultName)
            if args.flags.contains("config") {
                // Point clients at the launcher, not the versioned bundle, so upgrades keep working.
                let server: [String: Any] = ["command": launcherPath, "args": name == "default" ? ["mcp"] : ["mcp", name]]
                let data = try JSONSerialization.data(withJSONObject: ["mcpServers": ["sparehost": server]], options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                print(String(decoding: data, as: UTF8.self)); return
            }
            try await AgentServer(store: store, name: name).run()
        case "skills":
            let args = try Arguments(tail, options: ["dir"])
            guard let skill = bundledSkill else { throw Failure("This build has no bundled skill. Rebuild Sparehost with build.sh.") }
            switch args.positionals {
            case ["get"], []: print(try String(contentsOf: skill, encoding: .utf8), terminator: "")
            case ["path"]: print(skill.path)
            case ["install"]:
                let root = args.options["dir"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/skills")
                let destination = root.appendingPathComponent("terminal-mac/SKILL.md")
                if let existing = try? String(contentsOf: destination, encoding: .utf8), !existing.contains("\nname: terminal-mac\n") {
                    throw Failure("Refusing to replace a different skill at \(destination.path)")
                }
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(contentsOf: skill).write(to: destination, options: .atomic)
                try printJSON(["installed": destination.path])
            default: throw Failure("Usage: sparehost skills [get|path|install [--dir ~/.claude/skills]]")
            }
        case "view":
            let args = try Arguments(tail, flags: ["read-only"], options: ["protocol"])
            let name = try args.machineName(default: store.defaultName)
            let machine = try store.load(name)
            guard machine.guest == .macOS else { throw Failure("The terminal view is only for a virtual Mac. sparehost show \(name) opens its window; sparehost action \(name) screenshot takes a picture.") }
            guard runtimeIsLocked(try store.directory(name)) else { throw Failure("VM '\(name)' is stopped. Start it with: sparehost start \(name)") }
            let viewer = try TerminalViewer(directory: store.directory(name), machine: machine, graphics: args.options["protocol"], readOnly: args.flags.contains("read-only"))
            try await viewer.run()
        case "guest":
            let args = try Arguments(tail, flags: ["check"], options: ["exchange"])
            guard args.positionals.isEmpty else { throw Failure("Usage: sparehost guest [--check] [--exchange PATH]") }
            try GuestGuard.requireVirtualMac()
            if args.flags.contains("check") { print("virtual-mac"); return }
            if try await GuestBootstrap.installAndRelaunchIfNeeded() { return }
            let exchange = URL(fileURLWithPath: args.options["exchange"] ?? "/Volumes/My Shared Files/control")
            guest = try GuestRuntime(exchange: exchange)
            guest!.start()
            while true { try await Task.sleep(nanoseconds: 1_000_000_000) }
        default: throw Failure("Unknown command: \(command). Run sparehost help.")
        }
    }
    func host(_ name: String, action: String, arguments: [String: String] = [:], timeout: Double = 5) async throws -> Reply {
        let line = try store.directory(name).appendingPathComponent("host-control")
        guard FileManager.default.fileExists(atPath: line.path) else { throw Self.settingUp(name) }
        return try await Mailbox(line).call(Request(action: action, arguments: arguments, timeout: timeout))
    }
    static func settingUp(_ name: String) -> Failure { Failure("“\(name)” is still being set up. Try again once it has started for the first time.") }
    func action(_ input: [String]) async throws {
        let args = try Arguments(input, flags: ["double"], options: ["x", "y", "x2", "y2", "dx", "dy", "text", "key", "button", "count", "output", "timeout"])
        let actions: Set<String> = ["status", "screenshot", "snapshot", "click", "move", "drag", "scroll", "type", "key"]
        var positions = args.positionals
        let name: String
        if let first = positions.first, actions.contains(first) { name = store.defaultName }
        else { guard !positions.isEmpty else { throw Failure("Usage: sparehost action [NAME] screenshot|click|type|key|scroll|status") }; name = positions.removeFirst() }
        try validateName(name)
        _ = try store.load(name)
        guard !positions.isEmpty, actions.contains(positions[0]) else { throw Failure("Unknown or missing guest action") }
        let verb = positions.removeFirst()
        var parameters = args.options
        parameters.removeValue(forKey: "output"); parameters.removeValue(forKey: "timeout")
        if verb == "type", !positions.isEmpty { parameters["text"] = positions.joined(separator: " "); positions.removeAll() }
        if verb == "key", positions.count == 1 { parameters["key"] = positions.removeFirst() }
        if ["click", "move"].contains(verb), positions.count == 2 { parameters["x"] = positions.removeFirst(); parameters["y"] = positions.removeFirst() }
        if verb == "drag", positions.count == 4 {
            for key in ["x", "y", "x2", "y2"] { parameters[key] = positions.removeFirst() }
        }
        guard positions.isEmpty else { throw Failure("Unexpected action arguments") }
        if args.flags.contains("double") { parameters["double"] = "true" }
        let timeout = try args.integer("timeout", default: 15, range: 1...120)
        let exchange = try store.directory(name).appendingPathComponent("exchange")
        guard FileManager.default.fileExists(atPath: exchange.path) else { throw Self.settingUp(name) }
        let mailbox = try Mailbox(exchange)
        let wait = args.options["timeout"] == nil && verb == "type" ? GuestActions.typingTime(parameters["text"] ?? "") : Double(timeout)
        let request = Request(action: verb, arguments: parameters, timeout: wait)
        let imageName = "image-\(request.id.uuidString).png"
        defer { mailbox.remove(imageName) }
        let reply = try await GuestActions.call(request, store: store, name: name)   // 2.0: Sparehost drives it directly
        var values = reply.values
        if verb == "screenshot" || verb == "snapshot" {
            guard values["image"] == imageName, let png = try mailbox.read(imageName, limit: 32 * 1024 * 1024) else { throw Failure("Invalid guest image response") }
            let output = URL(fileURLWithPath: ((args.options["output"] ?? "terminal-mac-\(name).png") as NSString).expandingTildeInPath)
            try png.write(to: output, options: .atomic)
            values["image"] = output.path
        }
        try printJSON(values)
    }
    /// The agent skill shipped inside the app bundle, so its instructions match this version.
    /// Development builds outside a bundle fall back to the repository copy.
    var bundledSkill: URL? {
        let bundled = executableURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/skills/sparehost/SKILL.md")
        if FileManager.default.fileExists(atPath: bundled.path) { return bundled }
        var directory = executableURL.deletingLastPathComponent()
        for _ in 0..<6 {
            let candidate = directory.appendingPathComponent("skills/sparehost/SKILL.md")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            directory.deleteLastPathComponent()
        }
        return nil
    }
    /// How the user invoked us, before symlinks: the installer's stable launcher.
    var launcherPath: String {
        let invoked = CommandLine.arguments[0]
        if invoked.contains("/") { return URL(fileURLWithPath: invoked).standardizedFileURL.path }
        for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            let candidate = "\(directory)/\(invoked)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return executableURL.path
    }
    func runtimeIsLocked(_ directory: URL) -> Bool { Self.isRunning(directory) }
    static func isRunning(_ directory: URL) -> Bool {
        let fd = open(directory.appendingPathComponent("runtime.lock").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return true
    }
    static let help = """
    sparehost (Sparehost) — separate macOS, Windows and Ubuntu desktops, and phones, for computer-use agents
    Based on terminal-mac 0.2.0 by Govijr (MIT licence)

    up [NAME]                   Download, install, boot and open your virtual Mac
      [--ipsw PATH]             Optional existing image; otherwise downloaded from Apple
      [--no-view | --detach]    Wait for readiness without viewing, or just boot
      [--plan] [--timeout 1800] Preview steps without changes; setup wait in seconds
    setup [NAME]                Install if new, then answer macOS's setup screens with no window,
      [--account NAME]          open Sparehost Companion, make it passwordless and keep it awake
    sparehost                     Runs up in an interactive terminal

    image [--output PATH]         Find or download Apple's latest supported IPSW
    create [NAME] --ipsw PATH     Install a new virtual Mac (default name: default)
      [--cpus 4 --memory 4 --disk 64 --width 1280 --height 800 --offline]
      [--standard]                1x display; new VMs default to sharp 2x HiDPI
    create NAME --ios [--version 26.5] [--device "iPhone 17"]
                                Make an iPhone or iPad from this Mac's Xcode
    create NAME --android [--version 14] [--device "Pixel 8"]
                                Make an Android phone with Google Play, from Google's emulator
      [--display-name NAME --memory 3 --disk 16]  (agree to Google's terms in the app first)
    adb NAME [ARGUMENTS…]       A running Android phone's adb path and device id as JSON;
                                with arguments, runs adb on it (adb NAME shell input tap 10 20)
    create NAME --ubuntu [--version 26.04]
                                Install Ubuntu Desktop with no window, from Canonical's own disk
      [--display-name NAME --cpus 4 --memory 4 --disk 64 --width 1440 --height 900]
      [--image PATH]            Use a cloud image (.img) you already have
      [--keep-installer]        Keep the downloaded disk for the next one
    create NAME --windows --iso PATH | --iso-url URL
                                Install Windows 11 for Arm64 with no window (your own licence);
      [--sha256 HASH]           the disc is Microsoft's, from their Windows 11 Arm64 download page
      [--display-name NAME --cpus 4 --memory 8 --disk 64 --width 1440 --height 900 --offline]
      [--manual]                Leave Windows' first questions to you
      [--keep-installer]        Keep the downloaded disc for the next one
    display [NAME] --hidpi|--standard  Switch a stopped VM between 2x and 1x
    start [NAME] [--window]       Boot in the background; show setup window if requested
    view [NAME] [--read-only]     Live terminal desktop (Ghostty, Kitty, iTerm2)
      [--protocol kitty|iterm]    Ctrl+G opens Mac shortcuts; Ctrl+] exits
    show|hide [NAME]             Show or hide the native VM window
    status|pause|resume [NAME]   Manage the VM
    stop [NAME] [--force]        Request guest shutdown (or immediately power off)
    ls                          List VMs as JSON, each with its os (macos, windows, ios, android, ubuntu)
    doctor                      Check host support and bundled guest tools

    action [NAME] status
    action [NAME] screenshot [--output PATH]
    action [NAME] click X Y [--button right] [--double]
    action [NAME] move X Y
    action [NAME] drag X Y X2 Y2
    action [NAME] type 'text'
    action [NAME] key cmd+space    (Windows: win, win+r, ctrl+alt+delete; phones: home, lock;
                                Android also back, recents)
    action [NAME] scroll --dy -300 [--dx 0 --x 640 --y 400]

    settings [NAME]             Sparehost's settings, or one virtual machine's, as JSON
    set NAME SETTING on|off     A virtual Mac's: clipboard, sound, microphone, camera, passwordless, unlocked, awake;
                                screen sharp|standard (while it's off); while it runs: mute (its microphone, live)
                                and share-camera (this Mac's camera, live).
                                A Windows machine has clipboard, sound, microphone, passwordless and awake
                                An Ubuntu machine has clipboard, sound, microphone, passwordless and awake
                                An Android phone has clipboard (text), sound, microphone and camera
    set NAME memory GB          A desktop's or an Android phone's memory, such as 8; applies the next time it starts
    set NAME storage GB         A machine's storage, such as 96: only up, and its files stay. Applies the next time
                                it starts. An Android phone's can go up once
    set SETTING on|off          Sparehost's: toolbar-in-full-screen, ask-before-closing-tab,
                                check-updates, install-updates
    updates [--check]           Version and update settings; --check checks now (app open)
    installers [delete BUILD --yes]  Kept installers; delete frees the space for good

    mcp [NAME]                  MCP server (stdio) with computer-use tools for agents:
                                claude mcp add terminal-mac -- terminal-mac mcp
      [--config]                Print an mcpServers entry for Cursor, VS Code, Codex…
    skills get|path|install     The agent skill for this version; install copies it
      [--dir ~/.claude/skills]  into an agent's skills folder

    Actions go straight to the virtual machine; nothing needs to be installed inside it.
    SPAREHOST_HOME overrides the host data directory.
    """
}

/// The app bundle around the running executable. Bundle.main cannot find it when the CLI is
/// started through the installer's symlink, so versions would fall back to a guess.
let appBundle: Bundle = {
    let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).standardizedFileURL.resolvingSymlinksInPath()
    return Bundle(url: executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) ?? Bundle.main
}()
/// terminal-mac's version this app began from (its own version is SparehostVersion / CFBundleShortVersionString).
var appVersion: String { "0.2.0" }

func printJSON(_ value: [String: String]) throws {
    let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}
