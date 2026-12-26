import Foundation
import XCTest
@testable import TerminalMacCore

final class IOSSimulatorTests: XCTestCase {
    typealias S = IOSSimulator

    func entry(_ name: String, _ version: String, _ build: String, arch: [String]?, size: Int64 = 8_500_000_000) -> [String: Any] {
        var e: [String: Any] = ["name": name, "platform": "com.apple.platform.iphoneos", "fileSize": NSNumber(value: size),
                                "simulatorVersion": ["version": version, "buildUpdate": build]]
        if let arch { e["architectures"] = arch }
        return e
    }

    func testDownloadableKeepsFinalAppleSiliconFromIOS26() {
        let index: [String: Any] = ["downloadables": [
            entry("iOS 18.6 Simulator Runtime", "18.6", "22G86", arch: nil),                       // old kind: refused
            entry("iOS 26.5 Simulator Runtime", "26.5", "23F77", arch: ["arm64", "x86_64"]),        // universal
            entry("iOS 26.5 Simulator Runtime", "26.5", "23F77", arch: ["arm64"], size: 8_522_901_969),
            entry("iOS 26.5 beta 4 Simulator Runtime", "26.5", "23F5069b", arch: ["arm64"]),
            entry("iOS 26.5 Release Candidate Simulator Runtime", "26.5", "23F73", arch: ["arm64"]),
            entry("iOS 27.3 Simulator Runtime", "27.3", "24C64", arch: ["arm64"], size: 8_992_677_376),
            entry("iOS 27.4 Simulator Runtime", "27.4", "24D10", arch: ["arm64"]),                  // newer than Xcode
            entry("watchOS 27.3 Simulator Runtime", "27.3", "24S1", arch: ["arm64"]).merging(["platform": "com.apple.platform.watchos"]) { $1 },
        ]]
        let list = S.downloadable(index: index, newest: "27.3")
        XCTAssertEqual(list.map(\.version), ["27.3", "26.5"])
        XCTAssertEqual(list.last?.build, "23F77")
        XCTAssertEqual(list.last?.bytes, 8_522_901_969)
    }

    func testVersionOrder() {
        XCTAssertTrue(S.newer("26.10", than: "26.9"))
        XCTAssertTrue(S.newer("27.0", than: "26.5"))
        XCTAssertFalse(S.newer("26.5", than: "26.5"))
        XCTAssertTrue(S.newer("26.0.1", than: "26.0"))
    }

    func testChoicesListOnThisMacFirstAndOnce() {
        let installed = [S.Version(version: "18.6", build: "22G86", runtimeID: "rt.18"), S.Version(version: "26.5", build: "23F77", runtimeID: "rt.26")]
        let down = [S.Version(version: "27.3", build: "24C64", bytes: 9), S.Version(version: "26.5", build: "23F77", bytes: 8), S.Version(version: "26.4", build: "x", bytes: 8)]
        let all = S.choices(installed: installed, downloadable: down)
        XCTAssertEqual(all.map(\.version), ["27.3", "26.5", "26.4", "18.6"])
        XCTAssertTrue(all[1].installed)
        let (main, older) = S.split(all)
        XCTAssertEqual(main.map(\.version), ["27.3", "26.5", "18.6"])
        XCTAssertEqual(older.map(\.version), ["26.4"])
    }

    func testInstalledFromSimctl() {
        let json = Data(#"{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-5","version":"26.5","buildversion":"23F77","platform":"iOS","isAvailable":true},{"identifier":"com.apple.CoreSimulator.SimRuntime.watchOS-27-0","version":"27.0","platform":"watchOS","isAvailable":true}]}"#.utf8)
        XCTAssertEqual(S.installed(simctlRuntimes: json), [S.Version(version: "26.5", build: "23F77", runtimeID: "com.apple.CoreSimulator.SimRuntime.iOS-26-5")])
    }

    func testDownloadLines() {
        let text = "Downloading iOS 26.5 Simulator (23F77) (arm64): 1.3% (107.3 MB of 8.52 GB)Downloading iOS 26.5 Simulator (23F77) (arm64): 1.9% (157.9 MB of 8.52 GB)"
        XCTAssertEqual(S.parseDownload(text), .init(stage: .downloading(done: 157_900_000, total: 8_520_000_000)))
        XCTAssertTrue(abs((S.parseDownload(text)?.fraction ?? 0) - 0.0185) < 0.001)
        XCTAssertEqual(S.parseDownload("Downloading iOS 26.5 Simulator (23F77) (arm64): Installing...   ")?.stage, .installing)
        XCTAssertEqual(S.parseDownload("…(arm64): Done.        \niOS 26.5 (23F77) - 9D10B4CC")?.stage, .done)
        XCTAssertNil(S.parseDownload("Finding content..."))
    }

    func testTrueSizeOnA13InchMac() throws {
        let caps: [String: Any] = ["capabilities": ["DeviceCornerRadius": 62, "ScreenDimensionsCapability": [
            "main-screen-width": 1206, "main-screen-height": 2622, "main-screen-scale": 3, "main-screen-pitch": 460]]]
        let phone = try XCTUnwrap(S.model(identifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17", name: "iPhone 17", capabilities: caps))
        XCTAssertFalse(phone.isPad)
        XCTAssertEqual(phone.cornerRadius, 62)
        // A 13-inch MacBook Air at its default size: 1470 points over 290.57 mm = 128.5 points an inch; 923 points tall free.
        let t = S.trueSize(phone, macPointsPerInch: 128.5, fits: CGSize(width: 1470, height: 923))
        XCTAssertEqual(t, .init(size: CGSize(width: 337, height: 732), percent: 100))
        let pad = S.Model(identifier: "iPad-10th", name: "iPad (10th generation)", isPad: true, pixels: CGSize(width: 1640, height: 2360),
                          scale: 2, pixelsPerInch: 264, cornerRadius: 18)
        XCTAssertEqual(S.trueSize(pad, macPointsPerInch: 128.5, fits: CGSize(width: 1470, height: 923)).percent, 80)
        XCTAssertEqual(S.trueSize(pad, landscape: true, macPointsPerInch: 128.5, fits: CGSize(width: 1470, height: 923)).percent, 100)
        XCTAssertNil(S.model(identifier: "x", name: "x", capabilities: ["capabilities": ["main-screen-width": 1]]))
    }

    func testPhoneSizesFollowIPhoneMirroring() {
        let actual = CGSize(width: 318, height: 701)
        XCTAssertEqual(S.phoneSize(actual, step: -1, fits: CGSize(width: 1470, height: 900)), CGSize(width: 212, height: 467))
        XCTAssertEqual(S.phoneSize(actual, step: 0, fits: CGSize(width: 1470, height: 900)), actual)
        XCTAssertEqual(S.phoneSize(actual, step: 1, fits: CGSize(width: 1470, height: 920)), CGSize(width: 410, height: 904))
        XCTAssertEqual(S.phoneSize(actual, step: 1, fits: CGSize(width: 1470, height: 841)), CGSize(width: 382, height: 841))   // as big as fits
        XCTAssertNil(S.phoneSize(actual, step: 1, fits: CGSize(width: 1470, height: 720)))   // hardly bigger: Larger is off
    }
}
