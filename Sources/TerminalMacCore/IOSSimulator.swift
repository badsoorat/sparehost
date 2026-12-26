import Foundation

/// iOS machines are Apple's iOS Simulator, run from the person's own Xcode. Nothing of Apple's ships with Sparehost: Xcode,
/// iOS and the device models all come from Apple, on this Mac. This file holds the parts that are plain logic (no process,
/// no window), so they can be tested: reading Apple's lists, the download's progress line, and a device's true size.
///
/// What was found by testing on 2026-12-18 (Xcode 27.3, macOS 26.6, M5):
///  - `xcodebuild -downloadPlatform iOS` downloads iOS 27.3 and 26.5 with no sign-in; it refuses 18.6 ("not available for
///    download"), which only Xcode ▸ Settings ▸ Components can get. So the one-click list is iOS 26 and later.
///  - Opening Xcode once did not finish its setup: `xcodebuild -checkFirstLaunchStatus` stayed 69 until
///    `xcodebuild -runFirstLaunch` ran with the Mac's password.
///  - `simctl bootstatus -b` says "Finished" while the phone still shows the Apple logo.
///  - `simctl runtime delete` can leave a second copy under a new id: delete, list again, delete what came back.
public enum IOSSimulator {
    /// The oldest iOS Sparehost offers to download: older ones can't be fetched by Apple's command.
    public static let oldestDownload = 26

    // MARK: Xcode

    /// Where Sparehost stands with Xcode, in the order the iOS tile checks it.
    public enum XcodeState: Equatable {
        case missing                 // no Xcode on this Mac
        case tooOld(String)          // an Xcode with no `-downloadPlatform` (before 15): its version
        case termsNotAccepted        // Xcode is there; Apple's terms are not agreed yet (only the person can: Agree… in the sheet)
        case setupNotFinished        // terms agreed; its simulator parts are not installed (Finish Setup…)
        case ready
    }

    /// The developer folder of an Xcode app ("/Applications/Xcode.app/Contents/Developer").
    public static func developerDir(xcode: URL) -> URL { xcode.appendingPathComponent("Contents/Developer") }

    // MARK: Versions

    /// One iOS version in the pop-up.
    public struct Version: Equatable, Hashable, Sendable {
        public var version: String          // "26.5"
        public var build: String            // "23F77"
        public var bytes: Int64?            // download size; nil when it is already on this Mac
        public var runtimeID: String?       // simctl's runtime identifier once it is on this Mac
        public var installed: Bool { runtimeID != nil }
        public var title: String { "iOS \(version)" }

        public init(version: String, build: String, bytes: Int64? = nil, runtimeID: String? = nil) {
            self.version = version; self.build = build; self.bytes = bytes; self.runtimeID = runtimeID
        }

        public var major: Int { Int(version.split(separator: ".").first ?? "") ?? 0 }
    }

    /// Orders "27.3" after "27.10"? No: compares number by number, so 26.10 > 26.9 and 27.0 > 26.5.
    public static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    /// The versions Apple's list offers for Apple silicon, final releases only (no beta or release candidate), from iOS 26
    /// on and no newer than this Xcode's iOS (`newest`, e.g. "27.3"). The newest build of each version wins.
    /// `index` is Apple's simulator list (the plist Xcode reads, `downloadables`).
    public static func downloadable(index: [String: Any], newest: String?) -> [Version] {
        guard let items = index["downloadables"] as? [[String: Any]] else { return [] }
        var best: [String: Version] = [:]
        for item in items {
            guard item["platform"] as? String == "com.apple.platform.iphoneos",
                  let sim = item["simulatorVersion"] as? [String: Any],
                  let version = sim["version"] as? String, let build = sim["buildUpdate"] as? String,
                  let name = item["name"] as? String else { continue }
            let lower = name.lowercased()
            if lower.contains("beta") || lower.contains("release candidate") { continue }
            // Apple silicon: an entry that names only arm64. Entries that name no architecture are the old universal
            // kind, which the command refuses for us.
            guard let arch = item["architectures"] as? [String], arch == ["arm64"] else { continue }
            let v = Version(version: version, build: build, bytes: (item["fileSize"] as? NSNumber)?.int64Value)
            guard v.major >= oldestDownload else { continue }
            if let newest, newer(version, than: newest) { continue }
            if let had = best[version], had.build >= build { continue }
            best[version] = v
        }
        return best.values.sorted { newer($0.version, than: $1.version) }
    }

