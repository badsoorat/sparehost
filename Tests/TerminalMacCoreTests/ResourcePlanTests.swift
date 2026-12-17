import XCTest
import Foundation
@testable import TerminalMacCore

final class ResourcePlanTests: XCTestCase {
    let gib: Int64 = 1 << 30

    func plan(hostGiB: Int64 = 32, cores: Int = 10, major: Int, minGiB: Double = 4, minCores: Int = 2,
              others: Int = 0, freeGiB: Int64 = 500, downloadGiB: Int64 = 0) -> ResourcePlan {
        ResourcePlan(hostMemoryBytes: UInt64(hostGiB * gib), hostCores: cores, major: major,
                     minimumMemoryBytes: UInt64(minGiB * Double(gib)), minimumCores: minCores,
                     otherVMsMemoryGiB: others, freeDiskBytes: freeGiB * gib, downloadBytes: downloadGiB * gib)
    }

    func testStartingSizesAndImageMinimumsAreRespected() {
        let sonoma = plan(major: 14)
        XCTAssertEqual([sonoma.memoryGiB, sonoma.cores, sonoma.diskGiB], [4, 2, 64])
        XCTAssertEqual(sonoma.memory, .ok)
        let tahoe = plan(major: 26)
        XCTAssertEqual([tahoe.memoryGiB, tahoe.cores], [6, 4])
        let demanding = plan(major: 12, minGiB: 8, minCores: 3)
        XCTAssertEqual([demanding.memoryGiB, demanding.cores], [8, 3])
        XCTAssertEqual(plan(major: 14, minGiB: 4.5).memoryGiB, 5, "a fractional minimum rounds up")
        let unlisted = plan(major: 27)
        XCTAssertEqual([unlisted.memoryGiB, unlisted.cores], [6, 4], "an unlisted newer version uses 26's row")
        XCTAssertEqual(plan(major: 11).memoryGiB, 4)
        let measured = ResourcePlan(hostMemoryBytes: UInt64(32 * gib), hostCores: 10, major: 15, minimumMemoryBytes: UInt64(4 * gib),
                                    minimumCores: 2, freeDiskBytes: 500 * gib, sizes: [15: .init(memoryGiB: 5, cores: 3)])
        XCTAssertEqual([measured.memoryGiB, measured.cores], [5, 3], "the app can pass measured sizes")
    }

    func testChangingMemoryLater() {
        func host(_ size: Int64) -> UInt64 { UInt64(size * gib) }
        XCTAssertEqual(ResourcePlan.memoryChoices(hostMemoryBytes: host(16), current: 4), [4, 6, 8, 10, 12])
        XCTAssertEqual(ResourcePlan.memoryChoices(hostMemoryBytes: host(16), current: 5), [4, 5, 6, 8, 10, 12], "the size it has is always there")
        XCTAssertEqual(ResourcePlan.memoryChoices(hostMemoryBytes: host(8), current: 4), [4])
        XCTAssertEqual(ResourcePlan.memoryRange(hostMemoryBytes: host(36)), 4...32)
        XCTAssertEqual(ResourcePlan.recommendedMemory(.windows, major: 11, hostMemoryBytes: host(16)), 8)
        XCTAssertEqual(ResourcePlan.recommendedMemory(.macOS, major: 26, hostMemoryBytes: host(16)), 6)
        XCTAssertEqual(ResourcePlan.recommendedMemory(.macOS, major: nil, hostMemoryBytes: host(8)), 4)
        XCTAssertNil(ResourcePlan.memoryCaution(8, hostMemoryBytes: host(16)))
        XCTAssertEqual(ResourcePlan.memoryCaution(12, hostMemoryBytes: host(16)), "This Mac keeps 4 GB for itself, so it may slow down while this runs.")
    }

    func testCoresNeverMoreThanHalfTheHostUnlessTheImageNeedsMore() {
        XCTAssertEqual(plan(cores: 4, major: 15).cores, 2)
        XCTAssertEqual(plan(cores: 5, major: 26).cores, 2)
        XCTAssertEqual(plan(cores: 16, major: 15).cores, 4, "a big host does not raise the starting size")
        XCTAssertEqual(plan(cores: 4, major: 15, minCores: 3).cores, 3, "the image minimum wins over the half-host cap")
    }

