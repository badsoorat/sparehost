// Camera (1.1.5, companion build 9): the virtual Mac's half of its Camera (CameraLink.swift says the whole plan).
//
// Only for a virtual Mac whose Camera is on: Sparehost listens on the camera's direct line only then, and this side
// tries the line every few seconds. Once Sparehost is there, the companion:
//   - serves the picture to OBS on 127.0.0.1 (MJPEG, CameraLink.localPort): this Mac's camera while Sparehost shares
//     it, else a still picture that says why there's none (FramePicture);
//   - copies OBS from the shared folder to /Applications when it isn't there in Sparehost's version;
//   - writes OBS's settings (ObsConfig) and opens it hidden, again whenever it quits;
//   - reads macOS's word on OBS's camera extension and tells Sparehost, which allows it with its own clicks;
//   - starts OBS's virtual camera through OBS's remote control once macOS allows it (starting it at launch fails in a
//     virtual Mac: test 2.0).
// Nothing here records or keeps a picture: frames pass through memory, the newest one only.
import AppKit
import AVFoundation
import CryptoKit
import Darwin
import ClipboardSync
import TerminalMacCore

@MainActor
final class CameraGuest {
    static let shared = CameraGuest()

    private let frames = FrameStore()
    private var server: PictureServer?
    private var line: Line?
    private var connecting = false
    private var nextConnect = Date.distantPast
    private var lastPing = Date.distantPast
    private var timer: Timer?
    /// What Sparehost last said.
    private var hostSaid = false
    private var share = false
    private var obsSource = ""
    private var note = ""
    // What this side knows.
    private var obs: CameraLink.ObsState = .missing
    private var ext: ExtensionState = .missing
    private var live = false
    private var inUse: Bool?
    private var problem: String?
    private var busy = false
    /// OBS reads the picture and macOS lists OBS Virtual Camera: what apps inside need to see it.
    private var picture = false
    private var liveSince: Date?
    /// Sparehost turned the camera off: OBS is closed once, and not opened again until the camera is back on.
    private var turnedOff = false
    private var launchedAt: Date?
    private var nextLaunch = Date.distantPast
    private var nextExtensionCheck = Date.distantPast
    private var nextStart = Date.distantPast
    private var nextLiveCheck = Date.distantPast
    private var nextInUseCheck = Date.distantPast
    private var startFailures = 0
    /// OBS opened again because its remote control didn't answer (3 times at most, until its camera is on).
    private var remoteRestarts = 0
    /// macOS's word on the camera extension when OBS was opened: OBS opened before the yes is opened again once after
    /// it (in test 2.0 the virtual camera started in an OBS opened after the yes).
    private var extensionAtLaunch: ExtensionState = .missing
    private var password = ""
    private var sentState: [String: String] = [:]
    private let build: Int

    private init() { build = bundleVersion(Bundle.main.bundleURL) }

