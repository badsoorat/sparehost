import AppKit
import Virtualization
import TerminalMacCore
import Darwin
import ClipboardSync

@MainActor
enum VirtualMachines {
    /// `sound`: false while macOS is being installed (no one is listening yet, and macOS needn't ask about the
    /// microphone for it).
    static func configuration(_ machine: Machine, at directory: URL, tools: URL?, sound: Bool = true) throws -> VZVirtualMachineConfiguration {
        // 1.5.0: an Ubuntu machine has other hardware (UbuntuMachine.swift); everything after that is the same for both.
        if machine.isUbuntu { return try UbuntuMachines.configuration(machine, at: directory, tools: tools, sound: sound) }
        let config = VZVirtualMachineConfiguration()
        config.bootLoader = VZMacOSBootLoader()
        config.cpuCount = machine.cpu
        config.memorySize = UInt64(machine.memoryGiB) * 1024 * 1024 * 1024
        let platform = VZMacPlatformConfiguration()
        guard let hardware = VZMacHardwareModel(dataRepresentation: try Data(contentsOf: directory.appendingPathComponent("hardware.bin"))), hardware.isSupported,
              let identity = VZMacMachineIdentifier(dataRepresentation: try Data(contentsOf: directory.appendingPathComponent("identity.bin"))) else {
            throw Failure("This VM hardware model is not supported on this Mac")
        }
        platform.hardwareModel = hardware
        platform.machineIdentifier = identity
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(contentsOf: directory.appendingPathComponent("auxiliary.bin"))
        config.platform = platform
        let attachment = try VZDiskImageStorageDeviceAttachment(url: directory.appendingPathComponent("disk.img"), readOnly: false)
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: attachment)]
        let graphics = VZMacGraphicsDeviceConfiguration()
        // At 220 ppi macOS picks a 2x Retina mode, so the desktop keeps its point size with sharp text.
        let scale = machine.displayScale
        graphics.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: machine.width * scale, heightInPixels: machine.height * scale, pixelsPerInch: scale == 2 ? 220 : 80)]
        config.graphicsDevices = [graphics]
        config.keyboards = [VZUSBKeyboardConfiguration()]
        config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        if machine.network {
            let network = VZVirtioNetworkDeviceConfiguration()
            network.attachment = VZNATNetworkDeviceAttachment()
            config.networkDevices = [network]
        }
        // 1.1.0: made here too, not only at install, so a virtual Mac copied without it still starts (Apple refuses
        // a shared folder that doesn't exist: "A directory sharing device configuration is invalid").
        try? FileManager.default.createDirectory(at: directory.appendingPathComponent("exchange"), withIntermediateDirectories: true)
        var shares: [String: VZSharedDirectory] = ["control": VZSharedDirectory(url: directory.appendingPathComponent("exchange"), readOnly: false)]
        if let tools { shares["tools"] = VZSharedDirectory(url: tools, readOnly: true) }
        let filesystem = VZVirtioFileSystemDeviceConfiguration(tag: VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag)
        filesystem.share = VZMultipleDirectoryShare(directories: shares)
        config.directorySharingDevices = [filesystem]
        // Sync clipboard's direct line (1.0.2): joins this Mac's Sparehost and this virtual Mac only (ClipboardSync).
        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        // 1.1.4: sound, for meetings. Apple's sound device plays through this Mac's speakers and hears its default
        // microphone, at the same time as this Mac and every other virtual Mac. Each has its own switch (Sound,
        // Microphone; both on unless turned off), read at every start, so a change applies the next time it starts.
        // 1.1.5: Camera brings the speakers device too: OBS doesn't start in a Mac with no sound device at all (test 2.0).
        if sound {
            config.audioDevices = Self.soundDevices(speakers: SparehostPrefs.bool(vm: machine.name, "sound", default: true)
                                                        || SparehostPrefs.bool(vm: machine.name, "camera", default: false),
                                                    microphone: SparehostPrefs.bool(vm: machine.name, "microphone", default: true))
        }
        try config.validate()
        return config
    }

    /// Apple's Virtio sound devices: one for this Mac's speakers, one for its default microphone (none when both are off).
    /// 1.1.4.1: two devices, not one with both streams. With both streams on one device, the guest's sound never started
    /// when macOS credited the virtual Mac to Sparehost (afplay stuck, nothing reached the speakers). It did work when
    /// credited to an app that has "Screen & System Audio Recording", which Sparehost doesn't ask for; Apple's engine
    /// sets a two-way device up with voice processing, the likely reason. Tested 2026-12-15 on a copy credited to
    /// Sparehost: one device = stuck; two devices = speakers, microphone, and both at once all work, no new permission.
    static func soundDevices(speakers: Bool, microphone: Bool) -> [VZVirtioSoundDeviceConfiguration] {
        var devices: [VZVirtioSoundDeviceConfiguration] = []
        if speakers {
            let output = VZVirtioSoundDeviceOutputStreamConfiguration()
            output.sink = VZHostAudioOutputStreamSink()
            let device = VZVirtioSoundDeviceConfiguration(); device.streams = [output]; devices.append(device)
        }
        if microphone {
            let input = VZVirtioSoundDeviceInputStreamConfiguration()
            input.source = VZHostAudioInputStreamSource()
            let device = VZVirtioSoundDeviceConfiguration(); device.streams = [input]; devices.append(device)
        }
        return devices
    }

    static func create(_ args: Arguments, store: Store, retryIncomplete: Bool = false) async throws {
        guard VZVirtualMachine.isSupported else { throw Failure("Virtualization is unavailable. Use an Apple silicon Mac and the signed build.") }
        let name = try args.machineName()
        guard let ipsw = args.options["ipsw"] else { throw Failure("Provide --ipsw /path/to/restore.ipsw. Use sparehost image to find an Apple restore image.") }
        let imageURL = URL(fileURLWithPath: (ipsw as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: imageURL.path) else { throw Failure("Restore image does not exist: \(imageURL.path)") }
        let directory = try store.directory(name)
        let image = try await VZMacOSRestoreImage.image(from: imageURL)
        guard let requirements = image.mostFeaturefulSupportedConfiguration else { throw Failure("This restore image is not supported by this Mac") }
        if FileManager.default.fileExists(atPath: directory.path) {
            guard retryIncomplete, let partial = try? store.load(name), !partial.installed,
                  try Data(contentsOf: directory.appendingPathComponent("hardware.bin")) == requirements.hardwareModel.dataRepresentation else {
                throw Failure("VM directory already exists and cannot be automatically retried: \(directory.path). It will not be overwritten.")
            }
            stderr("Retrying the incomplete macOS installation for '\(name)' with its existing hardware and disk.")
            try await install(partial, at: directory, imageURL: imageURL, store: store)
            return
        }
        // Only disk space limits how many virtual Macs a Mac keeps (the same rule as the app's New Virtual Mac form).
        if let refusal = ResourcePlan.diskRefusal(freeDiskBytes: DiskSpace.free(at: store.root), downloadBytes: 0) { throw Failure(refusal) }
        let minMemory = Int((requirements.minimumSupportedMemorySize + 1_073_741_823) / 1_073_741_824)
        let fit = args.flags.contains("fit")   // Sparehost 2.0's sheet: raise to the image's minimum rather than refuse
        let cpu = try args.integer("cpus", default: max(requirements.minimumSupportedCPUCount, min(4, ProcessInfo.processInfo.activeProcessorCount / 2)), range: (fit ? 1 : requirements.minimumSupportedCPUCount)...VZVirtualMachineConfiguration.maximumAllowedCPUCount)
            .clamped(requirements.minimumSupportedCPUCount)
        let memory = try args.integer("memory", default: max(4, minMemory), range: (fit ? 1 : minMemory)...Int(VZVirtualMachineConfiguration.maximumAllowedMemorySize / 1_073_741_824))
            .clamped(minMemory)
        let disk = try args.integer("disk", default: 64, range: 32...2048)
        let width = try args.integer("width", default: 1280, range: 800...3840)
        let height = try args.integer("height", default: 800, range: 600...2160)
        let version = image.operatingSystemVersion
        let machine = Machine(name: name, cpu: cpu, memoryGiB: memory, diskGiB: disk, width: width, height: height, network: !args.flags.contains("offline"),
                              scale: args.flags.contains("standard") ? 1 : 2, displayName: args.options["display-name"],
                              osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)", osBuild: image.buildVersion)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try Mailbox(directory.appendingPathComponent("exchange"), create: true)
        try requirements.hardwareModel.dataRepresentation.write(to: directory.appendingPathComponent("hardware.bin"))
        try VZMacMachineIdentifier().dataRepresentation.write(to: directory.appendingPathComponent("identity.bin"))
        _ = try VZMacAuxiliaryStorage(creatingStorageAt: directory.appendingPathComponent("auxiliary.bin"), hardwareModel: requirements.hardwareModel, options: [])
        let diskURL = directory.appendingPathComponent("disk.img")
        guard FileManager.default.createFile(atPath: diskURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw Failure("Cannot create disk image") }
        let file = try FileHandle(forWritingTo: diskURL)
        try file.truncate(atOffset: UInt64(disk) * 1_073_741_824)
        try file.close()
        try store.save(machine)
        try await install(machine, at: directory, imageURL: imageURL, store: store)
    }
    private static func install(_ original: Machine, at directory: URL, imageURL: URL, store: Store) async throws {
        var machine = original
        let vm = VZVirtualMachine(configuration: try configuration(machine, at: directory, tools: nil, sound: false))
        let installer = VZMacOSInstaller(virtualMachine: vm, restoringFromImageAt: imageURL)
        stderr("Installing macOS into '\(machine.name)' (\(machine.cpu) CPUs, \(machine.memoryGiB) GiB RAM, \(machine.diskGiB) GiB sparse disk)…")
        let observation = installer.progress.observe(\.fractionCompleted, options: [.new]) { progress, _ in
            stderr(String(format: "Installation: %.0f%%", progress.fractionCompleted * 100))
        }
        defer { observation.invalidate() }
        try await installer.install()
        machine.installed = true
        try store.save(machine)
        stderr("macOS is installed in '\(machine.name)'.")
    }
}

