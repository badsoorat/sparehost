import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import Virtualization
import TerminalMacCore

// File ▸ New Virtual Mac… and "+". The user can create several virtual Macs with any macOS they want: the list comes from ipsw.me (Apple's virtual Mac model,
// VirtualMac2,1), the files only from Apple's own servers (RestoreCatalog), Apple's newest for this Mac first
// ("Recommended", also the fallback when the list can't be read). Memory and cores come from ResourcePlan, sized per
// macOS version; the sheet shows one line about them, no number pickers.
//
// The new virtual Mac gets its tab at once. Its download and install run there, in a child process (`sparehost up NAME
// --install-only`, the same as the first-run setup), so the other tab keeps working.
//
// Since 2026-12-10 (night) the form is not a sheet: it fills each empty tab, so a fresh install opens with two empty
// tabs, each leading the user to set one up. The 1.x
// "Set up your virtual Mac" window, which downloaded Apple's newest with no choice, is gone.

// MARK: - A virtual Mac being made

@MainActor
final class InstallJob {
    let name: String
    let title: String
    let arguments: [String]
    let placeholder: Machine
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

    func run(executable: URL, root: URL) {
        failed = nil; stopped = false
        progress = SetupProgress(macOS: placeholder.versionTitle ?? "macOS")
        let process = Process()
        process.executableURL = executable
        process.arguments = ["up", name, "--install-only"] + arguments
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
        do { try process.run(); self.process = process; stderr("new: setting up '\(name)' (\(arguments.joined(separator: " ")))") }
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

    @Published var loading = true
    @Published var choices: [Choice] = []
    @Published var all: [Choice] = []
    @Published var showAll = false
    /// The name follows the picked version until the user types their own (an empty field follows again).
    @Published var pick: String? {
        didSet {
            if !nameEdited || name.trimmingCharacters(in: .whitespaces).isEmpty { name = defaultName; nameEdited = false }
            keepInstaller = installerIsKept   // an installer kept earlier stays kept unless the user turns this off
        }
    }
    /// Keep the downloaded installer after setup, or let Sparehost delete it (the default).
    @Published var keepInstaller = false
    /// 1.0.3: once macOS is installed, Sparehost answers Apple's setup screens itself (`sparehost setup`).
    @Published var setUpForMe = SparehostPrefs.bool(vm: nil, "newSetUpForMe", default: true) {
        didSet { SparehostPrefs.set(setUpForMe, vm: nil, "newSetUpForMe") }
    }
    @Published var name = ""
    @Published var listNote: String?
    /// "Set up Virtual Mac 1": the empty tab's own name.
    @Published var heading = "New Virtual Mac"
    var nameEdited = false
    /// The tab replaces itself with the new virtual Mac, then Sparehost makes it (MachineLibrary.install).
    var onCreate: (InstallJob) -> Void = { MachineLibrary.shared.install($0) }
    weak var window: NSWindow?
    private var library: MachineLibrary { .shared }
    private var watching: AnyCancellable?

    init() {
        // The other tab may start making a virtual Mac: memory, the default name and Create follow.
        watching = NotificationCenter.default.publisher(for: MachineLibrary.changed)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var selected: Choice? { (choices + all).first { $0.id == pick } }

    /// The picked macOS's installer is already on this Mac, kept from an earlier setup.
    var installerIsKept: Bool {
        guard let selected, selected.file == nil else { return false }
        return InstallerCache(root: library.store.root).items().contains { $0.build == selected.build && $0.complete }
    }

    var keepNote: String {
        guard let selected else { return "" }
        if installerIsKept { return "It's already on this Mac, so nothing downloads this time. Turn this off to delete it after setup." }
        let size = Self.gb(selected.sizeBytes)
        return (size.isEmpty ? "Several GB. " : "\(size). ") + "Skips the download when you make another \(selected.short) virtual Mac. Settings ▸ General ▸ Installers can delete it later."
    }

    var defaultName: String {
        guard let selected else { return "" }
        let taken = Set(library.machines.map(\.title))
        return taken.contains(selected.short) ? "\(selected.short) 2" : selected.short
    }

    func load() async {
        // Apple's newest for this Mac, from Apple's own framework.
        let apple = try? await VZMacOSRestoreImage.latestSupported
        let cap = apple.map { MacOSVersion($0.operatingSystemVersion) } ?? MacOSVersion(ProcessInfo.processInfo.operatingSystemVersion)
        var catalog: RestoreCatalog?
        do { catalog = try await RestoreCatalog.fetch(appleNewest: cap) }
        catch { listNote = "Only Apple's newest is listed: the list of older versions couldn't be read (\(error.localizedDescription))."; stderr("new: catalog: \(error.localizedDescription)") }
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
        if list.isEmpty { listNote = "Sparehost couldn't reach Apple to list macOS versions. Check the internet connection, or use a restore file on this Mac." }
        loading = false
    }

    static func gb(_ bytes: Int64) -> String { bytes > 0 ? "\(Int((Double(bytes) / 1e9).rounded())) GB" : "" }

    /// "Use a File…": a restore image (.ipsw) already on this Mac; Apple's framework says if this Mac can run it.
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

    var plan: ResourcePlan? {
        guard let selected else { return nil }
        let root = library.store.root
        var probe = root
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" { probe.deleteLastPathComponent() }
        let free = (try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
        let cached = FileManager.default.fileExists(atPath: root.appendingPathComponent("cache/macOS-\(selected.build).ipsw").path)
        return ResourcePlan(hostMemoryBytes: ProcessInfo.processInfo.physicalMemory, hostCores: ProcessInfo.processInfo.activeProcessorCount,
                            major: selected.major, minimumMemoryBytes: selected.minimumMemory, minimumCores: selected.minimumCores,
                            otherVMsMemoryGiB: library.machines.map(\.memoryGiB).reduce(0, +), freeDiskBytes: Int64(free),
                            downloadBytes: selected.file != nil || cached ? 0 : selected.sizeBytes)
    }

    var footer: String {
        guard let selected, let plan else { return "" }   // while loading, the list itself says so
        return (["Sized for \(selected.short): \(plan.summary)"] + plan.notes).joined(separator: "\n")
    }

    var canCreate: Bool {
        guard !loading, let plan, selected != nil, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        if case .notEnoughDisk = plan.disk { return false }
        if case .notEnoughMemory = plan.memory { return false }
        return library.machines.count < MachineLibrary.capacity
    }

    func create() {
        guard canCreate, let selected, let plan else { return }
        let title = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        let id = Self.folderName(for: title, taken: Set(library.machines.map(\.name)))
        var arguments = ["--display-name", title, "--memory", String(plan.memoryGiB), "--cpus", String(plan.cores), "--fit"]
        if let file = selected.file { arguments += ["--ipsw", file.path] }
        else {
            if let url = selected.url {
                arguments += ["--image-url", url.absoluteString, "--build", selected.build]
                if let sha1 = selected.sha1, !sha1.isEmpty { arguments += ["--sha1", sha1] }
            }
            if keepInstaller { arguments.append("--keep-installer") }
        }
        let placeholder = Machine(name: id, cpu: plan.cores, memoryGiB: plan.memoryGiB, diskGiB: plan.diskGiB, installed: false,
                                  scale: 2, displayName: title, osVersion: selected.version, osBuild: selected.build)
        SparehostPrefs.set(setUpForMe, vm: id, "setUpForMe")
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

struct NewMachineView: View {
    @ObservedObject var model: NewMachineModel
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: Binding(get: { model.name }, set: { value in
                        // SwiftUI also writes the field back on focus; only a real change counts as the user's own name.
                        guard value != model.name else { return }
                        model.name = value
                        model.nameEdited = !value.isEmpty
                    }))
                } header: {
                    Text(model.heading).font(.headline)
                } footer: {
                    Text("Pick the macOS it runs. It downloads from Apple, then installs; you can keep using the other tab.")
                        .foregroundStyle(.secondary)
                }
                Section {
                    if model.loading {
                        HStack { ProgressView().controlSize(.small); Text("Finding the macOS versions Apple offers…").foregroundStyle(.secondary) }
                    } else {
                        Picker("macOS", selection: $model.pick) {
                            ForEach(model.choices) { choice in
                                HStack {
                                    Text(choice.title)
                                    Spacer()
                                    Text(choice.note).foregroundStyle(.secondary)
                                }.tag(Optional(choice.id))
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                        if !model.all.isEmpty {
                            Toggle("Show all versions", isOn: $model.showAll)
                            if model.showAll {
                                Picker("Version", selection: $model.pick) {
                                    ForEach(model.choices + model.all) { choice in
                                        Text("\(choice.title) (\(choice.build))").tag(Optional(choice.id))
                                    }
                                }
                                .pickerStyle(.menu)
                            }
                        }
                    }
                } header: {
                    Text("macOS")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.footer).foregroundStyle(.secondary)
                        if let note = model.listNote { Text(note).foregroundStyle(.secondary) }
                    }
                }
                Section {
                    Toggle(isOn: $model.setUpForMe) {
                        Text("Set it up for me")
                        Text("Sparehost answers macOS's setup screens: English, this Mac's region, no Apple Account. Then it has no password, logs in by itself and stays awake.")
                    }
                }
                // A file picked with "Use a File…" is the user's own and is never deleted, so no choice is shown for it.
                if !model.loading, let selected = model.selected, selected.file == nil {
                    Section {
                        Toggle(isOn: $model.keepInstaller) {
                            Text("Keep the installer after setup")
                            Text(model.keepNote)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            HStack {
                Button("Use a File…") { model.useFile() }
                Spacer()
                Button("Create") { model.create() }.keyboardShortcut(.defaultAction).disabled(!model.canCreate)
            }
            .controlSize(.large)
            .padding(.horizontal, 20).padding(.bottom, 20)
        }
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// An empty tab: the New Virtual Mac form, centred, scrolling if the window is short.
struct SlotView: View {
    @ObservedObject var model: NewMachineModel
    var body: some View {
        GeometryReader { geometry in
            ScrollView(.vertical) {
                NewMachineView(model: model)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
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
        library.install(InstallJob(name: name, title: machine.title, arguments: saved, placeholder: machine))
    }
}
