// `sparehost setup NAME` (1.0.3): makes a virtual Mac ready to use with nobody at it. It installs macOS if the
// virtual Mac is new, starts it with no window, answers Apple's setup screens one by one (FirstSetupRunner, from the
// pictures its screen view holds backstage), then opens Sparehost Companion inside and turns on Make it passwordless
// and Keep it awake. One line per step; a screen it doesn't know stops it with that screen's picture, nothing typed
// blind. Run again, it does only what is missing.
import AppKit
import ImageIO
import TerminalMacCore

extension CLI {
    func setupCommand(_ input: [String]) async throws {
        // Everything but --account goes to `up` when macOS has to be installed first.
        let creation: Set<String> = ["ipsw", "cpus", "memory", "disk", "width", "height", "image-url", "build", "sha1", "display-name"]
        let args = try Arguments(input, flags: ["offline", "fit", "keep-installer"], options: creation.union(["account"]))
        let name = try args.machineName(default: store.defaultName)
        try validateName(name)
        if let machine = try? store.load(name), machine.isIOS { throw Failure("“\(name)” is an iPhone or iPad: there is nothing to set up.") }
        if let machine = try? store.load(name), machine.isAndroid { throw Failure("“\(name)” is an Android phone: there is nothing to set up.") }
        if let machine = try? store.load(name), machine.isUbuntu {
            throw Failure(machine.installed ? "“\(name)” is an Ubuntu machine and already set up: sparehost start \(name)" : "“\(name)” is an unfinished Ubuntu machine: sparehost create \(name) --ubuntu installs it again.")
        }
        if let machine = try? store.load(name), machine.isWindows {
            throw Failure(machine.installed ? "“\(name)” is a Windows machine and already set up: sparehost start \(name)" : "“\(name)” is an unfinished Windows machine: sparehost create \(name) --windows --iso PATH installs it again.")
        }
        let directory = try store.directory(name)
        let lock = try FileLock(store.root.appendingPathComponent("firstsetup-\(name).lock"))
        defer { withExtendedLifetime(lock) {} }

        let exists = FileManager.default.fileExists(atPath: directory.appendingPathComponent("machine.json").path)
        if !exists || (try? store.load(name))?.installed != true {
            say("Installing macOS in “\(name)” first (about 15 minutes)…")
            var upInput = [name, "--install-only"]
            for key in creation { if let value = args.options[key] { upInput += ["--\(key)", value] } }
            for flag in ["offline", "fit", "keep-installer"] where args.flags.contains(flag) { upInput.append("--\(flag)") }
            try await up(upInput)
        }
        let machine = try store.load(name)
        let account = FirstSetup.Values.accountName(args.options["account"] ?? name)
        // The account's full name is the name it was given, else its folder name (never "macOS Tahoe").
        let given = machine.displayName?.trimmingCharacters(in: .whitespaces) ?? ""
        // A setup that stopped after making the account kept its password (SetupPassword): the same one again.
        let kept = SetupPassword(store: store, name: name)
        let saved = kept.read()
        let values = FirstSetup.Values(fullName: given.isEmpty ? name : given, account: account,
                                       password: saved ?? FirstSetup.Values.newPassword())
        let log = SetupLog(directory: directory)

        try await run(["start", name], quietStartup: true)
        say("Started “\(machine.title)” with no window; reading its screen…")

        // Apple's setup screens, answered by their words.
        let screen = SetupScreen(directory: directory, name: name)
        var madeAccount = false
        do {
            let answered = try await FirstSetupRunner.run(values, logIn: saved != nil, io: FirstSetupIO(
                look: { await screen.look() },
                click: { point in try await screen.click(point) },
                key: { key in _ = try await screen.call("key", ["key": key]) },
                type: { text in
                    // Kept before it goes in, so a setup that stops after this can still make it passwordless.
                    if text == values.password, kept.read() == nil { kept.save(text) }
                    _ = try await screen.call("type", ["text": text])
                },
                say: { line in log.write(line); print(line) }))
            madeAccount = answered.contains("mac-account")
        } catch let stuck as FirstSetupStuck {
            let picture = directory.appendingPathComponent("setup-stuck.png")
            if let image = screen.last, let png = SetupScreen.png(image) { try? png.write(to: picture) }
            log.write("stopped: \(stuck.localizedDescription)")
            throw Failure("\(stuck.localizedDescription)\nIts screen: \(picture.path)\nFinish in its window (sparehost show \(name)), then run `sparehost setup \(name)` again.")
        }

        // Inside: Sparehost Companion, then passwordless and awake.
        let exchange = directory.appendingPathComponent("exchange")
        let note: (String) -> Void = { line in log.write(line); print(line) }
        var state: GuestSwitches.State
        // Just after the first login macOS opens its own windows for a while, and one can come to the front while
        // the Companion is being opened (a test VM, 2026-12-12): it waits and tries again, three times in all.
        var tries = 0
        while true {
            tries += 1
            let outcome = await GuestSwitches.ready(exchange, note: note, quitTerminal: true)
            if case .ready(let ready) = outcome { state = ready; break }
            if case .failed(let message) = outcome { throw Failure(message) }
            guard case .notYet(let why) = outcome else { throw Failure("Sparehost Companion isn't running there yet.") }
            guard tries < 3 else {
                throw Failure(Companion.notYet(why, title: machine.title) ?? "Sparehost Companion isn't running there yet.")
            }
            note("… the Companion didn't open yet; trying again in 10 seconds")
            try await Task.sleep(nanoseconds: 10_000_000_000)
        }
        note("✓ Sparehost Companion is running inside")
        if !state.passwordless {
            // The account's password: none, the one setup made (this run or one that stopped), else the person's.
            let ours = madeAccount || saved != nil
            func ask() throws -> String { try GuestSwitches.readSecret("Password of \(machine.title)'s account: ", retry: "sparehost setup \(name)") }
            var password = !state.hasPassword ? "" : ours ? values.password : try ask()
            var result: (GuestSwitches.State, [String])
            do { result = try await GuestSwitches.change(.passwordless, on: true, exchange: exchange, password: password) }
            catch is GuestSwitches.WrongPassword where ours {
                password = try ask()
                result = try await GuestSwitches.change(.passwordless, on: true, exchange: exchange, password: password)
            }
            result.1.forEach(note)
            state = result.0
        }
        if state.passwordless || !state.hasPassword { kept.delete() }
        if !state.awake {
            let (after, steps) = try await GuestSwitches.change(.awake, on: true, exchange: exchange, password: "")
            steps.forEach(note)
            state = after
        }
        // An open Settings window shows the switches as setup left them (it waited while setup ran).
        if MachineLibrary.appIsRunning(store.root) {
            _ = try? await Mailbox(MachineLibrary.appControlURL(store.root)).call(Request(action: "refresh-settings", timeout: 5))
        }
        let done = "\(machine.title) is set up: account \(madeAccount ? account : "made before")"
            + (state.passwordless ? ", no password, logs in by itself" : "") + (state.awake ? ", awake" : "")
        log.write(done)
        print(done)
    }

