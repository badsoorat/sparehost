// Camera (1.1.5): Sparehost's half (CameraLink.swift in TerminalMacCore says the whole plan).
//
// Set Up Camera in a virtual Mac's settings (CameraSetup, at the end of this file) turns its Camera on, live: a second
// listener on its direct line, no restart (only one started with no sound device needs one: OBS doesn't start there,
// test 2.0). The set-up belongs to the process that runs the virtual Mac, so it goes on with the settings closed, and
// a virtual Mac shut down in the middle carries on at its next start. Sparehost then:
//   - gets OBS once for all virtual Macs (ObsSupply: downloaded from OBS's GitHub release, checked by size, checksum
//     and signature, kept in <data>/obs) and puts a copy in the virtual Mac's shared folder for Sparehost Companion;
//   - tells the companion, which installs and opens OBS;
//   - allows OBS's camera extension inside the virtual Mac with its own clicks (MachineRuntime.approveCamera), when
//     macOS asks;
//   - while "Share camera" is on (the toolbar's camera button, or `sparehost set NAME share-camera on`), reads this
//     Mac's camera (MacCamera) and sends each picture to the companion. Off at every start: this Mac's camera, and its
//     light, are on only while someone asked for it.
import AppKit
import AVFoundation
import CoreImage
import CryptoKit
import Darwin
import Virtualization
import TerminalMacCore

// MARK: - macOS's yes for this Mac's camera

/// Like the microphone (Microphone.swift): macOS asks once whether Sparehost may use the camera, at the first Share
/// camera (or when Camera is turned on in a virtual Mac's settings). The answer stays with Sparehost across updates.
@MainActor
enum CameraAccess {
    enum State { case allowed, notAsked, refused }

    static var state: State {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .allowed
        case .notDetermined: return .notAsked
        default: return .refused
        }
    }

    /// Asks macOS if it hasn't been asked, and waits at most `seconds` for the answer.
    static func settle(limit seconds: Double = 600) async {
        guard state == .notAsked else { return }
        stderr("Asking macOS whether Sparehost may use the camera (for the virtual Macs' Camera).")
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let once = Once()
            AVCaptureDevice.requestAccess(for: .video) { granted in
                once.run { stderr("Camera for Sparehost: \(granted ? "allowed" : "not allowed")."); done.resume() }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                once.run { stderr("No answer about the camera within \(Int(seconds)) s."); done.resume() }
            }
        }
    }

    /// System Settings ▸ Privacy & Security ▸ Camera.
    static let privacyPage = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!

    /// Tests only (SPAREHOST_CAMERA_TEST=pattern): a moving test picture made by Sparehost instead of this Mac's camera,
    /// so a test copy needs no camera and asks macOS nothing.
    nonisolated static var testPattern: Bool { ProcessInfo.processInfo.environment["SPAREHOST_CAMERA_TEST"] == "pattern" }
}

// MARK: - This Mac's camera, read once for every virtual Mac that shares it