// One virtual Mac running in this
// process (tabs let several run at the same time). Before 2.0 it owned its window and ended the process when the guest shut down; now the window belongs to a
// MachineWindowController (one or two tabs), and a stop is reported to MachineLibrary (`onStop`), which shows Start in
// the tab, or ends the process when it runs a single virtual Mac for the command line (`sparehost start`).
@MainActor
final class MachineRuntime: NSObject, VZVirtualMachineDelegate, VZVirtioSocketListenerDelegate {
    let vm: VZVirtualMachine
    let machine: Machine
    var name: String { machine.name }
    let directory: URL
    let mailbox: Mailbox
    private var lock: Int32
    var clipboard: ClipboardSync?   // Sparehost: Sync clipboard, its toggle in the toolbar
    /// Mute microphone (1.1.4.1): the toolbar's button and `sparehost set NAME mute on|off`, live. Apple's sound device
    /// can't change while it runs, so Sparehost Companion mutes the microphone inside (MicMute.swift). Off at every start.
    private(set) var micMuted = false
    /// Whether it started with a microphone (its Microphone setting, read at the start).
    let hasMicrophone: Bool
    /// Camera (1.1.5, Camera.swift): whether its Camera is on (its setting at the start; Set Up Camera and Turn Off change
    /// it live), and its line.
    var hasCamera: Bool
    var camera: CameraBridge?
    /// Whether it started with speakers: OBS doesn't open in a Mac with no sound device at all (test 2.0), and with only
    /// a microphone it is untried, so its set-up asks for a restart then too.
    let hasSpeakers: Bool
    /// This set-up began without OBS on this Mac, so its bar has a download.
    var cameraDownloads = false
    /// The fetch of OBS for it, and the opening of Sparehost Companion, while they go on.
    var cameraFetch: UUID?
    var cameraOpener: Task<Void, Never>?
    private(set) var startedAt = Date()
    /// What the camera's set-up waits for the person to do; nil when nothing.
    var cameraTurn: CameraTurn? { didSet { if cameraTurn != oldValue { NotificationCenter.default.post(name: MachineLibrary.changed, object: machine.name) } } }
    var cameraApproval: Task<Void, Never>? { didSet { if (cameraApproval == nil) != (oldValue == nil) { NotificationCenter.default.post(name: MachineLibrary.changed, object: machine.name) } } }
    var cameraApprovalTried = false
    /// Why the camera's set-up stopped, as Sparehost knows it (Sparehost Companion says its own); nil when it hasn't.
    var cameraProblem: String? { didSet { if cameraProblem != oldValue { NotificationCenter.default.post(name: MachineLibrary.changed, object: machine.name) } } }
    let exchange: URL
    let log: (String) -> Void
    var loop: Task<Void, Never>?
    var stopping = false
    var stopDeadline: Date?
    /// Called once, when the virtual Mac has stopped (nil: it shut down; an error: it stopped by itself).
    var onStop: ((MachineRuntime, Error?) -> Void)?
    /// `sparehost show` / `hide` from the command line.
    var onShow: (() -> Void)?
    var onHide: (() -> Void)?
    /// Asked to shut down a minute ago and still on (the app asks the user; the command line only logs it).
    var onSlowStop: (() -> Void)?
    private var finished = false
    private var direct: NoPortDriver?
    /// An Ubuntu machine's line to Sparehost's helper inside it (1.5.0); nil for a virtual Mac.
    let helper: UbuntuHelper?
    private var helperListener: VZVirtioSocketListener?

