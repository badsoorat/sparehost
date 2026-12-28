import Foundation
import Darwin

/// More storage for a macOS or Windows machine (1.4.4) or an Ubuntu one (1.5.0): its disk image gets longer, and its partition
/// table (GPT) is written for the new length. The system's own partition is not touched here: macOS's is enlarged after this
/// with Apple's diskutil (MachineStorage), Windows' by Windows itself, Ubuntu's by Ubuntu at its next start (UbuntuSetup). On macOS disks Apple's Recovery is behind macOS, so it moves to the new end.
public enum DiskGrowth {
    /// The smallest disks: what Sparehost has always asked for macOS, and what Microsoft asks for Windows 11.
    public static let minimumMacGiB = 32, minimumWindowsGiB = 64
    /// Ubuntu Desktop asks for 25 GB; 32 is the smallest size Sparehost offers.
    public static let minimumUbuntuGiB = 32
    public static func minimumGiB(_ guest: GuestOS) -> Int { guest == .windows ? minimumWindowsGiB : guest == .ubuntu ? minimumUbuntuGiB : minimumMacGiB }
    public static let sizes = [32, 40, 48, 56, 64, 72, 80, 96, 112, 128, 160, 192, 256, 384, 512, 768, 1024]

    /// What is added has to fit on this Mac, with 2 GB to spare.
    public static func fits(_ size: Int, over current: Int, freeBytes: Int64) -> Bool {
        size <= current || Double(size - current) * 1_073_741_824 + 2_000_000_000 < Double(freeBytes)
    }
    /// A new machine: the usual 64 GB always (a disk takes only what is used), more when it fits.
    public static func newSizes(_ guest: GuestOS, freeBytes: Int64) -> [Int] {
        sizes.filter { $0 >= minimumGiB(guest) && fits($0, over: ResourcePlan.virtualDiskGiB, freeBytes: freeBytes) }
    }
    /// One that exists: `own` is its disk's length now, `current` what it is to have.
    public static func raisedSizes(own: Int, current: Int, freeBytes: Int64) -> [Int] {
        Set([own, current] + sizes.filter { $0 > own && fits($0, over: own, freeBytes: freeBytes) }).sorted()
    }

    // MARK: The partition table

    static let sector: UInt64 = 512
    public static let recovery = "52637672-7900-11AA-AA11-00306543ECAC", apfs = "7C3457EF-0000-11AA-AA11-00306543ECAC"
    public static let windowsData = "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"
    /// Linux's plain "file system" type, and the one for an Arm64 system's own part: Canonical's disks use either.
    public static let linuxData = "0FC63DAF-8483-4772-8E79-3D69D8477DE4", linuxRootArm64 = "B921B045-1DF0-41C3-AF44-4C6F280D3FAE"

    public struct Partition: Equatable {
        public let index: Int, type: String
        public var first: UInt64, last: UInt64
        public var bytes: UInt64 { (last - first + 1) * DiskGrowth.sector }
    }
    public struct Table {
        var header: Data, entries: Data
        let entrySize: Int
        public let sectors: UInt64
        /// In the order they lie on the disk.
        public var partitions: [Partition]
    }
    /// The system's partition: the only one that may get the added room.
    public static func system(_ table: Table, _ guest: GuestOS) throws -> Partition {
        let parts = table.partitions
        if guest == .windows {
            guard let last = parts.last, last.type == windowsData else { throw Failure("Windows' own part isn't the last one on its disk, so its storage can't be raised.") }
            return last
        }
        if guest == .ubuntu {
            // Canonical puts Ubuntu's own part last on the disk, so that it can take room added behind it.
            guard let last = parts.last, [linuxData, linuxRootArm64].contains(last.type) else { throw Failure("Ubuntu's own part isn't the last one on its disk, so its storage can't be raised.") }
            return last
        }
        let own = parts.last?.type == recovery ? parts.dropLast().last : parts.last
        guard let own, own.type == apfs else { throw Failure("Its disk isn't laid out as Apple's installer does it, so its storage can't be raised.") }
        return own
    }

    public static func table(of disk: URL) throws -> Table {
        let file = try FileHandle(forReadingFrom: disk)
        defer { try? file.close() }
        return try table(file)
    }
    static func table(_ file: FileHandle) throws -> Table {
        let unreadable = Failure("Its disk's partition table can't be read.")
        let sectors = try file.seekToEnd() / sector
        try file.seek(toOffset: sector)
        guard let header = try file.read(upToCount: Int(sector)), header.count == Int(sector), header.prefix(8) == Data("EFI PART".utf8) else { throw unreadable }
        let length = Int(header.number(12, 4)), count = Int(header.number(80, 4)), size = Int(header.number(84, 4))
        guard (92...512).contains(length), (1...1024).contains(count), size >= 128, size <= 1024, size % 8 == 0 else { throw unreadable }
        var bare = header.prefix(length); bare.set(16, 4, 0)
        guard UInt64(crc(bare)) == header.number(16, 4) else { throw unreadable }
        // The system inside writes this table, so every place in it is checked before it is used.
        let place = header.number(72, 8)
        guard place >= 2, place < sectors, UInt64(count * size) <= (sectors - place) * sector else { throw unreadable }
        try file.seek(toOffset: place * sector)
        guard let entries = try file.read(upToCount: count * size), entries.count == count * size, UInt64(crc(entries)) == header.number(88, 4) else { throw unreadable }
        var partitions: [Partition] = []
        for i in 0..<count {
            let e = Data(entries[(i * size)..<((i + 1) * size)])
            guard e.prefix(16).contains(where: { $0 != 0 }) else { continue }
            let first = e.number(32, 8), last = e.number(40, 8)
            guard first >= 2, first <= last, last < sectors else { throw unreadable }
            partitions.append(Partition(index: i, type: guid(e), first: first, last: last))
        }
        return Table(header: header, entries: entries, entrySize: size, sectors: sectors, partitions: partitions.sorted { $0.first < $1.first })
    }

