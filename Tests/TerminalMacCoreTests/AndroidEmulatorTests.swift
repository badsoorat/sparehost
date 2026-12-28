import Foundation
import XCTest
@testable import TerminalMacCore

final class AndroidEmulatorTests: XCTestCase {
    /// Google's lists in small (2026-12-26): the same fields, one package of each kind that matters.
    private let tools = """
    <?xml version="1.0"?><sdk:sdk-repository xmlns:sdk="http://schemas.android.com/sdk/android/repo/repository2/03">
    <license id="android-sdk-license" type="text">Terms one.</license><license id="android-sdk-preview-license" type="text">Preview.</license>
    <channel id="channel-0">stable</channel><channel id="channel-3">canary</channel>
    <remotePackage path="emulator"><revision><major>38</major><minor>0</minor><micro>1</micro></revision><uses-license ref="android-sdk-preview-license"/><channelRef ref="channel-3"/>
      <archives><archive><complete><size>5</size><checksum>aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa</checksum><url>emulator-canary.zip</url></complete><host-os>macosx</host-os><host-arch>aarch64</host-arch></archive></archives></remotePackage>
    <remotePackage path="emulator"><revision><major>37</major><minor>3</minor><micro>10</micro></revision><uses-license ref="android-sdk-license"/><channelRef ref="channel-0"/>
      <archives>
        <archive><complete><size>1</size><checksum>bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb</checksum><url>emulator-linux.zip</url></complete><host-os>linux</host-os></archive>
        <archive><complete><size>2</size><checksum>cccccccccccccccccccccccccccccccccccccccc</checksum><url>emulator-intel.zip</url></complete><host-os>macosx</host-os><host-arch>x64</host-arch></archive>
        <archive><complete><size>420629851</size><checksum>3ec739595d44092e835f006d806dd380bc8d6dd7</checksum><url>emulator-darwin_aarch64-16970787.zip</url></complete><host-os>macosx</host-os><host-arch>aarch64</host-arch></archive>
      </archives></remotePackage>
    <remotePackage path="platform-tools"><revision><major>37</major></revision><uses-license ref="android-sdk-license"/><channelRef ref="channel-0"/>
      <archives><archive><complete><size>16597626</size><checksum>d48920e2650321710b4d15d3acd9e277d59cd55b</checksum><url>https://example.com/platform-tools.zip</url></complete><host-os>macosx</host-os></archive></archives></remotePackage>
    </sdk:sdk-repository>
    """
    private func image(_ api: String, tag: String = "google_apis_playstore", channel: String = "channel-0") -> String {
        """
        <remotePackage path="system-images;android-\(api);\(tag);arm64-v8a"><revision><major>14</major></revision><uses-license ref="arm"/><channelRef ref="\(channel)"/>
        <archives><archive><complete><size>1548905381</size><checksum>c307c3301dc52635ebc78b943c39b3c377856ebc</checksum><url>arm64-v8a-\(api).zip</url></complete></archive></archives></remotePackage>
        """
    }

    func testReadsGooglesListForThisMac() throws {
        let base = AndroidEmulator.repository
        let c = try AndroidEmulator.parse(Data(tools.utf8), base: base)
        let emulator = try XCTUnwrap(c.package("emulator"))
        XCTAssertEqual(emulator.file.url.absoluteString, "https://dl.google.com/android/repository/emulator-darwin_aarch64-16970787.zip")
        XCTAssertEqual(emulator.file.bytes, 420_629_851)
        XCTAssertEqual(emulator.revision, "37.3.10")
        XCTAssertEqual(c.packages.filter { $0.path == "emulator" }.count, 1, "the canary one is left out")
        XCTAssertNil(c.package("platform-tools"), "a file on another site is never taken")
        XCTAssertEqual(c.licenses["android-sdk-license"], "Terms one.")
    }