    func run() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated { CameraGuest.shared.tick() }
        }
    }

    // MARK: The line

    private func tick() {
        let now = Date()
        if turnedOff, !busy { turnedOff = false; closeObs() }
        if line == nil { connect(now); return }
        guard let line, line.isOpen else { return }
        if now.timeIntervalSince(lastPing) >= 1 { lastPing = now; line.send(["t": "ping"]) }
        if now.timeIntervalSince(line.lastHeard) > 10 { say("camera: nothing heard from Sparehost for 10 s; closing the line"); line.close(); return }
        guard hostSaid else { return }
        manageObs(now)
        sendState()
    }

    private func connect(_ now: Date) {
        guard !connecting, now >= nextConnect else { return }
        connecting = true
        nextConnect = now.addingTimeInterval(3)
        Task.detached {
            let fd = ClipboardSync.connectToHost(CameraLink.port)
            await MainActor.run {
                let me = CameraGuest.shared
                me.connecting = false
                guard fd >= 0 else { return }
                me.open(fd)
            }
        }
    }

    private func open(_ fd: Int32) {
        let frames = self.frames
        let toMain: @Sendable ([String: Any]) -> Void = { message in
            DispatchQueue.main.async { MainActor.assumeIsolated { CameraGuest.shared.receive(message) } }
        }
        line = Line(fd: fd, queue: DispatchQueue(label: "sparehost.camera.inbox"), onMessage: { message in
            // Frames stay off the main thread: straight to the picture server's store.
            if message["t"] as? String == "frame", let jpeg = message["jpeg"] as? Data { frames.put(jpeg); return }
            toMain(message)
        }, onClose: {
            DispatchQueue.main.async { MainActor.assumeIsolated { CameraGuest.shared.closed() } }
        })
        line?.send(["t": "hello", "build": build])
        sentState = [:]
        say("camera: on the line to Sparehost")
    }

    private func closed() {
        guard let line, !line.isOpen else { return }
        self.line = nil
        hostSaid = false
        share = false
        frames.setPlaceholder(FramePicture.make("Camera off", "Sparehost isn't connected to this virtual Mac."))
        say("camera: the line to Sparehost closed")
    }

    private func receive(_ message: [String: Any]) {
        if message["t"] as? String == "settings" {
            // Sparehost's clicks then switch OBS on in the sheet that opens (only Sparehost's own link, never another).
            if let url = URL(string: CameraLink.extensionSettingsURL) {
                say("camera: opening Camera Extensions in System Settings for Sparehost")
                NSWorkspace.shared.open(url)
            }
            return
        }
        if message["t"] as? String == "off" {
            say("camera: Sparehost turned this virtual Mac's camera off")
            turnedOff = true
            line?.close()
            return
        }
        if message["t"] as? String == "retry" {
            say("camera: trying again for Sparehost")
            if obs == .failed { obs = .missing }
            problem = nil; startFailures = 0; remoteRestarts = 0
            nextLaunch = .distantPast; nextStart = .distantPast; liveSince = live ? Date() : nil
            manageObs(Date()); sendState()
            return
        }
        guard message["t"] as? String == "camera" else { return }
        let first = !hostSaid
        hostSaid = true
        turnedOff = false
        share = message["share"] as? Bool ?? false
        obsSource = message["obs"] as? String ?? ""
        let newNote = message["note"] as? String ?? ""
        if newNote != note || first {
            note = newNote
            let lines = note.split(separator: "\n", maxSplits: 1).map(String.init)
            frames.setPlaceholder(FramePicture.make(lines.first ?? "Camera off", lines.count > 1 ? lines[1] : ""))
        }
        if first {
            say("camera: Sparehost gives this virtual Mac a camera")
            startServer()
        }
        manageObs(Date())
        sendState()
    }

    private func sendState() {
        guard let line, line.isOpen else { return }
        var state: [String: String] = ["obs": obs.rawValue, "extension": ext.rawValue, "live": String(live), "picture": String(picture),
                                       "hasPassword": String(KeepSwitches.hasPassword())]
        if let inUse { state["inUse"] = String(inUse) }
        if let problem { state["problem"] = problem }
        guard state != sentState else { return }
        sentState = state
        var message: [String: Any] = ["t": "state"]
        for (key, value) in state { message[key] = value }
        line.send(message)
    }

    private func startServer() {
        guard server == nil else { return }
        do {
            server = try PictureServer(port: CameraLink.localPort, frames: frames, log: say)
            say("camera: serving the picture to OBS on 127.0.0.1:\(CameraLink.localPort)")
        } catch {
            problem = "The picture for OBS couldn't start: \(error.localizedDescription)"
            say("camera: \(problem!)")
        }
    }

    // MARK: OBS

    private func manageObs(_ now: Date) {
        guard !busy else { return }
        let running = Obs.isRunning
        checkPicture(now)
        if !running, obs == .running || live {
            say("camera: OBS quit; opening it again in a few seconds")
            obs = .installed; live = false; launchedAt = nil; nextLaunch = now.addingTimeInterval(5)
        }
        switch obs {
        case .missing, .copying, .failed:
            if Obs.installedVersion == CameraLink.obsVersion { obs = running ? .running : .installed; return }
            guard !obsSource.isEmpty, obs != .failed || now >= nextLaunch else { return }
            busy = true; obs = .copying; problem = nil
            say("camera: copying OBS \(CameraLink.obsVersion) to /Applications")
            let source = obsSource
            Task.detached {
                let failure = Obs.install(from: source)
                await MainActor.run {
                    let me = CameraGuest.shared
                    me.busy = false
                    if let failure {
                        me.obs = .failed; me.problem = failure; me.nextLaunch = Date().addingTimeInterval(60)
                        say("camera: \(failure)")
                    } else {
                        me.obs = .installed
                        say("camera: OBS is in /Applications")
                    }
                    me.sendState()
                }
            }
        case .installed:
            // Running: opened by this companion just now (launchedAt set), or by someone else (handled under .running).
            if running { obs = .running; return }
            guard now >= nextLaunch else { return }
            nextLaunch = now.addingTimeInterval(30)
            password = Obs.newPassword()
            if let failure = Obs.writeSettings(password: password) {
                problem = failure; say("camera: \(failure)"); return
            }
            ext = Obs.extensionState()
            extensionAtLaunch = ext
            say("camera: opening OBS hidden (camera extension: \(ext.rawValue))")
            Obs.launch()
            launchedAt = now
            nextExtensionCheck = now.addingTimeInterval(3)
            startFailures = 0
        case .running:
            if launchedAt == nil {
                // OBS was already running (the companion updated itself, or someone opened it): its password is unknown
                // here, so it is opened again with Sparehost's settings.
                say("camera: OBS is running without Sparehost's settings; opening it again")
                busy = true
                Task.detached {
                    Obs.quit()
                    await MainActor.run { CameraGuest.shared.busy = false; CameraGuest.shared.obs = .installed }
                }
                return
            }
            checkExtension(now)
            if ext == .enabled, extensionAtLaunch != .enabled, !live {
                say("camera: macOS allowed OBS's camera extension; opening OBS again so its virtual camera can start")
                extensionAtLaunch = .enabled
                busy = true
                Task.detached {
                    Obs.quit()
                    await MainActor.run {
                        let me = CameraGuest.shared
                        me.busy = false; me.obs = .installed; me.launchedAt = nil; me.nextLaunch = Date()
                    }
                }
                return
            }
            if ext == .enabled, !live, now >= nextStart, let launchedAt, now.timeIntervalSince(launchedAt) > 6 {
                startVirtualCamera()
            }
            if live, now >= nextLiveCheck { checkLive(now) }
            if live, now >= nextInUseCheck {
                nextInUseCheck = now.addingTimeInterval(2)
                let was = inUse
                inUse = Obs.cameraInUse()
                if inUse != was { say("camera: macOS says the OBS Virtual Camera is \(inUse == true ? "in use" : inUse == false ? "not in use" : "not found")") }
            }
        }
    }

    /// The last step of the set-up: OBS reads the picture (from PictureServer) and macOS lists its camera.
    private func checkPicture(_ now: Date) {
        guard live else { liveSince = nil; picture = false; return }
        if liveSince == nil { liveSince = now }
        let sees = (server?.readers ?? 0) > 0 && inUse != nil
        if sees != picture {
            picture = sees
            say("camera: the picture \(sees ? "reaches OBS Virtual Camera" : "doesn't reach OBS Virtual Camera now")")
        }
        if picture { if problem == Self.noPicture { problem = nil } }
        else if let liveSince, now.timeIntervalSince(liveSince) > 60, problem == nil {
            problem = Self.noPicture
            say("camera: no picture after a minute (readers \(server?.readers ?? 0), macOS lists the camera: \(inUse != nil))")
        }
    }
    private static let noPicture = "OBS is on, but its camera doesn't show up inside. Shut the virtual Mac down, start it again, then try again."

    /// The camera was turned off: OBS is asked to quit (its app and its settings stay, so turning it on again is quick).
    private func closeObs() {
        guard Obs.isRunning, Obs.hasOurSettings else { return }
        busy = true
        say("camera: closing OBS")
        Task.detached {
            Obs.quit()
            await MainActor.run {
                let me = CameraGuest.shared
                me.busy = false; me.obs = .installed; me.live = false; me.picture = false; me.inUse = nil
                me.launchedAt = nil; me.nextLaunch = .distantPast
                say("camera: OBS is closed")
            }
        }
    }

    private func checkExtension(_ now: Date) {
        guard now >= nextExtensionCheck else { return }
        nextExtensionCheck = now.addingTimeInterval(ext == .enabled ? 30 : 2)
        busy = true
        Task.detached {
            let state = Obs.extensionState()
            await MainActor.run {
                let me = CameraGuest.shared
                me.busy = false
                if state != me.ext { say("camera: macOS says OBS's camera extension is \(state.rawValue)") }
                me.ext = state
                me.sendState()
            }
        }
    }

    private func startVirtualCamera() {
        busy = true
        let password = self.password
        Task {
            var failure: String?
            var unreachable = false
            do {
                let status = try await ObsRemote.request("GetVirtualCamStatus", password: password)
                if (status.data["outputActive"] as? Bool) != true {
                    let started = try await ObsRemote.request("StartVirtualCam", password: password)
                    if !started.ok, started.code != 500 { failure = "OBS didn't start its virtual camera (\(started.code): \(started.comment))" }
                }
            } catch { failure = "OBS's remote control: \(error.localizedDescription)"; unreachable = true }
            busy = false
            if let failure, unreachable, startFailures >= 2, remoteRestarts < 3 {
                // An OBS that macOS reopened at login, at the moment this companion opened its own, keeps its old
                // settings and doesn't answer (test 2.2): end it and open Sparehost's again.
                remoteRestarts += 1
                startFailures = 0
                say("camera: \(failure); opening OBS again")
                busy = true
                Task.detached {
                    Obs.quit()
                    await MainActor.run {
                        let me = CameraGuest.shared
                        me.busy = false; me.obs = .installed; me.live = false; me.launchedAt = nil; me.nextLaunch = Date()
                        me.sendState()
                    }
                }
                return
            }
            if let failure {
                startFailures += 1
                nextStart = Date().addingTimeInterval(min(60, 5 * Double(startFailures)))
                if startFailures == 1 || startFailures % 6 == 0 { say("camera: \(failure)") }
                if startFailures >= 3 { problem = failure }
            } else {
                live = true; problem = nil; startFailures = 0; remoteRestarts = 0
                nextLiveCheck = Date().addingTimeInterval(15)
                say("camera: OBS Virtual Camera is on")
            }
            sendState()
        }
    }

    /// Every 15 seconds: is the virtual camera still on (someone may have stopped it in OBS)?
    private func checkLive(_ now: Date) {
        nextLiveCheck = now.addingTimeInterval(15)
        let password = self.password
        busy = true
        Task {
            let status = try? await ObsRemote.request("GetVirtualCamStatus", password: password)
            busy = false
            if let status, (status.data["outputActive"] as? Bool) == false {
                live = false; nextStart = Date()
                say("camera: OBS's virtual camera was stopped; starting it again")
            }
            sendState()
        }
    }
}

