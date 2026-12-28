import AppKit
import SwiftUI
import TerminalMacCore

// The New sheet's Android tile (update 12). First time only: Google's terms, shown here in full, with Agree. Then a name, a
// device and an Android version, as for every other machine; Create downloads what is missing, installs it and starts the phone.

@MainActor
final class AndroidNewModel: ObservableObject {
    @Published var versions: [AndroidEmulator.Version] = []
    @Published var version: String?
    @Published var deviceID = AndroidEmulator.devices[0].id
    /// The storage chosen; nil: the most that fits, up to 32 GB.
    @Published var storage: Int?
    @Published var loading = false
    @Published var problem: String?
    /// Google's terms still to agree to, and their text; empty once agreed.
    @Published var terms: [String] = []
    @Published var termsText = ""
    private(set) var catalog = AndroidEmulator.Catalog()

    var selected: AndroidEmulator.Version? { versions.first { $0.api == version } }
    var device: AndroidEmulator.Device { AndroidEmulator.device(deviceID) ?? AndroidEmulator.devices[0] }
    var ready: Bool { !versions.isEmpty && terms.isEmpty }

    func load() async {
        guard versions.isEmpty, !loading else { return }
        loading = true
        problem = nil
        do {
            catalog = try await AndroidSDK.catalog()
            versions = AndroidEmulator.versions(catalog, installed: AndroidSDK.isHere)
            if selected == nil { version = (versions.first { $0.api == AndroidEmulator.recommended } ?? versions.first)?.api }
            if versions.isEmpty { problem = "Google's list has no Android for this Mac right now. Try again later." }
            checkTerms()
        } catch { problem = error.localizedDescription }
        loading = false
    }

    private func checkTerms() {
        guard let v = selected else { return }
        terms = AndroidSDK.terms(AndroidSDK.needed(v, catalog), catalog)
        let parts = terms.compactMap { id -> String? in
            guard let text = catalog.licenses[id]?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            return id.contains("arm-dbt") ? "FOR ANDROID ITSELF\n\n" + text : "FOR THE EMULATOR AND ADB\n\n" + text
        }
        termsText = parts.joined(separator: "\n\n\n")
    }

    func agree() {
        do { try AndroidSDK.agree(terms, catalog); checkTerms() } catch { problem = error.localizedDescription }
    }

    var downloadBytes: Int64 { selected.map { AndroidSDK.missing($0, catalog).reduce(Int64(0)) { $0 + $1.file.bytes } } ?? 0 }
    var needBytes: Int64 { AndroidEmulator.needs(download: downloadBytes) }
    var canCreate: Bool { ready && selected != nil && needBytes < free }
    /// The sizes that fit once Android has downloaded.
    var storageChoices: [Int] { AndroidEmulator.newSizes(freeBytes: free - downloadBytes * 3) }
    var storageSize: Int {
        let choices = storageChoices
        return storage.flatMap { choices.contains($0) ? $0 : nil } ?? choices.last { $0 <= 32 } ?? AndroidEmulator.minimumDiskGiB
    }
    /// What is empty right now: the emulator goes by this, not by what macOS could clear away.
    var free: Int64 { DiskSpace.empty(at: MachineLibrary.shared.store.root) }
}

struct AndroidSheetPart: View {
    @ObservedObject var model: AndroidNewModel
    @ObservedObject var sheet: NewMachineModel

