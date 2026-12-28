import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import Virtualization
import TerminalMacCore

// File ▸ New Virtual Mac… and Home's New card. The user can create as many virtual Macs as the disk holds, with any macOS they want: the list comes from ipsw.me (Apple's virtual Mac model,
// VirtualMac2,1), the files only from Apple's own servers (RestoreCatalog), Apple's newest for this Mac first
// ("Recommended", also the fallback when the list can't be read). Memory and cores come from ResourcePlan, sized per
// macOS version; the sheet shows one line about them, no number pickers.
//
// The new virtual Mac gets its card on Home at once. Its download and install run in a child process (`sparehost up
// NAME --install-only`, the same as the first-run setup), so everything else keeps working; when it is done it starts
// in a tab. Since update 3 (Home) the form is a sheet over Home again.

// MARK: - A virtual Mac being made

@MainActor
final class InstallJob {
    let name: String
    let title: String
    private(set) var arguments: [String]
    let placeholder: Machine
    var isWindows: Bool { placeholder.isWindows }
    /// Not a virtual Mac (Windows or an iPhone): doesn't count toward Apple's two, and has no macOS first setup.
    var notMac: Bool { placeholder.guest != .macOS }
    private(set) var progress: SetupProgress
    private(set) var failed: String?
    private var process: Process?
    private var buffer = Data()
    private var stopped = false
    var isRunning: Bool { process?.isRunning == true }
    var onChange: () -> Void = {}
    var onFinish: (Bool) -> Void = { _ in }

    init(name: String, title: String, arguments: [String], placeholder: Machine) {
        self.name = name; self.title = title; self.arguments = arguments; self.placeholder = placeholder
        progress = SetupProgress(macOS: placeholder.versionTitle ?? "macOS")
    }

    /// A new link from Microsoft's page instead of one that ran out; the partly downloaded file goes on from there.
    func use(_ link: WindowsLink) {
        var kept: [String] = [], skip = false
        for item in arguments {
            if skip { skip = false } else if item == "--iso-url" || item == "--sha256" { skip = true } else { kept.append(item) }
        }
        arguments = kept + link.arguments
        failed = nil
    }

    func run(executable: URL, root: URL) {
        failed = nil; stopped = false
        progress = SetupProgress(macOS: placeholder.versionTitle ?? "macOS")
        let process = Process()
        process.executableURL = executable
        process.arguments = (isWindows ? ["create", name, "--windows"] : placeholder.isIOS ? ["create", name, "--ios"] : placeholder.isAndroid ? ["create", name, "--android"] : placeholder.isUbuntu ? ["create", name, "--ubuntu"] : ["up", name, "--install-only"]) + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["SPAREHOST_HOME"] = root.path
        process.environment = environment
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            Task { @MainActor in self?.received(data) }
        }
        process.terminationHandler = { [weak self] finished in
            let code = finished.terminationStatus
            Task { @MainActor in
                pipe.fileHandleForReading.readabilityHandler = nil
                self?.finished(code)
            }
        }
        do { try process.run(); self.process = process; stderr("new: setting up '\(name)'") }
        catch { failed = "Sparehost couldn't start the setup: \(error.localizedDescription)"; onChange() }
        onChange()
    }

    func cancel() {
        stopped = true
        process?.terminate()
    }

    private func received(_ data: Data) {
        buffer.append(data)
        var changed = false
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...newline)
            stderr("new \(name): \(line)")
            if progress.read(line) { changed = true }
        }
        if changed { onChange() }
    }

    private func finished(_ code: Int32) {
        process = nil
        if code == 0 { onFinish(true); return }
        // A stopped download is deleted. The setup deletes its own; this catches one it couldn't (killed outright).
        if stopped { InstallerCache(root: MachineLibrary.shared.store.root).removeStoppedDownloads() }
        failed = stopped ? "Setup stopped. Anything partly downloaded was deleted." : (progress.lastError ?? "Setup stopped (code \(code)).")
        onChange()
        onFinish(false)
    }
}

// MARK: - The sheet

