import XCTest
import Foundation
@testable import TerminalMacCore

/// The sparehost command (added on start, Settings ▸ General), in a throwaway home folder.
final class CommandLineToolTests: XCTestCase {
    var home: URL!
    var app: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.appendingPathComponent("sparehost-tool-\(UUID().uuidString)")
        app = home.appendingPathComponent("Applications/Sparehost.app/Contents/MacOS/sparehost")
        try fm.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: app.path, contents: Data())
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: home) }

    func link(_ name: String, to target: String) throws {
        let bin = home.appendingPathComponent(".local/bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: bin.appendingPathComponent(name).path, withDestinationPath: target)
    }
    func target(_ name: String) throws -> String { try fm.destinationOfSymbolicLink(atPath: home.appendingPathComponent(".local/bin/\(name)").path) }

    /// Sparehost adds the command by itself when it starts, and only where nothing of someone else's is in the way.
    func testAddsTheCommandByItselfOnStart() throws {
        let tool = CommandLineTool(executable: app, home: home)
        XCTAssertEqual(tool.installAtStart(), .installed)
        XCTAssertEqual(try target("sparehost"), tool.executable.path)
        XCTAssertEqual(tool.installAtStart(), .alreadyHere)
    }

    func testOnStartTakesOverOnlyLinksThatAreGone() throws {
        let tool = CommandLineTool(executable: app, home: home)
        // Another copy of Sparehost that still exists keeps its link.
        let other = home.appendingPathComponent("Other/Sparehost.app/Contents/MacOS/sparehost")
        try fm.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: other.path, contents: Data())
        try link("sparehost", to: other.path)
        XCTAssertEqual(tool.installAtStart(), .leftAlone)
        XCTAssertEqual(try target("sparehost"), other.path)
        // Once that copy is gone, the link comes here.
        try fm.removeItem(at: other)
        XCTAssertEqual(tool.installAtStart(), .installed)
        XCTAssertEqual(try target("sparehost"), tool.executable.path)
        // Someone else's file is never touched.
        try fm.removeItem(at: tool.sparehost)
        fm.createFile(atPath: tool.sparehost.path, contents: Data("#!/bin/sh\n".utf8))
        XCTAssertEqual(tool.installAtStart(), .leftAlone)
        XCTAssertEqual(try String(contentsOf: tool.sparehost, encoding: .utf8), "#!/bin/sh\n")
        XCTAssertThrowsError(try tool.removeSparehost())
        XCTAssertTrue(fm.fileExists(atPath: tool.sparehost.path))
    }

    func testNothingIsAddedFromADiskImageOrAnUnmovedDownload() throws {
        for path in ["/Volumes/Sparehost/Sparehost.app/Contents/MacOS/sparehost",
                     "/private/var/folders/x/AppTranslocation/ABC/d/Sparehost.app/Contents/MacOS/sparehost"] {
            let tool = CommandLineTool(executable: URL(fileURLWithPath: path), home: home)
            XCTAssertEqual(tool.installAtStart(), .notFromHere)
            XCTAssertEqual(tool.state(tool.sparehost), .missing)
        }
    }

    func testRemoveTakesAwayOnlySparehostsLink() throws {
        let tool = CommandLineTool(executable: app, home: home)
        XCTAssertEqual(tool.installAtStart(), .installed)
        try tool.removeSparehost()
        XCTAssertEqual(tool.state(tool.sparehost), .missing)
        XCTAssertTrue(fm.fileExists(atPath: tool.executable.path))
    }

    func testInstallsTheCommandOnAFreshMac() throws {
        let tool = CommandLineTool(executable: app, home: home)
        XCTAssertEqual(tool.state(tool.sparehost), .missing)
        _ = try tool.installSparehost()
        XCTAssertEqual(try target("sparehost"), tool.executable.path)
        XCTAssertEqual(tool.state(tool.sparehost), .here)
        XCTAssertTrue(try tool.installSparehost().contains("already"))
    }

    func testReplacesAnOlderSparehostButNeverSomeoneElsesFile() throws {
        try link("sparehost", to: "/Applications/Old/Sparehost.app/Contents/MacOS/sparehost")
        let tool = CommandLineTool(executable: app, home: home)
        XCTAssertEqual(tool.state(tool.sparehost), .sparehost)
        _ = try tool.installSparehost()
        XCTAssertEqual(try target("sparehost"), tool.executable.path)

        try fm.removeItem(at: tool.sparehost)
        try link("sparehost", to: "/opt/other/sparehost")
        XCTAssertThrowsError(try tool.installSparehost())
        XCTAssertEqual(try target("sparehost"), "/opt/other/sparehost")

        try fm.removeItem(at: tool.sparehost)
        fm.createFile(atPath: tool.sparehost.path, contents: Data("#!/bin/sh\n".utf8))
        XCTAssertEqual(tool.state(tool.sparehost), .foreign)
        XCTAssertThrowsError(try tool.installSparehost())
        XCTAssertEqual(try String(contentsOf: tool.sparehost, encoding: .utf8), "#!/bin/sh\n")
    }

    func testTakesOverTerminalMacAndWritesDownTheOldLinkOnce() throws {
        let release = home.appendingPathComponent(".local/lib/terminal-mac/0.2.0-6-dbf5544b4acd/TerminalMac.app/Contents/MacOS/terminal-mac").path
        try link("terminal-mac", to: release)
        let tool = CommandLineTool(executable: app, home: home)
        XCTAssertEqual(tool.terminalMacState, .terminalMac)
        _ = try tool.pointTerminalMacHere()
        XCTAssertEqual(try target("terminal-mac"), tool.executable.path)
        XCTAssertEqual(try String(contentsOf: tool.record, encoding: .utf8), release + "\n")
        // A second Sparehost copy takes over from the first: the record still names terminal-mac's own copy.
        let other = home.appendingPathComponent("Other/Sparehost.app/Contents/MacOS/sparehost")
        try fm.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: other.path, contents: Data())
        let second = CommandLineTool(executable: other, home: home)
        XCTAssertEqual(second.terminalMacState, .sparehost)
        _ = try second.pointTerminalMacHere()
        XCTAssertEqual(try target("terminal-mac"), second.executable.path)
        XCTAssertEqual(try String(contentsOf: tool.record, encoding: .utf8), release + "\n")
    }

    func testLeavesAForeignTerminalMacAlone() throws {
        try link("terminal-mac", to: "/usr/local/bin/something-else")
        let tool = CommandLineTool(executable: app, home: home)
        XCTAssertEqual(tool.terminalMacState, .foreign)
        XCTAssertThrowsError(try tool.pointTerminalMacHere())
        XCTAssertEqual(try target("terminal-mac"), "/usr/local/bin/something-else")
        XCTAssertFalse(fm.fileExists(atPath: tool.record.path))
    }
}
