import XCTest
import Foundation
@testable import TerminalMacCore

/// several virtual Macs. Old machine.json files still load, tabs get their names, and a command that names
/// no virtual Mac still finds one after "default" is deleted.
final class MultiMachineTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("sparehost-multi-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("machines"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private func write(_ name: String, _ json: String) throws {
        let folder = root.appendingPathComponent("machines/\(name)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: folder.appendingPathComponent("machine.json"))
    }

    func testAMachineFileFromBefore2Point0StillLoads() throws {
        // The real "default" as wrote it: no display name, no macOS version.
        try write("default", #"{"name":"default","cpu":6,"memoryGiB":6,"diskGiB":64,"width":1280,"height":800,"network":true,"installed":true,"scale":2}"#)
        let machine = try Store(root: root).load("default")
        XCTAssertEqual(machine.memoryGiB, 6)
        XCTAssertNil(machine.displayName)
        XCTAssertNil(machine.osVersion)
        XCTAssertEqual(machine.title, "macOS")   // until Sparehost Companion says which macOS it runs
        XCTAssertNil(machine.versionTitle)
    }

    func testTabNamesFollowRenameThenMacOSThenFolder() {
        var machine = Machine(name: "default", cpu: 4, memoryGiB: 6, diskGiB: 64, installed: true)
        machine.osVersion = "26.6.2"
        XCTAssertEqual(machine.title, "macOS Tahoe")
        XCTAssertEqual(machine.versionTitle, "macOS Tahoe 26.6.2")
        machine.displayName = "Work Mac"
        XCTAssertEqual(machine.title, "Work Mac")
        machine.displayName = "   "   // renamed to nothing: back to its macOS
        XCTAssertEqual(machine.title, "macOS Tahoe")
        XCTAssertEqual(Machine(name: "macos-12", cpu: 2, memoryGiB: 4, diskGiB: 64).title, "macos-12")
    }

    func testANewMachineKeepsItsNameAndVersionThroughSaveAndLoad() throws {
        let store = Store(root: root)
        let made = Machine(name: "macos-monterey", cpu: 2, memoryGiB: 4, diskGiB: 64, installed: false, scale: 2,
                           displayName: "macOS Monterey", osVersion: "12.6", osBuild: "21G115")
        try fm.createDirectory(at: try store.directory("macos-monterey"), withIntermediateDirectories: true)
        try store.save(made)
        let loaded = try store.load("macos-monterey")
        XCTAssertEqual(loaded.displayName, "macOS Monterey")
        XCTAssertEqual(loaded.osVersion, "12.6")
        XCTAssertEqual(loaded.osBuild, "21G115")
    }

    func testCommandsWithoutANameFindAVirtualMacAfterDefaultIsDeleted() throws {
        let store = Store(root: root)
        XCTAssertEqual(store.defaultName, "default")   // nothing made yet: the first one will be "default"
        try write("macos-sonoma", #"{"name":"macos-sonoma","cpu":2,"memoryGiB":4,"diskGiB":64,"width":1280,"height":800,"network":true,"installed":true}"#)
        try write("default", #"{"name":"default","cpu":4,"memoryGiB":6,"diskGiB":64,"width":1280,"height":800,"network":true,"installed":true}"#)
        XCTAssertEqual(store.defaultName, "default")
        try fm.removeItem(at: root.appendingPathComponent("machines/default"))
        XCTAssertEqual(store.defaultName, "macos-sonoma")
        // A folder without machine.json (a setup that never started) is not a virtual Mac.
        try fm.createDirectory(at: root.appendingPathComponent("machines/aaa-empty"), withIntermediateDirectories: true)
        XCTAssertEqual(store.defaultName, "macos-sonoma")
    }
}