@MainActor
final class NewMachineModel: ObservableObject {
    struct Choice: Identifiable, Hashable {
        let id: String
        let title: String       // "macOS Sonoma 14.6.1"
        let short: String       // "macOS Sonoma"
        let note: String        // "Recommended", "14 GB"
        let major: Int
        let version: String
        let build: String
        let url: URL?
        let sha1: String?
        let sizeBytes: Int64
        let file: URL?
        let minimumMemory: UInt64
        let minimumCores: Int
    }

    /// The tile picked on top.
    @Published var system: GuestOS = .macOS { didSet { if system != oldValue { followName(); keepInstaller = installerIsKept } } }
    @Published var windowsSource = WindowsSource.microsoft
    /// The Ubuntu tile's version: the newest unless another is picked.
    @Published var ubuntuVersion = UbuntuDownload.newest.version { didSet { if ubuntuVersion != oldValue { followUbuntu() } } }
    var ubuntuRelease: UbuntuRelease { (try? UbuntuDownload.release(ubuntuVersion)) ?? UbuntuDownload.newest }
    /// Canonical's disk for that version, kept here from an earlier setup.
    var ubuntuIsKept: Bool {
        InstallerCache(root: MachineLibrary.shared.store.root).items().contains { $0.isUbuntu && $0.complete && $0.build.hasPrefix(ubuntuRelease.version + "-") }
    }
    @Published var loading = true
    @Published var choices: [Choice] = []
    @Published var all: [Choice] = []
    @Published var showAll = false
    /// The name follows the picked version until the user types their own (an empty field follows again).
    @Published var pick: String? {
        didSet {
            followName()
            keepInstaller = installerIsKept   // an installer kept earlier stays kept unless the user turns this off
        }
    }
    /// Keep the downloaded installer after setup, or let Sparehost delete it (the default).
    /// The storage chosen for a new macOS or Windows machine; nil: the usual 64 GB.
    @Published var storage: Int?
    @Published var keepInstaller = false
    /// 1.0.3: once macOS is installed, Sparehost answers Apple's setup screens itself (`sparehost setup`).
    @Published var setUpForMe = SparehostPrefs.bool(vm: nil, "newSetUpForMe", default: true) {
        didSet { SparehostPrefs.set(setUpForMe, vm: nil, "newSetUpForMe") }
    }
    @Published var name = ""
    @Published var listNote: String?
    @Published var heading = "New Virtual Machine"
    var nameEdited = false
    private func followName() {
        if !nameEdited || name.trimmingCharacters(in: .whitespaces).isEmpty { name = defaultName; nameEdited = false }
    }
    func followIOSName() { followName() }
    private func followUbuntu() { followName(); keepInstaller = ubuntuIsKept }
    /// The iOS tile's own part (IOSSheet.swift).
    /// The iOS tile's own choices. What changes there changes this sheet too, so its Create button follows them.
    lazy var ios: IOSNewModel = {
        let part = IOSNewModel()
        iosChanges = part.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        return part
    }()
    private var iosChanges: AnyCancellable?
    /// The Android tile's own choices (AndroidSheet.swift).
    lazy var android: AndroidNewModel = {
        let part = AndroidNewModel()
        androidChanges = part.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        return part
    }()
    private var androidChanges: AnyCancellable?
    /// Home makes it (MachineLibrary.install), or waits for a free place first.
    var onCreate: (InstallJob) -> Void = { MachineLibrary.shared.install($0) }
    /// Opens Microsoft's page and calls back with the link made there.
    var onWindowsPage: (@escaping (WindowsLink) -> Void) -> Void = { _ in }
    /// The sheet's Cancel; no Cancel button without it.
    var onCancel: (() -> Void)?
    weak var window: NSWindow?
    private var library: MachineLibrary { .shared }
    private var watching: AnyCancellable?

    init() {
        // The other tab may start making a virtual Mac: memory, the default name and Create follow.
        watching = NotificationCenter.default.publisher(for: MachineLibrary.changed)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
        if let disc = keptDisc { windowsSource = .kept(disc) }
    }

