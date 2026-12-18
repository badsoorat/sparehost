import AppKit
import TerminalMacCore

// `sparehost create NAME --ios [--version 26.5] [--device MODEL]`: an iPhone or iPad from the person's own Xcode
// (update 10). Downloads the iOS version first with Apple's own command when it isn't on this Mac, then makes the
// machine. The app's New sheet runs the same command in a child process and shows its lines as progress; the device's
// first start then shows in its tab.

extension CLI {
    static let iosOptions: Set<String> = ["version", "device", "display-name"]
    static let iosFlags: Set<String> = ["ios"]

    func createIOS(_ input: [String]) async throws {
        let args = try Arguments(input, flags: Self.iosFlags, options: Self.iosOptions)
        let name = try args.machineName()
        switch await IOSXcode.state() {
        case .missing: throw Failure("iPhones and iPads need Xcode, free from Apple: \(IOSXcode.appStoreURL.absoluteString)")
        case .tooOld(let v): throw Failure("Xcode \(v) is too old for Sparehost. Update it in the App Store.")
        case .termsNotAccepted: throw Failure("Xcode's terms aren't agreed yet: in Sparehost, choose New Virtual Machine, then iOS, read them and click Agree…")
        case .setupNotFinished: throw Failure("Xcode's setup isn't finished: in Sparehost, choose New Virtual Machine, then iOS, and click Finish Setup…")
        case .ready: break
        }
        guard let dev = IOSXcode.developerDir() else { throw Failure("Xcode isn't on this Mac.") }
        let directory = try store.directory(name)
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let setupLock = try FileLock(store.root.appendingPathComponent("setup-\(name).lock"))
        defer { withExtendedLifetime(setupLock) {} }
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("machine.json").path) {
            guard let partial = try? store.load(name), partial.isIOS, !partial.installed else {
                throw Failure("“\(name)” already exists. Choose another name.")
            }
        }

        // The iOS version: the one asked for, else the newest Apple's command offers.
        stderr("Finding iOS…")
        let choices = await IOSXcode.choices(dev)
        let wanted = args.options["version"]
        guard let version = wanted.flatMap({ w in choices.first { $0.version == w } }) ?? (wanted == nil ? choices.first : nil) else {
            throw Failure("iOS \(wanted ?? "") can't be downloaded by Sparehost. Versions: \(choices.map(\.version).joined(separator: ", ")). Older ones: Xcode ▸ Settings ▸ Components.")
        }
        if !version.installed {
            if let bytes = version.bytes,
               let refusal = ResourcePlan.diskRefusal(freeDiskBytes: DiskSpace.free(at: store.root), downloadBytes: bytes, minimum: 4) { throw Failure(refusal) }
            try await downloadIOS(dev, version)
        }
        guard let runtime = await IOSXcode.runtimeID(dev, version: version.version) else {
            throw Failure("iOS \(version.version) was downloaded, but Xcode doesn't list it. Try again in a minute.")
        }
        let models = await IOSXcode.models(dev, runtimeID: runtime)
        let asked = args.options["device"].flatMap { d in models.first { $0.identifier == d || $0.name.lowercased() == d.lowercased() } }
        if let d = args.options["device"], asked == nil { stderr("\(d) doesn't run iOS \(version.version); using another model.") }
        guard let model = asked ?? models.first(where: { !$0.isPad }) ?? models.first else {
            throw Failure("Xcode lists no such device for iOS \(version.version). Devices: \(models.map(\.name).joined(separator: ", ")).")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var machine = Machine(name: name, cpu: 0, memoryGiB: 0, diskGiB: 0, width: Int(model.pixels.width / max(1, model.scale)),
                              height: Int(model.pixels.height / max(1, model.scale)), scale: Int(model.scale),
                              displayName: args.options["display-name"], osVersion: version.version, osBuild: version.build, os: .ios,
                              device: model.identifier, deviceName: model.name)
        // The device is made now, so the first start only has to start it.
        _ = try await IOSXcode.device(dev, set: IOSXcode.deviceSet(directory), model: model.identifier, name: model.name, runtime: runtime)
        machine.installed = true
        try store.save(machine)
        stderr("iOS is ready: \(model.name) on iOS \(version.version) in “\(name)”.")
    }

    /// Apple's own download (`xcodebuild -downloadPlatform iOS`), its progress as "Downloading iOS: 12% (1.0 / 8.5 GB)".
    private func downloadIOS(_ dev: URL, _ version: IOSSimulator.Version) async throws {
        stderr("Downloading iOS \(version.version) from Apple…")
        let last = IOSXcode.OutputBox()
        let reported = IOSXcode.OutputBox()
        let r = await IOSXcode.tool(dev, "usr/bin/xcodebuild", ["-downloadPlatform", "iOS", "-buildVersion", version.version, "-architectureVariant", "arm64"]) { text in
            last.append(text)
            guard let line = IOSSimulator.parseDownload(text) else { return }
            switch line.stage {
            case let .downloading(done, total):
                let percent = Int((line.fraction ?? 0) * 100)
                let mark = "\(percent)"
                guard reported.text.split(separator: ",").last.map(String.init) != mark else { return }
                reported.append(",\(mark)")
                FileHandle.standardError.write(Data(String(format: "Downloading iOS: %d%% (%.1f / %.1f GB)\n", percent, Double(done) / 1e9, Double(total) / 1e9).utf8))
            case .installing:
                if !reported.text.hasSuffix(",installing") { reported.append(",installing"); FileHandle.standardError.write(Data("Installing iOS \(version.version)…\n".utf8)) }
            case .done: break
            }
        }
        guard r.status == 0 else {
            let why = r.output.components(separatedBy: CharacterSet(charactersIn: "\r\n")).last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? "code \(r.status)"
            throw Failure("Apple's download of iOS \(version.version) stopped: \(why.trimmingCharacters(in: .whitespaces))")
        }
    }
}
