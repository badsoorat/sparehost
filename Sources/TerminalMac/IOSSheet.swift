import AppKit
import SwiftUI
import TerminalMacCore

// The New sheet's iOS tile (update 10).
// Xcode first, with only what Apple leaves to the person: Get in the App Store (their own Apple ID), Agree under Apple's
// terms (shown here, from Xcode itself, so Xcode never has to be opened), and the Mac's password once, in macOS's own box,
// which records the agreement and finishes Xcode's setup together. Sparehost notices each step by itself and moves on.
// Then a device and an iOS version: only versions that download in one click (iOS 26 and later), plus any iOS already on
// this Mac.

@MainActor
final class IOSNewModel: ObservableObject {
    @Published var xcode: IOSSimulator.XcodeState?
    @Published var versions: [IOSSimulator.Version] = []
    @Published var version: String?
    @Published var models: [IOSSimulator.Model] = []
    @Published var device: String?
    @Published var loading = false
    @Published var finishing = false
    @Published var problem: String?
    /// Get Xcode was clicked: the App Store has it now, and the sheet says it is waiting.
    @Published var askedStore = false
    /// The App Store is putting Xcode in (its folder is there, its tools not yet).
    @Published var installing = false
    /// Apple's terms, read from Xcode once it is there.
    @Published var terms: String?
    private var watch: Task<Void, Never>?
    private var loadedFor: String?

    var selected: IOSSimulator.Version? { versions.first { $0.version == version } }
    var model: IOSSimulator.Model? { models.first { $0.identifier == device } }

    /// Checks Xcode now and every few seconds while the sheet is open, so each step moves on by itself.
    func begin() {
        guard watch == nil else { return }
        watch = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let state = await IOSXcode.state()
                if state != self.xcode { self.xcode = state }
                let installing = IOSXcode.installing
                if installing != self.installing { self.installing = installing }
                if state == .termsNotAccepted, self.terms == nil { self.terms = IOSXcode.terms() }
                if state == .ready, self.loadedFor == nil { await self.loadVersions() }
                try? await Task.sleep(nanoseconds: state == .ready ? 30_000_000_000 : 3_000_000_000)
            }
        }
    }
    func end() { watch?.cancel(); watch = nil }

    private func loadVersions() async {
        guard let dev = IOSXcode.developerDir() else { return }
        loadedFor = dev.path
        loading = true
        let list = await IOSXcode.choices(dev)
        versions = list
        if version == nil || !list.contains(where: { $0.version == version }) { version = list.first?.version }
        loading = false
        await loadModels()
    }

    func loadModels() async {
        guard let dev = IOSXcode.developerDir(), let v = selected else { return }
        let list = await IOSXcode.models(dev, runtimeID: v.runtimeID, version: v.version)
        models = list
        if device == nil || !list.contains(where: { $0.identifier == device }) {
            device = (list.first { $0.name == "iPhone 17" } ?? list.first { !$0.isPad } ?? list.first)?.identifier
        }
    }

    /// Opens Xcode's page in the App Store, where the person clicks Get (or Update); the sheet waits for it.
    func getXcode() {
        NSWorkspace.shared.open(IOSXcode.appStoreURL)
        askedStore = true
    }

    /// Agree… or Finish Setup…: one password box for what is left.
    func finishSetup() {
        let agreed = xcode == .termsNotAccepted
        finishing = true
        problem = nil
        Task { @MainActor in
            if let why = await IOSXcode.finishSetup(agreed: agreed), why != "Cancelled." { problem = why }
            xcode = await IOSXcode.state()
            finishing = false
            if xcode == .ready { await loadVersions() }
        }
    }

    /// Download plus about 3 GB for the device, in bytes.
    var needBytes: Int64 { (selected?.bytes ?? 0) + 3_000_000_000 }

    var canCreate: Bool { xcode == .ready && selected != nil && model != nil && needBytes < MachineLibrary.shared.freeSpace }
}

struct IOSSheetPart: View {
    @ObservedObject var model: IOSNewModel
    @ObservedObject var sheet: NewMachineModel