    private func say(_ line: String) { print(line) }
}

/// The temporary password of an account `sparehost setup` made, from just before it is typed until the virtual Mac is
/// passwordless, then deleted. Never printed or logged. Without it, a setup that stopped after making the account would
/// leave an account nobody knows the password of. It is a file in the virtual Mac's own folder that only this Mac's
/// user can read, not the keychain: a rebuilt or updated Sparehost asked for the login keychain's password to read it
/// back (2026-12-13), and the user would have had to answer that box.
struct SetupPassword {
    let file: URL
    init(store: Store, name: String) {
        file = ((try? store.directory(name)) ?? store.root.appendingPathComponent(name)).appendingPathComponent("setup-password")
    }

    func read() -> String? {
        guard let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8), !text.isEmpty else { return nil }
        return text
    }
    func save(_ password: String) {
        let manager = FileManager.default
        guard manager.createFile(atPath: file.path, contents: Data(password.utf8), attributes: [.posixPermissions: 0o600]) else {
            stderr("setup: couldn't keep the temporary password in \(file.path)")
            return
        }
    }
    func delete() { try? FileManager.default.removeItem(at: file) }
}

/// The setup's lines, also in the virtual Mac's runtime.log ("setup: …"). Never the password: the runner doesn't say it.
private struct SetupLog {
    let directory: URL
    func write(_ line: String) {
        guard let handle = try? FileHandle(forWritingTo: directory.appendingPathComponent("runtime.log")) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data("setup: \(line)\n".utf8))
    }
}