    init(machine: Machine, directory: URL, tools: URL, log: @escaping (String) -> Void) throws {
        self.machine = machine
        self.directory = directory
        self.log = log
        exchange = directory.appendingPathComponent("exchange")
        lock = open(directory.appendingPathComponent("runtime.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Failure("Cannot open VM lock") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { close(lock); throw Failure("VM is already running") }
        do {
            mailbox = try Mailbox(directory.appendingPathComponent("host-control"), create: true)
            let configuration = try VirtualMachines.configuration(machine, at: directory, tools: tools)
            vm = VZVirtualMachine(configuration: configuration)
            hasMicrophone = configuration.audioDevices.contains { device in
                (device as? VZVirtioSoundDeviceConfiguration)?.streams.contains { $0 is VZVirtioSoundDeviceInputStreamConfiguration } ?? false
            }
            hasSpeakers = configuration.audioDevices.contains { device in
                (device as? VZVirtioSoundDeviceConfiguration)?.streams.contains { $0 is VZVirtioSoundDeviceOutputStreamConfiguration } ?? false
            }
            hasCamera = !machine.isUbuntu && SparehostPrefs.bool(vm: machine.name, "camera", default: false)
            helper = machine.isUbuntu ? UbuntuHelper() : nil
        } catch { close(lock); throw error }
        super.init()
        vm.delegate = self
    }
    deinit { if lock >= 0 { close(lock) } }

    /// The virtual Mac's screen. Made once and kept: when a tab moves to another window, this view moves with it,
    /// still running.
    lazy var view: VZVirtualMachineView = {
        viewMade = true
        let view = VZVirtualMachineView(frame: NSRect(x: 0, y: 0, width: machine.width, height: machine.height))
        view.virtualMachine = vm
        view.capturesSystemKeys = true
        return view
    }()

    func start() async throws {
        try await vm.start()
        startedAt = Date()
        log("VM '\(machine.name)' is running (PID \(getpid())).")
        // 1.0.2.3: its screen view takes frames from the first one, backstage until a tab shows it.
        holdBackstage()
        startClipboard()
        if machine.isUbuntu { startHelper() } else { startCamera() }
        loop = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                do { for request in try mailbox.requests() { await handle(request) } }
                catch { log(error.localizedDescription) }
                if let stopDeadline, Date() > stopDeadline {
                    log("Guest shutdown is taking longer than 60 seconds. Use stop --force if needed.")
                    self.stopDeadline = nil
                    onSlowStop?()
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }
    /// Sync clipboard: listens for Sparehost Companion on this virtual Mac's socket device (the direct line), deletes
    /// what 1.0.1's folder sync may have left, then applies the toggle's last setting (off until it is turned on).
    func startClipboard() {
        guard clipboard == nil else { return }
        let sync = ClipboardSync(side: .host, legacyFolder: exchange.appendingPathComponent(ClipboardSync.folderName),
                                 log: { [log] in log($0) })
        if machine.isUbuntu {
            // Sparehost's helper in Ubuntu takes text and pictures; it tells nothing of a copy made before a new line.
            sync.kinds = UbuntuClipboard.kinds
            sync.noFiles = true
            sync.otherName = "Sparehost's helper"
        }
        clipboard = sync
        if let device = vm.socketDevices.first as? VZVirtioSocketDevice {
            let listener = VZVirtioSocketListener()
            listener.delegate = self
            device.setSocketListener(listener, forPort: ClipboardSync.port)
            socketListener = listener
        } else {
            log("clipboard: this virtual Mac started without Sparehost's direct line; restart it once to sync the clipboard")
        }
        sync.run()
        if SparehostPrefs.bool(vm: machine.name, "syncClipboard", default: false) { sync.setOn(true) }
    }
    private var socketListener: VZVirtioSocketListener?

    /// Ubuntu: listens for Sparehost's helper on the same socket device, on its own port.
    private func startHelper() {
        guard helperListener == nil, let device = vm.socketDevices.first as? VZVirtioSocketDevice else { return }
        let listener = VZVirtioSocketListener()
        listener.delegate = self
        device.setSocketListener(listener, forPort: UbuntuAgentLine.port)
        helperListener = listener
    }

    /// Sparehost Companion connecting from inside (on the virtual Mac's queue, which is the main queue here).
    nonisolated func listener(_ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
                              from socketDevice: VZVirtioSocketDevice) -> Bool {
        MainActor.assumeIsolated {
            if connection.destinationPort == UbuntuAgentLine.port {
                // Only Ubuntu's system can call from a port under 1024 (Linux keeps those for root). The helper does; a
                // program without admin rights that pretends to be the helper can't. It is no full guard: while the
                // machine is passwordless (the default), any program there becomes admin with sudo and no question.
                guard let helper, connection.sourcePort < 1024 else { return false }
                helper.attach(fd: connection.fileDescriptor, close: { connection.close() })
                log("helper: Sparehost's helper inside it is on the line")
                return true
            }
            guard let clipboard else { return false }
            clipboard.attach(fd: connection.fileDescriptor, close: { connection.close() })
            return true
        }
    }

    /// Whether `view` has been made (at the start, 1.0.2.3: it waits backstage until a tab shows it).
    private(set) var viewMade = false
    /// Where its screen view is now, for ScreenshotRule: in a window on screen, in one that isn't, backstage, or in none.
    var screen: ScreenshotRule.Screen {
        guard viewMade, let window = view.window, view.superview != nil else { return .noWindow }
        if window === backstage { return .backstage }
        // Every check counts: a window opened on another Space (an agent's `start --window` while the user is in a
        // full-screen app) still says occlusionState .visible until it has been on screen once, and a screenshot then
        // stops the virtual Mac (2026-12-11, the test copy). The window server's own "on screen" is the last word.
        let onScreen = window.isVisible && !window.isMiniaturized && !NSApp.isHidden && window.isOnActiveSpace
            && window.occlusionState.contains(.visible) && Self.windowServerShows(window.windowNumber)
        return onScreen ? .showing : .notShowing
    }

    /// 1.0.2.3: Sparehost's window that is never put on screen (ScreenshotRule.backstage). The screen view waits here
    /// from the start and whenever no tab shows it, and Apple keeps sending it frames there as in any window (a test
    /// VM, 2026-12-12), so screenshots stay current. It is never ordered in, takes no clicks or keys, and is on no
    /// Space; a tab that shows this virtual Mac takes the view back as it is.
    private var backstage: NSWindow?

    /// Puts the screen view backstage if no window holds it (making the view if need be).
    func holdBackstage() {
        if viewMade, view.window != nil { return }
        moveBackstage(from: nil)
    }
    /// A tab is about to stop showing this view: it goes backstage, still getting frames.
    func leaveWindow() {
        guard viewMade, let from = view.window, from !== backstage else { return }
        moveBackstage(from: from)
    }
    private func moveBackstage(from: NSWindow?) {
        // The same size, on the same display: a 2x virtual Mac's screen follows its view (WindowToolbar), so it stays.
        let size = viewMade && view.frame.width > 0 && view.frame.height > 0
            ? view.frame.size : NSSize(width: machine.width, height: machine.height)
        let window = backstage ?? {
            let made = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            made.isReleasedWhenClosed = false
            made.ignoresMouseEvents = true
            made.collectionBehavior = [.ignoresCycle, .transient]
            made.contentView = NSView(frame: NSRect(origin: .zero, size: size))
            backstage = made
            return made
        }()
        if let from { window.setFrameOrigin(from.frame.origin) }
        window.setContentSize(size)
        view.removeFromSuperview()
        view.frame = NSRect(origin: .zero, size: size)
        window.contentView?.addSubview(view)
    }

    /// A current picture of its screen from its own view (ViewPicture: nothing is asked of the virtual Mac), wherever
    /// the view is. A view found in no window may hold an old frame: moved backstage, it gets up to 2 seconds for a
    /// fresh one. nil before the first frame.
    func livePicture() async -> CGImage? {
        if screen == .noWindow {
            let before = viewMade ? ViewPicture.frameStamp(view) : [:]
            holdBackstage()
            guard await ViewPicture.newFrame(view, since: before, within: 2) else { return nil }
        }
        guard ScreenshotRule.direct(screen) else { return nil }
        return ViewPicture.take(view)
    }

    /// The window server's answer: is this window on the screen now?
    static func windowServerShows(_ number: Int) -> Bool {
        guard number > 0, let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number)) as? [[String: Any]],
              let window = info.first else { return false }
        return window[kCGWindowIsOnscreen as String] as? Bool == true
    }

    /// Screenshots and input with Apple's own calls (GuestDrive). Made on first use, while the virtual Mac runs.
    func driver() throws -> NoPortDriver {
        if let direct { return direct }
        guard vm.state == .running else { throw Failure("the virtual Mac isn't running") }
        let made = try NoPortDriver(vm: vm)
        direct = made
        return made
    }

    /// Asks the guest to shut down, as its Apple menu's Shut Down does.
    func requestStop() throws {
        guard !stopping else { return }
        if let helper {
            // Ubuntu: its desktop answers the power button with a question and a minute's wait, so Sparehost's helper is
            // asked to shut it down; the power button is for when the helper isn't there (the sign-in screen heeds it).
            guard vm.state == .running else { throw Failure("It is \(stateName).") }
            stopping = true
            stopDeadline = Date().addingTimeInterval(60)
            log("Asked Ubuntu to shut down.")
            Task { @MainActor [weak self] in
                if (try? await helper.ask("shutdown", timeout: 5)) == nil, let self, !self.finished { try? self.vm.requestStop() }
            }
            return
        }
        try vm.requestStop()
        stopping = true
        stopDeadline = Date().addingTimeInterval(60)
        log("Asked the virtual Mac to shut down.")
        answerShutdown()
    }

    /// 1.0.3: macOS answers that request with "Are you sure you want to shut down your computer now?", and at the login
    /// screen with nothing at all, so a stop used to wait. For 18 seconds after its own request only, Sparehost reads
    /// its screen and answers (ShutdownAnswer): Shut Down in that box, or the login screen's power menu, then Shut Down.
    /// Nothing is clicked without a current picture.
    private func answerShutdown() {
        shutdownAnswering?.cancel()
        shutdownAnswering = Task { @MainActor [weak self] in
            var lastPower = Date.distantPast
            var shutDownClicked = false
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, self.stopping, !self.finished, self.vm.state == .running else { return }
                guard let image = await self.livePicture() else { continue }
                let boxes = await Task.detached { ScreenText.read(image) }.value
                let answer = ShutdownAnswer.next(boxes)
                guard self.stopping, !self.finished, let driver = try? self.driver() else { continue }
                if answer == .escape {
                    self.log("stop: closing a menu that covers the login screen's power button")
                    driver.key(53, down: true); driver.key(53, down: false)
                    continue
                }
                guard case .click(let point) = answer else { continue }
                if point == ShutdownAnswer.powerButton {
                    // Once Shut Down is clicked, the login screen stays a while as macOS shuts down: no more clicks.
                    guard !shutDownClicked, Date().timeIntervalSince(lastPower) >= ShutdownAnswer.powerPatience else { continue }
                    lastPower = Date()
                } else {
                    shutDownClicked = true
                }
                let pixels = driver.sizeInPixels
                let read = boxes.prefix(6).map(\.text).joined(separator: " · ")
                self.log(ShutdownAnswer.isLoginScreen(boxes) && point == ShutdownAnswer.powerButton
                         ? "stop: the login screen ignores a shut-down request; opening its power menu (it reads: \(read))"
                         : "stop: answered the virtual Mac's question with Shut Down (it reads: \(read))")
                await driver.click(at: CGPoint(x: point.x * pixels.width, y: point.y * pixels.height), button: .left, count: 1)
            }
        }
    }
    private var shutdownAnswering: Task<Void, Never>?
    /// Cuts the power: anything unsaved inside it is lost.
    func turnOff() async {
        log("Turning the virtual Mac off.")
        do { try await vm.stop() } catch { log("Turn off: \(error.localizedDescription)") }
        finish(nil)
    }

