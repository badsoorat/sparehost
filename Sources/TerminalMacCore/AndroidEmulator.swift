import CryptoKit
import Foundation

/// Android machines run on Google's own Android Emulator (update 12). Nothing of Google's ships with Sparehost: the emulator,
/// adb and Android itself all come from Google's servers, once the person has agreed to Google's terms. This file holds the
/// parts that are plain logic (no process, no window), so they can be tested: reading Google's package lists, the
/// agreement's record, a phone's settings file, and its ports.
public enum AndroidEmulator {
    public static let repository = URL(string: "https://dl.google.com/android/repository/")!
    public static let toolsList = "repository2-3.xml"
    public static let imagesList = "sys-img/google_apis_playstore/sys-img2-3.xml"
    /// The Android Sparehost picks at first: the one it was tested with, and the lightest of the recent ones.
    public static let recommended = "34"
    /// The oldest Android offered.
    public static let oldest = 30

    // MARK: Google's package lists

    /// One file of Google's, with the checksum its list gives.
    public struct File: Equatable, Hashable, Sendable {
        public var url: URL
        public var bytes: Int64
        public var sha1: String
        public init(url: URL, bytes: Int64, sha1: String) { self.url = url; self.bytes = bytes; self.sha1 = sha1 }
    }

    /// A package: "emulator", "platform-tools", or "system-images;android-34;google_apis_playstore;arm64-v8a".
    public struct Package: Equatable, Hashable, Sendable {
        public var path: String
        public var revision: String
        public var license: String
        public var file: File
        public init(path: String, revision: String, license: String, file: File) {
            self.path = path; self.revision = revision; self.license = license; self.file = file
        }
        /// Its folder in the SDK: the path with ";" as "/".
        public var folder: String { path.replacingOccurrences(of: ";", with: "/") }
    }

    /// One Android in the pop-up.
    public struct Version: Equatable, Hashable, Sendable {
        public var api: String              // "34", "37.2"
        public var package: Package
        public var installed: Bool
        public init(api: String, package: Package, installed: Bool = false) { self.api = api; self.package = package; self.installed = installed }

        public var major: Int { Int(api.split(separator: ".").first ?? "") ?? 0 }
        private var minor: Int { api.split(separator: ".").dropFirst().first.flatMap { Int($0) } ?? 0 }
        /// "14": Google's name for this API level.
        public var name: String {
            switch major {
            case 30: return "11"
            case 31: return "12"
            case 32: return "12L"
            default: return "\(major - 20)" + (minor > 0 ? ".\(minor)" : "")
            }
        }
        public var title: String { "Android \(name)" }
        /// Versions of one Android share a line in the pop-up (12 and 12L; 17 and 17.2).
        public var family: Int { major == 32 ? 31 : major }
    }

    public struct Catalog: Equatable, Sendable {
        public var packages: [Package]
        /// Google's terms, by the name its packages give them.
        public var licenses: [String: String]
        public init(packages: [Package] = [], licenses: [String: String] = [:]) { self.packages = packages; self.licenses = licenses }
        public func package(_ path: String) -> Package? { packages.first { $0.path == path } }
        public func merging(_ other: Catalog) -> Catalog {
            Catalog(packages: packages + other.packages, licenses: licenses.merging(other.licenses) { a, _ in a })
        }
    }

    /// Reads one of Google's lists: final releases only (its "stable" channel), the file for Apple silicon.
    /// `base` is the folder the list is in; the files' addresses are relative to it.
    public static func parse(_ xml: Data, base: URL) throws -> Catalog {
        let document = try XMLDocument(data: xml)
        guard let root = document.rootElement() else { return Catalog() }
        var out = Catalog()
        for node in root.elements(forName: "license") {
            if let id = node.attribute(forName: "id")?.stringValue, let text = node.stringValue { out.licenses[id] = text }
        }
        let stable = Set(root.elements(forName: "channel").filter { $0.stringValue == "stable" }.compactMap { $0.attribute(forName: "id")?.stringValue })
        for node in root.elements(forName: "remotePackage") {
            guard let path = node.attribute(forName: "path")?.stringValue,
                  let channel = node.elements(forName: "channelRef").first?.attribute(forName: "ref")?.stringValue, stable.contains(channel),
                  let license = node.elements(forName: "uses-license").first?.attribute(forName: "ref")?.stringValue else { continue }
            let revision = (node.elements(forName: "revision").first?.children ?? []).compactMap(\.stringValue).joined(separator: ".")
            for archive in node.elements(forName: "archives").first?.elements(forName: "archive") ?? [] {
                func text(_ name: String) -> String? { archive.elements(forName: name).first?.stringValue }
                if let os = text("host-os"), os != "macosx" { continue }
                if let arch = text("host-arch"), arch != "aarch64" { continue }
                guard let complete = archive.elements(forName: "complete").first,
                      let name = complete.elements(forName: "url").first?.stringValue,
                      let url = URL(string: name, relativeTo: base)?.absoluteURL, isGoogles(url),
                      let bytes = complete.elements(forName: "size").first?.stringValue.flatMap({ Int64($0) }), bytes > 0,
                      let sum = complete.elements(forName: "checksum").first?.stringValue?.lowercased(),
                      sum.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil else { continue }
                out.packages.append(Package(path: path, revision: revision, license: license, file: File(url: url, bytes: bytes, sha1: sum)))
                break
            }
        }
        return out
    }

