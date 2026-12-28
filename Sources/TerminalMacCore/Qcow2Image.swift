import Foundation
import Compression

/// Reads a QCOW2 disk image, the format Canonical publishes Ubuntu's ready-made disks in, and writes the plain disk
/// inside it. Apple's Virtualization framework starts only a plain ("raw") disk, and Sparehost ships no converter
/// program, so the few parts of the format those images use are read here: version 2 or 3, 512-byte to 2 MB clusters,
/// plain and deflate-compressed clusters. Anything else (a backing file, encryption, an outside data file, Zstandard)
/// is refused with a reason rather than guessed at.
///
/// The format, from QEMU's docs/interop/qcow2.txt: a header, then a two-level table (L1 → L2) that says where each
/// cluster of the disk lives in the file, whether it is all zeros, and whether it is compressed.
public struct Qcow2Image {
    public let virtualSize: UInt64
    public let clusterBits: Int
    let l1Offset: UInt64
    let l1Count: Int
    var clusterSize: Int { 1 << clusterBits }

    static let magic: UInt32 = 0x5146_49FB   // "QFI\xfb"

    /// Reads and checks the header (the first 112 bytes are enough).
    public init(header: Data) throws {
        guard header.count >= 72 else { throw Failure("The disk image is too short to be a QCOW2 file") }
        func u32(_ at: Int) -> UInt32 { header.subdata(in: at..<at + 4).reduce(0) { $0 << 8 | UInt32($1) } }
        func u64(_ at: Int) -> UInt64 { header.subdata(in: at..<at + 8).reduce(0) { $0 << 8 | UInt64($1) } }
        guard u32(0) == Self.magic else { throw Failure("The disk image isn't a QCOW2 file") }
        let version = u32(4)
        guard version == 2 || version == 3 else { throw Failure("The disk image is QCOW2 version \(version); only 2 and 3 are read") }
        guard u64(8) == 0 else { throw Failure("The disk image needs a second file (a backing file), which isn't supported") }
        let bits = Int(u32(20))
        guard (9...21).contains(bits) else { throw Failure("The disk image has an unusual cluster size") }
        guard u32(32) == 0 else { throw Failure("The disk image is encrypted, which isn't supported") }
        if version == 3 {
            guard header.count >= 104 else { throw Failure("The disk image's header is cut short") }
            let incompatible = u64(72)
            // bit 0 "dirty" and bit 1 "corrupt" say the file wasn't closed properly; 2 = outside data file; 3 = a compression
            // other than deflate; 4 = extended L2 entries.
            guard incompatible & 0b10 == 0 else { throw Failure("The disk image is marked as damaged") }
            guard incompatible & 0b1_0100 == 0 else { throw Failure("The disk image uses a QCOW2 feature that isn't supported") }
            if incompatible & 0b1000 != 0 {
                guard header.count > 104, header[header.startIndex + 104] == 0 else {
                    throw Failure("The disk image is compressed with Zstandard, which isn't supported")
                }
            }
            guard incompatible >> 5 == 0 else { throw Failure("The disk image uses a newer QCOW2 feature that isn't supported") }
        }
        virtualSize = u64(24)
        clusterBits = bits
        l1Count = Int(u32(36))
        l1Offset = u64(40)
        // 1 TB is far more than any ready-made disk; a wild number means a damaged or hostile file.
        guard virtualSize > 0, virtualSize <= 1 << 40 else { throw Failure("The disk image's size doesn't make sense") }
        let entriesPerL2 = UInt64(1) << UInt64(bits - 3)
        let needed = (virtualSize + (UInt64(1) << UInt64(bits)) * entriesPerL2 - 1) / ((UInt64(1) << UInt64(bits)) * entriesPerL2)
        guard UInt64(l1Count) >= needed, l1Count <= 1 << 20 else { throw Failure("The disk image's table doesn't match its size") }
    }

    /// Where one cluster of the disk is kept.
    enum Place: Equatable {
        case zeros
        case plain(offset: UInt64)
        case compressed(offset: UInt64, length: Int)
    }

    /// Reads one L2 entry (QEMU's layout).
    func place(_ entry: UInt64) -> Place {
        if entry & (1 << 62) != 0 {
            let x = UInt64(62 - (clusterBits - 8))
            let offset = entry & ((1 << x) - 1)
            let sectors = ((entry >> x) & ((1 << UInt64(clusterBits - 8)) - 1)) + 1
            return .compressed(offset: offset, length: Int(sectors) * 512 - Int(offset & 511))
        }
        let offset = entry & 0x00FF_FFFF_FFFF_FE00
        if entry & 1 != 0 || offset == 0 { return .zeros }   // bit 0: reads as zeros (version 3); no offset: never written
        return .plain(offset: offset)
    }