    /// The iOS versions already on this Mac, from `simctl list runtimes -j`.
    public static func installed(simctlRuntimes json: Data) -> [Version] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let list = root["runtimes"] as? [[String: Any]] else { return [] }
        return list.compactMap { r in
            guard r["platform"] as? String == "iOS" || (r["identifier"] as? String)?.contains("SimRuntime.iOS") == true,
                  (r["isAvailable"] as? Bool) ?? true,
                  let version = r["version"] as? String, let id = r["identifier"] as? String else { return nil }
            return Version(version: version, build: r["buildversion"] as? String ?? "", runtimeID: id)
        }.sorted { newer($0.version, than: $1.version) }
    }

    /// The pop-up's list: what is on this Mac (any iOS, even one from Xcode's own window) and what Apple's command can fetch,
    /// newest first; a version on this Mac is listed once, as on this Mac.
    public static func choices(installed: [Version], downloadable: [Version]) -> [Version] {
        var out = installed
        for d in downloadable where !installed.contains(where: { $0.version == d.version }) { out.append(d) }
        return out.sorted { newer($0.version, than: $1.version) }
    }

    /// The pop-up's main list: the newest of each iOS (27, 26, 18…); the rest go under Older Versions.
    public static func split(_ all: [Version]) -> (main: [Version], older: [Version]) {
        var seen = Set<Int>(), main: [Version] = [], older: [Version] = []
        for v in all { if seen.insert(v.major).inserted { main.append(v) } else { older.append(v) } }
        return (main, older)
    }

    // MARK: Download

    /// One line of `xcodebuild -downloadPlatform`'s output, which rewrites itself with carriage returns:
    /// "Downloading iOS 26.5 Simulator (23F77) (arm64): 1.3% (107.3 MB of 8.52 GB)", then "…: Installing...", then "…: Done.".
    public struct DownloadLine: Equatable {
        public enum Stage: Equatable { case downloading(done: Int64, total: Int64), installing, done }
        public var stage: Stage
        public var fraction: Double? {
            if case let .downloading(done, total) = stage, total > 0 { return min(1, Double(done) / Double(total)) }
            return nil
        }
    }

    public static func parseDownload(_ text: String) -> DownloadLine? {
        // The output has no newlines while it downloads: take the last piece after a carriage return or "Downloading".
        let pieces = text.components(separatedBy: CharacterSet(charactersIn: "\r\n")).flatMap { $0.components(separatedBy: "Downloading ") }
        for piece in pieces.reversed() where !piece.trimmingCharacters(in: .whitespaces).isEmpty {
            if piece.contains("Done.") { return DownloadLine(stage: .done) }
            if piece.contains("Installing") { return DownloadLine(stage: .installing) }
            if let r = piece.range(of: #"\(([\d.]+) (bytes|KB|MB|GB|TB) of ([\d.]+) (bytes|KB|MB|GB|TB)\)"#, options: .regularExpression) {
                let inner = piece[r].dropFirst().dropLast().components(separatedBy: " ")
                guard inner.count == 5, let a = Double(inner[0]), let b = Double(inner[3]) else { continue }
                return DownloadLine(stage: .downloading(done: bytes(a, inner[1]), total: bytes(b, inner[4])))
            }
        }
        return nil
    }

    static func bytes(_ n: Double, _ unit: String) -> Int64 {
        let k: Double = ["bytes": 1, "KB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12][unit] ?? 1
        return Int64(n * k)
    }

    // MARK: Devices

    /// A device model (iPhone 17, iPad mini…), read from Xcode, never written into Sparehost.
    public struct Model: Equatable, Hashable, Sendable {
        public var identifier: String       // "com.apple.CoreSimulator.SimDeviceType.iPhone-17"
        public var name: String             // "iPhone 17"
        public var isPad: Bool
        public var pixels: CGSize           // the screen in pixels, upright (1206 × 2622)
        public var scale: Double            // pixels per point (3)
        public var pixelsPerInch: Double    // the real screen's density (460)
        public var cornerRadius: Double     // in the device's own points (62)

        public init(identifier: String, name: String, isPad: Bool, pixels: CGSize, scale: Double, pixelsPerInch: Double, cornerRadius: Double) {
            self.identifier = identifier; self.name = name; self.isPad = isPad; self.pixels = pixels
            self.scale = scale; self.pixelsPerInch = pixelsPerInch; self.cornerRadius = cornerRadius
        }

        /// The screen's real size in inches.
        public var inches: CGSize { CGSize(width: pixels.width / pixelsPerInch, height: pixels.height / pixelsPerInch) }
    }

    /// Reads a model from its `.simdevicetype` bundle's `capabilities.plist` (main-screen-width, -height, -scale, -pitch,
    /// DeviceCornerRadius). Nil when a key is missing.
    public static func model(identifier: String, name: String, capabilities: [String: Any]) -> Model? {
        func find(_ key: String, in any: Any) -> Any? {
            if let d = any as? [String: Any] {
                if let v = d[key] { return v }
                for v in d.values { if let f = find(key, in: v) { return f } }
            }
            return nil
        }
        func number(_ key: String) -> Double? { (find(key, in: capabilities) as? NSNumber)?.doubleValue }
        guard let w = number("main-screen-width"), let h = number("main-screen-height"),
              let pitch = number("main-screen-pitch"), pitch > 0 else { return nil }
        let scale = number("main-screen-scale") ?? 1
        let isPad = (find("DeviceClass", in: capabilities) as? String)?.lowercased() == "ipad"
            || identifier.contains("iPad") || name.hasPrefix("iPad")
        return Model(identifier: identifier, name: name, isPad: isPad, pixels: CGSize(width: w, height: h), scale: scale,
                     pixelsPerInch: pitch, cornerRadius: number("DeviceCornerRadius") ?? 0)
    }

    /// The window size, in the Mac's points, that shows the device at its true physical size, as a real one would look
    /// held against the screen. `macPointsPerInch` is the Mac screen's width in points over its width in inches
    /// (CGDisplayScreenSize). If that is taller than `fits` (the screen's free height) or wider, it shrinks to fit and
    /// `percent` says by how much.
    public struct TrueSize: Equatable {
        public var size: CGSize
        public var percent: Int     // 100 = true size
    }

    public static func trueSize(_ model: Model, landscape: Bool = false, macPointsPerInch: Double, fits: CGSize) -> TrueSize {
        var w = model.inches.width * macPointsPerInch, h = model.inches.height * macPointsPerInch
        if landscape { swap(&w, &h) }
        let k = min(1, fits.width / w, fits.height / h)
        return TrueSize(size: CGSize(width: (w * k).rounded(), height: (h * k).rounded()), percent: Int((k * 100).rounded()))
    }

    /// iPhone Mirroring's three sizes, measured on a Mac with it (2026-12-18): Smaller 212 × 471, Actual Size 318 × 701,
    /// Larger 410 × 898 points, one step each way. `step` -1, 0 or 1 from `actual`. Larger is as big as fits `fits`, up to
    /// Apple's step; nil when that is hardly bigger than Actual Size (on a small screen the true size already fills it).
    public static func phoneSize(_ actual: CGSize, step: Int, fits: CGSize) -> CGSize? {
        guard actual.width > 0, actual.height > 0 else { return nil }
        var k: Double = step < 0 ? 212.0 / 318.0 : step > 0 ? 410.0 / 318.0 : 1
        if step > 0 { k = min(k, fits.width / actual.width, fits.height / actual.height); if k < 1.05 { return nil } }
        return CGSize(width: (actual.width * k).rounded(), height: (actual.height * k).rounded())
    }
}