    var body: some View {
        Form {
            if model.xcode == .ready {
                Section {
                    TextField("Name", text: Binding(get: { sheet.name }, set: { value in
                        guard value != sheet.name else { return }
                        sheet.name = value
                        sheet.nameEdited = !value.isEmpty
                    }))
                    Picker("Device", selection: Binding(get: { model.device ?? "" }, set: { model.device = $0; sheet.iosDeviceChanged() })) {
                        let phones = model.models.filter { !$0.isPad }, pads = model.models.filter(\.isPad)
                        if !phones.isEmpty { Section("iPhone") { ForEach(phones, id: \.identifier) { Text($0.name).tag($0.identifier) } } }
                        if !pads.isEmpty { Section("iPad") { ForEach(pads, id: \.identifier) { Text($0.name).tag($0.identifier) } } }
                    }
                    .disabled(model.models.isEmpty)
                    Picker("iOS", selection: Binding(get: { model.version ?? "" }, set: { v in
                        model.version = v
                        Task { await model.loadModels() }
                    })) {
                        if model.loading { Text("Finding versions…").tag(model.version ?? "") }
                        let (main, older) = IOSSimulator.split(model.versions)
                        ForEach(main, id: \.version) { Text(label($0, recommended: $0 == model.versions.first)).tag($0.version) }
                        if !older.isEmpty {
                            Section("Older Versions") { ForEach(older, id: \.version) { Text(label($0, recommended: false)).tag($0.version) } }
                        }
                    }
                    .disabled(model.loading || model.versions.isEmpty)
                }
                Section {
                    LabeledContent {
                        EmptyView()
                    } label: {
                        Text("For testing apps and websites")
                        Text("Safari, Settings and apps you build yourself. No App Store, camera or calls.")
                    }
                }
                Section {
                    let free = MachineLibrary.shared.freeSpace
                    LabeledContent("Disk space") {
                        Text("Needs \(gb(model.needBytes)) · \(gb(free)) available").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Gauge(value: min(1, Double(model.needBytes) / Double(max(1, free)))) { EmptyView() }
                        .gaugeStyle(.linearCapacity)
                        .tint(model.needBytes < free ? Color.accentColor : .red)
                        .accessibilityLabel("Space it takes of what's free")
                    // The red bar alone doesn't say why Create is off.
                    if model.needBytes >= free { AttentionLabel.space(need: model.needBytes, free: free) }
                    if model.selected?.installed == true {
                        Label("iOS \(model.version ?? "") is already on this Mac: nothing downloads.", systemImage: "checkmark.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            } else {
                Section {
                    getStep
                    step(2, done: model.xcode == .setupNotFinished, "Agree to Apple's terms",
                         model.xcode == .termsNotAccepted ? "Xcode's terms, from Apple. Only you can agree to them."
                            : model.xcode == .setupNotFinished ? "Agreed." : "Shown here once Xcode is on this Mac.")
                    if model.xcode == .termsNotAccepted { TermsBox(text: model.terms ?? "").frame(height: 130) }
                    step(3, done: false, "Your Mac's password",
                         "Finishes Xcode's setup. macOS asks for it in its own box; Sparehost never sees it.")
                    if let problem = model.problem {
                        AttentionLabel(text: problem)
                    }
                } header: {
                    Text("iPhones and iPads come from Apple's Xcode")
                } footer: {
                    HStack {
                        Spacer()
                        if model.finishing { ProgressView().controlSize(.small) }
                        switch model.xcode {
                        case .missing?: Button(model.askedStore ? "Open the App Store" : "Get Xcode") { model.getXcode() }.disabled(model.installing)
                        case .tooOld?: Button("Update Xcode") { model.getXcode() }
                        case .termsNotAccepted?: Button("Agree…") { model.finishSetup() }.disabled(model.finishing || model.terms == nil)
                        case .setupNotFinished?: Button("Finish Setup…") { model.finishSetup() }.disabled(model.finishing)
                        default: ProgressView().controlSize(.small)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .onAppear { model.begin() }
        .onDisappear { model.end() }
    }

    /// Step 1: Get Xcode, waiting for the App Store, or Update Xcode; done once a new enough Xcode is here.
    @ViewBuilder private var getStep: some View {
        switch model.xcode {
        case .missing?:
            if model.installing || model.askedStore {
                HStack(alignment: .top, spacing: 10) {
                    ProgressView().controlSize(.small).frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.installing ? "The App Store is putting Xcode in" : "Get Xcode in the App Store")
                        Text(model.installing ? "Sparehost carries on by itself when it's there."
                                              : "Click Get there. Sparehost carries on by itself when Xcode is there.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            } else {
                step(1, done: false, "Get Xcode, free from Apple", "One click in the App Store, with your Apple ID.")
            }
        case .tooOld(let v)?:
            step(1, done: false, "Update Xcode", "Xcode \(v) is too old. Click Update in the App Store; Sparehost carries on by itself.")
        default:
            step(1, done: model.xcode != nil, "Get Xcode, free from Apple", IOSXcode.xcode().map { "Xcode \(IOSXcode.version(of: $0)) is on this Mac." } ?? "")
        }
    }

    private func label(_ v: IOSSimulator.Version, recommended: Bool) -> String {
        let note = v.installed ? "on this Mac" : (recommended ? "Recommended, " : "") + (v.bytes.map(gb) ?? "")
        return note.isEmpty ? v.title : "\(v.title) (\(note))"
    }

    private func gb(_ bytes: Int64) -> String { String(format: "%.0f GB", (Double(bytes) / 1e9).rounded()) }

    private func step(_ n: Int, done: Bool, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(n).circle")
                .foregroundStyle(done ? Color.green : Color.secondary)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if !detail.isEmpty { Text(detail).font(.callout).foregroundStyle(.secondary) }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

extension NewMachineModel {
    /// Create, for an iPhone or iPad: the same child process as the others (`sparehost create NAME --ios`).
    func createIOS(title: String, name id: String) {
        guard let v = ios.selected, let m = ios.model else { return }
        let arguments = ["--display-name", title, "--version", v.version, "--device", m.identifier]
        let placeholder = Machine(name: id, cpu: 0, memoryGiB: 0, diskGiB: 0, width: Int(m.pixels.width / max(1, m.scale)),
                                  height: Int(m.pixels.height / max(1, m.scale)), installed: false, scale: Int(m.scale), displayName: title,
                                  osVersion: v.version, osBuild: v.build, os: .ios, device: m.identifier, deviceName: m.name)
        onCreate(InstallJob(name: id, title: title, arguments: arguments, placeholder: placeholder))
    }

    func iosDeviceChanged() { followIOSName() }
}

/// Apple's terms for Xcode, or Google's for Android, read-only and scrollable, as Xcode's own first window shows them.
struct TermsBox: NSViewRepresentable {
    let text: String
    var label = "Xcode's terms"

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = true
            view.backgroundColor = .textBackgroundColor
            view.textContainerInset = NSSize(width: 6, height: 6)
            view.setAccessibilityLabel(label)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor]))
        view.scroll(.zero)
    }
}