    func testVersionsAreFinalOnesWithGooglePlayNewestFirst() throws {
        let xml = "<r><channel id=\"channel-0\">stable</channel><channel id=\"channel-3\">canary</channel>"
            + ["28", "34", "36", "36.1", "37.0", "37.2", "32", "31", "34-ext8", "CANARY", "35-ps16k"].map { image($0) }.joined()
            + image("35", tag: "google_apis") + image("38", channel: "channel-3") + "</r>"
        let c = try AndroidEmulator.parse(Data(xml.utf8), base: AndroidEmulator.repository.appendingPathComponent("sys-img/google_apis_playstore/"))
        let all = AndroidEmulator.versions(c) { $0.path.contains("android-34;") }
        XCTAssertEqual(all.map(\.api), ["37.2", "37", "36.1", "36", "34", "32", "31"])
        XCTAssertEqual(all.map(\.title), ["Android 17.2", "Android 17", "Android 16.1", "Android 16", "Android 14", "Android 12L", "Android 12"])
        XCTAssertEqual(all.filter(\.installed).map(\.name), ["14"])
        let (main, older) = AndroidEmulator.split(all)
        XCTAssertEqual(main.map(\.api), ["37.2", "36.1", "34", "32"])
        XCTAssertEqual(older.map(\.api), ["37", "36", "31"])
        XCTAssertEqual(all[4].package.folder, "system-images/android-34/google_apis_playstore/arm64-v8a")
        XCTAssertEqual(all[4].package.file.url.absoluteString, "https://dl.google.com/android/repository/sys-img/google_apis_playstore/arm64-v8a-34.zip")
    }

    func testAgreementIsKeptByTheTextItself() {
        let mark = AndroidEmulator.licenseMark("\nTerms one.\n")
        XCTAssertEqual(mark, AndroidEmulator.licenseMark("Terms one."))
        XCTAssertTrue(AndroidEmulator.agreed("Terms one.", marks: "\nabc\n\(mark)"))
        XCTAssertFalse(AndroidEmulator.agreed("Terms two.", marks: mark), "new terms are asked about again")
        XCTAssertFalse(AndroidEmulator.agreed("Terms one.", marks: ""))
    }

    func testPhoneSettingsFile() {
        let text = AndroidEmulator.config(device: AndroidEmulator.devices[0], image: "system-images/android-34/x", api: "34", memoryGiB: 3, cores: 4, diskGiB: 32)
        for line in ["PlayStore.enabled=yes", "image.sysdir.1=system-images/android-34/x/", "hw.lcd.width=1080", "hw.ramSize=3072", "disk.dataPartition.size=32G", "hw.keyboard=yes"] {
            XCTAssertTrue(text.contains(line + "\n"), line)
        }
        XCTAssertEqual(AndroidEmulator.values("grpc.token=a=b\n grpc.port = 59459\nnothing\n"), ["grpc.token": "a=b", "grpc.port": "59459"])
        let changed = AndroidEmulator.changing(text + "added.by=emulator\n", ["hw.ramSize": "4096", "new.key": "1"])
        XCTAssertTrue(changed.contains("hw.ramSize=4096\n"))
        XCTAssertFalse(changed.contains("hw.ramSize=3072"))
        XCTAssertTrue(changed.contains("added.by=emulator\nnew.key=1\n"))
    }

    func testStorageFitsTheFreeSpace() {
        XCTAssertEqual(AndroidEmulator.diskGiB(freeBytes: 200_000_000_000), 32)
        XCTAssertEqual(AndroidEmulator.diskGiB(freeBytes: 19_900_000_000), 12)
        XCTAssertEqual(AndroidEmulator.diskGiB(freeBytes: 10_000_000_000), 6)
        XCTAssertNil(AndroidEmulator.diskGiB(freeBytes: 9_000_000_000))
        XCTAssertNotNil(AndroidEmulator.diskGiB(freeBytes: AndroidEmulator.needs(download: 0)), "what the sheet asks for is enough")
    }