// MARK: - OBS on this virtual Mac

enum Obs {
    static let app = URL(fileURLWithPath: "/Applications/OBS.app")
    static var settings: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/obs-studio")
    }

    /// Whether the settings OBS has here are Sparehost's (ObsConfig.marker), not a person's own.
    static var hasOurSettings: Bool { FileManager.default.fileExists(atPath: settings.appendingPathComponent(ObsConfig.marker).path) }

    static var installedVersion: String? {
        Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    static var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: CameraLink.obsBundleID).isEmpty }

    /// Installs OBS.app from Sparehost's disk image in the shared folder (checked on the Mac) over any other version: the
    /// image is opened where no one sees it, and closed again. nil when done, else why not.
    nonisolated static func install(from image: String) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: image) else { return "OBS isn't in the shared folder yet." }
        guard fm.isWritableFile(atPath: "/Applications") else {
            return "This account can't add apps to /Applications (it isn't an administrator), so OBS can't be installed."
        }
        let mount = NSTemporaryDirectory() + "sparehost-obs-\(UUID().uuidString)"
        try? fm.createDirectory(atPath: mount, withIntermediateDirectories: true)
        let attach = run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount, image])
        guard attach.status == 0 else { try? fm.removeItem(atPath: mount); return "OBS's disk image didn't open: \(brief(attach.output))" }
        defer { _ = run("/usr/bin/hdiutil", ["detach", mount, "-force"]); try? fm.removeItem(atPath: mount) }
        let source = mount + "/OBS.app"
        guard (NSDictionary(contentsOfFile: source + "/Contents/Info.plist")?["CFBundleShortVersionString"] as? String) == CameraLink.obsVersion
        else { return "The disk image in the shared folder doesn't hold OBS \(CameraLink.obsVersion)." }
        quit()
        let staging = "/Applications/.OBS-sparehost-\(UUID().uuidString).app"
        let copy = run("/usr/bin/ditto", [source, staging])
        guard copy.status == 0 else { try? fm.removeItem(atPath: staging); return "Copying OBS failed: \(brief(copy.output))" }
        try? fm.removeItem(at: app)
        do { try fm.moveItem(atPath: staging, toPath: app.path) }
        catch { try? fm.removeItem(atPath: staging); return "Putting OBS in /Applications failed: \(error.localizedDescription)" }
        return nil
    }

    /// Writes Sparehost's OBS settings (OBS must not be running: it writes its own over them when it quits). Settings
    /// someone made in their own OBS are moved aside first, never deleted.
    static func writeSettings(password: String) -> String? {
        let fm = FileManager.default
        let folder = settings
        let marked = hasOurSettings
        if fm.fileExists(atPath: folder.path), !marked {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let aside = folder.deletingLastPathComponent().appendingPathComponent("obs-studio before Sparehost \(stamp)")
            do { try fm.moveItem(at: folder, to: aside); say("camera: moved this Mac's own OBS settings to \(aside.lastPathComponent)") }
            catch { return "OBS's own settings couldn't be moved aside: \(error.localizedDescription)" }
        }
        do {
            for (path, data) in ObsConfig.files(home: NSHomeDirectory(), password: password) {
                let file = folder.appendingPathComponent(path)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
            }
        } catch { return "Writing OBS's settings failed: \(error.localizedDescription)" }
        for (key, value) in ObsConfig.updaterKeys {
            CFPreferencesSetAppValue(key as CFString, value as CFBoolean, CameraLink.obsBundleID as CFString)
        }
        CFPreferencesAppSynchronize(CameraLink.obsBundleID as CFString)
        // OBS marks each run in .sentinel and, when the last one ended without quitting (the virtual Mac was forced off),
        // stops at "OBS Studio did not shut down properly. Run in Safe Mode?", whatever --disable-shutdown-check says
        // (OBS 33, test 2.2). This folder is Sparehost's, and no OBS runs now, so the marks go.
        try? fm.removeItem(at: folder.appendingPathComponent(".sentinel"))
        return nil
    }

    static func launch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.hides = true
        configuration.addsToRecentItems = false
        configuration.arguments = ObsConfig.launchArguments
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, error in
            if let error { say("camera: OBS didn't open: \(error.localizedDescription)") }
        }
    }

    /// Quits OBS and waits up to 15 seconds.
    /// Asks OBS to quit; if it is still there after 15 seconds, ends it. An OBS that macOS reopened at login after an
    /// unclean stop waits on its "didn't shut down properly" box, and neither asking nor forceTerminate() ended it
    /// (test 2.2): a signal to its process does.
    nonisolated static func quit() {
        let running = { NSRunningApplication.runningApplications(withBundleIdentifier: CameraLink.obsBundleID) }
        guard !running().isEmpty else { return }
        running().forEach { $0.terminate() }
        for _ in 0..<30 where !running().isEmpty { Thread.sleep(forTimeInterval: 0.5) }
        guard !running().isEmpty else { return }
        say("camera: OBS didn't quit when asked; ending it")
        running().forEach { _ = kill($0.processIdentifier, SIGKILL) }
        for _ in 0..<10 where !running().isEmpty { Thread.sleep(forTimeInterval: 0.5) }
    }

    nonisolated static func extensionState() -> ExtensionState {
        SystemExtensions.state(of: CameraLink.extensionID, inList: run("/usr/bin/systemextensionsctl", ["list"]).output)
    }

    /// Whether an app reads the OBS Virtual Camera now, as macOS says (nil when it can't tell). Reported to Sparehost
    /// and logged only: test 2.2 checks whether it tells a meeting app from OBS itself.
    static func cameraInUse() -> Bool? {
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) { types = [.external] } else { types = [.externalUnknown] }
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
        return devices.first { $0.localizedName == CameraLink.deviceName }?.isInUseByAnotherApplication
    }

    static func newPassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 18)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "/", with: "x").replacingOccurrences(of: "+", with: "y")
    }

    nonisolated static func run(_ tool: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A tool's output for a message to Sparehost: a failing copy prints a line per file, and the first says why.
    nonisolated static func brief(_ output: String) -> String {
        let first = output.split(separator: "\n").first.map(String.init) ?? ""
        return first.count > 300 ? String(first.prefix(300)) + "…" : first
    }
}

