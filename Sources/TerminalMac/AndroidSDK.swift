import AppKit
import Darwin
import TerminalMacCore

/// Google's Android tools on this Mac (update 12): where they are, whether the person agreed to Google's terms, and getting
/// what is missing. They live in Android's own usual place, ~/Library/Android/sdk, so a copy Android Studio put there is used
/// and nothing is downloaded twice. No Android Studio and no Java are needed.
enum AndroidSDK {
    static var root: URL {
        if let test = ProcessInfo.processInfo.environment["SPAREHOST_ANDROID_SDK"] { return URL(fileURLWithPath: test) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk")
    }
    static var emulator: URL { root.appendingPathComponent("emulator/emulator") }
    static var adb: URL { root.appendingPathComponent("platform-tools/adb") }

    static func folder(_ package: AndroidEmulator.Package) -> URL { root.appendingPathComponent(package.folder) }
    /// Every package of Google's carries this file; Sparehost moves a package into place only once it is whole.
    static func isHere(_ package: AndroidEmulator.Package) -> Bool {
        FileManager.default.fileExists(atPath: folder(package).appendingPathComponent("source.properties").path)
    }

    // MARK: Google's lists

    static func catalog() async throws -> AndroidEmulator.Catalog {
        async let tools = list(AndroidEmulator.toolsList)
        async let images = list(AndroidEmulator.imagesList)
        return try await tools.merging(images)
    }
    private static func list(_ name: String) async throws -> AndroidEmulator.Catalog {
        let url = AndroidEmulator.repository.appendingPathComponent(name)
        var request = URLRequest(url: url, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 30)
        request.setValue("Sparehost", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("Google's list of Android versions couldn't be read. Try again later.") }
        return try AndroidEmulator.parse(data, base: url.deletingLastPathComponent())
    }

    /// What this Android needs that isn't here yet, in the order it is downloaded.
    static func missing(_ version: AndroidEmulator.Version, _ catalog: AndroidEmulator.Catalog) -> [AndroidEmulator.Package] {
        [catalog.package("platform-tools"), catalog.package("emulator"), version.package].compactMap { $0 }.filter { !isHere($0) }
    }

    // MARK: Google's terms

    static func agreed(_ catalog: AndroidEmulator.Catalog, _ id: String) -> Bool {
        guard let text = catalog.licenses[id] else { return false }
        let marks = (try? String(contentsOf: root.appendingPathComponent("licenses/\(id)"), encoding: .utf8)) ?? ""
        return AndroidEmulator.agreed(text, marks: marks)
    }
    /// The terms still to agree to, in the order the packages come.
    static func terms(_ packages: [AndroidEmulator.Package], _ catalog: AndroidEmulator.Catalog) -> [String] {
        var out: [String] = []
        for p in packages where !out.contains(p.license) && !agreed(catalog, p.license) { out.append(p.license) }
        return out
    }
    /// The person clicked Agree under these texts. Only the New sheet calls this: an agent can't agree for them.
    static func agree(_ ids: [String], _ catalog: AndroidEmulator.Catalog) throws {
        let folder = root.appendingPathComponent("licenses")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for id in ids where id.range(of: "^[a-z0-9-]+$", options: .regularExpression) != nil {
            guard let text = catalog.licenses[id], !agreed(catalog, id) else { continue }
            let file = folder.appendingPathComponent(id)
            let had = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            try (had + "\n" + AndroidEmulator.licenseMark(text)).write(to: file, atomically: true, encoding: .utf8)
        }
    }

    // MARK: Programs

    /// Runs a program of Google's to its end, with what it printed. `seconds`: it is ended after that (adb can wait for ever).
    static func run(_ program: URL, _ arguments: [String], seconds: Double = 30) async -> (status: Int32, output: Data) {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = program
                process.arguments = arguments
                process.environment = environment()
                process.standardInput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                let pipe = Pipe()
                process.standardOutput = pipe
                do { try process.run() } catch { done.resume(returning: (-1, Data())); return }
                let end = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: end)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                end.cancel()
                done.resume(returning: (process.terminationStatus, data))
            }
        }
    }
    static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["ANDROID_HOME"] = root.path
        env["ANDROID_SDK_ROOT"] = root.path
        env["TMPDIR"] = temporary.path + "/"
        return env
    }
    /// This account's own temporary folder, closed to others. The emulator hands over its picture only in a file there (or in
    /// /tmp): anywhere else, such as the phone's own folder in Application Support, it answers "Rejected shared memory handle".
    static let temporary: URL = {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let n = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        return (n > 0 && n <= buffer.count ? URL(fileURLWithPath: String(cString: buffer)) : FileManager.default.temporaryDirectory).resolvingSymlinksInPath()
    }()
    static func adb(_ serial: String, _ arguments: [String], seconds: Double = 30) async -> (status: Int32, text: String) {
        let r = await run(adb, ["-s", serial] + arguments, seconds: seconds)
        return (r.status, String(decoding: r.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    /// adb's own helper program, started on its own with nothing of Sparehost's open: it stays behind, as it does for any tool.
    static func startServer() async { _ = await run(adb, ["start-server"], seconds: 15) }

    /// The password of a running emulator's control line, new at each start: the emulator writes it in a file only this
    /// account can read, one file for each running emulator.
    static func controlToken(port: Int) -> String? {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/TemporaryItems/avd/running")
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "ini" {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let values = AndroidEmulator.values(text)
            if values["grpc.port"] == String(port), let token = values["grpc.token"], !token.isEmpty { return token }
        }
        return nil
    }

    /// Whether nothing on this Mac listens on a port of 127.0.0.1.
    static func isFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } != 0
    }
    /// A port for the emulator's control line: whatever macOS has free.
    static func anyFreePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 }
        }
        return ok ? Int(in_port_t(bigEndian: address.sin_port)) : nil
    }
}

/// An Android machine's own files: machines/<name>/avd/.
struct AndroidFolder {
    let machine: URL
    var home: URL { machine.appendingPathComponent("avd") }
    var avd: URL { home.appendingPathComponent("\(AndroidEmulator.avd).avd") }
    var ini: URL { home.appendingPathComponent("\(AndroidEmulator.avd).ini") }
    var config: URL { avd.appendingPathComponent("config.ini") }
    private var portFile: URL { home.appendingPathComponent("port") }

    var port: Int? { (try? String(contentsOf: portFile, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
    func keep(port: Int) { try? "\(port)\n".write(to: portFile, atomically: true, encoding: .utf8) }

    func write(device: AndroidEmulator.Device, version: AndroidEmulator.Version, memoryGiB: Int, cores: Int, diskGiB: Int) throws {
        try FileManager.default.createDirectory(at: avd, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try AndroidEmulator.config(device: device, image: version.package.folder, api: version.api, memoryGiB: memoryGiB, cores: cores, diskGiB: diskGiB)
            .write(to: config, atomically: true, encoding: .utf8)
        try pointer(api: version.api)
    }
    /// The emulator finds a phone through this small file, which holds its full path: written again at each start, so a moved
    /// or restored machine still works.
    func pointer(api: String) throws {
        try "avd.ini.encoding=UTF-8\npath=\(avd.path)\npath.rel=avd/\(AndroidEmulator.avd).avd\ntarget=android-\(api)\n".write(to: ini, atomically: true, encoding: .utf8)
    }

    /// The ports the other Android machines keep.
    static func otherPorts(_ store: Store, but name: String) -> Set<Int> {
        let folder = store.root.appendingPathComponent("machines")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return Set(names.filter { $0 != name }.compactMap { AndroidFolder(machine: folder.appendingPathComponent($0)).port })
    }
}