    func testEachPhoneKeepsItsPort() {
        XCTAssertEqual(AndroidEmulator.port(kept: nil, others: [], isFree: { _ in true }), 5554)
        XCTAssertEqual(AndroidEmulator.port(kept: 5558, others: [5554], isFree: { _ in true }), 5558)
        XCTAssertEqual(AndroidEmulator.port(kept: nil, others: [5554], isFree: { _ in true }), 5556, "another phone keeps 5554, even while it is off")
        XCTAssertEqual(AndroidEmulator.port(kept: 5554, others: [], isFree: { $0 != 5554 }), 5556)
        XCTAssertNil(AndroidEmulator.port(kept: nil, others: [], isFree: { _ in false }))
        XCTAssertEqual(AndroidEmulator.serial(port: 5554), "emulator-5554")
    }

    func testMachineNamesAndSettings() throws {
        var m = Machine(name: "android-phone", cpu: 4, memoryGiB: 3, diskGiB: 32, osVersion: "14", os: .android, device: "pixel_8", deviceName: "Pixel 8")
        XCTAssertEqual(m.title, "Android phone")
        XCTAssertEqual(m.versionTitle, "Android 14")
        m.device = "pixel_tablet"
        XCTAssertEqual(m.title, "Android tablet")
        let back = try JSONDecoder().decode(Machine.self, from: JSONEncoder().encode(m))
        XCTAssertTrue(back.isAndroid && back.isPhone && !back.isIOS)
        XCTAssertEqual(SettingsCatalog.machine(.android).map(\.name).sorted(), ["camera", "clipboard", "memory", "microphone", "sound", "storage"])
        XCTAssertTrue(SettingsCatalog.machine(.ios).isEmpty)
        XCTAssertNil(SettingsCatalog.refusal("clipboard", .android))
        XCTAssertNotNil(SettingsCatalog.refusal("passwordless", .android))
        XCTAssertNil(SettingsCatalog.refusal("clipboard", .windows))
    }

    func testSoundMicrophoneAndCamera() {
        let webcam = ["-camera-back", "webcam0", "-camera-front", "webcam0"]
        func arguments(_ sound: Bool, _ microphone: Bool, _ camera: Bool) -> [String] {
            AndroidEmulator.media(sound: sound, microphone: microphone, camera: camera).arguments
        }
        XCTAssertEqual(arguments(true, false, false), [], "as before there was a choice")
        XCTAssertEqual(arguments(false, false, false), ["-no-audio"])
        XCTAssertEqual(arguments(true, true, false), ["-allow-host-audio"])
        XCTAssertEqual(arguments(false, true, false), ["-no-audio"], "no microphone without sound")
        XCTAssertEqual(arguments(true, false, true), webcam)
        XCTAssertEqual(arguments(true, true, true), ["-allow-host-audio"] + webcam)
        XCTAssertEqual(arguments(false, true, true), ["-no-audio"] + webcam)

        // A phone made before the choice has "no" in its file; turned on and off again it is as it was.
        let old = AndroidEmulator.config(device: AndroidEmulator.devices[0], image: "x", api: "34", memoryGiB: 3, cores: 4, diskGiB: 32)
        let on = AndroidEmulator.changing(old, AndroidEmulator.media(sound: true, microphone: true, camera: true).config)
        XCTAssertEqual(AndroidEmulator.values(on)["hw.audioInput"], "yes")
        XCTAssertEqual(AndroidEmulator.values(on)["hw.camera.back"], "emulated", "the Mac's camera is never kept in the file")
        XCTAssertEqual(AndroidEmulator.changing(on, AndroidEmulator.media(sound: true, microphone: false, camera: false).config), old)
        XCTAssertEqual(AndroidEmulator.media(sound: false, microphone: true, camera: false).config["hw.audioInput"], "no")
    }