/// The virtual Mac's screen for the runner, through the same requests as an agent's (GuestActions): pictures from its
/// screen view, Sparehost's own clicks and keys.
@MainActor
private final class SetupScreen {
    let directory: URL
    let name: String
    private(set) var last: CGImage?
    private var size = CGSize(width: 1280, height: 800)
    /// For tests of a new macOS: each picture is also kept in this folder.
    private let keep = ProcessInfo.processInfo.environment["SPAREHOST_SETUP_PICTURES"].map { URL(fileURLWithPath: $0) }
    private var kept = 0

    init(directory: URL, name: String) { self.directory = directory; self.name = name }

    @discardableResult
    func call(_ action: String, _ arguments: [String: String] = [:]) async throws -> Reply {
        try await GuestActions.call(Request(action: action, arguments: arguments, timeout: 10), directory: directory, name: name)
    }

    /// nil while there is no picture yet.
    func look() async -> SetupLook? {
        let request = Request(action: "screenshot", timeout: 10)
        let imageName = "image-\(request.id.uuidString).png"
        guard let mailbox = try? Mailbox(directory.appendingPathComponent("exchange")) else { return nil }
        defer { mailbox.remove(imageName) }
        guard let reply = try? await GuestActions.call(request, directory: directory, name: name), reply.values["image"] == imageName,
              let png = try? mailbox.read(imageName, limit: 64 * 1024 * 1024),
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        last = image
        size = CGSize(width: image.width, height: image.height)
        if let keep {
            kept += 1
            try? FileManager.default.createDirectory(at: keep, withIntermediateDirectories: true)
            try? png.write(to: keep.appendingPathComponent(String(format: "%03d.png", kept)))
        }
        let boxes = await Task.detached { ScreenText.read(image) }.value
        return SetupLook(boxes, ticked: { box in Self.ticked(box, in: image) })
    }

    /// Places come from 0 to 1; the picture is in the virtual Mac's points, which clicks take.
    func click(_ point: CGPoint) async throws {
        let x = min(max(Int(point.x * size.width), 0), Int(size.width) - 1)
        let y = min(max(Int(point.y * size.height), 0), Int(size.height) - 1)
        try await call("click", ["x": String(x), "y": String(y)])
    }

    /// A tick box sits just left of its label: filled with the accent colour when ticked, white or grey when not.
    nonisolated static func ticked(_ box: ScreenTextBox, in image: CGImage) -> Bool? {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let line = box.rect.height * height
        let side = max(3, (line * 0.5).rounded())
        let center = CGPoint(x: box.rect.minX * width - line * 1.1, y: box.rect.midY * height)
        let area = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side).integral
        guard area.minX >= 0, area.minY >= 0, area.maxX <= width, area.maxY <= height, let crop = image.cropping(to: area) else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let r = Int(pixel[0]), g = Int(pixel[1]), b = Int(pixel[2])
        let spread = max(r, g, b) - min(r, g, b)
        if spread > 70 { return true }
        if spread < 25 { return false }
        return nil
    }

    nonisolated static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
