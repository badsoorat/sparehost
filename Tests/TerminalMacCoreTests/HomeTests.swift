import Foundation
import XCTest
@testable import TerminalMacCore

final class HomeTests: XCTestCase {
    func testTwoRunAtOnceAndASetupCounts() {
        XCTAssertTrue(RunLimit.canStart(running: 0, settingUp: 0))
        XCTAssertTrue(RunLimit.canStart(running: 1, settingUp: 0))
        XCTAssertFalse(RunLimit.canStart(running: 2, settingUp: 0))
        XCTAssertFalse(RunLimit.canStart(running: 1, settingUp: 1))
        XCTAssertTrue(RunLimit.canStart(running: 0, settingUp: 1))
    }

    func testNamesCountUp() {
        XCTAssertEqual(NameMaker.unique("macOS Tahoe", taken: []), "macOS Tahoe")
        XCTAssertEqual(NameMaker.unique("macOS Tahoe", taken: ["macOS Tahoe"]), "macOS Tahoe 2")
        XCTAssertEqual(NameMaker.unique("macOS Tahoe", taken: ["macOS Tahoe", "macOS Tahoe 2"]), "macOS Tahoe 3")
        XCTAssertEqual(NameMaker.unique("macOS Tahoe", taken: ["macOS Tahoe", "macOS Tahoe 3"]), "macOS Tahoe 2")
    }

    func testRecentFirstThenNewestMade() {
        let now = Date()
        let entries = [
            HomeOrder.Entry(name: "a", title: "Alpha", lastUsed: now.addingTimeInterval(-3600), made: nil),
            HomeOrder.Entry(name: "b", title: "Beta", lastUsed: now, made: nil),
            HomeOrder.Entry(name: "c", title: "Gamma", lastUsed: nil, made: now.addingTimeInterval(-60)),
            HomeOrder.Entry(name: "d", title: "Delta", lastUsed: nil, made: nil),
            HomeOrder.Entry(name: "e", title: "Echo", lastUsed: nil, made: nil),
        ]
        XCTAssertEqual(HomeOrder.sorted(entries).map(\.name), ["b", "c", "a", "d", "e"])
    }

    func testSummaryLine() {
        XCTAssertEqual(HomeSummary.line(count: 8, usedBytes: 152_000_000_000, freeBytes: 149_400_000_000),
                       "8 virtual machines · 152 GB · 149 GB free on this Mac")
        XCTAssertEqual(HomeSummary.line(count: 1, usedBytes: 22_000_000_000, freeBytes: 90_000_000_000),
                       "1 virtual machine · 22 GB · 90 GB free on this Mac")
        XCTAssertEqual(HomeSummary.line(count: 0, usedBytes: 0, freeBytes: 90_000_000_000), "90 GB free on this Mac")
        XCTAssertEqual(HomeSummary.line(count: 15, usedBytes: 282_000_000_000, freeBytes: 158_000_000_000, running: 2),
                       "15 virtual machines · 282 GB · 2 running · 158 GB free on this Mac")
        XCTAssertEqual(HomeSummary.gb(400_000_000), "0.4 GB")
        XCTAssertEqual(HomeSummary.gb(5_200_000), "5 MB")
        XCTAssertEqual(HomeSummary.gb(20_000), "1 MB")
        XCTAssertEqual(HomeSummary.gb(0), "0 GB")
    }

    func testOnlyDiskSpaceLimitsANewVirtualMac() {
        let gib = ResourcePlan.bytesPerGiB
        // No count limit exists: the rule only looks at free space and the download.
        XCTAssertEqual(ResourcePlan.diskStatus(freeDiskBytes: 100 * gib, downloadBytes: 18 * gib), .ok)
        XCTAssertEqual(ResourcePlan.diskStatus(freeDiskBytes: 40 * gib, downloadBytes: 18 * gib), .low(missingBytes: 3 * gib))
        XCTAssertEqual(ResourcePlan.diskStatus(freeDiskBytes: 30 * gib, downloadBytes: 18 * gib), .notEnoughDisk(missingBytes: 3 * gib))
        XCTAssertEqual(ResourcePlan.diskStatus(freeDiskBytes: 15 * gib, downloadBytes: 0), .low(missingBytes: 10 * gib))
        XCTAssertNil(ResourcePlan.diskRefusal(freeDiskBytes: 15 * gib, downloadBytes: 0))
        XCTAssertNotNil(ResourcePlan.diskRefusal(freeDiskBytes: 14 * gib, downloadBytes: 0))
    }

    func testUsedSpaceCountsWhatIsOnDisk() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("home-used-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(count: 1_000_000).write(to: folder.appendingPathComponent("a.bin"))
        // A sparse file 1 GB long with nothing written takes almost no space.
        let sparse = folder.appendingPathComponent("disk.img")
        FileManager.default.createFile(atPath: sparse.path, contents: nil)
        let handle = try FileHandle(forWritingTo: sparse); try handle.truncate(atOffset: 1_000_000_000); try handle.close()
        let used = DiskSpace.used(folder: folder)
        XCTAssertTrue(used >= 1_000_000, "used \(used)")
        XCTAssertTrue(used < 100_000_000, "used \(used)")
        XCTAssertTrue(DiskSpace.free(at: folder.appendingPathComponent("not/there/yet")) > 0)
        XCTAssertTrue(DiskSpace.empty(at: folder.appendingPathComponent("not/there/yet")) > 0)
    }
}
