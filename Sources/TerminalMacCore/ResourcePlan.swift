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
    /// Windows 11 (1.2.0): what it starts with, the least Microsoft allows, and the room it needs beside its disc
    /// (it takes 11 GB once installed, about 12 while it installs, and its first updates want the rest).
    public static let windowsSizes = [11: Size(memoryGiB: 8, cores: 4)]
    public static let windowsMinimumMemoryGiB = 4, windowsMinimumCores = 2
    public static let windowsHeadroomGiB = 21, windowsComfortableGiB = 31
    /// Ubuntu Desktop (1.5.0): what Canonical asks for (4 GB, 2 cores), and the room beside its download: the desktop
    /// takes about 8 GB once it is added.
    public static let ubuntuSizes = [24: Size(memoryGiB: 4, cores: 4)]
    public static let ubuntuMinimumMemoryGiB = 4, ubuntuMinimumCores = 2
    public static let ubuntuHeadroomGiB = 10, ubuntuComfortableGiB = 20
    public static let bytesPerGiB: Int64 = 1_073_741_824
    public static let bytesPerGB: Int64 = 1_000_000_000

    // MARK: Result

    public let memoryGiB: Int
    public let cores: Int
    public let diskGiB: Int
    public let memory: MemoryStatus
    public let disk: DiskStatus
    public let freeDiskBytes: Int64
    /// The restore image still to download (0 when it is already on this Mac).
    public let downloadBytes: Int64
    private let headroomGiB: Int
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
                sizes: [Int: Size] = ResourcePlan.startingSizes,
                headroomGiB: Int = ResourcePlan.minimumHeadroomGiB, comfortableGiB: Int = ResourcePlan.comfortableHeadroomGiB) {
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
        self.downloadBytes = max(downloadBytes, 0)
        self.headroomGiB = headroomGiB
        disk = Self.diskStatus(freeDiskBytes: freeDiskBytes, downloadBytes: downloadBytes, minimum: headroomGiB, comfortable: comfortableGiB)
    }

    /// The sizes for a new Windows 11 machine.
    public static func windows(hostMemoryBytes: UInt64, hostCores: Int, otherVMsMemoryGiB: Int, freeDiskBytes: Int64, downloadBytes: Int64) -> ResourcePlan {
        ResourcePlan(hostMemoryBytes: hostMemoryBytes, hostCores: hostCores, major: 11,
                     minimumMemoryBytes: UInt64(windowsMinimumMemoryGiB) * UInt64(bytesPerGiB), minimumCores: windowsMinimumCores,
                     otherVMsMemoryGiB: otherVMsMemoryGiB, freeDiskBytes: freeDiskBytes, downloadBytes: downloadBytes,
                     sizes: windowsSizes, headroomGiB: windowsHeadroomGiB, comfortableGiB: windowsComfortableGiB)
    }

    /// The sizes for a new Ubuntu machine.
    public static func ubuntu(hostMemoryBytes: UInt64, hostCores: Int, otherVMsMemoryGiB: Int, freeDiskBytes: Int64, downloadBytes: Int64) -> ResourcePlan {
        ResourcePlan(hostMemoryBytes: hostMemoryBytes, hostCores: hostCores, major: 24,
                     minimumMemoryBytes: UInt64(ubuntuMinimumMemoryGiB) * UInt64(bytesPerGiB), minimumCores: ubuntuMinimumCores,
                     otherVMsMemoryGiB: otherVMsMemoryGiB, freeDiskBytes: freeDiskBytes, downloadBytes: downloadBytes,
                     sizes: ubuntuSizes, headroomGiB: ubuntuHeadroomGiB, comfortableGiB: ubuntuComfortableGiB)
    }

    /// The one disk rule for a new virtual Mac, shared by the app's New Virtual Mac form and the command line's
    /// `create` and `up`: disk space is the only limit on how many virtual Macs a Mac keeps.
    public static func diskStatus(freeDiskBytes: Int64, downloadBytes: Int64, minimum: Int = minimumHeadroomGiB,
                                  comfortable: Int = comfortableHeadroomGiB) -> DiskStatus {
        let download = max(downloadBytes, 0)
        let minimumFree = download + Int64(minimum) * bytesPerGiB
        let comfortableFree = download + Int64(comfortable) * bytesPerGiB
        if freeDiskBytes < minimumFree { return .notEnoughDisk(missingBytes: minimumFree - freeDiskBytes) }
        if freeDiskBytes < comfortableFree { return .low(missingBytes: comfortableFree - freeDiskBytes) }
        return .ok
    }

    /// The command line's refusal when the disk can't hold another virtual Mac; nil when it can.
    public static func diskRefusal(freeDiskBytes: Int64, downloadBytes: Int64, minimum: Int = minimumHeadroomGiB) -> String? {
        guard case .notEnoughDisk(let missing) = diskStatus(freeDiskBytes: freeDiskBytes, downloadBytes: downloadBytes, minimum: minimum) else { return nil }
        return "Not enough disk space for another virtual machine: \(gb(freeDiskBytes, roundUp: false)) GB free; free at least \(gb(missing, roundUp: true)) GB more."
    }

    /// "4 GB memory, 2 cores, up to 64 GB disk. 52 GB free on this Mac."
    public var summary: String {
        let coreWord = cores == 1 ? "core" : "cores"
        return "\(memoryGiB) GB memory, \(cores) \(coreWord), up to \(diskGiB) GB disk. \(Self.gb(freeDiskBytes, roundUp: false)) GB free on this Mac."
    }

    /// New Virtual Mac's space line (1.1.0, Home): "Needs about 33 GB free to start · 158 GB free on this Mac".
    public var spaceLine: String {
        let needed = neededBytes
        return "Needs about \(Self.gb(needed, roundUp: true)) GB free to start · \(Self.gb(freeDiskBytes, roundUp: false)) GB free on this Mac"
    }

    /// What it takes to start: the download (if any) and the room macOS needs to install and run.
    public var neededBytes: Int64 { downloadBytes + Int64(headroomGiB) * Self.bytesPerGiB }

    /// New Virtual Mac's disk line since the 1.1.0 redesign: "Needs 35 GB · 158 GB available".
    public var needLine: String {
        "Needs \(Self.gb(neededBytes, roundUp: true)) GB · \(Self.gb(freeDiskBytes, roundUp: false)) GB available"
    }

    /// How much of the free space it takes, 0 to 1 (the sheet's level meter).
    public var spaceFraction: Double { freeDiskBytes > 0 ? min(1, Double(neededBytes) / Double(freeDiskBytes)) : 1 }

    /// One short line under the meter, only when space is low or too little; nil when there is plenty.
    public var diskWarning: String? {
        switch disk {
        case .ok: return nil
        case .low(let missing): return "Free about \(Self.gb(missing, roundUp: true)) GB more to be comfortable."
        case .notEnoughDisk(let missing): return "Free at least \(Self.gb(missing, roundUp: true)) GB more to make it."
        }
    }

    /// One short line about memory, only when it is tight or too little; nil otherwise.
    public var memoryWarning: String? {
        switch memory {
        case .ok: return nil
        case .tight: return "Memory is tight: it gets \(memoryGiB) GB so this Mac keeps enough."
        case .overBudget: return "Memory is tight: with two running, this Mac may slow down."
        case .notEnoughMemory: return "This Mac has too little memory for it."
        }
    }

    /// One word for the space line: Enough, Low or Not enough.
    public var spaceWord: String {
        switch disk {
        case .ok: return "Enough"
        case .low: return "Low"
        case .notEnoughDisk: return "Not enough"
        }
    }

    /// Short reasons for the sheet to show under the summary; empty when everything fits.
    public var notes: [String] {
        var notes: [String] = []
        switch memory {
        case .ok: break
        case .tight: notes.append("Memory is tight: this one gets \(memoryGiB) GB so your Mac keeps enough for itself and the other virtual machines.")
        case .overBudget: notes.append("Memory is tight: this one gets the \(memoryGiB) GB it needs. With two running, your Mac may slow down; shut one down when you don't need it.")
        case .notEnoughMemory: notes.append("Not enough memory: this Mac has too little memory for the \(memoryGiB) GB it needs.")
        }
        switch disk {
        case .ok: break
        case .low(let missing): notes.append("Disk space is low: free about \(Self.gb(missing, roundUp: true)) GB more to be comfortable.")
        case .notEnoughDisk(let missing): notes.append("Not enough disk space: free at least \(Self.gb(missing, roundUp: true)) GB more to start.")
        }
        return notes
    }

    // MARK: Changing a machine's memory later (1.2.2)

    /// What a machine may be given: at least what macOS and Windows 11 both ask for, and this Mac keeps 4 GB for itself.
    public static func memoryRange(hostMemoryBytes: UInt64) -> ClosedRange<Int> { 4...max(4, Int(hostMemoryBytes / UInt64(bytesPerGiB)) - 4) }
    /// The sizes Settings offers, with the one it has now whatever that is.
    public static func memoryChoices(hostMemoryBytes: UInt64, current: Int) -> [Int] {
        let range = memoryRange(hostMemoryBytes: hostMemoryBytes)
        return Set([4, 6, 8, 10, 12, 16, 20, 24, 32, 48, 64, 96, 128].filter(range.contains) + [current]).sorted()
    }
    /// What Sparehost would give it on this Mac, with nothing else running.
    public static func recommendedMemory(_ guest: GuestOS, major: Int?, hostMemoryBytes: UInt64) -> Int {
        if guest == .ubuntu {
            return ResourcePlan(hostMemoryBytes: hostMemoryBytes, hostCores: 8, major: 24, minimumMemoryBytes: UInt64(4 * bytesPerGiB),
                                minimumCores: 2, freeDiskBytes: 0, sizes: ubuntuSizes).memoryGiB
        }
        return ResourcePlan(hostMemoryBytes: hostMemoryBytes, hostCores: 8, major: major ?? (guest == .windows ? 11 : 26), minimumMemoryBytes: UInt64(4 * bytesPerGiB),
                     minimumCores: 2, freeDiskBytes: 0, sizes: guest == .windows ? windowsSizes : startingSizes).memoryGiB
    }
    /// Said when a size leaves this Mac little; nil when it leaves enough.
    public static func memoryCaution(_ memoryGiB: Int, hostMemoryBytes: UInt64) -> String? {
        guard Double(memoryGiB) * Double(bytesPerGiB) > Double(hostMemoryBytes) * hostMemoryShare else { return nil }
        return "This Mac keeps \(max(0, Int(hostMemoryBytes / UInt64(bytesPerGiB)) - memoryGiB)) GB for itself, so it may slow down while this runs."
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