/// One capture session for the whole process, on while at least one virtual Mac shares the camera: each picture is
/// made a JPEG once (1280 × 720 at most, about 30 a second) and handed to every sink. Nothing is kept or written.
final class MacCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let shared = MacCamera()

    private let lock = NSLock()
    private var sinks: [UUID: (Data) -> Void] = [:]
    private var lastProblem: String?
    private var lastFrame = Date.distantPast
    private let queue = DispatchQueue(label: "sparehost.camera.capture")
    private var session: AVCaptureSession?
    private var pattern: DispatchSourceTimer?
    private var patternFrame = 0
    private let context = CIContext(options: [.cacheIntermediates: false])

    /// Why there's no picture (no camera, not allowed), as last found; nil while it works or is off.
    var problem: String? { lock.lock(); defer { lock.unlock() }; return lastProblem }
    /// Whether a picture came in the last two seconds.
    var flowing: Bool { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(lastFrame) < 2 }

    func add(_ sink: @escaping (Data) -> Void) -> UUID {
        let id = UUID()
        lock.lock(); sinks[id] = sink; let first = sinks.count == 1; lock.unlock()
        if first { queue.async { self.start() } }
        return id
    }

    func remove(_ id: UUID) {
        lock.lock(); sinks[id] = nil; let none = sinks.isEmpty; lock.unlock()
        if none { queue.async { self.stop() } }
    }

    private func setProblem(_ text: String?) { lock.lock(); lastProblem = text; lock.unlock() }

    private func start() {
        guard session == nil, pattern == nil else { return }
        lock.lock(); let wanted = !sinks.isEmpty; lock.unlock()
        guard wanted else { return }
        if CameraAccess.testPattern { startPattern(); return }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            setProblem("macOS doesn't let Sparehost use this Mac's camera. Allow it in System Settings ▸ Privacy & Security ▸ Camera, on the Mac.")
            return
        }
        guard let device = AVCaptureDevice.default(for: .video) else { setProblem("This Mac has no camera Sparehost can use."); return }
        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = session.canSetSessionPreset(.hd1280x720) ? .hd1280x720 : .high
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            session.commitConfiguration()
            setProblem("\(device.localizedName) couldn't be opened (another app may hold it).")
            return
        }
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { session.commitConfiguration(); setProblem("This Mac's camera gave no picture."); return }
        session.addOutput(output)
        session.commitConfiguration()
        session.startRunning()
        self.session = session
        setProblem(nil)
        stderr("camera: this Mac's camera is on (\(device.localizedName)) for the virtual Macs that share it")
    }

    private func stop() {
        lock.lock(); let wanted = !sinks.isEmpty; lock.unlock()
        guard !wanted else { return }
        if let session { session.stopRunning(); self.session = nil; stderr("camera: this Mac's camera is off") }
        pattern?.cancel(); pattern = nil
        setProblem(nil)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var image = CIImage(cvPixelBuffer: pixels)
        let scale = min(1, 1280 / image.extent.width, 720 / image.extent.height)
        if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = context.jpegRepresentation(of: image, colorSpace: space,
                                                    options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.7])
        else { return }
        deliver(jpeg)
    }

    private func deliver(_ jpeg: Data) {
        lock.lock(); lastFrame = Date(); let all = Array(sinks.values); lock.unlock()
        all.forEach { $0(jpeg) }
    }

    /// The test picture: a slowly changing colour, a square crossing it every 4 s, and the time to the millisecond,
    /// 30 a second (the same picture as test 2.0's stand-in camera).
    private func startPattern() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33))
        timer.setEventHandler { [weak self] in
            guard let self, let jpeg = Self.patternPicture(self.patternFrame) else { return }
            self.patternFrame += 1
            self.deliver(jpeg)
        }
        timer.resume()
        pattern = timer
        setProblem(nil)
        stderr("camera: sending Sparehost's test picture (SPAREHOST_CAMERA_TEST=pattern), not this Mac's camera")
    }

    static func patternPicture(_ frame: Int) -> Data? {
        let width = 1280, height = 720
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let t = Date().timeIntervalSince1970
        let hue = CGFloat(t.truncatingRemainder(dividingBy: 20) / 20)
        let background = NSColor(hue: hue, saturation: 0.45, brightness: 0.55, alpha: 1).usingColorSpace(.sRGB)!
        context.setFillColor(background.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let x = CGFloat(t.truncatingRemainder(dividingBy: 4) / 4) * CGFloat(width - 160)
        context.setFillColor(CGColor(red: 1, green: 0.85, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: x, y: 280, width: 160, height: 160))
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss.SSS"
        for (text, y, size) in [("Sparehost camera test", 600, 44.0), ("sent from the Mac \(formatter.string(from: Date()))", 120, 36.0),
                                ("frame \(frame)", 60, 28.0)] as [(String, Int, Double)] {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil), .foregroundColor: CGColor(gray: 1, alpha: 1)]))
            context.textPosition = CGPoint(x: 60, y: y)
            CTLineDraw(line, context)
        }
        guard let image = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        CGImageDestinationFinalize(destination)
        return out as Data
    }
}

// MARK: - One virtual Mac's camera line

/// The camera's direct line to Sparehost Companion in one virtual Mac (CameraLink's messages), and what it said last.
@MainActor
final class CameraBridge: NSObject, VZVirtioSocketListenerDelegate {
    let name: String
    private let log: (String) -> Void
    private var listener: VZVirtioSocketListener?
    private weak var device: VZVirtioSocketDevice?
    private var line: Line?
    private let frames = FrameSender()
    private var timer: Timer?
    private var lastPing = Date.distantPast
    private var sentCamera: [String: String] = [:]
    private var sink: UUID?
    /// Share camera: this Mac's camera goes to the virtual Mac. Off at every start.
    private(set) var share = false
    /// Where OBS is in its shared folder, once Sparehost has put it there ("" before).
    var obsPath = "" { didSet { sendCamera() } }
    /// The companion's last state message (CameraLink.ObsState, ExtensionState, live, inUse, hasPassword, problem).
    private(set) var guest: [String: String] = [:]
    /// Called when anything here changes (the toolbar and the settings follow it).
    var onChange: (() -> Void)?

