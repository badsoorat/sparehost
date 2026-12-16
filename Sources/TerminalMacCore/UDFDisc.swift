import Foundation

/// Reads files out of a Windows installation disc (an ISO holding a UDF 1.02 file system) without mounting it: nothing
/// shows up in Finder, and macOS has no disk to ask about. Only what those discs use is understood.
public struct UDFDisc {
    public struct File: Equatable {
        public let size: UInt64
        /// Where its pieces are on the disc, in order.
        let extents: [Extent]
    }
    struct Extent: Equatable { let offset: UInt64; let length: UInt64 }
    private struct Node { let file: File; let isFolder: Bool; let embedded: Data? }

    private static let sector = 2048
    private let read: (UInt64, Int) throws -> Data
    private var partition: UInt64 = 0
    private var root: Node!

    static let notADisc = Failure("This file isn't a Windows installation disc, or it didn't download completely.")

    /// `read(offset, count)`: bytes of the disc file.
    public init(_ read: @escaping (UInt64, Int) throws -> Data) throws {
        self.read = read
        let anchor = try block(256)
        guard anchor.number(0, 2) == 2 else { throw Self.notADisc }
        let length = anchor.number(16, 4), start = anchor.number(20, 4)
        var partitionStart: UInt64?, files: UInt64?
        for index in 0..<min(length / UInt64(Self.sector), 64) {
            let descriptor = try block(start + index)
            switch descriptor.number(0, 2) {
            case 5: partitionStart = descriptor.number(188, 4)
            case 6:
                guard descriptor.number(212, 4) == UInt64(Self.sector) else { throw Self.notADisc }
                files = descriptor.number(252, 4)
            default: break
            }
            if descriptor.number(0, 2) == 8 { break }
        }
        guard let partitionStart, let files else { throw Self.notADisc }
        partition = partitionStart
        let set = try block(partition + files)
        guard set.number(0, 2) == 256 else { throw Self.notADisc }
        root = try node(set.number(404, 4))
        guard root.isFolder else { throw Self.notADisc }
    }

    /// Opens the disc at `url`.
    public init(url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        try self.init { offset, count in
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: count) ?? Data()
        }
    }

    /// "sources/install.wim"; nil when the disc has no such file. Upper and lower case are the same.
    public func file(_ path: String) throws -> File? {
        var current = root!
        for part in path.split(separator: "/") {
            guard current.isFolder, let next = try entries(current).first(where: { $0.name.caseInsensitiveCompare(part) == .orderedSame }) else { return nil }
            current = try node(next.block)
        }
        return current.isFolder ? nil : current.file
    }

    public func contents(of file: File, at offset: UInt64, count: Int) throws -> Data {
        var result = Data(), skip = offset, left = UInt64(max(0, count))
        for extent in file.extents where left > 0 {
            if skip >= extent.length { skip -= extent.length; continue }
            let take = min(extent.length - skip, left)
            let piece = try read(extent.offset + skip, Int(take))
            guard piece.count == Int(take) else { throw Self.notADisc }
            result += piece
            left -= take
            skip = 0
        }
        return result
    }

    // MARK: The file system

    private func block(_ number: UInt64) throws -> Data {
        let data = try read(number * UInt64(Self.sector), Self.sector)
        guard data.count == Self.sector else { throw Self.notADisc }
        return Data(data)
    }

    private func node(_ number: UInt64) throws -> Node {
        let entry = try block(partition + number)
        let extended = entry.number(0, 2) == 266
        guard extended || entry.number(0, 2) == 261 else { throw Self.notADisc }
        let size = entry.number(56, 8)
        let attributes = Int(entry.number(extended ? 208 : 168, 4)), length = Int(entry.number(extended ? 212 : 172, 4))
        let start = (extended ? 216 : 176) + attributes
        guard start + length <= entry.count else { throw Self.notADisc }
        let isFolder = entry[27] == 4
        let kind = entry.number(34, 2) & 7
        if kind == 3 {
            return Node(file: File(size: size, extents: []), isFolder: isFolder, embedded: Data(entry[start..<start + length]))
        }
        guard kind < 2 else { throw Self.notADisc }
        var extents: [Extent] = [], left = size
        let step = kind == 0 ? 8 : 16
        for at in stride(from: start, to: start + length, by: step) where left > 0 {
            guard at + step <= start + length else { throw Self.notADisc }
            let raw = entry.number(at, 4), bytes = raw & 0x3FFF_FFFF
            if bytes == 0 { break }
            guard raw >> 30 == 0 else { throw Self.notADisc }   // every piece is on the disc, none in a further list
            let take = min(bytes, left)
            extents.append(Extent(offset: (partition + entry.number(at + 4, 4)) * UInt64(Self.sector), length: take))
            left -= take
        }
        guard left == 0 else { throw Self.notADisc }
        return Node(file: File(size: size, extents: extents), isFolder: isFolder, embedded: nil)
    }

    private func entries(_ folder: Node) throws -> [(name: String, block: UInt64)] {
        guard folder.file.size < 4 * 1024 * 1024 else { throw Self.notADisc }
        let data = try folder.embedded ?? contents(of: folder.file, at: 0, count: Int(folder.file.size))
        var found: [(String, UInt64)] = [], at = 0
        while at + 38 <= data.count, data.number(at, 2) == 257 {
            let nameLength = Int(data[at + 19]), extra = Int(data.number(at + 36, 2)), start = at + 38 + extra
            guard start + nameLength <= data.count else { throw Self.notADisc }
            // Bit 3 is the folder above, bit 2 a deleted entry.
            if data[at + 18] & 0b1100 == 0, nameLength > 1 {
                let bytes = Data(data[start + 1..<start + nameLength])
                if let name = String(data: bytes, encoding: data[start] == 16 ? .utf16BigEndian : .isoLatin1) { found.append((name, data.number(at + 24, 4))) }
            }
            at += (38 + extra + nameLength + 3) / 4 * 4
        }
        return found
    }
}

private extension Data {
    /// A little-endian number; these Data values all start at index 0.
    func number(_ at: Int, _ bytes: Int) -> UInt64 {
        (0..<bytes).reduce(UInt64(0)) { $0 | UInt64(self[at + $1]) << (8 * UInt64($1)) }
    }
}
