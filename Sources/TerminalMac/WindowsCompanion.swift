import Foundation
import AppKit
import TerminalMacCore

// Sparehost Companion for Windows, from this Mac's side: the line to it (a virtual serial port, through QEMU), bringing it
// into a Windows that doesn't have it yet, and what the Settings window and the commands ask of it. Its own side is
// windows-companion/ (the app carries it as text; Windows builds it).

/// The line into one running Windows: a question, an answer, one at a time or several at once.
final class WindowsLine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "sparehost.windows.line")
    private var link: SocketLink?
    private var cutter = LineCutter()
    private var waiting: [String: CheckedContinuation<[String: String], Error>] = [:]
    private var open = false, answered = false

    /// The Companion is there: it has answered since the port was opened. An open port alone isn't enough: the machine's
    /// firmware opens it too, for a moment, at every start (2026-12-17).
    var isOpen: Bool { queue.sync { open && answered && link != nil } }
    func portChanged(open now: Bool) {
        queue.async { [self] in
            open = now; answered = false
            if !now { drop(Failure("Sparehost Companion in Windows stopped answering.")) }
        }
    }

    func connect(_ path: String) {
        queue.sync { link = SocketLink(path: path, queue: queue, onData: { [weak self] in self?.received($0) }) }
    }
    func close() { queue.async { [self] in link?.close(); link = nil; open = false; drop(Failure("The virtual machine stopped")) } }
    private func drop(_ error: Failure) { let all = waiting.values; waiting = [:]; all.forEach { $0.resume(throwing: error) } }

    private func received(_ data: Data) {
        for line in cutter.feed(data) {
            guard let (id, result) = WindowsCompanionLine.answer(line) else { continue }
            answered = true
            waiting.removeValue(forKey: id)?.resume(with: result.mapError { $0 as Error })
        }
    }

    func ask(_ what: String, _ values: [String: String] = [:], timeout: TimeInterval) async throws -> [String: String] {
        let id = UUID().uuidString
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard open, let link else { continuation.resume(throwing: Failure("Sparehost Companion isn't running in Windows.")); return }
                waiting[id] = continuation
                link.send(WindowsCompanionLine.ask(what, values, id: id))
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.waiting.removeValue(forKey: id)?.resume(throwing: Failure("Sparehost Companion in Windows didn't answer in time."))
                }
            }
        }
    }
}

/// Sync clipboard's line into one running Windows, until ClipboardSync takes it: connected from the start, handed over when the
/// first message arrives (the firmware makes noise on it at every start), and connected afresh whenever it ends.
final class WindowsClipboardLine: @unchecked Sendable {
    private let path: String
    private let take: (Int32, @escaping () -> Void) -> Void
    private let queue = DispatchQueue(label: "sparehost.windows.clipboard")
    private var waiting: DispatchSourceRead?
    private var over = false

    /// `take`: gets the connected socket, and what to call once it is done with it.
    init(path: String, take: @escaping (Int32, @escaping () -> Void) -> Void) {
        self.path = path
        self.take = take
        queue.async { [self] in connect() }
    }
    func stop() { queue.async { [self] in over = true; waiting?.cancel() } }

    private func connect(after seconds: Double) { queue.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.connect() } }
    private func connect() {
        guard !over, waiting == nil else { return }
        let fd = SocketLink.connected(to: path)
        guard fd >= 0 else { connect(after: 1); return }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        var ready = false
        source.setEventHandler { [weak self] in
            var bytes = [UInt8](repeating: 0, count: 65536)
            let count = recv(fd, &bytes, 12, MSG_PEEK)
            guard count > 0 else { source.cancel(); return }
            switch WindowsClipboard.start(Data(bytes[0..<count])) {
            case .message: ready = true; source.cancel()
            case .noise: _ = recv(fd, &bytes, bytes.count, 0)
            case .tooShort: source.suspend(); self?.queue.asyncAfter(deadline: .now() + 0.1) { source.resume() }
            }
        }
        source.setCancelHandler { [weak self] in
            guard let self else { Darwin.close(fd); return }
            waiting = nil
            guard ready, !over else { Darwin.close(fd); connect(after: 1); return }
            take(fd) { [weak self] in Darwin.close(fd); self?.connect(after: 0.2) }
        }
        waiting = source
        source.resume()
    }
}

/// Bringing the Companion into a Windows that has none, as a person would: a small disk, the Run box, and Yes to Windows'
/// question. It types only once the Run box has really opened.
@MainActor
enum WindowsCompanionSetup {
    static let notAtDesktop = "Windows isn't at its desktop (it's still starting, locked, signed out, or something covers the screen), so Sparehost typed nothing there. Get it to its desktop, then try again."
    static let image = "companion.img"
    private static let node = "companiondisk", device = "companionusb"

