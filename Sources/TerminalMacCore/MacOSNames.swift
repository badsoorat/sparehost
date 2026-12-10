import Foundation

/// Marketing names for macOS, for the "New Virtual Mac" sheet. Pure lookup, no network.
public enum MacOSName {
    /// Major version → Apple's marketing name. A version missing here shows as "macOS N", so a new
    /// release that is not listed yet still reads correctly, only without its name.
    public static let names: [Int: String] = [12: "Monterey", 13: "Ventura", 14: "Sonoma", 15: "Sequoia", 26: "Tahoe"]

    /// "macOS Sonoma" for 14; "macOS 27" for a major version without a known name.
    public static func title(major: Int) -> String {
        if let name = names[major] { return "macOS \(name)" }
        return "macOS \(major)"
    }

    /// "macOS Sonoma 14.8.1" for "14.8.1"; "macOS 27.2.1" when the major version has no known name.
    public static func full(version: String) -> String {
        let version = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let major = MacOSVersion(version)?.major, let name = names[major] else {
            return version.isEmpty ? "macOS" : "macOS \(version)"
        }
        return "macOS \(name) \(version)"
    }
}

/// A macOS version such as 14.8.1, ordered numerically (14.10 is newer than 14.9).
/// Built from ipsw.me strings or from `VZMacOSRestoreImage.operatingSystemVersion`.
public struct MacOSVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int = 0, patch: Int = 0) {
        self.major = major; self.minor = minor; self.patch = patch
    }

    public init(_ version: OperatingSystemVersion) {
        self.init(major: version.majorVersion, minor: version.minorVersion, patch: version.patchVersion)
    }

    /// Accepts "14", "14.8" or "14.8.1". Anything else (letters, empty parts, more than three parts) is nil.
    public init?(_ string: String) {
        let parts = string.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(part) else { return nil }
            numbers.append(number)
        }
        while numbers.count < 3 { numbers.append(0) }
        self.init(major: numbers[0], minor: numbers[1], patch: numbers[2])
    }

    public static func < (lhs: MacOSVersion, rhs: MacOSVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    /// "14.8.1" or "14.8"; a zero patch is left out and a zero minor kept ("26.0"), the way Apple writes them.
    public var description: String {
        patch != 0 ? "\(major).\(minor).\(patch)" : "\(major).\(minor)"
    }
}