    init(device: VZVirtioSocketDevice, name: String, log: @escaping (String) -> Void) {
        self.name = name
        self.log = log
        super.init()
        let listener = VZVirtioSocketListener()
        listener.delegate = self
        device.setSocketListener(listener, forPort: CameraLink.port)
        self.listener = listener
        self.device = device
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// Whether Sparehost Companion is on the line now.
    var connected: Bool {
        guard let line, line.isOpen else { return false }
        return Date().timeIntervalSince(line.lastHeard) < 3.5
    }
    var extensionState: ExtensionState { ExtensionState(rawValue: guest["extension"] ?? "") ?? .missing }
    var obsState: CameraLink.ObsState? { guest["obs"].flatMap(CameraLink.ObsState.init(rawValue:)) }
    var live: Bool { guest["live"] == "true" }
    /// OBS reads the picture and macOS inside lists its camera.
    var picture: Bool { guest["picture"] == "true" }

    /// The virtual Mac has stopped.
    func stop() { end()?.close() }

    /// The camera was turned off while the virtual Mac runs: the companion closes OBS, and nothing listens any more.
    func turnOff() {
        guard let line = end() else { return }
        Task.detached {
            line.sendAndWait(["t": "off"])      // the companion closes the line itself
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            line.close()
        }
    }

    private func end() -> Line? {
        setShare(false)
        onChange = nil
        timer?.invalidate(); timer = nil
        let open = line
        line = nil
        frames.setLine(nil)
        if listener != nil { device?.removeSocketListener(forPort: CameraLink.port) }
        listener = nil
        return open
    }

    /// Try Again: the companion forgets what went wrong and starts over from where it was.
    func retry() {
        guest["problem"] = nil
        line?.send(["t": "retry"])
    }

    func setShare(_ on: Bool) {
        guard on != share else { return }
        share = on
        if on {
            let frames = self.frames
            sink = MacCamera.shared.add { jpeg in frames.send(jpeg) }
        } else if let sink {
            MacCamera.shared.remove(sink)
            self.sink = nil
        }
        log("camera: Share camera \(on ? "on" : "off")")
        sendCamera()
        onChange?()
    }

    /// What the picture in the virtual Mac says while no camera picture comes: a title line, then what to do.
    var note: String {
        if !share { return "Camera off\nTo show this Mac's camera here, click the camera button in Sparehost's toolbar." }
        if !CameraAccess.testPattern {
            switch CameraAccess.state {
            case .refused: return "No camera\nmacOS doesn't let Sparehost use this Mac's camera. Allow it on the Mac in System Settings ▸ Privacy & Security ▸ Camera."
            case .notAsked: return "Waiting for this Mac's camera\nmacOS is asking on the Mac whether Sparehost may use the camera."
            case .allowed: break
            }
        }
        if let problem = MacCamera.shared.problem { return "No camera\n\(problem)" }
        return "Starting this Mac's camera…\n"
    }

    nonisolated func listener(_ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
                              from socketDevice: VZVirtioSocketDevice) -> Bool {
        MainActor.assumeIsolated {
            guard self.listener != nil else { return false }
            attach(fd: connection.fileDescriptor, close: { connection.close() })
            return true
        }
    }

    private func attach(fd: Int32, close: @escaping () -> Void) {
        line?.close()
        let made = Line(fd: fd, closeSocket: close, onMessage: { [weak self] message in
            MainActor.assumeIsolated { self?.receive(message) }
        }, onClose: { [weak self] in
            MainActor.assumeIsolated { self?.closed() }
        })
        line = made
        frames.setLine(made)
        sentCamera = [:]
        log("camera: Sparehost Companion is on the camera line")
        sendCamera()
        onChange?()
    }

    private func closed() {
        guard let line, !line.isOpen else { return }
        self.line = nil
        frames.setLine(nil)
        log("camera: Sparehost Companion left the camera line")
        onChange?()
    }

    private func receive(_ message: [String: Any]) {
        switch message["t"] as? String {
        case "hello":
            log("camera: Sparehost Companion build \(message["build"] as? Int ?? 0)")
        case "state":
            var state: [String: String] = [:]
            for (key, value) in message where key != "t" { if let text = value as? String { state[key] = text } }
            if state != guest {
                let before = guest
                guest = state
                for key in ["obs", "extension", "live", "picture", "inUse", "problem"] where before[key] != state[key] {
                    log("camera: inside, \(key) = \(state[key] ?? "–")")
                }
                onChange?()
            }
        default:
            break
        }
    }

    private func tick() {
        guard let line, line.isOpen else { return }
        let now = Date()
        if now.timeIntervalSince(lastPing) >= 1 { lastPing = now; line.send(["t": "ping"]) }
        if now.timeIntervalSince(line.lastHeard) > 10 { log("camera: nothing heard on the camera line for 10 s; closing it"); line.close(); return }
        sendCamera()      // the note follows the camera's state (asked, refused, flowing)
    }

    /// Asks the companion to open System Settings at Camera Extensions (OBS's switch). false when not connected.
    @discardableResult
    func openExtensionSettings() -> Bool {
        guard let line, line.isOpen else { return false }
        line.send(["t": "settings"])
        return true
    }

    private func sendCamera() {
        guard let line, line.isOpen else { return }
        let now: [String: String] = ["share": String(share), "obs": obsPath, "note": note]
        guard now != sentCamera else { return }
        sentCamera = now
        line.send(["t": "camera", "share": share, "obs": obsPath, "note": note])
    }
}

/// Sends frames one at a time: while one is being written, newer ones are dropped, so a slow line never piles them up.
final class FrameSender: @unchecked Sendable {
    private let lock = NSLock()
    private var line: Line?
    private var busy = false
    private let queue = DispatchQueue(label: "sparehost.camera.send")

