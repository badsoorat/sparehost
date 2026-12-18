import AppKit
import Foundation
import TerminalMacCore

/// Sparehost's side of Xcode (update 10): finds the person's Xcode, checks its setup, lists and downloads iOS versions,
/// and runs Apple's own `simctl` on a device set that only Sparehost uses (each iOS machine keeps its devices in its own
/// folder, so Xcode's own list of devices is never touched). Every command names Xcode's folder itself: the Mac's
/// developer setting (`xcode-select`) may still point at the Command Line Tools, and Sparehost never changes it.
enum IOSXcode {
    /// Apple's list of simulator downloads, the one Xcode reads (found in Xcode 27.3's DVTFoundation).
    static let indexURL = URL(string: "https://devimages-cdn.apple.com/downloads/xcode/simulators/index2.dvtdownloadableindex")!
    static let appStoreURL = URL(string: "macappstore://apps.apple.com/app/xcode/id497799835")!

    // MARK: Finding Xcode

    /// The Xcode to use: the newest one macOS knows, /Applications/Xcode.app first when versions tie.
    /// Where the App Store puts Xcode; SPAREHOST_XCODE names another one (an Xcode kept elsewhere, or a test's).
    static var standard: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["SPAREHOST_XCODE"] ?? "/Applications/Xcode.app")
    }

    static func xcode() -> URL? {
        if ProcessInfo.processInfo.environment["SPAREHOST_XCODE"] != nil {
            return FileManager.default.fileExists(atPath: IOSSimulator.developerDir(xcode: standard).appendingPathComponent("usr/bin/simctl").path) ? standard : nil
        }
        var apps = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: "com.apple.dt.Xcode")
        let standard = URL(fileURLWithPath: "/Applications/Xcode.app")
        if FileManager.default.fileExists(atPath: standard.path), !apps.contains(standard) { apps.append(standard) }
        func version(_ u: URL) -> String { Bundle(url: u)?.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }
        return apps.filter { FileManager.default.fileExists(atPath: IOSSimulator.developerDir(xcode: $0).appendingPathComponent("usr/bin/simctl").path) }
            .max { a, b in
                let va = version(a), vb = version(b)
                if va == vb { return b == standard }
                return IOSSimulator.newer(vb, than: va)
            }
    }

    static func version(of xcode: URL) -> String { Bundle(url: xcode)?.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }

    static func developerDir() -> URL? { xcode().map(IOSSimulator.developerDir(xcode:)) }

    /// The App Store is still putting Xcode in: its folder is there, its tools not yet.
    static var installing: Bool { xcode() == nil && FileManager.default.fileExists(atPath: standard.path) }

    /// Apple's terms for this Xcode, as Xcode itself shows them (its License.rtf), in plain text.
    static func terms() -> String? {
        guard let app = xcode() else { return nil }
        let url = Bundle(url: app)?.url(forResource: "License", withExtension: "rtf")
            ?? app.appendingPathComponent("Contents/Resources/en.lproj/License.rtf")
        guard let text = try? NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        else { return nil }
        return text.string
    }

    /// Runs one of Xcode's own tools ("usr/bin/simctl") with Xcode's folder as the developer folder.
    nonisolated static func tool(_ developer: URL, _ relative: String, _ arguments: [String], onOutput: (@Sendable (String) -> Void)? = nil) async -> (status: Int32, output: String) {
        await withCheckedContinuation { done in
            let process = Process()
            process.executableURL = developer.appendingPathComponent(relative)
            process.arguments = arguments
            var env = ProcessInfo.processInfo.environment
            env["DEVELOPER_DIR"] = developer.path
            process.environment = env
            let pipe = Pipe()
            process.standardOutput = pipe; process.standardError = pipe
            let box = OutputBox()
            pipe.fileHandleForReading.readabilityHandler = { h in
                let data = h.availableData
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                box.append(text)
                onOutput?(text)
            }
            process.terminationHandler = { p in
                pipe.fileHandleForReading.readabilityHandler = nil
                if let rest = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) { box.append(rest) }
                done.resume(returning: (p.terminationStatus, box.text))
            }
            do { try process.run() } catch { done.resume(returning: (-1, "\(error.localizedDescription)")) }
        }
    }

    final class OutputBox: @unchecked Sendable {
        private let lock = NSLock(); private var parts: [String] = []
        func append(_ s: String) { lock.lock(); parts.append(s); lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return parts.joined() }
    }

    /// Where this Mac stands with Xcode, checked in order: there, new enough, terms agreed, setup finished.
    static func state() async -> IOSSimulator.XcodeState {
        guard let app = xcode() else { return .missing }
        let v = version(of: app)
        if let major = Int(v.split(separator: ".").first ?? ""), major < 15 { return .tooOld(v) }
        let dev = IOSSimulator.developerDir(xcode: app)
        if await tool(dev, "usr/bin/xcodebuild", ["-license", "check"]).status != 0 { return .termsNotAccepted }
        if await tool(dev, "usr/bin/xcodebuild", ["-checkFirstLaunchStatus"]).status != 0 { return .setupNotFinished }
        return .ready
    }

    /// Finishes Xcode's setup with Apple's own `xcodebuild`, which needs the Mac's password: macOS asks for it once, in its
    /// own box (AppleScript's "with administrator privileges"); Sparehost never sees it. With `agreed` (the person clicked
    /// Agree under Apple's terms, shown in the sheet) the same box first records that agreement (`-license accept`, as
    /// Xcode's own Agree button does), then installs the simulator parts (`-runFirstLaunch`). Nil on success, else why not.
    static func finishSetup(agreed: Bool) async -> String? {
        guard let dev = developerDir() else { return "Xcode is not on this Mac." }
        func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let tool = quoted(dev.path + "/usr/bin/xcodebuild")
        // This Xcode, whichever one xcode-select names.
        let command = "export DEVELOPER_DIR=\(quoted(dev.path)); " + (agreed ? "\(tool) -license accept && " : "") + "\(tool) -runFirstLaunch"
        let prompt = agreed ? "Sparehost is recording that you agreed to Xcode's terms and finishing Xcode's setup, so it can run iPhones and iPads."
                            : "Sparehost is finishing Xcode's setup, so it can run iPhones and iPads."
        let source = "do shell script \"\(command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with prompt \"\(prompt)\" with administrator privileges"
        return await MainActor.run {
            var error: NSDictionary?
            NSAppleScript(source: source)?.executeAndReturnError(&error)
            guard let error else { return nil }
            if (error[NSAppleScript.errorNumber] as? Int) == -128 { return "Cancelled." }
            return (error[NSAppleScript.errorMessage] as? String) ?? "Xcode's setup didn't finish."
        }
    }

    // MARK: iOS versions

    /// The iOS versions on this Mac.
    static func installed(_ dev: URL) async -> [IOSSimulator.Version] {
        let r = await tool(dev, "usr/bin/simctl", ["list", "runtimes", "-j"])
        return IOSSimulator.installed(simctlRuntimes: Data(r.output.utf8))
    }

    /// This Xcode's own iOS ("27.3"): newer iOS versions don't work with it.
    static func sdkVersion(_ dev: URL) async -> String? {
        let r = await tool(dev, "usr/bin/xcodebuild", ["-version", "-sdk", "iphonesimulator", "SDKVersion"])
        let v = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.status == 0 && !v.isEmpty ? v : nil
    }

    /// Everything the version pop-up offers: on this Mac, then what Apple's command can download.
    static func choices(_ dev: URL) async -> [IOSSimulator.Version] {
        async let here = installed(dev)
        async let newest = sdkVersion(dev)
        var down: [IOSSimulator.Version] = []
        if let (data, response) = try? await URLSession.shared.data(from: indexURL),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            down = IOSSimulator.downloadable(index: plist, newest: await newest)
        }
        return IOSSimulator.choices(installed: await here, downloadable: down)
    }

    // MARK: Device models

    /// The models a runtime can run (iPhones first, then iPads), each with its screen read from Xcode.
    static func models(_ dev: URL, runtimeID: String?, version: String? = nil) async -> [IOSSimulator.Model] {
        async let typesOut = tool(dev, "usr/bin/simctl", ["list", "devicetypes", "-j"])
        async let runtimesOut = tool(dev, "usr/bin/simctl", ["list", "runtimes", "-j"])
        guard let types = (try? JSONSerialization.jsonObject(with: Data(await typesOut.output.utf8)) as? [String: Any])?["devicetypes"] as? [[String: Any]]
        else { return [] }
        var allowed: Set<String>?
        if let runtimeID, let rts = (try? JSONSerialization.jsonObject(with: Data(await runtimesOut.output.utf8)) as? [String: Any])?["runtimes"] as? [[String: Any]],
           let rt = rts.first(where: { $0["identifier"] as? String == runtimeID }),
           let supported = rt["supportedDeviceTypes"] as? [[String: Any]] {
            allowed = Set(supported.compactMap { $0["identifier"] as? String })
        }
        var out: [IOSSimulator.Model] = []
        for t in types {
            guard let id = t["identifier"] as? String, let name = t["name"] as? String, let bundle = t["bundlePath"] as? String,
                  (t["productFamily"] as? String).map({ $0 == "iPhone" || $0 == "iPad" }) ?? (name.hasPrefix("iPhone") || name.hasPrefix("iPad")),
                  allowed?.contains(id) ?? true else { continue }
            // An iOS not downloaded yet: the model's own range of iOS versions (profile.plist) decides.
            if allowed == nil, let version {
                let profile = URL(fileURLWithPath: bundle).appendingPathComponent("Contents/Resources/profile.plist")
                if let data = try? Data(contentsOf: profile),
                   let p = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                    if let min = p["minRuntimeVersion"] as? String, IOSSimulator.newer(min, than: version) { continue }
                    if let max = p["maxRuntimeVersion"] as? String, IOSSimulator.newer(version, than: max) { continue }
                }
            }
            let caps = URL(fileURLWithPath: bundle).appendingPathComponent("Contents/Resources/capabilities.plist")
            guard let data = try? Data(contentsOf: caps),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let model = IOSSimulator.model(identifier: id, name: name, capabilities: plist) else { continue }
            out.append(model)
        }
        // iPhones before iPads; newest-looking first within each, as simctl lists oldest first.
        return out.filter { !$0.isPad }.reversed() + out.filter(\.isPad).reversed()
    }

    // MARK: Devices (Sparehost's own set, in the machine's folder)

    static func deviceSet(_ directory: URL) -> URL { directory.appendingPathComponent("devices") }

    static func simctl(_ dev: URL, set: URL, _ arguments: [String]) async -> (status: Int32, output: String) {
        try? FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
        return await tool(dev, "usr/bin/simctl", ["--set", set.path] + arguments)
    }

    struct Device: Equatable { var udid: String; var name: String; var type: String; var state: String }

    static func devices(_ dev: URL, set: URL) async -> [Device] {
        let r = await simctl(dev, set: set, ["list", "devices", "-j"])
        guard let root = try? JSONSerialization.jsonObject(with: Data(r.output.utf8)) as? [String: Any],
              let byRuntime = root["devices"] as? [String: [[String: Any]]] else { return [] }
        return byRuntime.values.flatMap { $0 }.compactMap { d in
            guard let udid = d["udid"] as? String, let name = d["name"] as? String else { return nil }
            return Device(udid: udid, name: name, type: d["deviceTypeIdentifier"] as? String ?? "", state: d["state"] as? String ?? "")
        }
    }

    /// The device for a model, made the first time it is asked for.
    static func device(_ dev: URL, set: URL, model: String, name: String, runtime: String) async throws -> Device {
        if let d = await devices(dev, set: set).first(where: { $0.type == model }) { return d }
        let r = await simctl(dev, set: set, ["create", name, model, runtime])
        let udid = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard r.status == 0, UUID(uuidString: udid) != nil else { throw Failure("Couldn't make \(name): \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))") }
        return Device(udid: udid, name: name, type: model, state: "Shutdown")
    }

    /// The runtime identifier for an iOS version on this Mac ("com.apple.CoreSimulator.SimRuntime.iOS-26-5").
    static func runtimeID(_ dev: URL, version: String) async -> String? {
        await installed(dev).first { $0.version == version }?.runtimeID
    }
}
