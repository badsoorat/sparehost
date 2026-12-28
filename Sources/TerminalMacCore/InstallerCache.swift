import Foundation

/// The installers Sparehost downloaded, in `<root>/cache`: macOS (Apple restore images), since 1.2.0 Windows discs, and
/// since 1.5.0 Canonical's ready-made Ubuntu disks.
/// The user chooses whether to keep a downloaded installer or delete it from the app: `up` deletes the installer once macOS is installed unless `--keep-installer`, and
/// Settings ▸ General lists what is kept (or half downloaded) with a Delete button. A file the user picked with
/// "Choose Restore File…" lives elsewhere and is never listed or deleted.
public struct InstallerCache {
    public struct Item: Equatable, Identifiable {
        public let build: String
        /// Where the finished installer is (or will be).
        public let file: URL
        /// False while only part of it has been downloaded (a stopped setup picks it up from there).
        public let complete: Bool
        /// Space it takes now, the half-downloaded part included.
        public let bytes: Int64
        /// Everything Delete removes: the installer, the download's resume note, the half-downloaded file.
        public let parts: [URL]
        public var id: String { build }
        /// "macOS Tahoe", from the build number.
        public var title: String {
            if isWindows { return WindowsName.title }
            if isUbuntu { return UbuntuName.full(version: String(build.prefix { $0 != "-" })) }
            return InstallerCache.major(forBuild: build).map(MacOSName.title(major:)) ?? "macOS"
        }
        public var isWindows: Bool { file.pathExtension == "iso" }
        /// Canonical's ready-made disk, as it was downloaded ("Ubuntu-26.04-7fd0f52ad740.qcow2").
        public var isUbuntu: Bool { file.pathExtension == "qcow2" }
    }

    public let folder: URL
    public init(root: URL) { folder = root.appendingPathComponent("cache", isDirectory: true) }

    public static func fileName(build: String) -> String { "macOS-\(build).ipsw" }
    public static func discName(_ name: String) -> String { "Windows-\(name).iso" }
    public static func ubuntuName(_ name: String) -> String { "Ubuntu-\(name).qcow2" }

    /// The macOS major version a build number belongs to: 21A… is macOS 12, 24… is 15, 25… is 26 (Tahoe), and from
    /// Tahoe on the major version is the build's number plus one. Nil for anything that isn't a macOS build number.
    public static func major(forBuild build: String) -> Int? {
        let digits = build.prefix { $0.isNumber }
        guard let darwin = Int(digits), digits.count == 2, build.count > 2, build.dropFirst(2).first?.isLetter == true else { return nil }
        switch darwin {
        case 20...24: return darwin - 9
        case 25...: return darwin + 1
        default: return nil
        }
    }

    /// Kept and half-downloaded installers, newest macOS first.
    public func items() -> [Item] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return [] }
        var files = Set<String>()
        for name in names {
            for (prefix, kind) in [("macOS-", ".ipsw"), ("Windows-", ".iso"), ("Ubuntu-", ".qcow2")] {
                for suffix in [kind, kind + ".part", kind + ".resume"] where name.hasPrefix(prefix) && name.hasSuffix(suffix) {
                    let build = String(name.dropFirst(prefix.count).dropLast(suffix.count))
                    if build.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil { files.insert(prefix + build + kind) }
                }
            }
        }
        return files.map { name in
            let file = folder.appendingPathComponent(name)
            let build = String(file.deletingPathExtension().lastPathComponent.drop { $0 != "-" }.dropFirst())
            let complete = fm.fileExists(atPath: file.path)
            // .part: Sparehost's own partial download; .resume: a note left by 2.0 builds before 2026-12-10 (evening).
            let parts = [file, file.appendingPathExtension("part"), file.appendingPathExtension("resume")].filter { fm.fileExists(atPath: $0.path) }
            let bytes = parts.reduce(Int64(0)) { $0 + Self.size($1) }
            return Item(build: build, file: file, complete: complete, bytes: bytes, parts: parts)
        }.sorted { ($0.complete ? 1 : 0, Self.major(forBuild: $0.build) ?? 0, $0.build) > ($1.complete ? 1 : 0, Self.major(forBuild: $1.build) ?? 0, $1.build) }
    }

    /// Held by the setup downloading this build; a second setup of the same macOS waits for it.
    public func downloadLock(build: String) -> URL { folder.appendingPathComponent("download-\(build).lock") }

    /// A stopped installer download is deleted automatically.
    /// Deletes every partial download no setup is working on now (its download lock is free), and returns what went.
    /// Finished installers are never touched here.
    @discardableResult
    public func removeStoppedDownloads() -> [Item] {
        let fm = FileManager.default
        var removed: [Item] = []
        for item in items() where !FileLock.isHeld(downloadLock(build: item.build)) {
            let partial = item.parts.filter { $0 != item.file }
            guard !partial.isEmpty else { continue }
            for url in partial { try? fm.removeItem(at: url) }
            removed.append(Item(build: item.build, file: item.file, complete: item.complete,
                                bytes: partial.reduce(Int64(0)) { $0 + Self.size($1) }, parts: partial))
        }
        return removed
    }

    /// Deletes an installer for good (not to the Trash: the point is to free the space; Apple has it to download again).
    public func remove(_ item: Item) throws {
        for part in item.parts where FileManager.default.fileExists(atPath: part.path) {
            try FileManager.default.removeItem(at: part)
        }
    }

    public var totalBytes: Int64 { items().reduce(0) { $0 + $1.bytes } }

    static func size(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
        return Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
    }
}