// MARK: - OBS's remote control (obs-websocket 5), on 127.0.0.1 with the password Sparehost wrote

enum ObsRemote {
    struct Response { let ok: Bool; let code: Int; let comment: String; let data: [String: Any] }
    struct Failed: LocalizedError { let errorDescription: String? }

    /// One request: hello, identify (with the password), the request, its answer. 5 seconds at most for each step.
    static func request(_ type: String, password: String) async throws -> Response {
        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(CameraLink.websocketPort)")!)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }
        let hello = try await receive(task)
        guard hello["op"] as? Int == 0, let helloData = hello["d"] as? [String: Any] else { throw Failed(errorDescription: "no hello") }
        var identify: [String: Any] = ["rpcVersion": 1, "eventSubscriptions": 0]
        if let auth = helloData["authentication"] as? [String: Any], let challenge = auth["challenge"] as? String,
           let salt = auth["salt"] as? String {
            let secret = Data(SHA256.hash(data: Data((password + salt).utf8))).base64EncodedString()
            identify["authentication"] = Data(SHA256.hash(data: Data((secret + challenge).utf8))).base64EncodedString()
        }
        try await send(task, ["op": 1, "d": identify])
        guard try await receive(task)["op"] as? Int == 2 else { throw Failed(errorDescription: "not identified (password?)") }
        let id = UUID().uuidString
        try await send(task, ["op": 6, "d": ["requestType": type, "requestId": id]])
        for _ in 0..<10 {
            let message = try await receive(task)
            guard message["op"] as? Int == 7, let d = message["d"] as? [String: Any], d["requestId"] as? String == id else { continue }
            let status = d["requestStatus"] as? [String: Any] ?? [:]
            return Response(ok: status["result"] as? Bool ?? false, code: status["code"] as? Int ?? 0,
                            comment: status["comment"] as? String ?? "", data: d["responseData"] as? [String: Any] ?? [:])
        }
        throw Failed(errorDescription: "no answer to \(type)")
    }

