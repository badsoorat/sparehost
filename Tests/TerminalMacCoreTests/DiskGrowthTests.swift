import Foundation
import XCTest
@testable import TerminalMacCore

final class DiskGrowthTests: XCTestCase {
    private let gib: UInt64 = 1_073_741_824

    /// A small disk with a partition table as diskutil or Windows' diskpart leave it, made with the same code that reads it.
    private func disk(_ parts: [(type: String, first: UInt64, last: UInt64)], sectors: UInt64, fill: [UInt64: UInt8] = [:], entriesAt: UInt64 = 2) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("growth-\(UUID().uuidString).img")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        var entries = Data(count: 128 * 128), header = Data(count: 512)
        func put(_ d: inout Data, _ offset: Int, _ size: Int, _ value: UInt64) { for i in 0..<size { d[offset + i] = UInt8(truncatingIfNeeded: value >> UInt64(8 * i)) } }
        for (i, part) in parts.enumerated() {
            let u = UUID(uuidString: part.type)!.uuid
            let b = [u.3, u.2, u.1, u.0, u.5, u.4, u.7, u.6, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15]
            for (j, byte) in b.enumerated() { entries[i * 128 + j] = byte }
            put(&entries, i * 128 + 32, 8, part.first); put(&entries, i * 128 + 40, 8, part.last)
        }
        header.replaceSubrange(0..<8, with: Data("EFI PART".utf8))
        put(&header, 8, 4, 0x10000); put(&header, 12, 4, 92); put(&header, 24, 8, 1); put(&header, 32, 8, sectors - 1); put(&header, 40, 8, 34); put(&header, 48, 8, sectors - 34)
        put(&header, 72, 8, entriesAt); put(&header, 80, 4, 128); put(&header, 84, 4, 128); put(&header, 88, 4, UInt64(DiskGrowth.crc(entries)))
        put(&header, 16, 4, UInt64(DiskGrowth.crc(header.prefix(92))))
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let file = try FileHandle(forUpdating: url)
        try file.truncate(atOffset: sectors * 512)
        try file.seek(toOffset: 512); try file.write(contentsOf: header + entries)
        for (sector, byte) in fill { try file.seek(toOffset: sector * 512); try file.write(contentsOf: Data(repeating: byte, count: 512)) }
        try file.close()
        return url
    }
    private func grown(_ url: URL, to sectors: UInt64) throws -> URL {
        let copy = url.appendingPathExtension("copy")
        addTeardownBlock { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.copyItem(at: url, to: copy)
        try DiskGrowth.grow(copy, from: url, to: sectors * 512)
        return copy
    }
    private func byte(_ url: URL, _ sector: UInt64) throws -> UInt8 {
        let file = try FileHandle(forReadingFrom: url)
        try file.seek(toOffset: sector * 512)
        return try file.read(upToCount: 1)![0]
    }

    func testCRC() { XCTAssertEqual(DiskGrowth.crc(Data("123456789".utf8)), 0xCBF4_3926) }

    func testRecoveryMovesToTheNewEnd() throws {
        // Recovery at 20000..<28000; far enough, and so little that its old and new places overlap.
        for new in [UInt64(60000), 30000] {
            let url = try disk([(DiskGrowth.apfs, 40, 19999), (DiskGrowth.recovery, 20000, 27999)], sectors: 28040, fill: [100: 7, 20000: 1, 24000: 2, 27999: 3])
            let copy = try grown(url, to: new), table = try DiskGrowth.table(of: copy)
            XCTAssertEqual(table.sectors, new)
            let recovery = table.partitions[1], mac = try DiskGrowth.system(table, .macOS)
            XCTAssertEqual(mac, DiskGrowth.Partition(index: 0, type: DiskGrowth.apfs, first: 40, last: 19999))
            XCTAssertEqual(recovery.bytes, 8000 * 512)
            XCTAssertEqual(recovery.first % 8, 0)
            XCTAssertTrue(recovery.last <= new - 34)
            XCTAssertGreaterThan(recovery.last, new - 34 - 8)
            XCTAssertEqual(try byte(copy, 100), 7)
            XCTAssertEqual(try byte(copy, recovery.first), 1)
            XCTAssertEqual(try byte(copy, recovery.first + 4000), 2)
            XCTAssertEqual(try byte(copy, recovery.last), 3)
            XCTAssertEqual(try byte(copy, recovery.first + 1), 0)
            // The second table, at the very end, says the same.
            XCTAssertEqual(try byte(copy, new - 1), UInt8(ascii: "E"))
            XCTAssertEqual(try DiskGrowth.table(of: url).partitions[1].first, 20000, "the original stays as it was")
        }
    }

    func testWindowsKeepsItsParts() throws {
        let efi = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
        let url = try disk([(efi, 2048, 4095), (DiskGrowth.windowsData, 4096, 20000)], sectors: 20480)
        let copy = try grown(url, to: 40960), table = try DiskGrowth.table(of: copy)
        XCTAssertEqual(table.partitions, try DiskGrowth.table(of: url).partitions)
        XCTAssertEqual(try DiskGrowth.system(table, .windows).index, 1)
        XCTAssertThrowsError(try DiskGrowth.grow(copy, from: url, to: 20480 * 512))
    }

    func testOtherLayoutsAreRefused() throws {
        let winre = "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC"
        XCTAssertThrowsError(try DiskGrowth.system(DiskGrowth.table(of: disk([(DiskGrowth.windowsData, 2048, 4095), (winre, 4096, 8000)], sectors: 8192)), .windows))
        XCTAssertThrowsError(try DiskGrowth.system(DiskGrowth.table(of: disk([(DiskGrowth.windowsData, 2048, 4095)], sectors: 8192)), .macOS))
        let bad = try disk([(DiskGrowth.apfs, 40, 4000)], sectors: 8192)
        let file = try FileHandle(forUpdating: bad); try file.seek(toOffset: 1024 + 40); try file.write(contentsOf: Data([9])); try file.close()
        XCTAssertThrowsError(try DiskGrowth.table(of: bad), "a table whose checksum is wrong")
    }

    /// The system inside can write anything into its table: a wrong one is refused, and never stops Sparehost.
    func testBrokenTablesAreRefused() throws {
        for place in [UInt64.max, UInt64.max / 512 + 1, 8192, 8191, 0] {
            XCTAssertThrowsError(try DiskGrowth.table(of: disk([(DiskGrowth.apfs, 40, 4000)], sectors: 8192, entriesAt: place)), "\(place)")
        }
        for (first, last) in [(UInt64(0), UInt64.max), (5000, 4000), (40, 8192), (0, 4000)] {
            XCTAssertThrowsError(try DiskGrowth.table(of: disk([(DiskGrowth.apfs, first, last)], sectors: 8192)), "\(first) \(last)")
        }
        // A Recovery of one sector, off the usual 4 KB steps: nothing to free, and no crash.
        let url = try disk([(DiskGrowth.apfs, 40, 4000), (DiskGrowth.recovery, 4001, 4001)], sectors: 8192, fill: [4001: 5])
        let copy = try grown(url, to: 16384)
        XCTAssertEqual(try byte(copy, DiskGrowth.table(of: copy).partitions[1].first), 5)
        // One as long as the whole disk, with hardly any room added.
        let full = try disk([(DiskGrowth.recovery, 34, 8191)], sectors: 8192)
        XCTAssertThrowsError(try grown(full, to: 8193))
    }

    func testSizes() {
        let free: Int64 = 20 * 1_073_741_824
        XCTAssertEqual(DiskGrowth.newSizes(.macOS, freeBytes: free), [32, 40, 48, 56, 64, 72, 80])
        XCTAssertEqual(DiskGrowth.newSizes(.windows, freeBytes: free), [64, 72, 80])
        XCTAssertEqual(DiskGrowth.newSizes(.windows, freeBytes: 0), [64])
        XCTAssertEqual(DiskGrowth.raisedSizes(own: 64, current: 64, freeBytes: free), [64, 72, 80])
        XCTAssertEqual(DiskGrowth.raisedSizes(own: 64, current: 96, freeBytes: free), [64, 72, 80, 96])
        XCTAssertFalse(DiskGrowth.fits(96, over: 64, freeBytes: free))
    }
}