    /// Mutes its microphone (true) or turns it back on, through Sparehost Companion inside; opens or updates the companion
    /// first when needed (GuestSwitches.ready), as Sync clipboard does.
    func setMicMuted(_ muted: Bool) async throws {
        guard hasMicrophone else {
            throw Failure("It started without a microphone (its Microphone setting was off). Turn Microphone on in its settings; it applies the next time it starts.")
        }
        switch await GuestSwitches.ready(exchange, note: { [log] in log("microphone: \($0)") }) {
        case .ready: break
        case .notYet(.unseen), .notYet(.interrupted):
            throw Failure("Sparehost Companion isn't answering inside it yet. Try again in a few seconds.")
        case .notYet:
            throw Failure("It isn't at its desktop yet (locked, not logged in, or on Apple's setup screens). Mute works once it shows its desktop.")
        case .failed(let why): throw Failure(why)
        }
        guard let box = Companion.box(exchange) else { throw Failure("The shared folder is missing") }
        let reply = try await box.call(Request(action: "mic", arguments: ["muted": String(muted)], timeout: 10))
        micMuted = reply.values["muted"] == "true"
        log("microphone: \(micMuted ? "muted" : "on"), inside the virtual Mac")
        NotificationCenter.default.post(name: MachineLibrary.changed, object: machine.name)
    }