    /// There once the Companion has answered in this machine: from then on it is waited for, never added again.
    static func mark(_ directory: URL) -> URL { directory.appendingPathComponent("companion.added") }
    static func isIn(_ directory: URL) -> Bool { FileManager.default.fileExists(atPath: mark(directory).path) }

    static func files() throws -> [FATImage.File] {
        let folder = try WindowsEngine.folder().appendingPathComponent("companion", isDirectory: true)
        return try WindowsCompanionLine.diskFiles { try Data(contentsOf: folder.appendingPathComponent($0)) }
    }
    static func source() throws -> Data {
        try Data(contentsOf: WindowsEngine.folder().appendingPathComponent("companion/SparehostCompanion.cs"))
    }

    static func run(on runtime: WindowsRuntime, engine: QEMUProcess, line: WindowsLine) async throws {
        if isIn(runtime.directory) {   // Windows is still starting
            for _ in 0..<120 where !line.isOpen && runtime.stateName == "running" { try? await Task.sleep(nanoseconds: 500_000_000) }
        }
        guard !line.isOpen else { return }
        let file = runtime.directory.appendingPathComponent(image)
        let drivers = try WindowsEngine.drivers().filter { $0.path.hasPrefix("vioserial/") }.map { FATImage.File(path: "drivers/" + $0.path, data: $0.data) }
        try? FileManager.default.removeItem(at: file)
        guard FileManager.default.createFile(atPath: file.path, contents: try FATImage.make(files() + drivers, label: WindowsSetup.diskLabel), attributes: [.posixPermissions: 0o600]) else {
            throw Failure("Cannot write Sparehost's disk for Windows.")
        }
        runtime.log("companion: adding it to Windows")
        do {
            try await engine.send("blockdev-add", ["driver": "raw", "node-name": node, "file": ["driver": "file", "filename": image]])
            try await engine.send("device_add", ["driver": "usb-storage", "id": device, "bus": "usb.0", "drive": node, "removable": true])
            try await type(on: runtime, file: file, line: line)
            await unplug(engine, file)
        } catch {
            await unplug(engine, file)
            runtime.log("companion: not added: \(error.localizedDescription)")
            throw error
        }
        runtime.log("companion: running in Windows")
    }

    private static func unplug(_ engine: QEMUProcess, _ file: URL) async {
        _ = try? await engine.send("device_del", ["id": device])
        for _ in 0..<20 {   // Windows lets go of it in a moment
            try? await Task.sleep(nanoseconds: 250_000_000)
            if (try? await engine.send("blockdev-del", ["node-name": node])) != nil { break }
        }
        try? FileManager.default.removeItem(at: file)
    }

