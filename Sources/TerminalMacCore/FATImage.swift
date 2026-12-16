import Foundation

/// Writes a small FAT32 disk image with files on it, with nothing mounted on this Mac: the answer disk Windows Setup and the
/// virtual machine's firmware read (both read FAT, neither reads a Mac disk). Long names included. Windows writes its notes
/// on it too; Sparehost finds them by their words in the raw image (SetupNotes), so nothing here reads FAT.
public enum FATImage {
    public struct File: Equatable {
        /// "drivers/NetKVM/netkvm.inf"
        public let path: String
        public let data: Data
        public init(path: String, data: Data) { self.path = path; self.data = data }
    }

    static let sector = 512
    static let reserved = 32

    private final class Node {
        let name: String
        var data: Data?
        var children: [Node] = []
        var cluster = 0
        init(_ name: String, data: Data? = nil) { self.name = name; self.data = data }
    }

    /// `megabytes` of at least 34: FAT32 needs 65,525 clusters, here of one sector each.
    public static func make(_ files: [File], label: String, megabytes: Int = 64) throws -> Data {
        guard megabytes >= 34, megabytes <= 1024 else { throw Failure("The answer disk must be 34 to 1024 MB") }
        let root = Node("")
        for file in files {
            var node = root
            let parts = file.path.split(separator: "/").map(String.init)
            guard let last = parts.last else { throw Failure("A file on the answer disk has no name") }
            for part in parts.dropLast() {
                if let next = node.children.first(where: { $0.name == part && $0.data == nil }) { node = next }
                else { let made = Node(part); node.children.append(made); node = made }
            }
            node.children.append(Node(last, data: file.data))
        }

        let sectors = megabytes * 1024 * 1024 / sector
        // One FAT's size: 4 bytes a cluster, one cluster a sector, two FATs.
        var fatSectors = 1
        while (sectors - reserved - 2 * fatSectors + 2) * 4 > fatSectors * sector { fatSectors += 1 }
        let clusters = sectors - reserved - 2 * fatSectors
        let dataStart = reserved + 2 * fatSectors
        var image = Data(count: sectors * sector)
        var fat = [UInt32](repeating: 0, count: clusters + 2)
        fat[0] = 0x0FFF_FFF8; fat[1] = 0x0FFF_FFFF
        var next = 2

        func allocate(_ bytes: Int) throws -> Int {
            let count = max(1, (bytes + sector - 1) / sector)
            guard next + count <= clusters + 2 else { throw Failure("The files don't fit on the answer disk") }
            let first = next
            for c in first..<(first + count) { fat[c] = c == first + count - 1 ? 0x0FFF_FFFF : UInt32(c + 1) }
            next += count
            return first
        }
        func put(_ data: Data, at cluster: Int) {
            let start = (dataStart + cluster - 2) * sector
            image.replaceSubrange(start..<(start + data.count), with: data)
        }
        func directorySize(_ node: Node, isRoot: Bool) -> Int {
            32 * ((isRoot ? 1 : 2) + node.children.reduce(0) { $0 + 1 + longEntries($1.name) } + 1)
        }
        func write(_ node: Node, parent: Int, isRoot: Bool) throws {
            for child in node.children {
                if let data = child.data {
                    child.cluster = data.isEmpty ? 0 : try allocate(data.count)
                    if !data.isEmpty { put(data, at: child.cluster) }
                } else {
                    child.cluster = try allocate(directorySize(child, isRoot: false))
                    try write(child, parent: isRoot ? 0 : node.cluster, isRoot: false)
                }
            }
            var entries = Data()
            if isRoot { entries += entry(padded(label.uppercased(), 11), attributes: 0x08, cluster: 0, size: 0) }
            else {
                entries += entry(padded(".", 11), attributes: 0x10, cluster: node.cluster, size: 0)
                entries += entry(padded("..", 11), attributes: 0x10, cluster: parent, size: 0)
            }
            var taken = Set<String>()
            for child in node.children {
                let short = shortName(child.name, taken: &taken)
                entries += longName(child.name, short: short)
                entries += entry(short, attributes: child.data == nil ? 0x10 : 0x20, cluster: child.cluster, size: child.data?.count ?? 0)
            }
            put(entries, at: node.cluster)
        }
        root.cluster = try allocate(directorySize(root, isRoot: true))
        try write(root, parent: 0, isRoot: true)

        // Boot sector, its copy, and the free-space hint.
        var boot = Data(count: sector)
        func set(_ value: Int, _ at: Int, _ bytes: Int) { for i in 0..<bytes { boot[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) } }
        boot.replaceSubrange(0..<3, with: [0xEB, 0x58, 0x90])
        boot.replaceSubrange(3..<11, with: Data("MSWIN4.1".utf8))
        set(sector, 11, 2); set(1, 13, 1); set(reserved, 14, 2); set(2, 16, 1)
        set(0xF8, 21, 1); set(63, 24, 2); set(255, 26, 2); set(sectors, 32, 4)
        set(fatSectors, 36, 4); set(root.cluster, 44, 4); set(1, 48, 2); set(6, 50, 2)
        set(0x80, 64, 1); set(0x29, 66, 1); set(0x5350_4152, 67, 4)
        boot.replaceSubrange(71..<82, with: padded(label.uppercased(), 11))
        boot.replaceSubrange(82..<90, with: Data("FAT32   ".utf8))
        boot[510] = 0x55; boot[511] = 0xAA
        var info = Data(count: sector)
        func note(_ value: UInt32, _ at: Int) { withUnsafeBytes(of: value.littleEndian) { info.replaceSubrange(at..<(at + 4), with: $0) } }
        note(0x4161_5252, 0); note(0x6141_7272, 484); note(UInt32(clusters + 2 - next), 488); note(UInt32(next), 492); note(0xAA55_0000, 508)
        for copy in [0, 6] {
            image.replaceSubrange(copy * sector..<(copy + 1) * sector, with: boot)
            image.replaceSubrange((copy + 1) * sector..<(copy + 2) * sector, with: info)
        }
        let table = fat.withUnsafeBytes { Data($0) }   // little-endian, as this Mac is
        for copy in 0..<2 {
            let start = (reserved + copy * fatSectors) * sector
            image.replaceSubrange(start..<(start + table.count), with: table)
        }
        return image
    }

