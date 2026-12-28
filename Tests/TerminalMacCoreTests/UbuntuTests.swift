import XCTest
import Foundation
import Compression
@testable import TerminalMacCore

/// Ubuntu machines (1.5.0): Canonical's disk format, the answers for its first start, and what its serial line says.
final class UbuntuTests: XCTestCase {
    // MARK: QCOW2

    /// A tiny QCOW2 file, built by hand: 4 clusters of 512 bytes; cluster 0 plain, 1 never written, 2 compressed, 3 zeros.
    private func sample(version: UInt32 = 3, incompatible: UInt64 = 0, compression: UInt8 = 0, backing: UInt64 = 0) -> Data {
        let size = 512
        func be32(_ v: UInt32) -> Data { Data([UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }
        func be64(_ v: UInt64) -> Data { be32(UInt32(v >> 32)) + be32(UInt32(v & 0xFFFF_FFFF)) }
        var header = Data()
        header += be32(0x5146_49FB) + be32(version) + be64(backing) + be32(0) + be32(9) + be64(UInt64(4 * size))
        header += be32(0) + be32(1) + be64(UInt64(size)) + be64(0) + be32(0) + be32(0) + be64(0)
        header += be64(incompatible) + be64(0) + be64(0) + be32(4) + be32(112)
        header += Data([compression]) + Data(count: 7)
        header += Data(count: size - header.count)
        let plain = Data((0..<size).map { UInt8($0 % 251) })
        let packedSource = Data(repeating: 0x5A, count: size)
        var packed = Data(count: size)
        let packedCount = packed.withUnsafeMutableBytes { out in
            packedSource.withUnsafeBytes { src in
                compression_encode_buffer(out.bindMemory(to: UInt8.self).baseAddress!, size, src.bindMemory(to: UInt8.self).baseAddress!, size, nil, COMPRESSION_ZLIB)
            }
        }
        packed = packed.prefix(packedCount) + Data(count: size - packedCount)
        // File: header | L1 | L2 | plain cluster | compressed cluster
        var l1 = be64(UInt64(2 * size)); l1 += Data(count: size - l1.count)
        // Compressed entry: bit 62, then (512-byte sectors - 1) above bit 61 for 512-byte clusters (x = 62 - 1), then the offset.
        let x: UInt64 = 62 - (9 - 8)
        let compressedEntry = (UInt64(1) << 62) | (0 << x) | UInt64(4 * size)
        var l2 = be64(UInt64(3 * size)) + be64(0) + be64(compressedEntry) + be64(1)
        l2 += Data(count: size - l2.count)
        return header + l1 + l2 + plain + packed
    }

    private func temporary(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sparehost-ubuntu-tests-\(UUID().uuidString)-\(name)")
    }

    func testQcow2BecomesThePlainDisk() throws {
        let source = temporary("in.qcow2"), destination = temporary("out.img")
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        try sample().write(to: source)
        var last = 0.0
        try Qcow2Image.convert(from: source, to: destination, progress: { last = $0 })
        let disk = try Data(contentsOf: destination)
        XCTAssertEqual(disk.count, 4 * 512)
        XCTAssertEqual(disk.subdata(in: 0..<512), Data((0..<512).map { UInt8($0 % 251) }))
        XCTAssertEqual(disk.subdata(in: 512..<1024), Data(count: 512))
        XCTAssertEqual(disk.subdata(in: 1024..<1536), Data(repeating: 0x5A, count: 512))
        XCTAssertEqual(disk.subdata(in: 1536..<2048), Data(count: 512))
        XCTAssertEqual(last, 1)
    }

    func testQcow2RefusesWhatItCannotRead() throws {
        XCTAssertThrowsError(try Qcow2Image(header: Data(count: 112)))                          // not a QCOW2 file
        XCTAssertThrowsError(try Qcow2Image(header: sample(version: 4).prefix(112)))            // a newer version
        XCTAssertThrowsError(try Qcow2Image(header: sample(backing: 4096).prefix(112)))         // needs a second file
        XCTAssertThrowsError(try Qcow2Image(header: sample(incompatible: 0b100).prefix(112)))   // an outside data file
        XCTAssertThrowsError(try Qcow2Image(header: sample(incompatible: 0b1000, compression: 1).prefix(112)))   // Zstandard
        XCTAssertNoThrow(try Qcow2Image(header: sample(incompatible: 0b1).prefix(112)))         // "dirty" alone is fine
        XCTAssertNoThrow(try Qcow2Image(header: sample(version: 2).prefix(72)))                 // version 2's short header
    }

    func testQcow2KeepsAnExistingFileAndLeavesNoHalfDisk() throws {
        let source = temporary("in.qcow2"), destination = temporary("out.img")
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        try sample().write(to: source)
        try Data("mine".utf8).write(to: destination)
        XCTAssertThrowsError(try Qcow2Image.convert(from: source, to: destination))
        XCTAssertEqual(try Data(contentsOf: destination), Data("mine".utf8))
        try FileManager.default.removeItem(at: destination)
        // Cut short: the compressed cluster is missing.
        try sample().prefix(4 * 512).write(to: source)
        XCTAssertThrowsError(try Qcow2Image.convert(from: source, to: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    // MARK: Canonical's download

    func testReleasesAndSums() throws {
        XCTAssertEqual(try UbuntuDownload.release(nil).version, "26.04")
        XCTAssertEqual(try UbuntuDownload.release("24.04").image.absoluteString,
                       "https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-arm64.img")
        XCTAssertThrowsError(try UbuntuDownload.release("22.04"))
        let sums = """
        0000000000000000000000000000000000000000000000000000000000000001 *ubuntu-26.04-server-cloudimg-amd64.img
        7FD0F52AD740E2AB1B174B3019EDED655ED9334A5815098EB0E8C0056B9EE950 *ubuntu-26.04-server-cloudimg-arm64.img
        short *ubuntu-26.04-server-cloudimg-arm64.img
        """
        let sum = UbuntuDownload.checksum(for: "ubuntu-26.04-server-cloudimg-arm64.img", in: sums)
        XCTAssertEqual(sum, "7fd0f52ad740e2ab1b174b3019eded655ed9334a5815098eb0e8c0056b9ee950")
        XCTAssertNil(UbuntuDownload.checksum(for: "ubuntu-26.04-server-cloudimg-arm64.img.zsync", in: sums))
        XCTAssertEqual(UbuntuDownload.cacheName(try UbuntuDownload.release("26.04"), checksum: sum!), "26.04-7fd0f52ad740")
        XCTAssertTrue(UbuntuDownload.isCanonicals(URL(string: "https://cloud-images.ubuntu.com/releases/resolute/release/x.img")!))
        XCTAssertFalse(UbuntuDownload.isCanonicals(URL(string: "http://cloud-images.ubuntu.com/x.img")!))
        XCTAssertFalse(UbuntuDownload.isCanonicals(URL(string: "https://cloud-images.ubuntu.com.example.org/x.img")!))
    }

    func testNames() {
        XCTAssertEqual(UbuntuName.full(version: "26.04"), "Ubuntu 26.04 LTS")
        XCTAssertEqual(UbuntuName.full(version: "26.04.1"), "Ubuntu 26.04.1 LTS")
        XCTAssertEqual(UbuntuName.full(version: "25.10"), "Ubuntu 25.10")
        XCTAssertEqual(UbuntuName.full(version: nil), "Ubuntu")
        let machine = Machine(name: "u1", cpu: 4, memoryGiB: 4, diskGiB: 64, osVersion: "26.04.1", os: .ubuntu)
        XCTAssertEqual(machine.title, "Ubuntu")
        XCTAssertEqual(machine.versionTitle, "Ubuntu 26.04.1 LTS")
        XCTAssertTrue(machine.isUbuntu); XCTAssertFalse(machine.isPhone)
        XCTAssertEqual(UbuntuSetup.account(for: "Ubuntu"), "ubuntu")
        XCTAssertEqual(UbuntuSetup.account(for: "My Box 2!"), "my-box-2")
        XCTAssertEqual(UbuntuSetup.account(for: "24 dev"), "u24-dev")
        XCTAssertEqual(UbuntuSetup.account(for: "root"), "my-root")
        // A name Ubuntu already has as a group, or that YAML reads as yes or no, would leave a machine with no account.
        XCTAssertEqual(UbuntuSetup.account(for: "Video"), "my-video")
        XCTAssertEqual(UbuntuSetup.account(for: "No"), "my-no")
        XCTAssertEqual(UbuntuSetup.account(for: "Null"), "my-null")
        XCTAssertEqual(UbuntuSetup.account(for: "दफ़्तर"), "u")
        XCTAssertTrue(UbuntuSetup.account(for: String(repeating: "a", count: 80)).count <= 32)
    }

    // MARK: The answer disk

    func testAnswersHoldNothingThatBreaksOutOfTheirLines() throws {
        let setup = UbuntuSetup(account: "ubuntu", fullName: "A \"quoted\"\nname: x", hostname: "ubuntu", timeZone: "Asia/Kolkata; rm -rf /")
        let text = setup.userData
        XCTAssertTrue(text.hasPrefix("#cloud-config\n"))
        XCTAssertTrue(text.contains("timezone: Etc/UTC\n"))
        XCTAssertTrue(text.contains("gecos: \"A quotedname x\"\n"))
        // Beside the first start, not inside it: a snap installed inside it never finishes.
        XCTAssertTrue(text.contains("  - [systemd-run, --no-block, --collect, --unit=sparehost-setup, /usr/local/sbin/sparehost-setup, \"ubuntu\"]\n"))
        XCTAssertTrue(UbuntuSetup.setupScript.contains("is-system-running"))
        // The script sits inside a YAML block: every line of it is indented by six spaces or empty.
        let lines = text.components(separatedBy: "\n")
        let start = lines.firstIndex { $0.contains("path: /usr/local/sbin/sparehost-setup") }!
        let end = lines.firstIndex { $0.contains("path: /usr/local/sbin/sparehost-grow") }!
        for line in lines[(start + 3)..<end] { XCTAssertTrue(line.isEmpty || line.hasPrefix("      "), line) }
        XCTAssertTrue(text.contains("      say \"READY $VERSION_ID\"\n"))
        let files = setup.files(instance: "sparehost-u1-1")
        XCTAssertEqual(files.map(\.path), ["user-data", "meta-data"])
        XCTAssertEqual(String(decoding: files[1].data, as: UTF8.self), "instance-id: sparehost-u1-1\nlocal-hostname: \"ubuntu\"\n")
        // It fits the small disk cloud-init reads.
        XCTAssertNoThrow(try FATImage.make(files, label: UbuntuSetup.diskLabel, megabytes: 34))
    }

    func testSerialLineBecomesProgress() {
        XCTAssertEqual(UbuntuSetup.progress(in: "").percent, 0)
        var serial = "boot text\r\nSPAREHOST-STEP update\r\n"
        XCTAssertEqual(UbuntuSetup.progress(in: serial).percent, 1)
        // The browser's snaps first: how full snapd's folder is, against their usual size.
        serial += "SPAREHOST-STEP browser\r\n"
        XCTAssertEqual(UbuntuSetup.progress(in: serial).percent, 2)
        serial += "snapstatus:550000\r\n"
        XCTAssertTrue(abs(UbuntuSetup.progress(in: serial).percent - (2 + 11.5)) < 0.01)
        XCTAssertTrue(abs(UbuntuSetup.progress(in: serial + "snapstatus:9000000\r\n").percent - 25) < 0.01)
        serial += "ubuntu login: SPAREHOST-STEP desktop\r\ndlstatus:276:50.0:Retrieving file 276 of 875\r\n"
        XCTAssertTrue(abs(UbuntuSetup.progress(in: serial).percent - (25 + 12.5)) < 0.01)
        serial += "pmstatus:gdm3:50.0000:Unpacking gdm3 (arm64)\r\n"
        XCTAssertTrue(abs(UbuntuSetup.progress(in: serial).percent - (50 + 23.5)) < 0.01)
        // A lower number later never moves the bar back.
        serial += "dlstatus:1:1.0:Retrieving\r\npmstatus:x:900:bad\r\npmstatus:x:abc:bad\r\nsnapstatus:x\r\n"
        XCTAssertTrue(abs(UbuntuSetup.progress(in: serial).percent - (73.5)) < 0.01)
        XCTAssertNil(UbuntuSetup.progress(in: serial).readyVersion)
        let done = UbuntuSetup.progress(in: serial + "SPAREHOST-STEP settings\r\nSPAREHOST-READY 26.04.1\r\n")
        XCTAssertEqual(done.readyVersion, "26.04.1"); XCTAssertEqual(done.percent, 100); XCTAssertNil(done.failure)
        XCTAssertEqual(UbuntuSetup.progress(in: "SPAREHOST-READY $(reboot)\n").readyVersion, "")
        let failed = UbuntuSetup.progress(in: serial + "SPAREHOST-FAILED: Ubuntu's package servers can't be reached.\r\n")
        XCTAssertEqual(failed.failure, "Ubuntu's package servers can't be reached.")
        XCTAssertNil(failed.readyVersion)
    }

    // MARK: Settings, sizes, storage

    func testWhatAnUbuntuMachineHas() {
        XCTAssertNil(SettingsCatalog.refusal("clipboard", .ubuntu))
        XCTAssertNil(SettingsCatalog.refusal("microphone", .ubuntu))
        XCTAssertNotNil(SettingsCatalog.refusal("unlocked", .ubuntu))
        XCTAssertEqual(Set(SettingsCatalog.machine(.ubuntu).map(\.name)), SettingsCatalog.onUbuntu)
        let plan = ResourcePlan.ubuntu(hostMemoryBytes: 16 << 30, hostCores: 10, otherVMsMemoryGiB: 0, freeDiskBytes: 40 << 30, downloadBytes: 930_000_000)
        XCTAssertEqual(plan.memoryGiB, 4); XCTAssertEqual(plan.cores, 4); XCTAssertEqual(plan.disk, .ok)
        XCTAssertEqual(ResourcePlan.recommendedMemory(.ubuntu, major: nil, hostMemoryBytes: 16 << 30), 4)
        XCTAssertEqual(DiskGrowth.minimumGiB(.ubuntu), 32)
        XCTAssertEqual(InstallerCache.ubuntuName("26.04-7fd0f52ad740"), "Ubuntu-26.04-7fd0f52ad740.qcow2")
    }

    func testSetupProgressReadsUbuntuLines() {
        var progress = SetupProgress(macOS: "Ubuntu 26.04 LTS")
        XCTAssertTrue(progress.read("Downloading Ubuntu: 40% (0.4 / 0.9 GB)"))
        XCTAssertEqual(progress.status, "Step 1 of 2: downloading Ubuntu 26.04 LTS from Canonical")
        XCTAssertEqual(progress.amount, "0.4 GB of 0.9 GB · 40%")
        XCTAssertTrue(progress.read("Installing Ubuntu: 55%"))
        XCTAssertEqual(progress.percent, 55)
        XCTAssertTrue(progress.read("Ubuntu is installed in 'u1'."))
        XCTAssertEqual(progress.percent, 100)
    }

    func testInstallerCacheListsUbuntuDisks() throws {
        let root = temporary("cache-root")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = InstallerCache(root: root)
        try FileManager.default.createDirectory(at: cache.folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: cache.folder.appendingPathComponent(InstallerCache.ubuntuName("26.04-7fd0f52ad740")))
        let items = cache.items()
        XCTAssertEqual(items.count, 1)
        XCTAssertTrue(items[0].isUbuntu); XCTAssertFalse(items[0].isWindows)
        XCTAssertEqual(items[0].title, "Ubuntu 26.04 LTS")
    }
}