    private static func type(on runtime: WindowsRuntime, file: URL, line: WindowsLine) async throws {
        func rest(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func press(_ chord: String) async throws {
            let codes = try WindowsDrive.keys(chord)
            for code in codes { runtime.screen.key(code, down: true); await rest(0.03) }
            for code in codes.reversed() { runtime.screen.key(code, down: false); await rest(0.03) }
        }
        func note() -> WindowsCompanionLine.Note { (try? Data(contentsOf: file, options: .mappedIfSafe)).map(WindowsCompanionLine.note(in:)) ?? .none }
        /// Waits for a note the test accepts; nil when the time is up.
        func wait(_ seconds: Double, _ test: (WindowsCompanionLine.Note) -> Bool) async throws -> WindowsCompanionLine.Note? {
            let until = Date().addingTimeInterval(seconds)
            while Date() < until {
                guard runtime.stateName == "running" else { throw Failure("It is \(runtime.stateName).") }
                let now = note()
                if test(now) { return now }
                await rest(0.5)
            }
            return nil
        }

        await rest(3)                // Windows finds the disk
        try await press("shift")     // wakes a dark display
        await rest(1.5)
        // A Windows still starting changes its screen by itself, which could pass for the Run box: wait until it's still.
        func settled() async -> Bool {
            var last = await picture(runtime, .all), still = 0
            for _ in 0..<60 {
                await rest(1)
                let now = await picture(runtime, .all)
                if let last, let now, DesktopCheck.difference(last, now) < DesktopCheck.stillBelow { still += 1 } else { still = 0 }
                if still == 3 { return true }
                last = now
            }
            return false
        }
        var opened = false, tries = 0
        // A start-up screen is still too, so just after a start it looks again for a while.
        while !opened, tries < 2 || Date().timeIntervalSince(runtime.startedAt) < 120 {
            guard runtime.stateName == "running" else { throw Failure("It is \(runtime.stateName).") }
            guard await settled() else { break }
            if line.isOpen { return }
            if tries > 1 { await rest(3) }
            tries += 1
            let before = await picture(runtime, .corner), above = await picture(runtime, .top)
            try await press("win+r")
            await rest(1.5)
            // The Run box changes the bottom left and nothing above it; a desktop appearing changes everything.
            if let before, let above, let after = await picture(runtime, .corner), let aboveNow = await picture(runtime, .top) {
                opened = DesktopCheck.difference(before, after) > 0.01 && DesktopCheck.difference(above, aboveNow) < 0.01
            }
        }
        guard opened else { throw Failure(notAtDesktop) }
        _ = try await WindowsDrive.run(Request(action: "drive", arguments: ["verb": "type", "text": WindowsCompanionLine.command], timeout: 60), on: runtime)
        try await press("return")

        guard try await wait(20, { $0 != .none }) != nil else { throw Failure(notAtDesktop) }
        // Windows asks "Do you want to allow this app to make changes?": No is chosen, Yes is at its left.
        if note() == .asking {
            await rest(2.5)
            for _ in 0..<2 where note() == .asking {
                try await press("left"); await rest(0.2); try await press("return")
                _ = try await wait(8) { $0 != .asking }
            }
        }
        guard let going = try await wait(60, { $0 != .asking }), going != .refused else {
            throw Failure("Windows asked whether Sparehost may make changes, and the answer wasn't Yes. Try again, and choose Yes in its window if it asks.")
        }
        switch try await wait(180, { if case .failed = $0 { return true }; return $0 == .added }) {
        case .added?: break
        case .failed(let step)?: throw Failure("Windows stopped while \(step). Restart it, then try again.")
        default: throw Failure("Windows took too long to add Sparehost Companion. Restart it, then try again.")
        }
        for _ in 0..<60 { if line.isOpen { return }; await rest(0.5) }
        throw Failure("Sparehost Companion is in Windows but doesn't answer yet. Restart Windows, then try again.")
    }

    /// The screen's parts it looks at: the bottom left is where the Run box opens.
    private enum Part { case all, corner, top }
    /// A small grey copy of it.
    private static func picture(_ runtime: WindowsRuntime, _ part: Part) async -> [UInt8]? {
        guard let picture = await runtime.screen.freshPicture() else { return nil }
        let width = Double(picture.width), height = Double(picture.height)
        switch part {
        case .all: return DesktopCheck.thumbnail(picture)
        case .corner: return picture.cropping(to: CGRect(x: 0, y: height * 0.6, width: width * 0.35, height: height * 0.33)).map(DesktopCheck.thumbnail)
        case .top: return picture.cropping(to: CGRect(x: 0, y: 0, width: width, height: height * 0.55)).map(DesktopCheck.thumbnail)
        }
    }
}

/// What the Settings window and `sparehost set` ask of a running Windows: through the process that runs it (host-control),
/// so both work the same whether it runs in the app or in its own `sparehost start`.
@MainActor
struct WindowsGuest {
    private let directory: URL

    /// nil for a virtual Mac. `exchange`: the machine's exchange folder, as GuestSwitches uses for both.
    init?(_ exchange: URL) {
        directory = exchange.deletingLastPathComponent()
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("machine.json")),
              let machine = try? JSONDecoder().decode(Machine.self, from: data), machine.isWindows else { return nil }
    }

    /// Its Companion has answered before.
    var isIn: Bool { WindowsCompanionSetup.isIn(directory) }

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

    /// nil: the Companion isn't there, or Windows is still starting.
    func state() async -> [String: String]? { try? await call("state", timeout: 10) }

    func ready(note: (String) -> Void) async -> GuestSwitches.Readiness {
        do {
            if await state() == nil {
                note(isIn ? "Waiting for Windows to finish starting…" : "Adding Sparehost Companion to Windows (once). It opens the Run box there and answers Windows' question with Yes: leave its keyboard and mouse alone for a minute…")
                _ = try await call("add", timeout: 400)
            }
            if let values = await state(), Int(values["build"] ?? "") ?? 0 < WindowsCompanionLine.build {
                note("Updating Sparehost Companion inside it…")
                _ = try await call("update", timeout: 120)
            }
            guard let values = await state() else { return .failed("Sparehost Companion in Windows doesn't answer. Restart Windows there.") }
            return .ready(GuestSwitches.State(windows: values))
        } catch { return .failed(error.localizedDescription) }
    }

    func change(_ name: GuestSwitches.Name, on: Bool, password: String, newPassword: String) async throws -> [String: String] {
        try await call(name.rawValue, ["on": String(on), "password": password, "newPassword": newPassword], timeout: 60)
    }
}
