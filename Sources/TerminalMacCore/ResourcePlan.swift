import Foundation

/// Picks memory and CPU cores for a new virtual Mac, and checks the host's disk, for the
/// "New Virtual Mac" sheet. Pure arithmetic: the app passes in what it measured on this Mac.
///
/// Units: memory sizes and the virtual disk are whole GiB, shown as "GB" the way Apple labels memory.
/// Free and missing disk space are shown in decimal GB, the way Finder shows them, so the number
/// matches what the user sees in Finder.
public struct ResourcePlan: Equatable, Sendable {
    public struct Size: Equatable, Sendable {
        public let memoryGiB: Int
        public let cores: Int
        public init(memoryGiB: Int, cores: Int) { self.memoryGiB = memoryGiB; self.cores = cores }
    }

    public enum MemoryStatus: Equatable, Sendable {
        /// The starting size fits.
        case ok
        /// Memory was lowered toward the image's minimum so all virtual Macs stay within the budget.
        case tight
        /// With the other virtual Macs, even the image's minimum goes over the budget. This one still gets the minimum
        /// (the second one starts smaller and the sheet says so); the Mac may slow down while
        /// both run.
        case overBudget
        /// The image's minimum is more than the budget even with no other virtual Mac: this Mac is too small for it.
        case notEnoughMemory
    }

    public enum DiskStatus: Equatable, Sendable {
        case ok
        /// Below the comfortable amount; `missingBytes` more would reach it.
        case low(missingBytes: Int64)
        /// Below the minimum to download and install; `missingBytes` more would reach the minimum.
        case notEnoughDisk(missingBytes: Int64)
    }

    // MARK: Named numbers

    /// Starting sizes per macOS major version. These are first guesses, to be replaced by values
    /// measured on real installs; until then the app may pass its own table to `init`.
    /// A major version not listed uses the nearest listed version below it (macOS 27 uses 26's).
    public static let startingSizes: [Int: Size] = [
        12: Size(memoryGiB: 4, cores: 2),
        13: Size(memoryGiB: 4, cores: 2),
        14: Size(memoryGiB: 4, cores: 2),
        15: Size(memoryGiB: 4, cores: 4),
        26: Size(memoryGiB: 6, cores: 4),
    ]
    /// Used only if a caller passes an empty table.
    public static let fallbackSize = Size(memoryGiB: 4, cores: 2)
    /// All virtual Macs together, this one included, stay within this share of the host's memory.
    public static let hostMemoryShare = 0.6
    /// A new virtual Mac gets at most this share of the host's cores (never below the image's minimum).
    public static let hostCoreShare = 0.5
    /// The virtual disk is sparse: it only takes space on the host as the guest fills it.
    public static let virtualDiskGiB = 64
    /// Free space beyond the download below which the sheet warns.
    public static let comfortableHeadroomGiB = 25
    /// Free space beyond the download below which the sheet blocks.
    public static let minimumHeadroomGiB = 15
    public static let bytesPerGiB: Int64 = 1_073_741_824
    public static let bytesPerGB: Int64 = 1_000_000_000

    // MARK: Result

    public let memoryGiB: Int
    public let cores: Int
    public let diskGiB: Int
    public let memory: MemoryStatus
    public let disk: DiskStatus
    public let freeDiskBytes: Int64
    public var memoryBytes: UInt64 { UInt64(memoryGiB) * UInt64(Self.bytesPerGiB) }