    var body: some View {
        Form {
            if model.ready { choices } else if !model.terms.isEmpty { agreement } else {
                Section {
                    if let problem = model.problem {
                        AttentionLabel(text: problem)
                        Button("Try Again") { Task { await model.load() } }
                    } else {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Asking Google for its Android versions…").foregroundStyle(.secondary) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .task { await model.load() }
    }

    /// Google's terms, once: only the person can agree to them.
    private var agreement: some View {
        Section {
            TermsBox(text: model.termsText, label: "Google's terms").frame(height: 190)
            if let problem = model.problem {
                AttentionLabel(text: problem)
            }
        } header: {
            Text("Google's terms for Android")
        } footer: {
            HStack {
                Text("Google makes its emulator for developing and testing apps. You are asked this once.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Agree") { model.agree() }
            }
        }
    }

    @ViewBuilder private var choices: some View {
        Section {
            TextField("Name", text: Binding(get: { sheet.name }, set: { value in
                guard value != sheet.name else { return }
                sheet.name = value
                sheet.nameEdited = !value.isEmpty
            }))
            Picker("Device", selection: Binding(get: { model.deviceID }, set: { model.deviceID = $0; sheet.followIOSName() })) {
                ForEach(AndroidEmulator.devices, id: \.id) { Text($0.name).tag($0.id) }
            }
            Picker("Android", selection: Binding(get: { model.version ?? "" }, set: { model.version = $0 })) {
                let (main, older) = AndroidEmulator.split(model.versions)
                ForEach(main, id: \.api) { Text(label($0)).tag($0.api) }
                if !older.isEmpty { Section("Older Versions") { ForEach(older, id: \.api) { Text(label($0)).tag($0.api) } } }
            }
        }
        Section {
            Picker(selection: Binding(get: { model.storageSize }, set: { model.storage = $0 })) {
                ForEach(model.storageChoices.isEmpty ? [model.storageSize] : model.storageChoices, id: \.self) { Text("\($0) GB").tag($0) }
            } label: {
                Text("Storage")
                Text("Takes only what the phone uses. You can raise it once later, not lower it.")
            }
        }
        Section {
            LabeledContent {
                EmptyView()
            } label: {
                Text("With Google Play")
                Text("Sign in with a Google Account on the phone to get apps. No lock screen, so it is always ready.")
            }
        }
        Section {
            let free = model.free
            LabeledContent("Disk space") {
                Text("Needs \(gb(model.needBytes)) · \(gb(free)) available").monospacedDigit().foregroundStyle(.secondary)
            }
            Gauge(value: min(1, Double(model.needBytes) / Double(max(1, free)))) { EmptyView() }
                .gaugeStyle(.linearCapacity)
                .tint(model.needBytes < free ? Color.accentColor : .red)
                .accessibilityLabel("Space it takes of what's free")
            // The red bar alone doesn't say why Create is off.
            if model.needBytes >= free { AttentionLabel.space(need: model.needBytes, free: free) }
            if model.downloadBytes == 0 {
                Label("Android \(model.selected?.name ?? "") is already on this Mac: nothing downloads.", systemImage: "checkmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func label(_ v: AndroidEmulator.Version) -> String {
        let size = String(format: "%.1f GB", Double(v.package.file.bytes) / 1e9)
        let note = v.installed ? "on this Mac" : (v.api == AndroidEmulator.recommended ? "Recommended, " : "") + size
        return "\(v.title) (\(note))"
    }
    private func gb(_ bytes: Int64) -> String { String(format: "%.0f GB", (Double(bytes) / 1e9).rounded()) }
}

extension NewMachineModel {
    /// Create, for an Android phone: the same child process as the others (`sparehost create NAME --android`).
    func createAndroid(title: String, name id: String) {
        guard let v = android.selected else { return }
        let device = android.device, memory = AndroidEmulator.memory(hostBytes: ProcessInfo.processInfo.physicalMemory)
        let arguments = ["--display-name", title, "--version", v.api, "--device", device.id, "--disk", String(android.storageSize)]
        let placeholder = Machine(name: id, cpu: 4, memoryGiB: memory, diskGiB: android.storageSize, width: device.width, height: device.height,
                                  installed: false, displayName: title, osVersion: v.name, osBuild: v.api, os: .android,
                                  device: device.id, deviceName: device.name)
        onCreate(InstallJob(name: id, title: title, arguments: arguments, placeholder: placeholder))
    }
}