    func setLine(_ new: Line?) { lock.lock(); line = new; lock.unlock() }

    func send(_ jpeg: Data) {
        lock.lock()
        guard !busy, let line, line.isOpen else { lock.unlock(); return }
        busy = true
        lock.unlock()
        queue.async { [self] in
            line.sendAndWait(["t": "frame", "jpeg": jpeg])
            lock.lock(); busy = false; lock.unlock()
        }
    }
}

// MARK: - OBS, once for every virtual Mac

/// OBS Studio for the virtual Macs: its disk image, downloaded once (CameraLink's pinned version) into <data>/obs and
/// checked before use: size, SHA-256, and OBS.app inside signed by its Developer ID (Wizards of OBS LLC). A file next to
/// it records the check. Each virtual Mac gets a copy in its shared folder (a clone: no extra space on APFS), which its
/// companion opens and installs from; the copy goes once OBS is installed inside.
@MainActor
enum ObsSupply {
    static func folder(_ root: URL) -> URL { root.appendingPathComponent("obs", isDirectory: true) }
    static func image(_ root: URL) -> URL { folder(root).appendingPathComponent(CameraLink.obsFileName) }
    static func checkedMark(_ root: URL) -> URL { folder(root).appendingPathComponent(CameraLink.obsFileName + ".checked") }

    static func version(of app: URL) -> String? {
        (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any])?["CFBundleShortVersionString"] as? String
    }
    static func isReady(_ root: URL) -> Bool {
        fileSize(image(root)) == CameraLink.obsBytes
            && (try? String(contentsOf: checkedMark(root), encoding: .utf8))?.contains(CameraLink.obsSHA256) == true
    }

    /// The download, for the bar in the settings: bytes so far and in all; `checking` once they are all here.
    private(set) static var got: Int64 = 0
    private(set) static var total = CameraLink.obsBytes
    private(set) static var checking = false
    private static var job: Task<URL, Error>?
    private static var download: RestoreDownload?
    /// Which virtual Macs wait for it: the download stops when the last of them no longer wants it.
    private static var waiting: [UUID: String] = [:]

    /// Where OBS comes from. SPAREHOST_OBS_URL is for tests only (another server for the same file: its size, checksum
    /// and signature are checked all the same).
    private static var source: URL {
        ProcessInfo.processInfo.environment["SPAREHOST_OBS_URL"].flatMap(URL.init(string:)) ?? CameraLink.obsURL
    }

    /// OBS's checked disk image; downloads and checks it first when needed (one job, however many ask).
    /// CancellationError when the person stopped it.
    static func ensure(root: URL, for name: String, log: @escaping (String) -> Void) async throws -> URL {
        let token = UUID()
        waiting[token] = name
        defer { waiting[token] = nil }
        while waiting[token] != nil {
            if isReady(root) { return image(root) }
            let running: Task<URL, Error>
            if let job { running = job } else {
                running = Task { @MainActor () throws -> URL in
                    defer { job = nil; download = nil; checking = false; got = 0; CameraSetup.moved() }
                    return try await fetch(root: root, log: log)
                }
                job = running
            }
            // Stopped for another, and asked for again here meanwhile: it starts over.
            do { return try await running.value } catch is CancellationError { continue }
        }
        throw CancellationError()
    }

    /// Stop: this virtual Mac no longer waits for OBS.
    static func giveUp(_ name: String) {
        for (token, waiter) in waiting where waiter == name { waiting[token] = nil }
        if waiting.isEmpty { download?.stop() }
    }

