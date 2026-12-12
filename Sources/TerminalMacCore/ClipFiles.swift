import Foundation

/// Copied files on Sync clipboard's direct line (1.0.2): the checks the receiving side makes before it writes anything.
/// Paths arrive from the other Mac, so each is checked before it becomes a file in the cache folder.
public enum ClipFiles {
    /// The parts of a relative path that arrived on the line, or nil when it could reach outside the cache folder:
    /// empty, absolute, ".", "..", an empty part, a NUL, or a name longer than macOS allows.
    public static func safeComponents(_ path: String) -> [String]? {
        guard !path.isEmpty, !path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for part in parts {
            guard !part.isEmpty, part != ".", part != "..", !part.contains("\0"), part.utf8.count <= 255 else { return nil }
        }
        return parts
    }

    /// Room left on the disk after a paste: the files must fit with 1 GB to spare, so a paste never fills the disk.
    public static let spare: Int64 = 1 << 30
    public static func fits(_ bytes: Int64, available: Int64) -> Bool { bytes >= 0 && available - bytes >= spare }
}