    /// - Parameters:
    ///   - hostMemoryBytes: `ProcessInfo.physicalMemory`.
    ///   - hostCores: `ProcessInfo.activeProcessorCount`.
    ///   - major: the macOS major version being installed.
    ///   - minimumMemoryBytes / minimumCores: the image's `VZMacOSConfigurationRequirements`.
    ///   - otherVMsMemoryGiB: memory already given to the other virtual Macs on this host.
    ///   - freeDiskBytes: free space on the volume that will hold the download and the virtual Mac.
    ///   - downloadBytes: the restore image's size; 0 when it is already on this Mac.
    ///   - sizes: the per-version table; defaults to `startingSizes`.
    public init(hostMemoryBytes: UInt64, hostCores: Int, major: Int,
                minimumMemoryBytes: UInt64, minimumCores: Int,
                otherVMsMemoryGiB: Int = 0, freeDiskBytes: Int64, downloadBytes: Int64 = 0,
                sizes: [Int: Size] = ResourcePlan.startingSizes) {
        let start = Self.size(for: major, in: sizes)
        let gib = UInt64(Self.bytesPerGiB)
        let minimumMemoryGiB = max(1, Int(minimumMemoryBytes / gib + (minimumMemoryBytes % gib == 0 ? 0 : 1)))
        let minimumCores = max(1, minimumCores)

        // Cores: the starting size, at least the image's minimum, at most half the host (unless the minimum needs more).
        let coreCap = max(minimumCores, Int(Double(max(hostCores, 0)) * Self.hostCoreShare))
        cores = min(max(start.cores, minimumCores), coreCap)

        // Memory: the starting size, at least the image's minimum, then the shared budget.
        let wanted = max(start.memoryGiB, minimumMemoryGiB)
        let budgetGiB = Double(hostMemoryBytes) * Self.hostMemoryShare / Double(gib)
        let roomGiB = Int((budgetGiB - Double(max(otherVMsMemoryGiB, 0))).rounded(.down))
        if wanted <= roomGiB {
            memoryGiB = wanted; memory = .ok
        } else if minimumMemoryGiB <= roomGiB {
            memoryGiB = roomGiB; memory = .tight
        } else if Double(minimumMemoryGiB) <= budgetGiB {
            memoryGiB = minimumMemoryGiB; memory = .overBudget
        } else {
            memoryGiB = minimumMemoryGiB; memory = .notEnoughMemory
        }

        // Disk.
        diskGiB = Self.virtualDiskGiB
        self.freeDiskBytes = freeDiskBytes
        let download = max(downloadBytes, 0)
        let minimumFree = download + Int64(Self.minimumHeadroomGiB) * Self.bytesPerGiB
        let comfortableFree = download + Int64(Self.comfortableHeadroomGiB) * Self.bytesPerGiB
        if freeDiskBytes < minimumFree {
            disk = .notEnoughDisk(missingBytes: minimumFree - freeDiskBytes)
        } else if freeDiskBytes < comfortableFree {
            disk = .low(missingBytes: comfortableFree - freeDiskBytes)
        } else {
            disk = .ok
        }
    }

    /// "4 GB memory, 2 cores, up to 64 GB disk. 52 GB free on this Mac."
    public var summary: String {
        let coreWord = cores == 1 ? "core" : "cores"
        return "\(memoryGiB) GB memory, \(cores) \(coreWord), up to \(diskGiB) GB disk. \(Self.gb(freeDiskBytes, roundUp: false)) GB free on this Mac."
    }

    /// Short reasons for the sheet to show under the summary; empty when everything fits.
    public var notes: [String] {
        var notes: [String] = []
        switch memory {
        case .ok: break
        case .tight: notes.append("Memory is tight: this virtual Mac gets \(memoryGiB) GB so your Mac keeps enough for itself and the other virtual Macs.")
        case .overBudget: notes.append("Memory is tight: this virtual Mac gets the \(memoryGiB) GB this macOS needs. With both running, your Mac may slow down; shut one down when you don't need it.")
        case .notEnoughMemory: notes.append("Not enough memory: this Mac has too little memory for the \(memoryGiB) GB this macOS needs.")
        }
        switch disk {
        case .ok: break
        case .low(let missing): notes.append("Disk space is low: free about \(Self.gb(missing, roundUp: true)) GB more to be comfortable.")
        case .notEnoughDisk(let missing): notes.append("Not enough disk space: free at least \(Self.gb(missing, roundUp: true)) GB more to start.")
        }
        return notes
    }

    /// The table row for a major version: exact, else the nearest listed version below, else the lowest listed.
    public static func size(for major: Int, in sizes: [Int: Size] = startingSizes) -> Size {
        if let exact = sizes[major] { return exact }
        if let below = sizes.keys.filter({ $0 < major }).max(), let size = sizes[below] { return size }
        if let lowest = sizes.keys.min(), let size = sizes[lowest] { return size }
        return fallbackSize
    }

    /// Whole decimal GB: rounded down for free space (never overstate it), up for missing space (never understate it).
    static func gb(_ bytes: Int64, roundUp: Bool) -> Int64 {
        let bytes = max(bytes, 0)
        return roundUp ? (bytes + bytesPerGB - 1) / bytesPerGB : bytes / bytesPerGB
    }
}
