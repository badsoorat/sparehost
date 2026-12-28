import Foundation

public struct Failure: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct Arguments {
    public var positionals: [String] = []
    public var options: [String: String] = [:]
    public var flags: Set<String> = []
    public init(_ input: [String], flags allowedFlags: Set<String> = [], options allowedOptions: Set<String> = []) throws {
        var i = 0
        while i < input.count {
            let item = input[i]
            if item == "--" { positionals += input.dropFirst(i + 1); break }
            if item.hasPrefix("--") {
                let name = String(item.dropFirst(2))
                guard !flags.contains(name), options[name] == nil else { throw Failure("Duplicate option: \(item)") }
                if allowedFlags.contains(name) { flags.insert(name) }
                else if allowedOptions.contains(name) {
                    i += 1
                    guard i < input.count, !input[i].hasPrefix("--") else { throw Failure("Missing value for \(item)") }
                    options[name] = input[i]
                } else { throw Failure("Unknown option: \(item)") }
            } else { positionals.append(item) }
            i += 1
        }
    }
    public func integer(_ key: String, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
        guard let raw = options[key] else { return fallback }
        guard let value = Int(raw), range.contains(value) else { throw Failure("--\(key) must be in \(range)") }
        return value
    }
    public func machineName(default fallback: String = "default") throws -> String {
        guard positionals.count <= 1 else { throw Failure("Expected one VM name") }
        let name = positionals.first ?? fallback
        try validateName(name)
        return name
    }
}

public func validateName(_ name: String) throws {
    guard name.range(of: "^[a-zA-Z0-9][a-zA-Z0-9_-]{0,47}$", options: .regularExpression) != nil else {
        throw Failure("VM names must be 1–48 letters, numbers, underscores or hyphens, starting with a letter or number")
    }
}

public struct Machine: Codable {
    public var name: String
    public var cpu: Int
    public var memoryGiB: Int
    public var diskGiB: Int
    public var width: Int
    public var height: Int
    public var network: Bool
    public var installed: Bool
    /// 2 renders the guest at Retina density: twice the pixels for the same point size. Older VMs have none.
    public var scale: Int?
    public var displayScale: Int { scale == 2 ? 2 : 1 }
    /// the name its tab shows, if it was renamed. The folder name (`name`) stays its ID.
    public var displayName: String?
    /// The macOS inside, as Sparehost Companion reports it ("26.6.2", "25G..."), or as it was chosen when created.
    public var osVersion: String?
    public var osBuild: String?
    /// What it runs; nil (every machine.json from before 1.2.0) is macOS. Read it through `guest` (GuestOS.swift).
    public var os: GuestOS?
    /// iOS only: the device model it shows now, as Xcode names it ("com.apple.CoreSimulator.SimDeviceType.iPhone-17"), and
    /// that model's name ("iPhone 17"). Each model gets its own simulated device, kept in the machine's folder.
    public var device: String?
    public var deviceName: String?
    /// What its tab says: the name it was given, else its macOS ("macOS Tahoe"), else "macOS" for the first virtual
    /// Mac ("default" is never shown) or its folder name. A Windows one says "Windows 11".
    public var title: String {
        if let displayName, !displayName.trimmingCharacters(in: .whitespaces).isEmpty { return displayName }
        if isWindows { return WindowsName.title }
        if isUbuntu { return UbuntuName.title }
        if isAndroid { return AndroidEmulator.device(device)?.isTablet == true ? "Android tablet" : "Android phone" }
        if isIOS { return deviceName.map { $0.hasPrefix("iPad") ? "iPad" : "iPhone" } ?? "iPhone" }
        if let osVersion, let major = Int(osVersion.split(separator: ".").first ?? "") { return MacOSName.title(major: major) }
        return name == "default" ? "macOS" : name
    }
    /// "macOS Tahoe 26.6.2", "Windows 11 26H2", "Ubuntu 26.04 LTS", or nil before the version is known.
    public var versionTitle: String? {
        if isWindows { return WindowsName.full(build: osBuild) }
        if isUbuntu { return osVersion.map { UbuntuName.full(version: $0) } }
        if isIOS { return osVersion.map { "iOS \($0)" } }
        if isAndroid { return osVersion.map { "Android \($0)" } }
        return osVersion.map { MacOSName.full(version: MacOSVersion($0)?.description ?? $0) }
    }
    public init(name: String, cpu: Int, memoryGiB: Int, diskGiB: Int, width: Int = 1280, height: Int = 800, network: Bool = true, installed: Bool = false, scale: Int? = nil,
                displayName: String? = nil, osVersion: String? = nil, osBuild: String? = nil, os: GuestOS? = nil,
                device: String? = nil, deviceName: String? = nil) {
        self.name = name; self.cpu = cpu; self.memoryGiB = memoryGiB; self.diskGiB = diskGiB
        self.width = width; self.height = height; self.network = network; self.installed = installed; self.scale = scale
        self.displayName = displayName; self.osVersion = osVersion; self.osBuild = osBuild; self.os = os
        self.device = device; self.deviceName = deviceName
    }
}

public struct Request: Codable {
    public let id: UUID
    public let action: String
    public let arguments: [String: String]
    public let deadline: Date
    public init(action: String, arguments: [String: String] = [:], timeout: TimeInterval = 15) {
        id = UUID(); self.action = action; self.arguments = arguments; deadline = Date().addingTimeInterval(timeout)
    }
}

public struct Reply: Codable {
    public let id: UUID
    public let ok: Bool
    public let values: [String: String]
    public let error: String?
    public init(id: UUID, values: [String: String] = [:], error: String? = nil) {
        self.id = id; ok = error == nil; self.values = values; self.error = error
    }
}

public struct Store {
    /// Sparehost's own folder in ~/Library/Application Support (terminal-mac, which Sparehost is made from, uses
    /// "terminal-mac", so the two never share virtual Macs).
    public static let folderName = "Library/Application Support/Sparehost"
    public let root: URL
    /// True when this is the real folder in the user's home, not a test copy (SPAREHOST_HOME or an explicit root).
    public var isDefault: Bool {
        root.standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(Store.folderName).standardizedFileURL.path
    }
    public init(root: URL? = nil) {
        self.root = root ?? ProcessInfo.processInfo.environment["SPAREHOST_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(Store.folderName)
    }
    /// The virtual Mac a command means when it names none: "default" (the first one, from before 2.0) if it is still
    /// there, else the first by name ("default" can be deleted), else "default" (to be made).
    public var defaultName: String {
        let folder = root.appendingPathComponent("machines")
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).appendingPathComponent("machine.json").path) }
        if exists("default") { return "default" }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        return names.first { (try? validateName($0)) != nil && exists($0) } ?? "default"
    }
    public func directory(_ name: String) throws -> URL {
        try validateName(name)
        return root.appendingPathComponent("machines").appendingPathComponent(name)
    }
    public func load(_ name: String) throws -> Machine {
        let url = try directory(name).appendingPathComponent("machine.json")
        guard FileManager.default.fileExists(atPath: url.path) else { throw Failure("VM '\(name)' does not exist. `sparehost ls` lists the ones there; `sparehost create` makes one (see sparehost --help).") }
        return try JSONDecoder().decode(Machine.self, from: Data(contentsOf: url))
    }
    public func save(_ machine: Machine) throws {
        let data = try JSONEncoder().encode(machine)
        try data.write(to: directory(machine.name).appendingPathComponent("machine.json"), options: .atomic)
    }
}
