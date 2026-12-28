import Foundation

/// An Ubuntu release Sparehost can make a machine from: Canonical's own ready-made disk for Arm64 ("cloud image"), which
/// starts as it is, with no installer to click through. Sparehost downloads it from Canonical, checks it against
/// Canonical's list of SHA-256 sums, and its first start adds the desktop (UbuntuSetup).
public struct UbuntuRelease: Equatable, Sendable {
    /// "26.04"
    public let version: String
    public let lts: Bool
    /// About what the download weighs, for the space line before Canonical's server says so exactly.
    public let typicalBytes: Int64

    /// "Ubuntu 26.04 LTS"
    public var title: String { UbuntuName.full(version: version) }
    public var fileName: String { "ubuntu-\(version)-server-cloudimg-arm64.img" }
    var folder: String { "https://cloud-images.ubuntu.com/releases/\(version)/release/" }
    public var image: URL { URL(string: folder + fileName)! }
    /// Canonical's list of sums for that folder: "<64 hex digits> *<file name>" a line.
    public var sums: URL { URL(string: folder + "SHA256SUMS")! }
}

public enum UbuntuName {
    public static let title = "Ubuntu"
    /// Every April of an even year is a long-term release.
    public static func isLTS(_ version: String) -> Bool {
        let parts = version.split(separator: ".").compactMap { Int($0) }
        return parts.count >= 2 && parts[0] % 2 == 0 && parts[1] == 4
    }
    /// "Ubuntu 26.04 LTS" from "26.04" or "26.04.1".
    public static func full(version: String?) -> String {
        guard let version, !version.isEmpty else { return title }
        return "\(title) \(version)" + (isLTS(version) ? " LTS" : "")
    }
}

public enum UbuntuDownload {
    /// The newest first: a new machine gets the first unless another is chosen.
    public static let releases = [
        UbuntuRelease(version: "26.04", lts: true, typicalBytes: 930_000_000),
        UbuntuRelease(version: "24.04", lts: true, typicalBytes: 605_000_000),
    ]
    public static var newest: UbuntuRelease { releases[0] }

    public static func release(_ version: String?) throws -> UbuntuRelease {
        guard let version else { return newest }
        guard let found = releases.first(where: { $0.version == version }) else {
            throw Failure("Sparehost makes Ubuntu \(releases.map(\.version).joined(separator: " or ")), not \(version).")
        }
        return found
    }

    /// Over a secure connection, on Canonical's server for these disks (its redirects stay on it).
    public static func isCanonicals(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "cloud-images.ubuntu.com"
    }

    /// The sum Canonical lists for `fileName`: lower-case hex, 64 digits. nil when the list doesn't name the file.
    public static func checksum(for fileName: String, in sums: String) -> String? {
        for line in sums.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            let name = parts[1].hasPrefix("*") ? parts[1].dropFirst() : parts[1]
            let sum = parts[0].lowercased()
            if name == fileName, sum.count == 64, sum.allSatisfy(\.isHexDigit) { return sum }
        }
        return nil
    }

    /// Its name in the cache: the release and the start of its sum, since Canonical renews a release's disk every few
    /// weeks under the same name ("26.04-7fd0f52ad740").
    public static func cacheName(_ release: UbuntuRelease, checksum: String) -> String {
        "\(release.version)-\(checksum.prefix(12))"
    }
}
