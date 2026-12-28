import Foundation
import TerminalMacCore
import Darwin

// Windows virtual machines run on QEMU, a program of its own inside the app (Contents/Helpers/qemu, built from source by
// qemu/build-qemu.sh). Sparehost starts one for each Windows machine and talks to it over two sockets only this user can
// open: one to control it (QMP: shut down, pause) and one for its screen, keys and mouse (VNC; WindowsScreen.swift).
// Nothing listens on the network.

enum WindowsEngine {
    static var program: URL { appBundle.bundleURL.appendingPathComponent("Contents/Helpers/qemu/bin/qemu-system-aarch64") }
    /// The engine's firmware and drivers inside this copy of Sparehost; a build without them runs macOS only.
    static func folder() throws -> URL {
        let folder = appBundle.bundleURL.appendingPathComponent("Contents/Resources/windows-engine", isDirectory: true)
        guard FileManager.default.isExecutableFile(atPath: program.path), FileManager.default.fileExists(atPath: folder.appendingPathComponent("share").path) else {
            throw Failure("This copy of Sparehost has no Windows engine. Download Sparehost again.")
        }
        return folder
    }
    static var isHere: Bool { (try? folder()) != nil }

    /// The Windows drivers, as files of the answer disk: "NetKVM/netkvm.inf"…
    static func drivers() throws -> [FATImage.File] {
        let root = try folder().appendingPathComponent("drivers", isDirectory: true)
        var files: [FATImage.File] = []
        for group in try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() where !group.hasPrefix(".") {
            let folder = root.appendingPathComponent(group)
            for name in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() where !name.hasPrefix(".") {
                files.append(FATImage.File(path: "\(group)/\(name)", data: try Data(contentsOf: folder.appendingPathComponent(name))))
            }
        }
        guard files.contains(where: { $0.path.hasSuffix(".inf") }) else { throw Failure("This copy of Sparehost is missing its Windows drivers. Download Sparehost again.") }
        return files
    }

    static let firmwareBytes: UInt64 = 64 * 1_048_576

    /// Puts the firmware in the machine's folder: the program fresh at each start (an update may bring a newer one), its
    /// notes (what it boots) only once. Both are 64 MB long and take 3 MB on disk.
    static func prepareFirmware(in directory: URL) throws {
        let share = try folder().appendingPathComponent("share")
        func place(_ source: String, _ name: String) throws {
            let target = directory.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.copyItem(at: share.appendingPathComponent(source), to: target)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            let handle = try FileHandle(forWritingTo: target)
            try handle.truncate(atOffset: firmwareBytes)
            try handle.close()
        }
        try place("firmware-code.bin", QEMUCommand.firmware)
        if !FileManager.default.fileExists(atPath: directory.appendingPathComponent(QEMUCommand.firmwareNotes).path) {
            try place("firmware-vars.bin", QEMUCommand.firmwareNotes)
        }
    }
}

/// A connected Unix socket: reads on its own queue, writes in order on another.
final class SocketLink: @unchecked Sendable {
    private let fd: Int32
    private let reading: DispatchSourceRead
    private let writing = DispatchQueue(label: "sparehost.socket.write")
    private let gate = NSLock()
    private var closed = false

    /// Connects, or nil when nothing listens there (yet). `onData` gets an empty Data when the other side closes.
    init?(path: String, queue: DispatchQueue, onData: @escaping (Data) -> Void) {
        let fd = Self.connected(to: path)
        guard fd >= 0 else { return nil }
        self.fd = fd
        reading = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        var buffer = [UInt8](repeating: 0, count: 1_048_576)
        let source = reading
        reading.setEventHandler {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 { onData(Data(buffer[0..<count])) }
            else if count == 0 || (errno != EINTR && errno != EAGAIN) { source.cancel(); onData(Data()) }
        }
        let writing = self.writing
        reading.setCancelHandler { writing.async { Darwin.close(fd) } }
        reading.resume()
    }

    /// A socket connected to `path`, or -1.
    static func connected(to path: String) -> Int32 {
        guard SocketPath.fits(path) else { return -1 }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { Darwin.close(fd); return -1 }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var room: Int32 = 1_048_576
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &room, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    func send(_ data: Data) {
        guard !data.isEmpty else { return }
        writing.async { [self] in
            gate.lock(); let over = closed; gate.unlock()
            guard !over, !reading.isCancelled else { return }
            data.withUnsafeBytes { bytes in
                var at = 0
                while at < bytes.count {
                    let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: at), bytes.count - at)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { return }
                    at += count
                }
            }
        }
    }

    func close() {
        gate.lock(); let already = closed; closed = true; gate.unlock()
        if !already { reading.cancel() }
    }
    deinit { if !reading.isCancelled { reading.cancel() } }
}

/// One running QEMU: its process, and its control socket. Holds the machine's runtime.lock through the process itself (its
/// standard input is the lock), so nothing else can use the disk for as long as QEMU really runs.
final class QEMUProcess: @unchecked Sendable {
    let directory: URL
    private let process = Process()
    private let sockets: URL
    let screenPath: String
    let linePath: String
    let clipboardPath: String
    private let controlPath: String
    private let queue = DispatchQueue(label: "sparehost.qemu")
    private var link: SocketLink?
    private var cutter = LineCutter()
    private var waiting: [Int: CheckedContinuation<[String: String], Error>] = [:]
    private var nextID = 1
    private var ended = false
    private var exits: [CheckedContinuation<Void, Never>] = []
    /// Why Windows stopped, from QEMU's SHUTDOWN event ("guest-shutdown", "host-qmp-quit"…).
    private(set) var shutdownReason: String?
    /// On QEMU's own queue, once, when the process has ended.
    var onExit: (() -> Void)?
    /// On QEMU's own queue: Sparehost Companion in Windows took its end of the line, or let go of it.
    var onCompanion: ((Bool) -> Void)?
    /// The same for Sync clipboard's line.
    var onClipboard: ((Bool) -> Void)?