    func handle(_ request: Request) async {
        do {
            var values: [String: String] = [:]
            switch request.action {
            case "status":
                values = ["name": machine.name, "state": stateName, "pid": String(getpid())]
                values["shareCamera"] = String(camera?.share == true)
                values["camera"] = CameraSetup.sentence(machine.name)
            case "mute":
                // `sparehost set NAME mute on|off`. Answered when done, without holding up the requests behind it.
                let muted = request.arguments["on"] == "on"
                Task { @MainActor in
                    do {
                        try await self.setMicMuted(muted)
                        try? self.mailbox.respond(Reply(id: request.id, values: ["mute": self.micMuted ? "on" : "off"]))
                    } catch { try? self.mailbox.respond(Reply(id: request.id, error: error.localizedDescription)) }
                }
                return
            case "share-camera":
                // `sparehost set NAME share-camera on|off`, answered when done (macOS may ask about the camera first).
                let on = request.arguments["on"] == "on"
                Task { @MainActor in
                    do {
                        try await self.setCameraShared(on)
                        try? self.mailbox.respond(Reply(id: request.id, values: ["share-camera": self.camera?.share == true ? "on" : "off"]))
                    } catch { try? self.mailbox.respond(Reply(id: request.id, error: error.localizedDescription)) }
                }
                return
            case "companion":
                // The Settings window and `sparehost set` asking Sparehost's helper in an Ubuntu machine (UbuntuGuest).
                guard let helper else { throw Failure("This machine has no such helper.") }
                var asked = request.arguments
                let verb = asked.removeValue(forKey: "verb") ?? ""
                let timeout = max(5, request.deadline.timeIntervalSinceNow - 2)
                Task { @MainActor in
                    do { try? self.mailbox.respond(Reply(id: request.id, values: try await helper.ask(verb, asked, timeout: timeout))) }
                    catch { try? self.mailbox.respond(Reply(id: request.id, error: error.localizedDescription)) }
                }
                return
            case "show": onShow?()
            case "hide": onHide?()
            case "drive": values = try await GuestDrive.run(request, on: self)
            case "set":
                // `sparehost set` for a virtual Mac running in its own `sparehost start` process (SettingsCommands.swift).
                let setting = try SettingsCatalog.named(request.arguments["setting"] ?? "", scope: .machine)
                try SettingsApply.apply(setting, machine: machine.name, value: request.arguments["value"] ?? "", store: MachineLibrary.shared.store)
            case "pause": try await vm.pause()
            case "resume": try await vm.resume()
            case "stop":
                if request.arguments["force"] == "true" {
                    try mailbox.respond(Reply(id: request.id, values: ["state": "stopped"]))
                    await turnOff()
                    return
                }
                guard !stopping else { throw Failure("Shutdown is already in progress") }
                try requestStop()
                values["state"] = "shutdown-requested"
            default: throw Failure("Unknown lifecycle action")
            }
            try mailbox.respond(Reply(id: request.id, values: values))
        } catch { try? mailbox.respond(Reply(id: request.id, error: error.localizedDescription)) }
    }
    var stateName: String {
        if finished { return "stopped" }
        switch vm.state {
        case .stopped: return "stopped"
        case .running: return stopping ? "stopping" : "running"
        case .paused: return "paused"
        case .starting: return "starting"
        case .pausing: return "pausing"
        case .resuming: return "resuming"
        case .stopping: return "stopping"
        case .saving: return "saving"
        case .restoring: return "restoring"
        case .error: return "error"
        @unknown default: return "unknown"
        }
    }

