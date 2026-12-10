import XCTest
@testable import TerminalMacCore

/// The download screen names the macOS and shows the size on one line, updating with each 1%.
final class SetupProgressTests: XCTestCase {
    func testDownloadNamesTheMacOSAndPutsTheSizeOnOneLine() {
        var progress = SetupProgress(macOS: "macOS Sequoia 15.6.1")
        XCTAssertTrue(progress.read("Downloading macOS 24G90 from Apple…"))
        XCTAssertEqual(progress.status, "Step 1 of 2: downloading macOS Sequoia 15.6.1")
        XCTAssertNil(progress.percent)
        XCTAssertTrue(progress.read("Downloading macOS: 10% (1.8 / 18.4 GB)"))
        XCTAssertEqual(progress.status, "Step 1 of 2: downloading macOS Sequoia 15.6.1")
        XCTAssertEqual(progress.amount, "1.8 GB of 18.4 GB · 10%")
        XCTAssertEqual(progress.percent, 10)
        XCTAssertFalse(progress.amount!.contains("\n"))
    }

    func testEveryOnePercentIsAChange() {
        var progress = SetupProgress(macOS: "macOS Tahoe 26.6.2")
        _ = progress.read("Downloading macOS: 10% (2.0 / 19.8 GB)")
        XCTAssertTrue(progress.read("Downloading macOS: 11% (2.2 / 19.8 GB)"))
        XCTAssertEqual(progress.percent, 11)
        XCTAssertEqual(progress.amount, "2.2 GB of 19.8 GB · 11%")
        XCTAssertFalse(progress.read("Downloading macOS: 11% (2.2 / 19.8 GB)"), "the same line again changes nothing")
    }

    func testOlderGiBLinesAreShownInGB() {
        var progress = SetupProgress(macOS: "macOS Tahoe 26.6.2")
        _ = progress.read("Downloading macOS: 10% (1.8 / 18.4 GiB)")
        XCTAssertEqual(progress.amount, "1.9 GB of 19.8 GB · 10%")
    }

    func testInstallStepNamesTheMacOSAndShowsPercentUnderTheBar() {
        var progress = SetupProgress(macOS: "macOS Monterey 12.7.6")
        _ = progress.read("Installing macOS into 'vm2' (4 CPUs, 4 GiB RAM, 64 GiB sparse disk)…")
        XCTAssertEqual(progress.status, "Step 2 of 2: installing macOS Monterey 12.7.6")
        XCTAssertNil(progress.amount)
        _ = progress.read("Installation: 34%")
        XCTAssertEqual(progress.amount, "34% installed")
        XCTAssertEqual(progress.percent, 34)
        _ = progress.read("macOS is installed in 'vm2'.")
        XCTAssertEqual(progress.status, "macOS Monterey 12.7.6 is installed. Starting the virtual Mac…")
        XCTAssertNil(progress.amount)
    }

    func testOtherLinesAndErrors() {
        var progress = SetupProgress()
        XCTAssertEqual(progress.macOS, "macOS")
        XCTAssertTrue(progress.read("Waiting for the other virtual Mac's download of this macOS…"))
        XCTAssertEqual(progress.status, "Waiting for the other virtual Mac's download of macOS…")
        XCTAssertFalse(progress.read("sparehost: Apple's server answered 503"))
        XCTAssertEqual(progress.lastError, "Apple's server answered 503")
        XCTAssertFalse(progress.read("something else"))
    }
}