    /// `lock`: an open, locked runtime.lock; QEMU gets its own hold of it.
    init(machine: Machine, directory: URL, mode: QEMUCommand.Mode, sound: Bool, microphone: QEMUCommand.Microphone = .off, lock: Int32) throws {
        self.directory = directory
        let engine = try WindowsEngine.folder()
        let short = "sparehost-" + UUID().uuidString.prefix(8)
        var base = FileManager.default.temporaryDirectory.appendingPathComponent(short, isDirectory: true)
        if !SocketPath.fits(base.appendingPathComponent("control").path) { base = URL(fileURLWithPath: "/tmp/\(short)", isDirectory: true) }
        sockets = base
        controlPath = base.appendingPathComponent("control").path
        screenPath = base.appendingPathComponent("screen").path
        linePath = base.appendingPathComponent("line").path
        clipboardPath = base.appendingPathComponent("clip").path
        try WindowsEngine.prepareFirmware(in: directory)
        try FileManager.default.createDirectory(at: sockets, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let command = QEMUCommand(machine: machine, mode: mode, share: engine.appendingPathComponent("share").path,
                                  control: controlPath, screen: screenPath, line: linePath, clipboard: clipboardPath, sound: sound, microphone: microphone)
        process.executableURL = WindowsEngine.program
        process.arguments = command.arguments
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        process.standardInput = FileHandle(fileDescriptor: lock, closeOnDealloc: false)
        let logURL = directory.appendingPathComponent(QEMUCommand.log)
        FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let log = try FileHandle(forWritingTo: logURL)
        process.standardOutput = log
        process.standardError = log
        process.terminationHandler = { [weak self] _ in self?.queue.async { self?.didExit() } }
    }

    var isRunning: Bool { process.isRunning }
    var pid: Int32 { process.processIdentifier }

    /// Runs it and waits until its control socket answers.
    func start() async throws {
        do { try process.run() } catch { clean(); throw Failure("The Windows engine didn't start: \(error.localizedDescription)") }
        for _ in 0..<200 {
            guard process.isRunning else { throw failure() }
            if connect() { _ = try await send("qmp_capabilities"); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        kill()
        throw Failure("The Windows engine didn't answer.")
    }

    private func connect() -> Bool {
        queue.sync {
            guard let made = SocketLink(path: controlPath, queue: queue, onData: { [weak self] in self?.received($0) }) else { return false }
            link = made
            return true
        }
    }

    private func received(_ data: Data) {
        for line in cutter.feed(data) {
            switch QMPMessage.parse(line) {
            case .reply(let id?, let values): waiting.removeValue(forKey: id)?.resume(returning: values)
            case .failure(let id?, let message): waiting.removeValue(forKey: id)?.resume(throwing: Failure(message))
            case .event("SHUTDOWN", let values): shutdownReason = values["reason"]
            case .event("VSERPORT_CHANGE", let values):
                if values["id"] == WindowsCompanionLine.id { onCompanion?(values["open"] == "true") }
                if values["id"] == WindowsClipboard.id { onClipboard?(values["open"] == "true") }
            default: break
            }
        }
    }

    /// One control command ("system_powerdown", "stop", "cont", "quit").
    @discardableResult
    func send(_ name: String, _ arguments: [String: Any] = [:]) async throws -> [String: String] {
        let text = QMPMessage.command(name, arguments, id: 0)   // checked here: the arguments are never sent half-made
        guard text.count > 1 else { throw Failure("Bad engine command") }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !ended, let link else { continuation.resume(throwing: Failure("The virtual machine isn't running")); return }
                let id = nextID
                nextID += 1
                waiting[id] = continuation
                link.send(QMPMessage.command(name, arguments, id: id))
            }
        }
    }

    /// Presses a key by QEMU's name for it, as the firmware and "Press any key" need before the screen is connected.
    func press(_ key: String) async {
        _ = try? await send("send-key", ["keys": [["type": "qcode", "data": key]]])
    }

    /// Cuts the power.
    func quit() async {
        Task { _ = try? await send("quit") }
        for _ in 0..<40 where process.isRunning { try? await Task.sleep(nanoseconds: 50_000_000) }
        if process.isRunning { kill() }
        await waitForExit()
    }
    /// This is Sparehost's own child process, never another one.
    private func kill() { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }

    func waitForExit() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in ended ? continuation.resume() : exits.append(continuation) }
        }
    }

    private func didExit() {
        guard !ended else { return }
        ended = true
        waiting.values.forEach { $0.resume(throwing: Failure("The virtual machine stopped")) }
        waiting = [:]
        link?.close(); link = nil
        clean()
        onExit?(); onExit = nil
        onCompanion = nil; onClipboard = nil
        exits.forEach { $0.resume() }
        exits = []
    }
    private func clean() { try? FileManager.default.removeItem(at: sockets) }

    /// nil when it ended as it should (Windows shut down, or Sparehost turned it off).
    var endError: Failure? { process.isRunning || process.terminationStatus == 0 || shutdownReason != nil ? nil : failure() }

    private func failure() -> Failure {
        let text = (try? String(contentsOf: directory.appendingPathComponent(QEMUCommand.log), encoding: .utf8)) ?? ""
        let last = text.split(separator: "\n").last.map(String.init)?.replacingOccurrences(of: "qemu-system-aarch64: ", with: "")
        return Failure("The Windows engine stopped" + (last.map { ": \($0)" } ?? "."))
    }
}