    /// Makes `copy`, an exact copy of `original`, `bytes` long. Only `copy` is written.
    public static func grow(_ copy: URL, from original: URL, to bytes: UInt64) throws {
        let source = try FileHandle(forReadingFrom: original), file = try FileHandle(forUpdating: copy)
        defer { try? source.close(); try? file.close() }
        var table = try table(source)
        let new = bytes / sector, tableSectors = (UInt64(table.entries.count) + sector - 1) / sector
        guard new > table.sectors else { throw Failure("Storage only goes up.") }
        let lastUsable = new - tableSectors - 2
        try file.truncate(atOffset: new * sector)
        if let part = table.partitions.last, part.type == recovery {
            let count = part.last - part.first + 1
            guard count <= lastUsable else { throw Failure("The added storage is too small.") }
            let first = (lastUsable + 1 - count) / 8 * 8
            guard first >= part.first else { throw Failure("The added storage is too small.") }
            // Read from the original, so it doesn't matter when the old and new places overlap.
            let apart = first > part.last
            var done: UInt64 = 0
            while done < part.bytes {
                try autoreleasepool {
                    try source.seek(toOffset: part.first * sector + done)
                    guard let piece = try source.read(upToCount: Int(min(4 << 20, part.bytes - done))), !piece.isEmpty else { throw Failure("Its disk can't be read.") }
                    if !apart || piece.contains(where: { $0 != 0 }) {
                        try file.seek(toOffset: first * sector + done)
                        try file.write(contentsOf: piece)
                    }
                    done += UInt64(piece.count)
                }
            }
            // Its old place is empty room now, and takes none on this Mac.
            if apart {
                let start = (part.first * sector + 4095) / 4096 * 4096, end = (part.last + 1) * sector / 4096 * 4096
                if end > start {
                    var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(start), fp_length: off_t(end - start))
                    _ = fcntl(file.fileDescriptor, F_PUNCHHOLE, &hole)
                }
            }
            table.entries.set(part.index * table.entrySize + 32, 8, first)
            table.entries.set(part.index * table.entrySize + 40, 8, first + count - 1)
        }
        func write(at place: UInt64, other: UInt64, entries: UInt64) throws {
            var header = table.header
            header.set(24, 8, place); header.set(32, 8, other); header.set(48, 8, lastUsable); header.set(72, 8, entries)
            header.set(88, 4, UInt64(crc(table.entries))); header.set(16, 4, 0)
            header.set(16, 4, UInt64(crc(header.prefix(Int(header.number(12, 4))))))
            try file.seek(toOffset: entries * sector); try file.write(contentsOf: table.entries)
            try file.seek(toOffset: place * sector); try file.write(contentsOf: header)
        }
        try write(at: new - 1, other: 1, entries: new - 1 - tableSectors)
        try write(at: 1, other: new - 1, entries: table.header.number(72, 8))
        // The first sector says how long the disk is too, for tools that know no GPT (as far as 32 bits go).
        try file.seek(toOffset: 0)
        if var first = try file.read(upToCount: Int(sector)), first.count == Int(sector), first[450] == 0xEE {
            first.set(458, 4, min(new - 1, 0xFFFF_FFFF))
            try file.seek(toOffset: 0); try file.write(contentsOf: first)
        }
        try file.synchronize()
    }

    /// The CRC-32 a partition table carries.
    static func crc(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }
    private static func guid(_ e: Data) -> String {
        let b = [UInt8](e.prefix(16)), order = [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15]
        return UUID(uuid: { o in (o[0], o[1], o[2], o[3], o[4], o[5], o[6], o[7], o[8], o[9], o[10], o[11], o[12], o[13], o[14], o[15]) }(order.map { b[$0] })).uuidString
    }
}

/// Numbers as a partition table keeps them: the lowest byte first.
private extension Data {
    func number(_ offset: Int, _ size: Int) -> UInt64 {
        (0..<size).reduce(0) { $0 | UInt64(self[startIndex + offset + $1]) << UInt64(8 * $1) }
    }
    mutating func set(_ offset: Int, _ size: Int, _ value: UInt64) {
        for i in 0..<size { self[startIndex + offset + i] = UInt8(truncatingIfNeeded: value >> UInt64(8 * i)) }
    }
}