    /// Only Google's own download server, over https.
    public static func isGoogles(_ url: URL) -> Bool { url.scheme == "https" && url.host == "dl.google.com" }

    /// The Androids with Google Play for Apple silicon: final ones only (no beta, no canary, no extension builds), newest first.
    public static func versions(_ catalog: Catalog, installed: (Package) -> Bool = { _ in false }) -> [Version] {
        catalog.packages.compactMap { package -> Version? in
            let parts = package.path.split(separator: ";").map(String.init)
            guard parts.count == 4, parts[0] == "system-images", parts[2] == "google_apis_playstore", parts[3] == "arm64-v8a",
                  parts[1].range(of: #"^android-\d+(\.\d+)?$"#, options: .regularExpression) != nil else { return nil }
            var api = String(parts[1].dropFirst("android-".count))
            if api.hasSuffix(".0") { api = String(api.dropLast(2)) }
            let v = Version(api: api, package: package, installed: installed(package))
            return v.major >= oldest ? v : nil
        }.sorted { IOSSimulator.newer($0.api, than: $1.api) }
    }

    /// The pop-up's main list: the newest of each Android; the rest go under Older Versions.
    public static func split(_ all: [Version]) -> (main: [Version], older: [Version]) {
        var seen = Set<Int>(), main: [Version] = [], older: [Version] = []
        for v in all { if seen.insert(v.family).inserted { main.append(v) } else { older.append(v) } }
        return (main, older)
    }

    // MARK: Google's terms

    /// What Android's own tools keep in the SDK's `licenses` folder once the person has agreed: the text's SHA-1. Sparehost keeps
    /// the same, so an agreement given in Android Studio counts here, and a new text is asked about again.
    public static func licenseMark(_ text: String) -> String {
        Insecure.SHA1.hash(data: Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether the file's marks (one a line) hold this text's.
    public static func agreed(_ text: String, marks: String) -> Bool {
        marks.split(whereSeparator: \.isNewline).contains { $0.trimmingCharacters(in: .whitespaces) == licenseMark(text) }
    }

    // MARK: Phones

    /// A phone or tablet's shape. Android takes any size; these are Google's own phones'.
    public struct Device: Equatable, Hashable, Sendable {
        public var id: String           // "pixel_8", the emulator's own name for it
        public var name: String         // "Pixel 8"
        public var width: Int, height: Int
        public var density: Int         // Android's dpi step, which sets how big things are drawn
        public var ppi: Double          // the real screen's points per inch, for the true-size window
        public var corner: Double       // the screen's corner radius in pixels
        public var isTablet: Bool
    }
    public static let devices = [
        Device(id: "pixel_8", name: "Pixel 8", width: 1080, height: 2400, density: 420, ppi: 428, corner: 100, isTablet: false),
        Device(id: "pixel_9_pro_xl", name: "Pixel 9 Pro XL", width: 1344, height: 2992, density: 480, ppi: 486, corner: 130, isTablet: false),
        Device(id: "pixel_tablet", name: "Pixel Tablet", width: 2560, height: 1600, density: 320, ppi: 276, corner: 40, isTablet: true),
    ]
    public static func device(_ wanted: String?) -> Device? {
        guard let wanted = wanted?.lowercased() else { return nil }
        return devices.first { $0.id == wanted || $0.name.lowercased() == wanted }
    }

    /// The phone's memory: 3 GB, or 2 on a Mac with 8.
    public static func memory(hostBytes: UInt64) -> Int { hostBytes > 9_000_000_000 ? 3 : 2 }
    public static func memoryChoices(hostBytes: UInt64, current: Int) -> [Int] {
        let most = max(4, Int(hostBytes / 1_073_741_824) / 2)
        return Set([2, 3, 4, 6, 8].filter { $0 <= most } + [current]).sorted()
    }

    public static func memoryRange(hostBytes: UInt64) -> ClosedRange<Int> { 2...max(4, Int(hostBytes / 1_073_741_824) / 2) }
    /// The most its storage grows to, by the free space: it takes only what is used (about 2 GB after the first start), but
    /// Google's emulator wants 1.2 times the whole of it free before the first start (37.3.10, 2026-12-26). Nil: not even the
    /// smallest fits.
    public static func diskGiB(freeBytes: Int64) -> Int? {
        newSizes(freeBytes: freeBytes).last { $0 <= 32 }
    }
    /// The smallest storage a phone gets: Android 14 with Google Play starts and works in it (2026-12-26).
    public static let minimumDiskGiB = 6
    public static let diskSizes = [6, 8, 12, 16, 24, 32, 48, 64, 96, 128, 256]
    public static func fitsNew(_ size: Int, freeBytes: Int64) -> Bool { Double(size) * 1.2 * 1_073_741_824 + 2_000_000_000 < Double(freeBytes) }
    /// What a new phone can be made with.
    public static func newSizes(freeBytes: Int64) -> [Int] { diskSizes.filter { fitsNew($0, freeBytes: freeBytes) } }
    /// More storage for a phone that has started (1.4.3): what is added has to fit on this Mac, with 2 GB to spare.
    public static func fitsRaised(_ size: Int, own: Int, freeBytes: Int64) -> Bool { Double(size - own) * 1_073_741_824 + 2_000_000_000 < Double(freeBytes) }
    public static func raisedSizes(own: Int, current: Int, freeBytes: Int64) -> [Int] {
        Set([own, current] + diskSizes.filter { $0 > own && fitsRaised($0, own: own, freeBytes: freeBytes) }).sorted()
    }
    /// The size of Android's own disk, from `config.ini`.
    public static func ownDiskGiB(_ config: String) -> Int? {
        values(config)["disk.dataPartition.size"].flatMap { $0.uppercased().hasSuffix("G") ? Int($0.dropLast()) : nil }
    }
    /// Android's name for a disk joined to its internal storage, from `sm list-volumes private`: "private:253,82 mounted <id>".
    /// Its own storage is the line "private mounted null".
    public static func joinedVolume(_ list: String) -> String? {
        for line in list.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ").map(String.init)
            if words.count == 3, words[0].hasPrefix("private:"), words[1] == "mounted", UUID(uuidString: words[2]) != nil { return words[2] }
        }
        return nil
    }
    /// Whether Android has a joined disk at all, ready or not.
    public static func hasAddedVolume(_ list: String) -> Bool { list.contains("private:") }
    /// The added disk, from `sm list-disks`: "disk:253,80".
    public static func addedDisk(_ list: String) -> String? {
        list.split(whereSeparator: \.isWhitespace).map(String.init).first { $0.range(of: #"^disk:\d+,\d+$"#, options: .regularExpression) != nil }
    }
    /// Free space to have before making one: the download, what it unpacks to (about twice that), and the smallest phone.
    public static func needs(download: Int64) -> Int64 { download * 3 + 10_000_000_000 }

    /// The name of the phone inside its own folder (`avd/sparehost.avd`).
    public static let avd = "sparehost"

    /// `config.ini`: what Android Studio's device manager would write, which needs Java and isn't here.
    public static func config(device: Device, image folder: String, api: String, memoryGiB: Int, cores: Int, diskGiB: Int) -> String {
        let values: [(String, String)] = [
            ("AvdId", avd), ("avd.ini.displayname", device.name), ("avd.ini.encoding", "UTF-8"),
            ("PlayStore.enabled", "yes"), ("abi.type", "arm64-v8a"), ("hw.cpu.arch", "arm64"),
            ("image.sysdir.1", folder.hasSuffix("/") ? folder : folder + "/"),
            ("tag.id", "google_apis_playstore"), ("tag.display", "Google Play"), ("target", "android-\(api)"),
            ("hw.device.manufacturer", "Google"), ("hw.device.name", device.id),
            ("hw.lcd.width", String(device.width)), ("hw.lcd.height", String(device.height)), ("hw.lcd.density", String(device.density)),
            ("hw.initialOrientation", device.width > device.height ? "landscape" : "portrait"),
            ("hw.cpu.ncore", String(cores)), ("hw.ramSize", String(memoryGiB * 1024)), ("vm.heapSize", "384"),
            ("disk.dataPartition.size", "\(diskGiB)G"),
            ("hw.gpu.enabled", "yes"), ("hw.gpu.mode", "host"), ("hw.keyboard", "yes"), ("hw.mainKeys", "no"), ("hw.dPad", "no"),
            ("hw.trackBall", "no"), ("hw.sdCard", "no"), ("hw.battery", "yes"), ("hw.accelerometer", "yes"), ("hw.gps", "yes"),
            ("hw.audioInput", "no"), ("hw.audioOutput", "yes"), ("hw.camera.back", "emulated"), ("hw.camera.front", "emulated"),
            ("showDeviceFrame", "no"), ("fastboot.forceColdBoot", "yes"), ("fastboot.forceFastBoot", "no"),
        ]
        return values.map { "\($0.0)=\($0.1)" }.joined(separator: "\n") + "\n"
    }

    /// "key=value" lines, as all of the emulator's own files are.
    public static func values(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let at = line.firstIndex(of: "=") else { continue }
            out[line[..<at].trimmingCharacters(in: .whitespaces)] = line[line.index(after: at)...].trimmingCharacters(in: .whitespaces)
        }
        return out
    }

    /// The settings file with some values changed, everything else (what the emulator added too) as it was.
    public static func changing(_ config: String, _ values: [String: String]) -> String {
        var left = values
        var lines = config.split(whereSeparator: \.isNewline).map { line -> String in
            let key = line.prefix { $0 != "=" }.trimmingCharacters(in: .whitespaces)
            guard let value = left.removeValue(forKey: key) else { return String(line) }
            return "\(key)=\(value)"
        }
        lines += left.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Sound, microphone, camera

    /// What a start passes for its sound, microphone and camera: the emulator's arguments, and the lines of `config.ini`.
    public struct Media: Equatable, Sendable {
        public var arguments: [String]
        public var config: [String: String]
    }
    /// The microphone needs the sound on: `-no-audio` takes the emulator's whole audio away. Without `-allow-host-audio` the phone
    /// hears silence.
    /// The camera's lines in the file always stay the made-up scene: only the arguments of this one start name the Mac's camera, so
    /// a phone started with Camera off can't have it left over from an earlier start.
    /// Still owed: a live proof that the Mac's camera reaches the phone. Google's emulator (37.3.10) has no camera entitlement in its
    /// signature, so macOS may keep the camera from it. "webcam0" is the first camera the emulator finds, which can be an iPhone's.
    public static func media(sound: Bool, microphone: Bool, camera: Bool) -> Media {
        let hears = sound && microphone
        var arguments: [String] = []
        if !sound { arguments.append("-no-audio") }
        if hears { arguments.append("-allow-host-audio") }
        if camera { arguments += ["-camera-back", "webcam0", "-camera-front", "webcam0"] }
        return Media(arguments: arguments, config: ["hw.audioInput": hears ? "yes" : "no", "hw.camera.back": "emulated", "hw.camera.front": "emulated"])
    }

    // MARK: Ports

    /// The emulator's console ports adb looks at by itself: even, 5554 to 5584; adb's own is the next one up. The phone's
    /// name for adb is "emulator-<port>", so each machine keeps the port it first got.
    public static let ports = Array(stride(from: 5554, through: 5584, by: 2))
    public static func serial(port: Int) -> String { "emulator-\(port)" }
    /// Its own port if that is free now, else the first one free that no other machine keeps, else any free one.
    public static func port(kept: Int?, others: Set<Int>, isFree: (Int) -> Bool) -> Int? {
        if let kept, ports.contains(kept), isFree(kept) { return kept }
        return ports.first { !others.contains($0) && isFree($0) } ?? ports.first(where: isFree)
    }

    // MARK: Clipboard

    public static let plainText = "public.utf8-plain-text"
    /// The emulator's clipboard line carries text only: a copy's text, or the address of a copied link.
    public static func clipboardKinds(of types: [String]) -> [String] {
        [plainText, "public.url"].first(where: types.contains).map { [$0] } ?? []
    }
    /// The text of a copy; several copied items go as lines. Nil: there is no text in it.
    public static func clipboardText(_ items: [[String: Data]]) -> String? {
        let texts = items.compactMap { ($0[plainText] ?? $0["public.url"]).flatMap { String(data: $0, encoding: .utf8) } }.filter { !$0.isEmpty }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }
    /// The text in the emulator's message; empty when the phone's clipboard has none.
    public static func clipboardText(message: Data) -> String {
        for case let (1, .bytes(text)) in GRPCWire.fields(message) { return String(decoding: text, as: UTF8.self) }
        return ""
    }
    /// Android hands a copy to an app in one piece of at most 1 MB, two bytes a letter.
    public static let clipboardLimit = 400_000

    // MARK: Keys

    /// Android's own key numbers for `adb shell input keyevent`, by the names Sparehost's agents use.
    public static let keys: [String: Int] = [
        "home": 3, "back": 4, "recents": 187, "apps": 187, "lock": 26, "power": 26, "volumeup": 24, "volumedown": 25,
        "return": 66, "enter": 66, "tab": 61, "escape": 111, "esc": 111, "space": 62, "backspace": 67, "delete": 67, "forwarddelete": 112,
        "up": 19, "down": 20, "left": 21, "right": 22, "pageup": 92, "pagedown": 93, "end": 123, "search": 84, "menu": 82, "wake": 224,
    ]
}