    func testMicrophoneAndCameraAreOffUntilTurnedOn() throws {
        let microphone = try SettingsCatalog.named("microphone", scope: .machine), camera = try SettingsCatalog.named("camera", scope: .machine)
        XCTAssertEqual(SettingsCatalog.kept(microphone, by: .android).kind, .pref(key: "microphone", fallback: false))
        XCTAssertEqual(SettingsCatalog.kept(camera, by: .android).kind, .pref(key: "androidCamera", fallback: false), "not the key that sets OBS up")
        for guest in [GuestOS.macOS, .ubuntu] { XCTAssertEqual(SettingsCatalog.kept(microphone, by: guest), microphone) }
        XCTAssertEqual(SettingsCatalog.kept(camera, by: .macOS), camera)
        let sound = try SettingsCatalog.named("sound", scope: .machine)
        XCTAssertEqual(SettingsCatalog.kept(sound, by: .android), sound)
    }

    func testProgressLines() {
        var p = SetupProgress(macOS: "Android 14")
        XCTAssertTrue(p.read("Finding Android…"))
        XCTAssertTrue(p.read("Downloading Android: 12% (0.2 / 2.0 GB)"))
        XCTAssertEqual(p.status, "Step 1 of 2: downloading Android 14 from Google")
        XCTAssertEqual(p.amount, "0.2 GB of 2.0 GB · 12%")
        XCTAssertTrue(p.read("Installing Android…"))
        XCTAssertEqual(p.status, "Step 2 of 2: installing Android 14…")
        XCTAssertTrue(p.read("Android is ready: Pixel 8 on Android 14 in “x”."))
        XCTAssertEqual(p.percent, 100)
    }

    // MARK: Storage

    func testStorageSizes() throws {
        XCTAssertEqual(AndroidEmulator.newSizes(freeBytes: 19_900_000_000), [6, 8, 12])
        XCTAssertEqual(AndroidEmulator.newSizes(freeBytes: 9_000_000_000), [])
        XCTAssertEqual(AndroidEmulator.diskGiB(freeBytes: 900_000_000_000), 32, "more only when it is asked for")
        XCTAssertEqual(AndroidEmulator.raisedSizes(own: 16, current: 16, freeBytes: 17_000_000_000), [16, 24])
        XCTAssertEqual(AndroidEmulator.raisedSizes(own: 16, current: 32, freeBytes: 5_000_000_000), [16, 32])
        XCTAssertEqual(AndroidEmulator.raisedSizes(own: 16, current: 16, freeBytes: 1_000_000_000), [16], "never less than it has")
        XCTAssertEqual(AndroidEmulator.ownDiskGiB("a=b\ndisk.dataPartition.size = 16G\n"), 16)
        XCTAssertNil(AndroidEmulator.ownDiskGiB("a=b"))
        XCTAssertEqual(try SettingsCatalog.parseSet(["vm4", "storage", "24GB"]).value, "24")
        XCTAssertNotNil(SettingsCatalog.refusal("storage", .ios))
        for guest in [GuestOS.macOS, .windows, .android] { XCTAssertNil(SettingsCatalog.refusal("storage", guest)) }
    }

    func testAndroidsOwnWordsForAnAddedDisk() {
        let id = "fa78c2a6-083a-4471-afb2-8c4b6ef0a449"
        XCTAssertEqual(AndroidEmulator.joinedVolume("private:253,82 mounted \(id)\nprivate mounted null\n"), id)
        XCTAssertNil(AndroidEmulator.joinedVolume("private mounted null"))
        XCTAssertNil(AndroidEmulator.joinedVolume("private:253,82 unmounted \(id)"))
        XCTAssertNil(AndroidEmulator.joinedVolume("private:253,82 mounted null"))
        XCTAssertTrue(AndroidEmulator.hasAddedVolume("private:253,82 checking null\nprivate mounted null"), "never joined, and so erased, twice")
        XCTAssertFalse(AndroidEmulator.hasAddedVolume("private mounted null\nemulated;0 mounted null"))
        XCTAssertEqual(AndroidEmulator.addedDisk("disk:253,80\r\n"), "disk:253,80")
        XCTAssertNil(AndroidEmulator.addedDisk(""))
    }

