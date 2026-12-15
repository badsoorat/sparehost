// Sparehost Companion: Sparehost's own small app inside the virtual Mac. It does the virtual Mac's half of five Sparehost
// settings: Sync clipboard (ClipboardSync.swift, over a direct line to Sparehost since 1.0.2), Make it passwordless
// (Passwordless.swift), Keep it awake and Keep it unlocked (KeepSwitches.swift, 1.0.2), Mute microphone
// (MicMute.swift, 1.1.4.1), and the virtual Mac's half of Camera (CameraGuest.swift, 1.1.5, through OBS). It runs inside the
// virtual Mac only, with no window and no Dock icon, and needs no permissions. It is its own app, not part of the
// guest helper, because the helper is terminal-mac's release, signed by them: the virtual Mac's Screen Recording and
// Accessibility yes belong to that signature, and a changed helper would have to be allowed again.
//
// Sparehost opens it by itself the first time it is needed (Sparehost's Companion.swift, through the guest helper). By hand:
// Finder ▸ Go ▸ Go to Folder ▸ /Volumes/My Shared Files/tools ▸ Sparehost Companion. It copies itself to ~/Applications,
// opens at every login, and updates itself from the shared copy when Sparehost brings a newer one.
//
// Runs on macOS 12 and later (2026-12-10); what differs on 12 and 13 is in OlderMacs.swift.
import AppKit
import Darwin
import os
import ClipboardSync
import TerminalMacCore

let bundleID = CompanionLink.bundleID
let control = URL(fileURLWithPath: "/Volumes/My Shared Files/control")
let tools = URL(fileURLWithPath: CompanionLink.guestTools)
let appName = CompanionLink.appName
let quiet = CommandLine.arguments.contains(CompanionLink.quietFlag)
let logger = Logger(subsystem: CompanionLink.bundleID, category: "companion")

/// To standard error and to the virtual Mac's log (Console, or: log show --predicate 'subsystem == "io.github.badsoorat.sparehost.companion"').
/// Never a password or a copy's contents.
func say(_ message: String) {
    FileHandle.standardError.write(Data(("sparehost-companion: " + message + "\n").utf8))
    logger.log("\(message, privacy: .public)")
}

func isVirtualMac() -> Bool { sysctlString("hw.model")?.hasPrefix("VirtualMac") == true }