    var selected: Choice? { (choices + all).first { $0.id == pick } }

    /// The picked macOS's installer is already on this Mac, kept from an earlier setup.
    var installerIsKept: Bool {
        guard system == .macOS, let selected, selected.file == nil else { return false }
        return InstallerCache(root: library.store.root).items().contains { $0.build == selected.build && $0.complete }
    }

    var keepNote: String {
        if system == .windows { return "8.5 GB. Skips the download next time." }
        if system == .ubuntu {
            return ubuntuIsKept ? "Already on this Mac: nothing downloads." : "\(Self.gb(ubuntuRelease.typicalBytes)). Skips the download next time."
        }
        guard let selected else { return "" }
        if installerIsKept { return "Already on this Mac: nothing downloads." }
        let size = Self.gb(selected.sizeBytes)
        return (size.isEmpty ? "" : "\(size). ") + "Skips the download next time."
    }

    /// "macOS Tahoe", then "macOS Tahoe 2", "macOS Tahoe 3"…
    var defaultName: String {
        if system == .ios {
            return NameMaker.unique(ios.model?.isPad == true ? "iPad" : "iPhone", taken: Set(library.machines.map(\.title)))
        }
        if system == .android {
            return NameMaker.unique(android.device.isTablet ? "Android tablet" : "Android phone", taken: Set(library.machines.map(\.title)))
        }
        if system == .windows { return NameMaker.unique(WindowsName.title, taken: Set(library.machines.map(\.title))) }
        if system == .ubuntu { return NameMaker.unique(UbuntuName.title, taken: Set(library.machines.map(\.title))) }
        guard let selected else { return "" }
        return NameMaker.unique(selected.short, taken: Set(library.machines.map(\.title)))
    }

    func load() async {
        // Apple's newest for this Mac, from Apple's own framework.
        let apple = try? await VZMacOSRestoreImage.latestSupported
        let cap = apple.map { MacOSVersion($0.operatingSystemVersion) } ?? MacOSVersion(ProcessInfo.processInfo.operatingSystemVersion)
        var catalog: RestoreCatalog?
        do { catalog = try await RestoreCatalog.fetch(appleNewest: cap) }
        catch { listNote = "Only Apple's newest is listed: the other versions couldn't be read."; stderr("new: catalog: \(error.localizedDescription)") }
        var list: [Choice] = []
        if let apple {
            let version = MacOSVersion(apple.operatingSystemVersion)
            let same = catalog?.all.first { $0.build == apple.buildVersion }
            let requirements = apple.mostFeaturefulSupportedConfiguration
            list.append(Choice(id: apple.buildVersion, title: MacOSName.full(version: version.description), short: MacOSName.title(major: version.major),
                               note: "Recommended", major: version.major, version: version.description, build: apple.buildVersion,
                               url: apple.url, sha1: same?.sha1, sizeBytes: same?.sizeBytes ?? 0, file: nil,
                               minimumMemory: requirements?.minimumSupportedMemorySize ?? 0, minimumCores: requirements?.minimumSupportedCPUCount ?? 0))
        }
        let appleMajor = list.first?.major
        func choice(_ entry: RestoreCatalog.Entry) -> Choice {
            Choice(id: entry.build, title: MacOSName.full(version: entry.parsedVersion.description), short: entry.title,
                   note: Self.gb(entry.sizeBytes), major: entry.major, version: entry.parsedVersion.description, build: entry.build,
                   url: entry.url, sha1: entry.sha1, sizeBytes: entry.sizeBytes, file: nil, minimumMemory: 0, minimumCores: 0)
        }
        list += (catalog?.latest ?? []).filter { $0.major != appleMajor }.map(choice)
        choices = list
        all = (catalog?.all ?? []).filter { entry in !list.contains { $0.id == entry.build } }.map(choice)
        if pick == nil { pick = list.first?.id }
        if list.isEmpty { listNote = "Sparehost couldn't reach Apple. Check the internet connection, or choose a restore file." }
        loading = false
    }

    static func gb(_ bytes: Int64) -> String { bytes > 0 ? "\(Int((Double(bytes) / 1e9).rounded())) GB" : "" }

