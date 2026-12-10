import Foundation

/// The list of macOS versions the "New Virtual Mac" sheet offers, read from ipsw.me's list for
/// Apple's virtual Mac model (VirtualMac2,1). ipsw.me only supplies the list; every download link
/// kept here points at Apple's own servers, and anything newer than what this Mac's Virtualization
/// framework supports (`VZMacOSRestoreImage.latestSupported`) is left out.
///
/// Real data, checked 2026-12-10: 61 entries, macOS 12.4 to 27.2.1, every one https on
/// `updates.cdn-apple.com`, every one with sha1sum, sha256sum and filesize, and every one marked
/// `"signed": false` (ipsw.me does not track signing for the virtual Mac), so signing is ignored.
public struct RestoreCatalog: Equatable, Sendable {
    public struct Entry: Equatable, Hashable, Sendable {
        /// "14.6.1", as ipsw.me writes it.
        public let version: String
        /// Apple's build id, e.g. "23G93".
        public let build: String
        /// Always https on an Apple-owned host (see `isAppleDownload`).
        public let url: URL
        /// Lowercase hex, 40 characters.
        public let sha1: String
        /// Lowercase hex, 64 characters, when ipsw.me has it.
        public let sha256: String?
        /// Download size in bytes (ipsw.me's `filesize`).
        public let sizeBytes: Int64
        public let major: Int
        public let parsedVersion: MacOSVersion
        /// "macOS Sonoma".
        public var title: String { MacOSName.title(major: major) }
        /// "macOS Sonoma 14.6.1".
        public var fullTitle: String { MacOSName.full(version: version) }
    }

    /// ipsw.me's list of restore images for Apple's virtual Mac.
    public static let endpoint = URL(string: "https://api.ipsw.me/v4/device/VirtualMac2,1?type=ipsw")!
    public static let deviceIdentifier = "VirtualMac2,1"
    /// Apple's Virtualization framework installs macOS 12 and later only.
    public static let minimumMajor = 12
    /// Apple-owned download hosts. The only host in the real data is updates.cdn-apple.com; any
    /// other subdomain of Apple's cdn-apple.com is accepted too. Nothing else, not even mirrors.
    public static let appleHostSuffixes = [".cdn-apple.com"]
    /// The ipsw.me answer is about 30 KB; refuse anything far bigger.
    public static let maximumResponseBytes = 4 * 1024 * 1024

    /// The newest build of each major version, newest major first. This is the main list.
    public let latest: [Entry]
    /// Every kept build, newest first. For the "all versions" list.
    public let all: [Entry]

    /// - Parameters:
    ///   - json: the body of `endpoint`.
    ///   - appleNewest: `VZMacOSRestoreImage.latestSupported`'s version; anything newer is dropped.
    public init(json: Data, appleNewest: MacOSVersion) throws {
        let device: Device
        do { device = try JSONDecoder().decode(Device.self, from: json) }
        catch { throw Failure("The list of macOS versions could not be read.") }
        guard let firmwares = device.firmwares else { throw Failure("The list of macOS versions is empty.") }

        var seenBuilds = Set<String>()
        var kept: [Entry] = []
        for raw in firmwares {
            guard let entry = RestoreCatalog.entry(raw, appleNewest: appleNewest), seenBuilds.insert(entry.build).inserted else { continue }
            kept.append(entry)
        }
        all = kept.sorted(by: RestoreCatalog.newerFirst)
        var majors = Set<Int>()
        latest = all.filter { majors.insert($0.major).inserted }
    }

    /// Downloads the list from ipsw.me. Throws on a network error, a non-200 answer or an unreadable body.
    public static func fetch(session: URLSession = .shared, appleNewest: MacOSVersion) async throws -> RestoreCatalog {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Failure("The list of macOS versions is not available right now.")
        }
        guard data.count <= maximumResponseBytes else { throw Failure("The list of macOS versions was unexpectedly large.") }
        return try RestoreCatalog(json: data, appleNewest: appleNewest)
    }

    /// True only for https links to an Apple-owned host, without a login part or an unusual port.
    public static func isAppleDownload(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(), !host.isEmpty else { return false }
        return appleHostSuffixes.contains { host.hasSuffix($0) && host.count > $0.count }
    }

    // MARK: - Private

    private struct Device: Decodable {
        let firmwares: [Firmware]?
    }

    /// Every field optional: one odd entry is skipped instead of failing the whole list.
    private struct Firmware: Decodable {
        let identifier: String?
        let version: String?
        let buildid: String?
        let sha1sum: String?
        let sha256sum: String?
        let filesize: Int64?
        let url: String?
    }

    private static func entry(_ raw: Firmware, appleNewest: MacOSVersion) -> Entry? {
        if let identifier = raw.identifier, identifier != deviceIdentifier { return nil }
        guard let versionText = raw.version?.trimmingCharacters(in: .whitespaces),
              let version = MacOSVersion(versionText),
              version.major >= minimumMajor, version <= appleNewest,
              let build = raw.buildid?.trimmingCharacters(in: .whitespaces), !build.isEmpty,
              let link = raw.url, let url = URL(string: link), isAppleDownload(url),
              let sha1 = hex(raw.sha1sum, length: 40),
              let size = raw.filesize, size > 0 else { return nil }
        return Entry(version: versionText, build: build, url: url, sha1: sha1, sha256: hex(raw.sha256sum, length: 64),
                     sizeBytes: size, major: version.major, parsedVersion: version)
    }

    private static func hex(_ value: String?, length: Int) -> String? {
        guard let value = value?.lowercased(), value.count == length,
              value.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return nil }
        return value
    }

    /// Newer version first; for the same version, the higher build id first (e.g. a re-released build).
    private static func newerFirst(_ a: Entry, _ b: Entry) -> Bool {
        if a.parsedVersion != b.parsedVersion { return a.parsedVersion > b.parsedVersion }
        return a.build.compare(b.build, options: .numeric) == .orderedDescending
    }
}