    /// Writes the plain disk to `destination` (made new; an existing file is refused). Clusters of zeros are skipped, so
    /// the file takes only the space the disk really uses. `progress` gets 0...1 as it goes; `isCancelled` is asked often.
    /// `limit`: the machine's disk size; an image that says it is larger is refused before anything is written (a made-up
    /// image could otherwise unpack into far more than its own size and fill this Mac's disk).
    public static func convert(from source: URL, to destination: URL, limit: UInt64? = nil, progress: ((Double) -> Void)? = nil,
                               isCancelled: () -> Bool = { false }) throws {
        let input = open(source.path, O_RDONLY | O_CLOEXEC)
        guard input >= 0 else { throw Failure("Can't open the disk image: \(String(cString: strerror(errno)))") }
        defer { close(input) }
        let fileSize = UInt64(max(0, lseek(input, 0, SEEK_END)))

        func read(_ offset: UInt64, _ count: Int) throws -> Data {
            guard offset <= fileSize, UInt64(count) <= fileSize - offset else { throw Failure("The disk image is cut short or damaged") }
            var data = Data(count: count)
            let got = data.withUnsafeMutableBytes { pread(input, $0.baseAddress, count, off_t(offset)) }
            guard got == count else { throw Failure("The disk image couldn't be read") }
            return data
        }

        let image = try Qcow2Image(header: read(0, Int(min(fileSize, 112))))
        let size = image.clusterSize
        let entriesPerL2 = size / 8
        if let limit, image.virtualSize > limit { throw Failure("The disk image is larger than the disk asked for") }

        let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Failure("Can't make the disk: \(String(cString: strerror(errno)))") }
        var finished = false
        defer { close(output); if !finished { unlink(destination.path) } }
        guard ftruncate(output, off_t(image.virtualSize)) == 0 else { throw Failure("Can't make the disk: \(String(cString: strerror(errno)))") }

        func write(_ data: Data, at offset: UInt64) throws {
            // The last cluster may reach past the disk's end.
            let count = Int(min(UInt64(data.count), image.virtualSize - offset))
            let put = data.withUnsafeBytes { pwrite(output, $0.baseAddress, count, off_t(offset)) }
            guard put == count else { throw Failure("Can't write the disk: \(String(cString: strerror(errno)))") }
        }

        let l1 = try read(image.l1Offset, image.l1Count * 8)
        func entry(_ table: Data, _ index: Int) -> UInt64 {
            table.subdata(in: index * 8..<index * 8 + 8).reduce(0) { $0 << 8 | UInt64($1) }
        }
        var inflated = [UInt8](repeating: 0, count: size)
        let clusters = (image.virtualSize + UInt64(size) - 1) / UInt64(size)
        var done: UInt64 = 0
        var lastShown = -1.0

        for l1Index in 0..<image.l1Count {
            let first = UInt64(l1Index) * UInt64(entriesPerL2)
            guard first < clusters else { break }
            let l2Offset = entry(l1, l1Index) & 0x00FF_FFFF_FFFF_FE00
            let count = Int(min(UInt64(entriesPerL2), clusters - first))
            if l2Offset != 0 {
                let l2 = try read(l2Offset, size)
                for index in 0..<count {
                    if index % 64 == 0, isCancelled() { throw CancellationError() }
                    let at = (first + UInt64(index)) * UInt64(size)
                    switch image.place(entry(l2, index)) {
                    case .zeros: break
                    case .plain(let offset):
                        let data = try read(offset, Int(min(UInt64(size), fileSize - min(fileSize, offset))))
                        guard data.count == size || at + UInt64(data.count) >= image.virtualSize else { throw Failure("The disk image is cut short or damaged") }
                        if data.contains(where: { $0 != 0 }) { try write(data, at: at) }
                    case .compressed(let offset, let length):
                        // The stored length is rounded up to 512 bytes, so it may reach past the file's end.
                        let data = try read(offset, Int(min(UInt64(max(length, 0)), fileSize - min(fileSize, offset))))
                        let got = data.withUnsafeBytes { raw in
                            compression_decode_buffer(&inflated, size, raw.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
                        }
                        guard got == size else { throw Failure("A part of the disk image couldn't be unpacked; it may be damaged") }
                        if inflated.contains(where: { $0 != 0 }) { try write(Data(inflated), at: at) }
                    }
                }
            }
            done += UInt64(count)
            let fraction = Double(done) / Double(max(clusters, 1))
            if fraction - lastShown >= 0.01 { lastShown = fraction; progress?(fraction) }
        }
        guard fsync(output) == 0 else { throw Failure("Can't finish writing the disk: \(String(cString: strerror(errno)))") }
        finished = true
        progress?(1)
    }
}