    private static func send(_ task: URLSessionWebSocketTask, _ message: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: message)
        try await task.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private static func receive(_ task: URLSessionWebSocketTask) async throws -> [String: Any] {
        try await withThrowingTaskGroup(of: [String: Any].self) { group in
            group.addTask {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: data = Data()
                }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                throw Failed(errorDescription: "OBS's remote control didn't answer in 5 s")
            }
            let first = try await group.next() ?? [:]
            group.cancelAll()
            return first
        }
    }
}

// MARK: - The picture for OBS

/// The newest frame from Sparehost, and the still picture shown while none comes. Shared by the line's reader and the
/// picture server's threads.
final class FrameStore: @unchecked Sendable {
    private let condition = NSCondition()
    private var frame = Data()
    private var number = 0
    private var at = Date.distantPast
    private var still = FramePicture.make("Camera off", "")

    func put(_ jpeg: Data) {
        condition.lock(); frame = jpeg; number += 1; at = Date(); condition.broadcast(); condition.unlock()
    }
    func setPlaceholder(_ jpeg: Data) {
        condition.lock(); still = jpeg; condition.broadcast(); condition.unlock()
    }
    /// The next frame after `after`, waiting up to `timeout`; with none, the still picture (number unchanged).
    func next(after: Int, timeout: TimeInterval) -> (Data, Int) {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while number == after, condition.wait(until: deadline) {}
        if number != after, Date().timeIntervalSince(at) < 1.5 { return (frame, number) }
        return (still, number)
    }
}