    /// Once the virtual Mac has stopped: the mailbox loop and clipboard end, the lock is released (so it can start
    /// again, here or from the command line), then the library is told.
    private func finish(_ error: Error?) {
        guard !finished else { return }
        finished = true
        stopping = false
        stopDeadline = nil
        loop?.cancel(); loop = nil
        shutdownAnswering?.cancel(); shutdownAnswering = nil
        backstage?.contentView?.subviews.forEach { $0.removeFromSuperview() }
        if let clipboard { clipboard.setOn(false); clipboard.stop() }
        cameraApproval?.cancel(); cameraApproval = nil
        cameraOpener?.cancel(); cameraOpener = nil
        ObsSupply.giveUp(machine.name)
        camera?.stop(); camera = nil
        ObsSupply.removeDrop(from: exchange)     // left there by a Stop in the middle of copying OBS in
        socketListener = nil        // goes with the stopped virtual Mac's socket device
        helperListener = nil
        helper?.stop()
        direct = nil
        clipboard = nil
        if lock >= 0 { close(lock); lock = -1 }
        log(error.map { "The virtual Mac stopped: \($0.localizedDescription)" } ?? "Guest shut down.")
        onStop?(self, error)
    }
    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        Task { @MainActor in self.finish(nil) }
    }
    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        Task { @MainActor in self.finish(error) }
    }
}

private extension Int {
    func clamped(_ minimum: Int) -> Int { Swift.max(self, minimum) }
}

func stderr(_ message: String) { FileHandle.standardError.write(Data((message + "\n").utf8)) }