    private static func padded(_ text: String, _ length: Int) -> Data {
        let bytes = Data(text.utf8.prefix(length))
        return bytes + Data(repeating: 0x20, count: length - bytes.count)
    }

    private static func entry(_ name: Data, attributes: UInt8, cluster: Int, size: Int) -> Data {
        var e = Data(count: 32)
        e.replaceSubrange(0..<11, with: name)
        e[11] = attributes
        // 1 January 2025: a fixed date, so the same files always make the same disk.
        for at in [16, 18, 24] { e[at] = 0x21; e[at + 1] = 0x5A }
        e[20] = UInt8(truncatingIfNeeded: cluster >> 16); e[21] = UInt8(truncatingIfNeeded: cluster >> 24)
        e[26] = UInt8(truncatingIfNeeded: cluster); e[27] = UInt8(truncatingIfNeeded: cluster >> 8)
        for i in 0..<4 { e[28 + i] = UInt8(truncatingIfNeeded: size >> (8 * i)) }
        return e
    }

    static func longEntries(_ name: String) -> Int { (name.utf16.count + 12) / 13 }

    /// "AUTOUN~1XML": the 8.3 name every file also has.
    static func shortName(_ name: String, taken: inout Set<String>) -> Data {
        let dot = name.lastIndex(of: ".").flatMap { $0 == name.startIndex ? nil : $0 }
        func clean(_ text: Substring) -> String {
            String(text.uppercased().compactMap { c -> Character? in
                if c == " " || c == "." { return nil }
                return c.isASCII && (c.isLetter || c.isNumber || "_-~!#$%&".contains(c)) ? c : "_"
            })
        }
        let stem = clean(dot.map { name[..<$0] } ?? name[...]), ext = String(clean(dot.map { name[name.index(after: $0)...] } ?? "").prefix(3))
        var base = String(stem.prefix(8)), n = 0
        let fits = stem.count <= 8 && name.uppercased() == (ext.isEmpty ? stem : "\(stem).\(ext)")
        while !fits && n == 0 || taken.contains(base + "." + ext) {
            n += 1
            let tail = "~\(n)"
            base = String(stem.prefix(8 - tail.count)) + tail
        }
        taken.insert(base + "." + ext)
        return padded(base, 8) + padded(ext, 3)
    }

    private static func longName(_ name: String, short: Data) -> Data {
        let sum = short.reduce(UInt8(0)) { ($0 >> 1 | $0 << 7) &+ $1 }
        var units = Array(name.utf16)
        let count = longEntries(name)
        if units.count < count * 13 { units.append(0) }
        while units.count < count * 13 { units.append(0xFFFF) }
        var out = Data()
        for part in stride(from: count, through: 1, by: -1) {
            var e = Data(count: 32)
            e[0] = UInt8(part) | (part == count ? 0x40 : 0)
            e[11] = 0x0F; e[13] = sum
            let places = [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30]
            for (i, at) in places.enumerated() {
                let unit = units[(part - 1) * 13 + i]
                e[at] = UInt8(unit & 0xFF); e[at + 1] = UInt8(unit >> 8)
            }
            out += e
        }
        return out
    }
}