    func testSixtyPercentRuleWithAnotherVirtualMac() {
        // 16 GiB host: all virtual Macs together get at most 9.6 GiB.
        let fits = plan(hostGiB: 16, major: 15, others: 4)
        XCTAssertEqual(fits.memoryGiB, 4); XCTAssertEqual(fits.memory, .ok); XCTAssertTrue(fits.notes.isEmpty)
        let tight = plan(hostGiB: 16, major: 26, others: 4)
        XCTAssertEqual(tight.memoryGiB, 5); XCTAssertEqual(tight.memory, .tight)
        XCTAssertTrue(tight.notes.contains { $0.hasPrefix("Memory is tight") })
        // On a 16 GiB Mac: a 6 GiB first virtual Mac leaves 3 GiB of the 9.6. The second still gets its 4 GiB minimum and
        // can be made; the sheet says the Mac may slow down while both run (it is not blocked).
        let full = plan(hostGiB: 16, major: 15, others: 6)
        XCTAssertEqual(full.memoryGiB, 4); XCTAssertEqual(full.memory, .overBudget)
        XCTAssertTrue(full.notes.contains { $0.hasPrefix("Memory is tight") && $0.contains("may slow down") })
        XCTAssertFalse(full.notes.contains { $0.contains("shrink") }, "no advice the app gives no way to follow")
        // Only a Mac too small for the macOS at all is refused: 4 GiB host, budget 2.4 GiB, minimum 4 GiB.
        let tooSmall = plan(hostGiB: 4, major: 15)
        XCTAssertEqual(tooSmall.memory, .notEnoughMemory)
        XCTAssertTrue(tooSmall.notes.contains { $0.hasPrefix("Not enough memory") })
        XCTAssertEqual(plan(hostGiB: 16, major: 26).memory, .ok, "alone, Tahoe's 6 GiB fits in 9.6")
        let smallHost = plan(hostGiB: 8, major: 26)
        XCTAssertEqual(smallHost.memoryGiB, 4); XCTAssertEqual(smallHost.memory, .tight)
    }

    func testDiskWarnings() {
        // Download 15 GiB: comfortable from 40 GiB free, possible from 30 GiB free.
        XCTAssertEqual(plan(major: 15, freeGiB: 45, downloadGiB: 15).disk, .ok)
        XCTAssertEqual(plan(major: 15, freeGiB: 40, downloadGiB: 15).disk, .ok)
        let low = plan(major: 15, freeGiB: 35, downloadGiB: 15)
        XCTAssertEqual(low.disk, .low(missingBytes: 5 * gib))
        XCTAssertTrue(low.notes.contains("Disk space is low: free about 6 GB more to be comfortable."), "5 GiB is 5.4 GB, rounded up")
        let blocked = plan(major: 15, freeGiB: 25, downloadGiB: 15)
        XCTAssertEqual(blocked.disk, .notEnoughDisk(missingBytes: 5 * gib))
        XCTAssertTrue(blocked.notes.contains { $0.hasPrefix("Not enough disk space") })
        XCTAssertEqual(plan(major: 15, freeGiB: 20).disk, .low(missingBytes: 5 * gib), "an image already downloaded needs only the headroom")
    }

    func testSummaryLine() {
        let plan = ResourcePlan(hostMemoryBytes: UInt64(16 * gib), hostCores: 10, major: 14, minimumMemoryBytes: UInt64(4 * gib),
                                minimumCores: 2, freeDiskBytes: 52_900_000_000)
        XCTAssertEqual(plan.summary, "4 GB memory, 2 cores, up to 64 GB disk. 52 GB free on this Mac.")
        XCTAssertEqual(plan.spaceWord, "Enough")
        // 18 GB to download + 15 GiB (16.1 GB) of room = 34.1 GB, said as "about 35".
        let line = ResourcePlan(hostMemoryBytes: UInt64(16 * gib), hostCores: 8, major: 26, minimumMemoryBytes: UInt64(4 * gib),
                                minimumCores: 2, freeDiskBytes: 158_000_000_000, downloadBytes: 18_000_000_000)
        XCTAssertEqual(line.spaceLine, "Needs about 35 GB free to start · 158 GB free on this Mac")
        XCTAssertEqual(line.needLine, "Needs 35 GB · 158 GB available")
        XCTAssertNil(line.diskWarning)
        XCTAssertTrue(abs(line.spaceFraction - 34.1 / 158) < 0.01, "about a fifth of what is free")
        XCTAssertEqual(self.plan(major: 15, freeGiB: 35, downloadGiB: 15).diskWarning, "Free about 6 GB more to be comfortable.")
        XCTAssertEqual(self.plan(major: 15, freeGiB: 25, downloadGiB: 15).diskWarning?.hasPrefix("Free at least"), true)
        XCTAssertEqual(self.plan(major: 15, freeGiB: 35, downloadGiB: 15).spaceWord, "Low")
        XCTAssertEqual(self.plan(major: 15, freeGiB: 25, downloadGiB: 15).spaceWord, "Not enough")
        XCTAssertEqual(plan.memoryBytes, UInt64(4 * gib))
        XCTAssertTrue(plan.notes.isEmpty)
        let oneCore = ResourcePlan(hostMemoryBytes: UInt64(16 * gib), hostCores: 2, major: 14, minimumMemoryBytes: UInt64(4 * gib),
                                   minimumCores: 1, freeDiskBytes: 100 * gib)
        XCTAssertTrue(oneCore.summary.contains("1 core,"))
    }
}
