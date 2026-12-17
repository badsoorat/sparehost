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

    /// A copy's id from the other side: it names a folder in the cache, so only a UUID will do.
    public static func isID(_ id: String) -> Bool { UUID(uuidString: id) != nil }

    /// Kinds that point at files. They never cross as ordinary data: a clipboard here must only ever name files that were
    /// copied on this side, or that came over the line and lie in the cache folder.
    public static func namesFiles(_ kind: String, _ data: Data) -> Bool {
        let name = kind.lowercased()
        if name == "public.url" || name == "nsurlpboardtype" { return data.range(of: Data("file:".utf8)) != nil }
        return name.contains("file-url") || name.contains("filename") || name.contains("promise") || name.contains("furl") || name.contains("6675726c")
            || name.hasPrefix("com.apple.finder") || name == "io.github.badsoorat.sparehost.clipboard-files"
    }

    /// A different name for each copied file: two with one name (picked in search results) both cross, the second as "a 2.txt".
    public static func different(_ names: [String]) -> [String] {
        var taken = Set<String>()
        return names.map { name in
            let stem = (name as NSString).deletingPathExtension, end = (name as NSString).pathExtension
            var now = name, number = 2
            while !taken.insert(now.lowercased()).inserted { now = "\(stem) \(number)" + (end.isEmpty ? "" : ".\(end)"); number += 1 }
            return now
        }
    }

    /// Room left on the disk after a paste: the files must fit with 1 GB to spare, so a paste never fills the disk.
    public static let spare: Int64 = 1 << 30
    public static func fits(_ bytes: Int64, available: Int64) -> Bool { bytes >= 0 && available - bytes >= spare }
}