    // MARK: Clipboard

    func testClipboardTakesTextAndLinks() {
        XCTAssertEqual(AndroidEmulator.clipboardKinds(of: ["public.html", "public.utf8-plain-text", "public.url", "public.png"]), ["public.utf8-plain-text"])
        XCTAssertEqual(AndroidEmulator.clipboardKinds(of: ["public.url"]), ["public.url"])
        XCTAssertEqual(AndroidEmulator.clipboardKinds(of: ["public.png", "public.file-url"]), [], "a picture or a file doesn't go")
        let text = { (s: String) in ["public.utf8-plain-text": Data(s.utf8)] }
        XCTAssertEqual(AndroidEmulator.clipboardText([text("नमस्ते 👋")]), "नमस्ते 👋")
        XCTAssertEqual(AndroidEmulator.clipboardText([text("a"), text(""), ["public.url": Data("https://example.com".utf8)]]), "a\nhttps://example.com")
        XCTAssertNil(AndroidEmulator.clipboardText([["public.png": Data([1])]]))
        var clip = GRPCWire.Message(); clip.string(1, "é")
        XCTAssertEqual(AndroidEmulator.clipboardText(message: clip.data), "é")
        XCTAssertEqual(AndroidEmulator.clipboardText(message: Data()), "")
    }

    // MARK: The control line's format

    func testMessagesReadBack() {
        var inner = GRPCWire.Message(); inner.int(3, 1080); inner.int(4, 2400); inner.int(5, 0)
        var m = GRPCWire.Message(); m.bytes(1, inner.data); m.string(4, "GoHome"); m.int(9, 300)
        let fields = GRPCWire.fields(m.data)
        XCTAssertEqual(fields.map(\.0), [1, 4, 9])
        XCTAssertEqual(fields[2].1, .number(300))
        guard case let .bytes(size) = fields[0].1 else { return XCTFail() }
        XCTAssertEqual(GRPCWire.fields(size).map(\.1), [.number(1080), .number(2400)], "a 0 is left out")
        XCTAssertTrue(GRPCWire.fields(Data([0x0A, 0x7F, 1])).isEmpty, "a length past the end is not read")
        XCTAssertTrue(GRPCWire.fields(Data([0x80])).isEmpty)
    }

    func testMessagesArriveInPieces() {
        let whole = GRPCWire.message(Data([1, 2, 3])) + GRPCWire.message(Data()) + GRPCWire.message(Data([4]))
        var buffer = Data(), out: [Data] = []
        for byte in whole { buffer.append(byte); out += GRPCWire.takeMessages(&buffer) }
        XCTAssertEqual(out, [Data([1, 2, 3]), Data(), Data([4])])
        XCTAssertTrue(buffer.isEmpty)
    }

    func testFrames() throws {
        let f = GRPCWire.frame(.data, flags: GRPCWire.endStream, stream: 5, Data([9, 9]))
        XCTAssertEqual([UInt8](f), [0, 0, 2, 0, 1, 0, 0, 0, 5, 9, 9])
        let h = try XCTUnwrap(GRPCWire.header([UInt8](f.prefix(9))))
        XCTAssertEqual(h.length, 2); XCTAssertEqual(h.stream, 5)
        let long = String(repeating: "x", count: 200)
        let headers = GRPCWire.headers(path: "/a", authority: "b", token: long)
        XCTAssertTrue(headers.contains(Data("Bearer \(long)".utf8)))
        XCTAssertEqual([UInt8](headers.prefix(9)), [0x10, 7] + [UInt8](":method".utf8))
        // "Bearer " and 200 letters: 207, written as 127 and 80.
        let at = try XCTUnwrap(headers.range(of: Data("Bearer".utf8)))
        XCTAssertEqual([UInt8](headers[(at.lowerBound - 2)..<at.lowerBound]), [127, 80])
    }
}