    /// A version picked from Older Versions, shown in the pop-up's main list while it is picked.
    private var promoted: Choice?

    /// Picks a version; one from Older Versions moves up into the pop-up's main list, so the pop-up can show it.
    func choose(_ id: String) {
        if let index = all.firstIndex(where: { $0.id == id }) {
            if let old = promoted { choices.removeAll { $0.id == old.id }; all.insert(old, at: 0) }
            let choice = all.remove(at: index)
            choices.append(choice)
            promoted = choice
        }
        pick = id
    }

    /// "Choose Restore File…": a restore image (.ipsw) already on this Mac; Apple's framework says if this Mac can run it.
    func useFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "ipsw") ?? .data]
        panel.message = "Choose a macOS restore image (.ipsw)."
        let pickFile: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in await self?.add(file: url) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: pickFile) } else { pickFile(panel.runModal()) }
    }

    private func add(file: URL) async {
        do {
            let image = try await VZMacOSRestoreImage.image(from: file)
            let version = MacOSVersion(image.operatingSystemVersion)
            guard let requirements = image.mostFeaturefulSupportedConfiguration else {
                throw Failure("This Mac can't run \(MacOSName.full(version: version.description)).")
            }
            let entry = Choice(id: "file:\(file.path)", title: MacOSName.full(version: version.description), short: MacOSName.title(major: version.major),
                               note: file.lastPathComponent, major: version.major, version: version.description, build: image.buildVersion,
                               url: nil, sha1: nil, sizeBytes: 0, file: file,
                               minimumMemory: requirements.minimumSupportedMemorySize, minimumCores: requirements.minimumSupportedCPUCount)
            choices.removeAll { $0.file != nil }
            choices.insert(entry, at: 0)
            pick = entry.id
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Sparehost can't use this file"
            alert.informativeText = error.localizedDescription
            if let window { alert.beginSheetModal(for: window, completionHandler: nil) } else { alert.runModal() }
        }
    }

    /// The sizes a new macOS or Windows machine can have once its installer has downloaded.
    var storageChoices: [Int] { DiskGrowth.newSizes(system, freeBytes: (plan?.freeDiskBytes ?? 0) - (plan?.downloadBytes ?? 0)) }
    var storageSize: Int { storage.flatMap { storageChoices.contains($0) ? $0 : nil } ?? ResourcePlan.virtualDiskGiB }

    var plan: ResourcePlan? {
        if system == .windows {
            return .windows(hostMemoryBytes: ProcessInfo.processInfo.physicalMemory, hostCores: ProcessInfo.processInfo.activeProcessorCount,
                            otherVMsMemoryGiB: library.machines.map(\.memoryGiB).max() ?? 0, freeDiskBytes: library.freeSpace,
                            downloadBytes: windowsSource == .microsoft ? WindowsDownload.typicalBytes : 0)
        }
        if system == .ubuntu {
            return .ubuntu(hostMemoryBytes: ProcessInfo.processInfo.physicalMemory, hostCores: ProcessInfo.processInfo.activeProcessorCount,
                           otherVMsMemoryGiB: library.machines.map(\.memoryGiB).max() ?? 0, freeDiskBytes: library.freeSpace,
                           downloadBytes: ubuntuIsKept ? 0 : ubuntuRelease.typicalBytes)
        }
        guard let selected else { return nil }
        let root = library.store.root
        var probe = root
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" { probe.deleteLastPathComponent() }
        let free = (try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
        let cached = FileManager.default.fileExists(atPath: root.appendingPathComponent("cache/macOS-\(selected.build).ipsw").path)
        return ResourcePlan(hostMemoryBytes: ProcessInfo.processInfo.physicalMemory, hostCores: ProcessInfo.processInfo.activeProcessorCount,
                            major: selected.major, minimumMemoryBytes: selected.minimumMemory, minimumCores: selected.minimumCores,
                            // Two run at once, so only the biggest other one can run beside it.
                            otherVMsMemoryGiB: library.machines.map(\.memoryGiB).max() ?? 0, freeDiskBytes: Int64(free),
                            downloadBytes: selected.file != nil || cached ? 0 : selected.sizeBytes)
    }

    var footer: String {
        guard let selected, let plan else { return "" }   // while loading, the list itself says so
        return (["Sized for \(selected.short): \(plan.summary)"] + plan.notes).joined(separator: "\n")
    }

    /// Two virtual Macs already run (or set up), so creating one asks which to shut down first.
    var bothRunning: Bool { !library.canStartAnother }

    var canCreate: Bool {
        if system == .ios { return ios.canCreate && !name.trimmingCharacters(in: .whitespaces).isEmpty }
        if system == .android { return android.canCreate && !name.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let plan, system == .windows || system == .ubuntu || (!loading && selected != nil), !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        if case .notEnoughDisk = plan.disk { return false }
        if case .notEnoughMemory = plan.memory { return false }
        return true   // no count limit: only disk space and memory decide
    }

    func create() {
        guard canCreate else { return }
        let title = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        let id = Self.folderName(for: title, taken: Set(library.machines.map(\.name)))
        if system == .ios { createIOS(title: title, name: id); return }
        if system == .android { createAndroid(title: title, name: id); return }
        guard let plan else { return }
        if system == .windows { createWindows(title: title, name: id, plan: plan); return }
        if system == .ubuntu { createUbuntu(title: title, name: id, plan: plan); return }
        guard let selected else { return }
        var arguments = ["--display-name", title, "--memory", String(plan.memoryGiB), "--cpus", String(plan.cores), "--disk", String(storageSize), "--fit"]
        if let file = selected.file { arguments += ["--ipsw", file.path] }
        else {
            if let url = selected.url {
                arguments += ["--image-url", url.absoluteString, "--build", selected.build]
                if let sha1 = selected.sha1, !sha1.isEmpty { arguments += ["--sha1", sha1] }
            }
            if keepInstaller { arguments.append("--keep-installer") }
        }
        let placeholder = Machine(name: id, cpu: plan.cores, memoryGiB: plan.memoryGiB, diskGiB: storageSize, installed: false,
                                  scale: 2, displayName: title, osVersion: selected.version, osBuild: selected.build)
        SparehostPrefs.set(setUpForMe, vm: id, "setUpForMe")
        onCreate(InstallJob(name: id, title: title, arguments: arguments, placeholder: placeholder))
    }

    /// Create, for an Ubuntu machine: the same child process as the others (`sparehost create NAME --ubuntu`).
    func createUbuntu(title: String, name id: String, plan: ResourcePlan) {
        let release = ubuntuRelease
        var arguments = ["--display-name", title, "--version", release.version, "--memory", String(plan.memoryGiB), "--cpus", String(plan.cores), "--disk", String(storageSize)]
        if keepInstaller { arguments.append("--keep-installer") }
        let placeholder = Machine(name: id, cpu: plan.cores, memoryGiB: plan.memoryGiB, diskGiB: storageSize, width: 1440, height: 900, installed: false,
                                  scale: 1, displayName: title, osVersion: release.version, os: .ubuntu)
        onCreate(InstallJob(name: id, title: title, arguments: arguments, placeholder: placeholder))
    }

    /// The folder name (its ID for the command line): the name in lowercase letters, numbers and hyphens.
    static func folderName(for title: String, taken: Set<String>) -> String {
        var base = title.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "-" }.joined()
        while base.contains("--") { base = base.replacingOccurrences(of: "--", with: "-") }
        base = String(base.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(40))
        if base.isEmpty || (try? validateName(base)) == nil { base = "mac" }
        var name = base, n = 2
        while taken.contains(name) { name = "\(base)-\(n)"; n += 1 }
        return name
    }
}

