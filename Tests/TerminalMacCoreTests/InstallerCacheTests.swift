import XCTest
import Foundation
@testable import TerminalMacCore

/// The user chooses to keep or delete downloaded macOS installers. These check what Settings lists and
/// what Delete may touch.
final class InstallerCacheTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private var cache: InstallerCache { InstallerCache(root: root) }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("sparehost-installers-\(UUID().uuidString)")
        try fm.createDirectory(at: cache.folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private func file(_ name: String, bytes: Int = 1000) throws -> URL {
        let url = cache.folder.appendingPathComponent(name)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    func testBuildNumbersNameTheirMacOS() {
        XCTAssertEqual(InstallerCache.major(forBuild: "21G115"), 12)
        XCTAssertEqual(InstallerCache.major(forBuild: "22G120"), 13)
        XCTAssertEqual(InstallerCache.major(forBuild: "23G93"), 14)
        XCTAssertEqual(InstallerCache.major(forBuild: "24G90"), 15)
        XCTAssertEqual(InstallerCache.major(forBuild: "25G83"), 26)
        XCTAssertEqual(InstallerCache.major(forBuild: "26A100"), 27)
        XCTAssertNil(InstallerCache.major(forBuild: "abc"))
        XCTAssertNil(InstallerCache.major(forBuild: "2"))
        XCTAssertNil(InstallerCache.major(forBuild: "19H15"))
    }

    func testListsKeptAndHalfDownloadedInstallersOnly() throws {
        _ = try file("macOS-25G83.ipsw", bytes: 5000)
        _ = try file("macOS-23G93.ipsw.part", bytes: 10)   // a download still going (or failed, waiting for Try Again)
        _ = try file("download-25G83.lock")
        _ = try file("notes.txt")
        _ = try file("macOS-bad name.ipsw")
        let items = cache.items()
        XCTAssertEqual(items.map(\.build), ["25G83", "23G93"])   // finished first, then newest macOS
        XCTAssertEqual(items[0].title, "macOS Tahoe")
        XCTAssertTrue(items[0].complete)
        XCTAssertFalse(items[1].complete)
        XCTAssertEqual(items[1].title, "macOS Sonoma")
        XCTAssertGreaterThan(items[0].bytes, 0)
    }

    func testDeleteRemovesTheInstallerAndItsPartsButNothingElse() throws {
        _ = try file("macOS-25G83.ipsw")
        _ = try file("macOS-25G83.ipsw.resume", bytes: 10)   // left by an earlier 2.0 build
        let other = try file("macOS-24G90.ipsw")
        let lock = try file("download-24G90.lock")
        let item = try XCTUnwrap(cache.items().first { $0.build == "25G83" })
        try cache.remove(item)
        XCTAssertFalse(fm.fileExists(atPath: cache.folder.appendingPathComponent("macOS-25G83.ipsw").path))
        XCTAssertFalse(fm.fileExists(atPath: cache.folder.appendingPathComponent("macOS-25G83.ipsw.resume").path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
        XCTAssertTrue(fm.fileExists(atPath: lock.path))
        XCTAssertEqual(cache.items().map(\.build), ["24G90"])
    }

    /// A stopped installer download is deleted automatically.
    func testStoppedDownloadsAreDeletedButNotOnesStillGoingOrFinished() throws {
        let stopped = try file("macOS-24G90.ipsw.part", bytes: 3000)
        let going = try file("macOS-26A100.ipsw.part", bytes: 2000)
        let finished = try file("macOS-25G83.ipsw", bytes: 4000)
        let oldNote = try file("macOS-23G93.ipsw.resume", bytes: 10)
        // Another setup is downloading 26A100 now: it holds that build's download lock.
        let held = try XCTUnwrap(try FileLock.attempt(cache.downloadLock(build: "26A100")))
        XCTAssertTrue(FileLock.isHeld(cache.downloadLock(build: "26A100")))
        XCTAssertFalse(FileLock.isHeld(cache.downloadLock(build: "24G90")))
        let removed = cache.removeStoppedDownloads()
        XCTAssertEqual(Set(removed.map(\.build)), ["24G90", "23G93"])
        XCTAssertEqual(removed.first { $0.build == "24G90" }?.bytes ?? 0 > 0, true)
        XCTAssertFalse(fm.fileExists(atPath: stopped.path))
        XCTAssertFalse(fm.fileExists(atPath: oldNote.path))
        XCTAssertTrue(fm.fileExists(atPath: going.path), "a download still going is left alone")
        XCTAssertTrue(fm.fileExists(atPath: finished.path), "a finished installer is the user's to keep or delete")
        withExtendedLifetime(held) {}
        XCTAssertNil(try FileLock.attempt(cache.downloadLock(build: "26A100")), "still held until released")
    }

    func testNothingKeptListsNothing() throws {
        XCTAssertTrue(cache.items().isEmpty)
        XCTAssertTrue(InstallerCache(root: root.appendingPathComponent("missing")).items().isEmpty)
    }
}