    private static func fetch(root: URL, log: @escaping (String) -> Void) async throws -> URL {
        let folder = folder(root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dmg = image(root)
        try? FileManager.default.removeItem(at: checkedMark(root))
        if fileSize(dmg) != CameraLink.obsBytes {
            try? FileManager.default.removeItem(at: dmg)
            log("camera: downloading OBS \(CameraLink.obsVersion) (\(CameraLink.obsBytes / 1_000_000) MB) from OBS's release on GitHub")
            let download = RestoreDownload(destination: dmg, label: "OBS", item: "OBS disk image", endsWithProcess: false, quietLimit: 30) { now, all in
                DispatchQueue.main.async { MainActor.assumeIsolated { got = now; total = all; CameraSetup.moved() } }
            }
            self.download = download
            do { _ = try await download.run(from: source) }
            catch where !(error is CancellationError) {
                if let network = download.networkError {
                    log("camera: the download stopped: \(network.localizedDescription) (\(network.code.rawValue))")
                    throw Failure(CameraDownload.problem(network.code))
                }
                throw error
            }
        }
        checking = true
        CameraSetup.moved()
        let file = dmg
        let digest = await Task.detached { sha256(file) }.value
        guard fileSize(dmg) == CameraLink.obsBytes, digest == CameraLink.obsSHA256 else {
            try? FileManager.default.removeItem(at: dmg)
            throw Failure("The OBS download didn't match OBS's published checksum, so it was deleted. Try again later.")
        }
        // Open the disk image where no one sees it (no Finder window, nothing on the desktop), check OBS.app, close it.
        let mount = FileManager.default.temporaryDirectory.appendingPathComponent("sparehost-obs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let attach = await run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, dmg.path])
        guard attach.status == 0 else { throw Failure("OBS's disk image didn't open: \(attach.output)") }
        defer {
            let path = mount.path
            Task.detached { _ = await run("/usr/bin/hdiutil", ["detach", path, "-force"]); try? FileManager.default.removeItem(atPath: path) }
        }
        let inside = mount.appendingPathComponent("OBS.app")
        let requirement = "anchor apple generic and certificate leaf[subject.OU] = \"\(CameraLink.obsTeam)\""
        let signed = await run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R=\(requirement)", inside.path])
        guard signed.status == 0 else { throw Failure("OBS.app isn't signed by OBS's developer (\(signed.output)); not used.") }
        guard version(of: inside) == CameraLink.obsVersion else { throw Failure("The disk image holds another OBS version; not used.") }
        guard !waiting.isEmpty else { throw CancellationError() }
        try "OBS \(CameraLink.obsVersion), SHA-256 \(CameraLink.obsSHA256), signed by \(CameraLink.obsTeam), checked \(Date())\n"
            .write(to: checkedMark(root), atomically: true, encoding: .utf8)
        log("camera: OBS \(CameraLink.obsVersion) checked (size, checksum, Developer ID \(CameraLink.obsTeam)) and kept in \(folder.lastPathComponent)/")
        return dmg
    }

    /// A copy of OBS's disk image in the virtual Mac's shared folder (exchange/obs/OBS.dmg); its path as the virtual Mac
    /// sees it.
    static func drop(_ image: URL, into exchange: URL) throws -> String {
        let folder = exchange.appendingPathComponent(CameraLink.dropFolder)
        let target = folder.appendingPathComponent(CameraLink.dropFile)
        if fileSize(target) == CameraLink.obsBytes { return CameraLink.guestDrop }
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if clonefile(image.path, target.path, 0) != 0 { try FileManager.default.copyItem(at: image, to: target) }
        return CameraLink.guestDrop
    }

    /// Once OBS is installed inside, the copy goes (the virtual Mac's card would otherwise count its 210 MB).
    static func removeDrop(from exchange: URL) {
        try? FileManager.default.removeItem(at: exchange.appendingPathComponent(CameraLink.dropFolder))
    }

    nonisolated static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? -1
    }

    nonisolated static func sha256(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try? handle.read(upToCount: 4 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func run(_ tool: String, _ arguments: [String]) async -> (status: Int32, output: String) {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe; process.standardError = pipe
            do { try process.run() } catch { return (Int32(-1), error.localizedDescription) }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }.value
    }
}

// MARK: - The virtual Mac's camera, from its start

extension MachineRuntime {
    private var dataRoot: URL { directory.deletingLastPathComponent().deletingLastPathComponent() }
    private var cameraFinished: Bool { CameraSetup.finished(machine.name) }

    /// Turns its Camera on or off while it runs (Set Up Camera, Turn On, Try Again; Stop, Turn Off).
    func setCamera(_ on: Bool) {
        hasCamera = on
        guard on else {
            cameraApproval?.cancel(); cameraApproval = nil; cameraApprovalTried = false
            cameraOpener?.cancel(); cameraOpener = nil
            cameraFetch = nil
            ObsSupply.giveUp(machine.name)
            // While OBS is being copied in from the shared folder its file stays: taken away then, macOS inside kept
            // looking for it and every later set-up failed ("No such file or directory", a copy of vm2, 2026-12-15).
            // The copy ends by itself, and the file goes when the virtual Mac stops (finish).
            let copying = camera?.obsState == .copying
            camera?.turnOff(); camera = nil
            if !copying { ObsSupply.removeDrop(from: exchange) }
            cameraProblem = nil; cameraTurn = nil
            log("camera: turned off")
            return
        }
        cameraProblem = nil
        cameraApprovalTried = cameraApproval != nil
        guard vm.state == .running || vm.state == .paused else { return }     // start() does it in a moment
        if let camera { camera.retry(); bringObs(camera); openCompanion(camera); cameraChanged() } else { startCamera() }
    }

    /// At the start of a virtual Mac whose Camera is on, and when it is turned on while it runs: the line, OBS for it,
    /// Sparehost Companion, then the yes.
    func startCamera() {
        guard hasCamera, camera == nil else { return }
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
            log("camera: this virtual Mac started without Sparehost's direct line; restart it once for its camera"); return
        }
        cameraDownloads = !ObsSupply.isReady(dataRoot)
        guard hasSpeakers else {
            log("camera: it started without speakers (Sound off), and OBS needs them; it needs one restart")
            cameraTurn = .restart
            if cameraDownloads { bringObs(nil) }     // so the restart finds OBS here
            return
        }
        let bridge = CameraBridge(device: device, name: machine.name, log: log)
        bridge.onChange = { [weak self] in self?.cameraChanged() }
        camera = bridge
        // Set up before: OBS is inside it already, so nothing is fetched unless its companion says otherwise
        // (cameraChanged).
        if !cameraFinished { bringObs(bridge) }
        openCompanion(bridge)
    }

    /// OBS's checked disk image into its shared folder, downloaded first when this Mac doesn't have it.
    private func bringObs(_ bridge: CameraBridge?) {
        guard bridge?.obsPath.isEmpty ?? true, cameraFetch == nil else { return }
        let id = UUID()
        cameraFetch = id
        let root = dataRoot
        let name = machine.name
        let exchange = self.exchange
        Task { @MainActor [weak self] in
            defer { if self?.cameraFetch == id { self?.cameraFetch = nil } }
            do {
                let image = try await ObsSupply.ensure(root: root, for: name, log: { [weak self] in self?.log($0) })
                guard let self, self.cameraFetch == id, let bridge, self.camera === bridge else { return }
                bridge.obsPath = try ObsSupply.drop(image, into: exchange)
            } catch is CancellationError {
                self?.log("camera: the download of OBS was stopped")
            } catch {
                guard let self, self.cameraFetch == id else { return }
                self.cameraProblem = error.localizedDescription
                self.log("camera: \(error.localizedDescription)")
            }
        }
    }

    /// Sparehost Companion opens at every login once it was opened; a virtual Mac that never had it gets it opened (or
    /// updated) once it shows its desktop. A virtual Mac that just started gets a minute to open it by itself.
    private func openCompanion(_ bridge: CameraBridge) {
        cameraOpener?.cancel()
        let exchange = self.exchange
        cameraOpener = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.camera === bridge, Date().timeIntervalSince(self.startedAt) < 60, !bridge.connected {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            for _ in 0..<360 {
                guard let self, !Task.isCancelled, self.camera === bridge, !self.stopping else { return }
                if bridge.connected { return }
                switch await GuestSwitches.ready(exchange, note: { [weak self] in self?.log("camera: \($0)") }) {
                case .ready:
                    if self.cameraTurn == .login { self.cameraTurn = nil }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                case .notYet(.loginScreen):
                    guard self.camera === bridge, !bridge.connected else { return }
                    if self.cameraTurn == nil { self.cameraTurn = .login }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                case .notYet: try? await Task.sleep(nanoseconds: 10_000_000_000)
                case .failed(let why):
                    guard self.camera === bridge, !bridge.connected else { return }
                    self.log("camera: \(why)")
                    if !self.cameraFinished { self.cameraProblem = why; return }
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                }
            }
        }
    }

    private func cameraChanged() {
        guard let camera else { return }
        if camera.connected, cameraTurn == .login { cameraTurn = nil }
        if let obs = camera.obsState, obs == .installed || obs == .running { ObsSupply.removeDrop(from: exchange) }
        // Set up before, and OBS is gone from inside it (or Sparehost uses a newer one now).
        if cameraFinished, camera.obsState == .missing { bringObs(camera) }
        // As soon as OBS runs without its camera allowed: the clicks wait for macOS's box (it reads the screen), so they
        // don't depend on how `systemextensionsctl list` words "waiting for user".
        if camera.extensionState != .enabled, camera.obsState == .running, cameraApproval == nil, !cameraApprovalTried {
            approveCamera()
        }
        if camera.extensionState == .enabled, cameraTurn == .password || cameraTurn == .covered { cameraTurn = nil }
        if camera.live, camera.picture { cameraProblem = nil }
        if camera.live, camera.picture, !cameraFinished {
            log("camera: set up (OBS Virtual Camera is on, and it shows Sparehost's picture)")
            CameraSetup.setFinished(machine.name)
        }
        NotificationCenter.default.post(name: MachineLibrary.changed, object: machine.name)
    }

    /// Share camera, from the toolbar or `sparehost set NAME share-camera on|off`. Turning it on asks macOS about this
    /// Mac's camera first if it never has.
    func setCameraShared(_ on: Bool) async throws {
        guard let camera else {
            throw Failure("It has no camera yet. Choose Set Up Camera in its settings (or: sparehost set \(machine.name) camera on).")
        }
        if on, !CameraAccess.testPattern, CameraAccess.state == .notAsked { await CameraAccess.settle() }
        camera.setShare(on)
    }

    /// macOS's "would like to use a new camera extension", answered inside the virtual Mac with Sparehost's own clicks
    /// (CameraApproval), for up to four minutes. Nothing is typed; a virtual Mac with a password stops at its password
    /// box for the person.
    func approveCamera() {
        cameraApprovalTried = true
        let points = CGSize(width: machine.width, height: machine.height)
        cameraApproval = Task { @MainActor [weak self] in
            defer { self?.cameraApproval = nil }
            // Every 2 seconds for 4 minutes, then every 5 while macOS still waits for the yes (a new virtual Mac's
            // Welcome screen can cover System Settings until someone clicks Get Started: test 2.2), for 30 minutes at most.
            let started = Date()
            let deadline = started.addingTimeInterval(30 * 60)
            var switchClicks = 0
            var idleAfterAllowed = 0
            // After a click on the switch or on OK, no click on the switch until macOS has had time to say it's allowed
            // (the companion looks every 2 seconds): a second click would turn it off again.
            // Half a minute: on a busy Mac the password box took more than 8 seconds to show, and the second click undid the
            // first (2026-12-15).
            var noSwitchUntil = Date.distantPast
            // After macOS's "Disabling" note: no click at all until the companion has looked at the extension again (it looks
            // every 30 seconds once it was allowed), so an old "allowed" doesn't end the set-up with the camera off.
            var holdUntil = Date.distantPast
            // macOS shows its box once per request: when it waits for the yes and nothing on screen is the box, the
            // sheet or the password box for 20 seconds, the companion opens the sheet (3 times at most, a minute apart).
            var lastSeen = Date()
            var settingsOpened = 0
            var lastOpened = Date.distantPast
            self?.log("camera: allowing OBS's camera extension inside the virtual Mac (Sparehost's clicks)")
            while Date() < deadline {
                let slow = Date().timeIntervalSince(started) > 240
                try? await Task.sleep(nanoseconds: slow ? 5_000_000_000 : 2_000_000_000)
                guard let self, !Task.isCancelled, let camera = self.camera, !self.stopping, self.vm.state == .running else { return }
                let enabled = camera.extensionState == .enabled
                if Date() < holdUntil { lastSeen = Date(); continue }
                if slow, camera.extensionState == .missing, camera.obsState != .running { break }
                guard let image = await self.livePicture() else { continue }
                let boxes = await Task.detached { ScreenText.read(image) }.value
                guard !Task.isCancelled else { return }
                let nudges: [CGFloat] = [0, 6, -6]
                let answer = CameraApproval.next(boxes, enabled: enabled, hasPassword: camera.guest["hasPassword"] != "false",
                                                 points: points, switchNudge: nudges[min(switchClicks, nudges.count - 1)])
                guard let driver = try? self.driver() else { continue }
                let pixels = driver.sizeInPixels
                switch answer {
                case .click(let point):
                    let read = boxes.prefix(5).map(\.text).joined(separator: " · ")
                    let passwordBox = ScreenText.contains("Enter your password", in: boxes)
                    if passwordBox { noSwitchUntil = Date().addingTimeInterval(30) }
                    self.log("camera: click\(passwordBox ? (enabled ? " Cancel on a second password box" : " OK on the password box") : "") (it reads: \(read))")
                    await driver.click(at: CGPoint(x: point.x * pixels.width, y: point.y * pixels.height), button: .left, count: 1)
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                case .flipSwitch(let point):
                    guard Date() >= noSwitchUntil else { break }
                    noSwitchUntil = Date().addingTimeInterval(30)
                    switchClicks += 1
                    guard switchClicks <= 3 else {
                        self.cameraProblem = "Sparehost couldn't switch on OBS Virtual Camera inside it. In the virtual Mac: System Settings ▸ General ▸ Login Items & Extensions ▸ Camera Extensions ▸ OBS Virtual Camera."
                        self.log("camera: \(self.cameraProblem!)"); return
                    }
                    self.log("camera: click on the OBS Virtual Camera switch (\(switchClicks) of 3)")
                    await driver.click(at: CGPoint(x: point.x * pixels.width, y: point.y * pixels.height), button: .left, count: 1)
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                case .closeNote(let point):
                    self.log("camera: the switch was turned off again; closing macOS's note about it")
                    await driver.click(at: CGPoint(x: point.x * pixels.width, y: point.y * pixels.height), button: .left, count: 1)
                    holdUntil = Date().addingTimeInterval(enabled ? 35 : 5)
                case .quitFront:
                    self.log("camera: allowed; quitting System Settings inside it")
                    if let (modifiers, key) = try? GuestDrive.parse("cmd+q") { await driver.press(key, modifiers: modifiers) }
                    self.cameraProblem = nil
                    return
                case .needsPassword:
                    // The person types it (Sparehost never does); the clicks go on once the box is gone.
                    if self.cameraTurn != .password { self.log("camera: macOS asks for the virtual Mac's password; waiting for the person"); self.cameraTurn = .password }
                    noSwitchUntil = Date().addingTimeInterval(15)
                case .nothing:
                    if enabled { idleAfterAllowed += 1; if idleAfterAllowed >= 5 { self.cameraProblem = nil; return } }
                    if !enabled, camera.extensionState == .waiting, Date().timeIntervalSince(lastSeen) > 20,
                       settingsOpened < 3, Date().timeIntervalSince(lastOpened) > 60, camera.openExtensionSettings() {
                        settingsOpened += 1; lastOpened = Date(); lastSeen = Date()
                        self.log("camera: macOS waits for the yes but shows no box; opening Camera Extensions inside it")
                    }
                    if !enabled, settingsOpened > 0, Date().timeIntervalSince(lastOpened) > 25, self.cameraTurn == nil {
                        self.log("camera: something covers System Settings inside it; waiting for the person")
                        self.cameraTurn = .covered
                    }
                }
                if case .nothing = answer {} else { lastSeen = Date() }
                if enabled || (answer != .nothing && answer != .needsPassword), self.cameraTurn == .password || self.cameraTurn == .covered {
                    self.cameraTurn = nil
                }
            }
            guard let self, !Task.isCancelled, self.camera != nil else { return }
            self.log("camera: stopped looking for macOS's camera extension box")
            self.cameraTurn = nil
            if self.camera?.extensionState != .enabled { self.cameraProblem = "OBS's camera wasn't allowed inside it." }
        }
    }
}

// MARK: - Set Up Camera

/// The camera's set-up as the settings, the toolbar and the command line see it: what is known now (CameraFacts), what
/// to show for it (CameraView, TerminalMacCore), and the buttons.
@MainActor
enum CameraSetup {
    /// The bar moved (the download): only the settings' camera row follows it; everything else follows
    /// MachineLibrary.changed.
    static let movedNote = Notification.Name("SparehostCameraMoved")
    static func moved() { NotificationCenter.default.post(name: movedNote, object: nil) }

