import Foundation

// The rules behind Sparehost's Home (update 3): keep any number of virtual Macs, limited only by disk space, and run
// at most two macOS at once (Apple's limit). Pure logic, tested by scripts/test.sh; the app and the command line use it.

/// Apple runs at most two macOS virtual machines at once on a Mac; one being set up counts, as installing runs it. Windows
/// ones don't count (1.2.0): only this Mac's memory limits them.
public enum RunLimit {
    public static let maxRunningMacOS = 2

    /// Room to start one more, with `running` started (here or by another Sparehost process) and `settingUp` setups.
    public static func canStart(running: Int, settingUp: Int) -> Bool { running + settingUp < maxRunningMacOS }
}

/// Default names count up: "macOS Tahoe", then "macOS Tahoe 2", "macOS Tahoe 3"…
public enum NameMaker {
    public static func unique(_ base: String, taken: Set<String>) -> String {
        guard taken.contains(base) else { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }
}

/// Home's order: most recently used first, like Figma's Recents. Never used: newest made first, then by title.
public enum HomeOrder {
    public struct Entry: Equatable {
        public let name: String
        public let title: String
        public let lastUsed: Date?
        public let made: Date?
        public init(name: String, title: String, lastUsed: Date?, made: Date?) {
            self.name = name; self.title = title; self.lastUsed = lastUsed; self.made = made
        }
    }

    public static func sorted(_ entries: [Entry]) -> [Entry] {
        entries.sorted { a, b in
            let ta = a.lastUsed ?? a.made ?? .distantPast, tb = b.lastUsed ?? b.made ?? .distantPast
            if ta != tb { return ta > tb }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
    }
}

/// Home's top line and each card's size.
public enum HomeSummary {
    /// "8 virtual machines · 152 GB · 2 running · 149 GB free on this Mac" (the running part only while one runs or
    /// is set up). Sizes in decimal GB, as Finder shows them.
    public static func line(count: Int, usedBytes: Int64, freeBytes: Int64, running: Int = 0) -> String {
        let word = count == 1 ? "virtual machine" : "virtual machines"
        guard count > 0 else { return "\(gb(freeBytes)) free on this Mac" }
        let runningPart = running > 0 ? " · \(running) running" : ""
        return "\(count) \(word) · \(gb(usedBytes))\(runningPart) · \(gb(freeBytes)) free on this Mac"
    }

    /// "22 GB"; "0.4 GB" under 1 GB; "5 MB" under 0.1 GB (a virtual Mac not set up yet); "0 GB" for nothing.
    public static func gb(_ bytes: Int64) -> String {
        let value = Double(max(bytes, 0)) / 1e9
        if value > 0, value < 0.1 { return "\(max(1, Int((value * 1000).rounded()))) MB" }
        if value > 0, value < 1 { return String(format: "%.1f GB", value) }
        return "\(Int(value.rounded())) GB"
    }
}

/// Space on disk, measured the way Finder does.
public enum DiskSpace {
    /// Free space for the folder (or the nearest folder above it that exists), as macOS offers it to important files.
    public static func free(at url: URL) -> Int64 {
        let values = try? existing(url).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }
    /// Only what is empty this moment, without what macOS would clear away for important files: Google's emulator counts this,
    /// and refuses to make a phone's storage when it is too little.
    public static func empty(at url: URL) -> Int64 {
        let values = try? existing(url).resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Int64(values?.volumeAvailableCapacity ?? 0)
    }
    private static func existing(_ url: URL) -> URL {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" { probe.deleteLastPathComponent() }
        return probe
    }

    /// What a folder really takes: the disk image is sparse, so its size on disk, not its 64 GB length, is counted.
    public static func used(folder: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { total += Int64(values?.totalFileAllocatedSize ?? 0) }
        }
        return total
    }
}