func bundleVersion(_ url: URL) -> Int { Int(Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0 }

@MainActor
func alert(_ title: String, _ text: String) {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert(); alert.messageText = title; alert.informativeText = text; alert.runModal()
}

/// Opened from the shared folder: copy into ~/Applications (over an older copy), open that copy, quit this one.
@MainActor
func installIfNeeded() -> Bool {
    let here = Bundle.main.bundleURL.resolvingSymlinksInPath()
    let applications = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
    let destination = applications.appendingPathComponent(appName)
    if here == destination.resolvingSymlinksInPath() { return false }
    let fresh = !FileManager.default.fileExists(atPath: destination.path)
    do {
        if !fresh {
            guard Bundle(url: destination)?.bundleIdentifier == bundleID else {
                alert("Sparehost Companion", "\(destination.path) is a different app. Move it away, then open Sparehost Companion again."); return true
            }
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            where app.processIdentifier != getpid() { app.terminate() }
            Thread.sleep(forTimeInterval: 0.5)
        }
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        let staging = applications.appendingPathComponent(".SparehostCompanion-\(UUID().uuidString).app")
        try FileManager.default.copyItem(at: here, to: staging)
        if !fresh { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.moveItem(at: staging, to: destination)
    } catch {
        alert("Sparehost Companion", "It could not copy itself to \(applications.path): \(error.localizedDescription)"); return true
    }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.arguments = quiet ? [CompanionLink.quietFlag] : (fresh ? ["--first-run"] : [])
    NSWorkspace.shared.openApplication(at: destination, configuration: configuration) { _, error in
        if let error { say("could not open the installed copy: \(error.localizedDescription)") }
        DispatchQueue.main.async { exit(0) }
    }
    return true
}

@MainActor
final class Agent: NSObject, NSApplicationDelegate {
    var sync: ClipboardSync?
    var requests: Mailbox?
    var timers: [Timer] = []
    var busy = false
    // Waiting for the shared folder (waitForSharedFolder).
    var mounting = false
    var mountGivenUp = false
    var nextMount = Date.distantPast
    var mountDelay: TimeInterval = 15

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard isVirtualMac() else {
            alert("Sparehost Companion", "This app runs only inside Sparehost's virtual Mac. On this Mac, Sparehost itself does the job.")
            exit(1)
        }
        if installIfNeeded() { return }
        say("macOS \(GuestOS.version) (\(GuestOS.build))")
        MicMute.resume()
        // Sync clipboard: the direct line to Sparehost (1.0.2) needs no shared folder, so it starts right away.
        let s = ClipboardSync(side: .guest, build: bundleVersion(Bundle.main.bundleURL), log: say)
        s.run(); sync = s
        // Camera (build 9): its own direct line, tried every few seconds; Sparehost listens only when Camera is on.
        CameraGuest.shared.run()
        if SharedFolder.isReady(control) { start() } else { waitForSharedFolder() }
    }

    /// The shared folder isn't mounted yet: at login macOS may not have mounted it yet, and macOS 12 doesn't mount it
    /// by itself, so there the companion tries (SharedFolder.mount), more gently each time: 15 s, 30 s, … up to 5 min
    /// between tries. It looks for the folder every 2 seconds and starts as soon as it is there.
    func waitForSharedFolder() {
        say("waiting for the shared folder at \(SharedFolder.mountPoint)"
            + (SharedFolder.mountsItself ? " (macOS 12 doesn't mount it by itself; Sparehost Companion will try)" : ""))
        let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated { self?.checkSharedFolder(timer) }
        }
        checkSharedFolder(timer)
    }

    func checkSharedFolder(_ timer: Timer) {
        guard timer.isValid else { return }
        if SharedFolder.isReady(control) {
            timer.invalidate()
            say("the shared folder is there")
            start(); return
        }
        guard SharedFolder.mountsItself, !mounting, !mountGivenUp, Date() >= nextMount else { return }
        guard SharedFolder.canMount else {
            mountGivenUp = true
            say("shared folder: this macOS (\(GuestOS.version)) has no \(SharedFolder.tool), so it can't mount Sparehost's shared folder. Shared folders need macOS 13 or later inside the virtual Mac; Sync clipboard and Make Sparehost passwordless can't reach this one.")
            return
        }
        mounting = true
        Task { @MainActor in
            let failure = await SharedFolder.mount()
            mounting = false
            if let failure {
                say("shared folder: could not mount \(SharedFolder.tag) at \(SharedFolder.mountPoint) (it needs admin rights): \(failure). Trying again in \(Int(mountDelay)) s.")
                nextMount = Date().addingTimeInterval(mountDelay)
                mountDelay = min(mountDelay * 2, 300)
            } else {
                say("shared folder: mounted at \(SharedFolder.mountPoint)")
            }
        }
    }

    /// The shared folder is there: answer Sparehost, open at every login, update from the shared copy.
    func start() {
        do {
            requests = try Mailbox(control.appendingPathComponent(CompanionLink.folder), create: true)
        } catch {
            alert("Sparehost Companion", "The shared folder isn't there (\(error.localizedDescription)). Is this the virtual Mac Sparehost started?")
            exit(1)
        }
        // Open at every login (macOS 13 and later show their own note once; macOS 12: a LaunchAgent, OlderMacs.swift).
        if !UserDefaults.standard.bool(forKey: "loginItem") {
            do { try LoginItem.register(); UserDefaults.standard.set(true, forKey: "loginItem") }
            catch { say("login item: \(error.localizedDescription)") }
        }
        if CommandLine.arguments.contains("--first-run") {
            alert("Sparehost Companion is ready",
                  "It runs in the background in this virtual Mac and opens at every login. Sparehost's Sync clipboard and Make Sparehost passwordless work through it.")
        }
        // Sparehost's requests: what the switches show now, and turning one on or off.
        timers.append(Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.serve() }
        })
        // A newer copy in the shared folder (Sparehost was updated): open it; it installs itself over this one.
        timers.append(Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            MainActor.assumeIsolated {
                let shared = tools.appendingPathComponent(appName)
                guard bundleVersion(shared) > bundleVersion(Bundle.main.bundleURL) else { return }
                say("updating from the shared copy")
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                configuration.arguments = [CompanionLink.quietFlag]
                NSWorkspace.shared.openApplication(at: shared, configuration: configuration) { _, _ in }
            }
        })
    }

    func serve() {
        guard !busy, let requests, let list = try? requests.requests(), !list.isEmpty else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            for request in list { await handle(request, requests) }
        }
    }

    func handle(_ request: Request, _ box: Mailbox) async {
        switch request.action {
        case "state":
            // What the switches show, read from macOS's own settings (off the main thread: a few small commands).
            let hasPassword = KeepSwitches.hasPassword()
            let (awake, unlocked) = await Task.detached { (KeepSwitches.isAwake, KeepSwitches.isUnlocked) }.value
            try? box.respond(Reply(id: request.id, values: [
                "passwordless": String(Passwordless.isOn), "user": NSUserName(),
                "hasPassword": String(hasPassword), "awake": String(awake), "unlocked": String(unlocked),
                "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?",
                "micMuted": String(MicMute.isMuted),
                CompanionLink.osVersionKey: GuestOS.version, CompanionLink.osBuildKey: GuestOS.build]))
        case "passwordless", "awake", "unlocked":
            let turnOn = request.arguments["on"] == "true"
            say("\(request.action): turning \(turnOn ? "on" : "off")")      // never a password
            let script: String
            switch (request.action, turnOn) {
            case ("passwordless", true): script = Passwordless.on
            case ("passwordless", false): script = Passwordless.off
            case ("awake", true): script = KeepSwitches.awakeOn
            case ("awake", false): script = KeepSwitches.awakeOff
            case (_, true): script = KeepSwitches.unlockedOn
            default: script = KeepSwitches.unlockedOff
            }
            let lines = await GuestScriptRunner.run(script, password: request.arguments["password"] ?? "",
                                                    newPassword: request.arguments["newPassword"] ?? "")
            KeepSwitches.passwordChecked = nil      // the password may have changed
            if let failure = lines.first(where: { $0.hasPrefix("FAIL|") }) {
                try? box.respond(Reply(id: request.id, error: String(failure.dropFirst(5))))
            } else {
                let (awake, unlocked) = await Task.detached { (KeepSwitches.isAwake, KeepSwitches.isUnlocked) }.value
                try? box.respond(Reply(id: request.id, values: [
                    "passwordless": String(Passwordless.isOn), "awake": String(awake), "unlocked": String(unlocked),
                    "hasPassword": String(KeepSwitches.hasPassword()), "steps": lines.joined(separator: "\n")]))
            }
        case "mic":
            // Mute microphone (build 8): muted "true" mutes it, "false" turns it back on. Quick: no password, no script.
            let mute = request.arguments["muted"] == "true"
            do {
                try MicMute.set(mute)
                say("microphone: \(mute ? "muted" : "on")")
                try? box.respond(Reply(id: request.id, values: ["muted": String(MicMute.isMuted)]))
            } catch {
                say("microphone: \(error.localizedDescription)")
                try? box.respond(Reply(id: request.id, error: error.localizedDescription))
            }
        default:
            try? box.respond(Reply(id: request.id, error: "Unknown request: \(request.action)"))
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let agent = Agent()
    app.delegate = agent
    app.run()
}