    private static var library: MachineLibrary { .shared }
    static func wanted(_ name: String) -> Bool { SparehostPrefs.bool(vm: name, "camera", default: false) }
    /// Its set-up reached the end once.
    static func finished(_ name: String) -> Bool { SparehostPrefs.bool(vm: name, "cameraReady", default: false) }
    static func setFinished(_ name: String) { SparehostPrefs.set(true, vm: name, "cameraReady") }

    static func facts(_ name: String) -> CameraFacts {
        var f = CameraFacts()
        let runtime = library.runtimes[name]
        f.wanted = wanted(name)
        f.finished = finished(name)
        f.running = runtime != nil || library.isReserved(name)
        if library.state(name) == .elsewhere {
            f.unavailable = "The sparehost command started “\(library.title(name))”. Shut it down and start it here, or run: sparehost set \(name) camera on"
        }
        f.obsHere = ObsSupply.isReady(library.store.root)
        f.got = ObsSupply.got; f.total = ObsSupply.total; f.checking = ObsSupply.checking
        guard let runtime else { return f }
        f.justStarted = Date().timeIntervalSince(runtime.startedAt) < 60
        f.downloads = runtime.cameraDownloads
        f.clicking = runtime.cameraApproval != nil
        f.turn = runtime.cameraTurn
        f.problem = runtime.cameraProblem ?? runtime.camera?.guest["problem"]
        if let camera = runtime.camera {
            f.connected = camera.connected
            f.obs = camera.obsState
            f.ext = camera.extensionState
            f.live = camera.live
            f.picture = camera.picture
        }
        return f
    }

