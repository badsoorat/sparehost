import Foundation

/// Sparehost Companion for Windows, seen from this Mac: the words of the line to it (one JSON object a line, over a virtual
/// serial port), and the small disk that brings it into a Windows that doesn't have it yet. The program itself is
/// windows-companion/SparehostCompanion.cs, built inside Windows.
public enum WindowsCompanionLine {
    /// The newest one this Sparehost knows: `Build` in SparehostCompanion.cs. An older one inside is replaced over the line.
    public static let build = 3   // 2: Sync clipboard; 3: storage
    /// The serial port's name; QEMU's id for it, in its "the port was opened" event.
    public static let port = "com.sparehost.0", id = "companion"

    public static func ask(_ what: String, _ values: [String: String] = [:], id: String) -> Data {
        var object = values
        object["do"] = what; object["id"] = id
        return ((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()) + Data([0x0A])
    }

    /// Its answer's id and words, or what went wrong.
    public static func answer(_ line: Data) -> (id: String, result: Result<[String: String], Failure>)? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = object["id"] as? String else { return nil }
        let values = object.compactMapValues { $0 as? String }
        if values["ok"] == "true" { return (id, .success(values)) }
        return (id, .failure(Failure(values["error"] ?? "Windows didn't make the change.")))
    }

    // MARK: Bringing it in

    /// The folder on either disk: the answer disk of a new Windows, or the small disk for an existing one.
    public static let folder = "companion"
    public static let files = ["SparehostCompanion.cs", "setup.cmd", "add.cmd"]

    /// What goes on the disk. Windows' own tools want Windows' line ends, and the compiler a mark that the file is UTF-8.
    public static func diskFiles(_ read: (String) throws -> Data) throws -> [FATImage.File] {
        try files.map { name in
            let text = String(decoding: try read(name), as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
            return FATImage.File(path: "\(folder)/\(name)", data: (name.hasSuffix(".cs") ? Data([0xEF, 0xBB, 0xBF]) : Data()) + Data(text.utf8))
        }
    }

    /// Typed into Windows' Run box: finds Sparehost's disk, whatever its letter, and starts add.cmd on it.
    public static let command = "cmd /c \"for %d in (D E F G H I J K L) do if exist %d:\\\(folder)\\add.cmd %d:\\\(folder)\\add.cmd %d:\""

    public enum Note: Equatable { case none, asking, refused, running, added, failed(String) }

    /// The last note its scripts left in the raw disk image. Words of their own: a new Windows is ready even if adding this failed.
    public static func note(in image: Data) -> Note {
        func has(_ word: String) -> Range<Data.Index>? { image.range(of: Data(("SPAREHOST-COMPANION-" + word).utf8)) }
        if has("ADDED") != nil { return .added }
        if let found = has("FAILED:") {
            let rest = image[found.upperBound..<min(image.endIndex, found.upperBound + 60)].prefix { $0 >= 0x20 && $0 < 0x7F }
            return .failed(String(decoding: rest, as: UTF8.self).trimmingCharacters(in: .whitespaces))
        }
        if has("RUNNING") != nil { return .running }
        if has("REFUSED") != nil { return .refused }
        return has("ASKING") != nil ? .asking : .none
    }
}