/// MJPEG over HTTP on 127.0.0.1, the form OBS's media source reads (test 2.0): one part per frame, about 30 a second
/// while frames come, the still picture twice a second otherwise.
final class PictureServer: @unchecked Sendable {
    private let fd: Int32
    private let frames: FrameStore
    private let log: (String) -> Void
    private let lock = NSLock()
    private var reading = 0
    /// How many are reading the picture now (OBS: one).
    var readers: Int { lock.lock(); defer { lock.unlock() }; return reading }
    private func count(_ change: Int) { lock.lock(); reading += change; lock.unlock() }

    init(port: UInt16, frames: FrameStore, log: @escaping (String) -> Void) throws {
        self.frames = frames
        self.log = log
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("no socket") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")      // this virtual Mac only
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(fd, 8) == 0 else {
            let why = String(cString: strerror(errno)); Darwin.close(fd)
            throw Failure("port \(port): \(why)")
        }
        let thread = Thread { [self] in acceptLoop() }
        thread.name = "sparehost.camera.server"
        thread.start()
    }

    private func acceptLoop() {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { if errno == EINTR { continue }; return }
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let thread = Thread { [self] in serve(client) }
            thread.name = "sparehost.camera.client"
            thread.start()
        }
    }

    private func serve(_ client: Int32) {
        defer { Darwin.close(client) }
        // The request: read up to its blank line; only GET of the stream is answered.
        var request = Data()
        var byte = [UInt8](repeating: 0, count: 1024)
        while request.count < 8192, request.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = recv(client, &byte, byte.count, 0)
            if n <= 0 { return }
            request.append(contentsOf: byte[0..<n])
        }
        let first = String(decoding: request.prefix { $0 != 13 }, as: UTF8.self)
        guard first.hasPrefix("GET \(CameraLink.streamPath)") else {
            _ = write(client, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)); return
        }
        log("camera: OBS is reading the picture")
        guard write(client, Data("HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n".utf8)) else { return }
        count(1)
        defer { count(-1) }
        var number = -1
        while true {
            let (jpeg, now) = frames.next(after: number, timeout: 0.5)
            number = now
            var part = Data("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8)
            part.append(jpeg); part.append(Data("\r\n".utf8))
            if !write(client, part) { break }
        }
        log("camera: OBS stopped reading the picture")
    }

    private func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                if n <= 0 { if n < 0 && errno == EINTR { continue }; return false }
                offset += n
            }
            return true
        }
    }
}

/// The still picture OBS shows while no frame comes: dark, with one line saying why and a smaller one saying what to do.
enum FramePicture {
    static func make(_ title: String, _ detail: String) -> Data {
        let width = 1280, height = 720
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return Data() }
        context.setFillColor(CGColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let centred = NSMutableParagraphStyle(); centred.alignment = .center
        NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 40, weight: .semibold),
                                                       .foregroundColor: NSColor(white: 0.9, alpha: 1), .paragraphStyle: centred])
            .draw(in: NSRect(x: 80, y: 370, width: width - 160, height: 60))
        NSAttributedString(string: detail, attributes: [.font: NSFont.systemFont(ofSize: 24),
                                                        .foregroundColor: NSColor(white: 0.65, alpha: 1), .paragraphStyle: centred])
            .draw(in: NSRect(x: 120, y: 230, width: width - 240, height: 120))
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else { return Data() }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        CGImageDestinationFinalize(destination)
        return out as Data
    }
}