    static func view(_ name: String) -> CameraView { CameraView.from(facts(name)) }

    /// `sparehost settings NAME` and the toolbar's tip.
    static func sentence(_ name: String) -> String {
        view(name).sentence(library.title(name), sharing: library.runtimes[name]?.camera?.share == true)
    }

    /// Set Up Camera, Turn On, Try Again. macOS is asked about this Mac's camera now if it never was, so its box comes
    /// while the person is here and not in the middle of a meeting. An off virtual Mac does it at its start.
    static func begin(_ name: String) {
        SparehostPrefs.set(true, vm: name, "camera")
        library.runtimes[name]?.setCamera(true)
        NotificationCenter.default.post(name: MachineLibrary.changed, object: name)
        guard library.runtimes[name] != nil || library.isApp, !CameraAccess.testPattern, CameraAccess.state == .notAsked else { return }
        Task { @MainActor in
            await CameraAccess.settle(limit: 600)
            NotificationCenter.default.post(name: MachineLibrary.changed, object: name)
        }
    }

    /// Stop (a set-up) and Turn Off. OBS stays, on this Mac and inside the virtual Mac, so turning it on again is quick.
    static func end(_ name: String) {
        SparehostPrefs.set(false, vm: name, "camera")
        library.runtimes[name]?.setCamera(false)
        NotificationCenter.default.post(name: MachineLibrary.changed, object: name)
    }
}