extension IOSSimulator {
    /// A Mac key code as the USB keyboard key the simulator takes (usage page 7), for typing into an iPhone or iPad from the
    /// Mac's keyboard and for agents' text. Command is the iPad's Command key, Option is Alt.
    public static func hid(mac: UInt16) -> UInt32? { hidTable[mac] }

    static let hidTable: [UInt16: UInt32] = [
        0x00: 0x04, 0x01: 0x16, 0x02: 0x07, 0x03: 0x09, 0x04: 0x0B, 0x05: 0x0A, 0x06: 0x1D, 0x07: 0x1B, 0x08: 0x06, 0x09: 0x19,
        0x0A: 0x64, 0x0B: 0x05, 0x0C: 0x14, 0x0D: 0x1A, 0x0E: 0x08, 0x0F: 0x15, 0x10: 0x1C, 0x11: 0x17, 0x12: 0x1E, 0x13: 0x1F,
        0x14: 0x20, 0x15: 0x21, 0x16: 0x23, 0x17: 0x22, 0x18: 0x2E, 0x19: 0x26, 0x1A: 0x24, 0x1B: 0x2D, 0x1C: 0x25, 0x1D: 0x27,
        0x1E: 0x30, 0x1F: 0x12, 0x20: 0x18, 0x21: 0x2F, 0x22: 0x0C, 0x23: 0x13, 0x24: 0x28, 0x25: 0x0F, 0x26: 0x0D, 0x27: 0x34,
        0x28: 0x0E, 0x29: 0x33, 0x2A: 0x31, 0x2B: 0x36, 0x2C: 0x38, 0x2D: 0x11, 0x2E: 0x10, 0x2F: 0x37, 0x30: 0x2B, 0x31: 0x2C,
        0x32: 0x35, 0x33: 0x2A, 0x35: 0x29, 0x36: 0xE7, 0x37: 0xE3, 0x38: 0xE1, 0x39: 0x39, 0x3A: 0xE2, 0x3B: 0xE0, 0x3C: 0xE5,
        0x3D: 0xE6, 0x3E: 0xE4, 0x4C: 0x58, 0x73: 0x4A, 0x74: 0x4B, 0x75: 0x4C, 0x77: 0x4D, 0x79: 0x4E, 0x7B: 0x50, 0x7C: 0x4F,
        0x7D: 0x51, 0x7E: 0x52,
        0x7A: 0x3A, 0x78: 0x3B, 0x63: 0x3C, 0x76: 0x3D, 0x60: 0x3E, 0x61: 0x3F, 0x62: 0x40, 0x64: 0x41, 0x65: 0x42, 0x6D: 0x43,
        0x67: 0x44, 0x6F: 0x45,
    ]
    public static let hidShift: UInt32 = 0xE1
}