/// The 1.1.0 redesign (board v2, after Apple's guidelines): three short groups (name and macOS, set it up for me, disk
/// space), the sizes Sparehost picks folded into Options, and one short line only where something needs attention.
struct NewMachineView: View {
    @ObservedObject var model: NewMachineModel
    @State private var options = false
    private var windows: Bool { model.system == .windows }
    private var ubuntu: Bool { model.system == .ubuntu }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(model.heading).font(.headline).padding(.horizontal, 20).padding(.top, 18)
            SystemTiles(model: model).padding(.horizontal, 20).padding(.top, 14)
            if model.system == .ios { IOSSheetPart(model: model.ios, sheet: model) }
            else if model.system == .android { AndroidSheetPart(model: model.android, sheet: model) } else {
            Form {
                Section {
                    TextField("Name", text: Binding(get: { model.name }, set: { value in
                        // SwiftUI also writes the field back on focus; only a real change counts as the user's own name.
                        guard value != model.name else { return }
                        model.name = value
                        model.nameEdited = !value.isEmpty
                    }))
                    if windows { WindowsSourceMenu(model: model) }
                    else if ubuntu {
                        Picker("Ubuntu", selection: $model.ubuntuVersion) {
                            ForEach(UbuntuDownload.releases, id: \.version) { release in
                                Text(release.version == UbuntuDownload.newest.version ? "\(release.title) (Recommended)" : release.title).tag(release.version)
                            }
                        }
                    }
                    else { LabeledContent("macOS") { VersionPopUp(model: model).frame(maxWidth: 300) } }
                    if !windows, !ubuntu, let note = model.listNote { Text(note).font(.callout).foregroundStyle(.secondary) }
                }
                Section {
                    if ubuntu {
                        // Ubuntu's ready-made disk sets itself up: there is no other way to offer.
                        LabeledContent {
                            EmptyView()
                        } label: {
                            Text("Sets itself up")
                            Text("Installs with no window, from Canonical's own disk. Its own account, no password.")
                        }
                    } else {
                    Toggle(isOn: $model.setUpForMe) {
                        Text("Set it up for me")
                        Text(!windows ? "Answers Apple's setup screens. No password, no Apple Account."
                             : model.setUpForMe ? "Installs with no window. Local account, no password." : "Installs with no window, then you answer Windows' questions in its tab.")
                    }
                    .toggleStyle(.switch)
                    }
                }
                if windows || ubuntu || !model.loading, let plan = model.plan {
                    Section {
                        LabeledContent("Disk space") {
                            Text(plan.needLine).monospacedDigit().foregroundStyle(.secondary)
                        }
                        Gauge(value: plan.spaceFraction) { EmptyView() }
                            .gaugeStyle(.linearCapacity)
                            .tint(spaceTint(plan.disk))
                            .accessibilityLabel("Space it takes of what's free")
                        if let warning = plan.diskWarning { attention(warning, blocks: isBlocked(plan.disk)) }
                        if let warning = plan.memoryWarning { attention(warning, blocks: lacksMemory(plan.memory)) }
                    }
                    Section {
                        DisclosureGroup("Options", isExpanded: $options) {
                            LabeledContent("Memory", value: "\(plan.memoryGiB) GB")
                            LabeledContent("Cores", value: "\(plan.cores)")
                            Picker(selection: Binding(get: { model.storageSize }, set: { model.storage = $0 })) {
                                ForEach(model.storageChoices, id: \.self) { Text("\($0) GB").tag($0) }
                            } label: {
                                Text("Storage")
                                Text("Takes only what it uses. You can raise it later, not lower it.")
                            }
                            // A file picked with "Choose Restore File…" is the user's own and is never deleted.
                            if windows ? model.windowsSource == .microsoft : ubuntu ? true : model.selected.map({ $0.file == nil }) == true {
                                Toggle(isOn: $model.keepInstaller) {
                                    Text("Keep the installer")
                                    Text(model.keepNote)
                                }
                                .toggleStyle(.switch)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            }
            HStack {
                HelpLink { SparehostApp.shared.showHelp(nil) }
                Spacer()
                if let cancel = model.onCancel { Button("Cancel", action: cancel).keyboardShortcut(.cancelAction) }
                Button(windows && model.windowsSource == .microsoft ? "Continue" : "Create") { model.create() }.keyboardShortcut(.defaultAction).disabled(!model.canCreate)
            }
            .controlSize(.large)
            .padding(.horizontal, 20).padding(.bottom, 20)
        }
        .frame(width: 560)   // five system tiles side by side, each with room for "From Canonical"
        .fixedSize(horizontal: false, vertical: true)
    }

    private func attention(_ text: String, blocks: Bool) -> some View {
        AttentionLabel(text: text, blocks: blocks)
    }

    private func isBlocked(_ disk: ResourcePlan.DiskStatus) -> Bool { if case .notEnoughDisk = disk { return true }; return false }
    private func lacksMemory(_ memory: ResourcePlan.MemoryStatus) -> Bool { if case .notEnoughMemory = memory { return true }; return false }

    private func spaceTint(_ disk: ResourcePlan.DiskStatus) -> Color {
        switch disk {
        case .ok: return .accentColor
        case .low: return .orange
        case .notEnoughDisk: return .red
        }
    }
}

/// The macOS pop-up: Apple's newest (Recommended) and the newest of each other version with its size, then Older
/// Versions as a submenu, then Choose Restore File…. AppKit's own pop-up button, because SwiftUI's menu picker has no
/// submenus or command items.
struct VersionPopUp: NSViewRepresentable {
    @ObservedObject var model: NewMachineModel

    @MainActor
    final class Coordinator: NSObject {
        var model: NewMachineModel
        var signature = ""
        init(_ model: NewMachineModel) { self.model = model }
        @objc func picked(_ sender: NSMenuItem) {
            guard let id = sender.representedObject as? String else { return }
            model.choose(id)
        }
        @objc func chooseFile(_ sender: Any?) {
            signature = ""   // the pop-up shows the picked version again until a file is added
            model.useFile()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.autoenablesItems = false
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.model = model
        let signature = [model.loading ? "loading" : "", model.pick ?? ""].joined(separator: "|") + "|"
            + (model.choices + model.all).map(\.id).joined(separator: ",")
        guard signature != coordinator.signature else { return }
        coordinator.signature = signature
        let menu = NSMenu()
        func entry(_ choice: NewMachineModel.Choice) -> NSMenuItem {
            let title = choice.note.isEmpty ? choice.title : "\(choice.title) (\(choice.note))"
            let item = NSMenuItem(title: title, action: #selector(Coordinator.picked(_:)), keyEquivalent: "")
            item.target = coordinator
            item.representedObject = choice.id
            item.image = NSImage(systemSymbolName: choice.file == nil ? "desktopcomputer" : "doc", accessibilityDescription: nil)
            return item
        }
        if model.loading {
            let item = NSMenuItem(title: "Finding versions…", action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
            menu.addItem(item)
            button.menu = menu
            button.isEnabled = false
            return
        }
        model.choices.forEach { menu.addItem(entry($0)) }
        if !model.all.isEmpty {
            menu.addItem(.separator())
            let older = NSMenu(title: "Older Versions")
            model.all.forEach { older.addItem(entry($0)) }
            let holder = NSMenuItem(title: "Older Versions", action: nil, keyEquivalent: "")
            holder.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
            holder.submenu = older
            menu.addItem(holder)
        }
        menu.addItem(.separator())
        let file = NSMenuItem(title: "Choose Restore File…", action: #selector(Coordinator.chooseFile(_:)), keyEquivalent: "")
        file.target = coordinator
        file.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        menu.addItem(file)
        button.menu = menu
        button.isEnabled = true
        if let index = menu.items.firstIndex(where: { ($0.representedObject as? String) == model.pick }) { button.selectItem(at: index) }
    }
}

// MARK: - Set it up for me (1.0.3)

/// Once a new virtual Mac is installed and started in its tab, `sparehost setup NAME` runs in a child process and
/// answers Apple's setup screens there (the tab shows it happening), then makes it passwordless and keeps it awake.
/// Its lines go to Sparehost's log; if it stops, the window says why and the person finishes in the tab.
@MainActor
enum FirstSetupJob {
    private static var running: Set<String> = []

    /// Whether Sparehost is setting this virtual Mac up now: from its New Virtual Mac window, or a `sparehost setup`
    /// command (which holds its lock). Settings then leaves its switches to setup (it asked for setup's own temporary
    /// password once, 2026-12-13).
    static func isRunning(_ name: String) -> Bool {
        if running.contains(name) { return true }
        let path = MachineLibrary.shared.store.root.appendingPathComponent("firstsetup-\(name).lock").path
        let fd = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return true
    }
    private static func changed(_ name: String) { NotificationCenter.default.post(name: MachineLibrary.changed, object: name) }

    static func run(_ name: String) {
        guard !running.contains(name) else { return }
        running.insert(name)
        let library = MachineLibrary.shared
        Task { @MainActor in
            for _ in 0..<120 where library.runtimes[name] == nil { try? await Task.sleep(nanoseconds: 500_000_000) }
            guard library.runtimes[name] != nil else { running.remove(name); return }
            let process = Process()
            process.executableURL = library.executable
            process.arguments = ["setup", name]
            var environment = ProcessInfo.processInfo.environment
            environment["SPAREHOST_HOME"] = library.store.root.path
            process.environment = environment
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            var output = ""
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let text = String(decoding: handle.availableData, as: UTF8.self)
                Task { @MainActor in
                    output += text
                    text.split(separator: "\n").forEach { stderr("setup \(name): \($0)") }
                }
            }
            process.terminationHandler = { finished in
                let code = finished.terminationStatus
                Task { @MainActor in
                    pipe.fileHandleForReading.readabilityHandler = nil
                    running.remove(name)
                    changed(name)
                    SparehostPrefs.defaults.removeObject(forKey: SparehostPrefs.key(name, "setUpForMe"))
                    guard code != 0 else { return }
                    let reason = output.split(separator: "\n").last { $0.hasPrefix("sparehost: ") }
                        .map { String($0.dropFirst("sparehost: ".count)) } ?? "It stopped (code \(code))."
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "Sparehost couldn't finish setting up “\(library.title(name))”"
                    alert.informativeText = reason + "\n\nFinish the remaining steps in its tab."
                    if let window = MachineWindowController.containing(name)?.window { alert.beginSheetModal(for: window) }
                    else { alert.runModal() }
                }
            }
            do { try process.run(); stderr("setup \(name): started"); changed(name) }
            catch { running.remove(name); stderr("setup \(name): couldn't start: \(error.localizedDescription)") }
        }
    }
}

@MainActor
enum NewMachineFlow {
    /// A virtual Mac whose setup didn't finish: the same version again if Sparehost remembers it, else Apple's newest.
    static func retry(_ name: String) {
        let library = MachineLibrary.shared
        guard let machine = library.machine(name) else { return }
        let saved = SparehostPrefs.defaults.stringArray(forKey: SparehostPrefs.key(name, "install")) ?? []
        if machine.isWindows, !saved.contains("--iso"), !saved.contains("--iso-url") {
            // Begun some other way (the command line): its disc isn't known, so Microsoft's page comes first.
            SparehostApp.shared.newWindowsLink(for: machine.title) { link in
                library.install(InstallJob(name: name, title: machine.title, arguments: ["--display-name", machine.title] + link.arguments, placeholder: machine))
            }
            return
        }
        library.install(InstallJob(name: name, title: machine.title, arguments: saved, placeholder: machine))
    }
}

/// One line that needs attention, the same in every system's sheet. Only the symbol has the color: orange or red words
/// are too faint to read on a light sheet.
struct AttentionLabel: View {
    let text: String
    var blocks = false

    var body: some View {
        Label { Text(text) } icon: {
            Image(systemName: blocks ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(blocks ? .red : .orange)
        }
        .font(.callout)
    }

    /// Too little space, in the words ResourcePlan uses for the other systems.
    static func space(need: Int64, free: Int64) -> AttentionLabel {
        let missing = max(1, Int((Double(need - free) / 1e9).rounded(.up)))
        return AttentionLabel(text: "Free at least \(missing) GB more to make it.", blocks: true)
    }
}
