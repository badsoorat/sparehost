import Foundation
import XCTest
@testable import TerminalMacCore

final class WindowsTests: XCTestCase {
    // MARK: Machine

    func testOldMachinesAreMacOS() throws {
        let old = Data(#"{"name":"vm1","cpu":4,"memoryGiB":4,"diskGiB":64,"width":1280,"height":800,"network":true,"installed":true}"#.utf8)
        let machine = try JSONDecoder().decode(Machine.self, from: old)
        XCTAssertEqual(machine.guest, .macOS)
        let windows = Machine(name: "w", cpu: 4, memoryGiB: 4, diskGiB: 64, osVersion: "11", osBuild: "26300.9457", os: .windows)
        XCTAssertEqual(try JSONDecoder().decode(Machine.self, from: JSONEncoder().encode(windows)).guest, .windows)
        XCTAssertEqual(windows.title, "Windows 11")
        XCTAssertEqual(windows.versionTitle, "Windows 11 26H2")
    }

    // MARK: The disc

    static let xml = """
    <WIM><TOTALBYTES>1</TOTALBYTES><IMAGE INDEX="1"><WINDOWS><ARCH>12</ARCH><LANGUAGES><LANGUAGE>en-GB</LANGUAGE><DEFAULT>en-GB</DEFAULT></LANGUAGES><VERSION><MAJOR>10</MAJOR><BUILD>26300</BUILD><SPBUILD>9457</SPBUILD></VERSION></WINDOWS><NAME>Windows 11 Home</NAME><DISPLAYNAME>Windows 11 Home</DISPLAYNAME></IMAGE><IMAGE INDEX="6"><WINDOWS><ARCH>12</ARCH></WINDOWS><NAME>Windows 11 Pro</NAME></IMAGE></WIM>
    """

    func testReadsTheDisc() throws {
        let text = Data([0xFF, 0xFE]) + Self.xml.data(using: .utf16LittleEndian)!
        var file = Data("MSWIM\0\0\0".utf8) + Data(count: 200)
        for i in 0..<7 { file[72 + i] = UInt8(truncatingIfNeeded: text.count >> (8 * i)) }
        file[80] = 208
        file += text
        let image = try WindowsImage.read { offset, count in file.subdata(in: Int(offset)..<min(file.count, Int(offset) + count)) }
        XCTAssertEqual(image.preferred, WindowsImage.Edition(index: 6, name: "Windows 11 Pro"))
        XCTAssertEqual(image.architecture, "arm64")
        XCTAssertEqual(image.build, "26300.9457")
        XCTAssertEqual(image.language, "en-GB")
        XCTAssertNil(image.problem)
        XCTAssertThrowsError(try WindowsImage.read { _, count in Data(count: count) })
    }

    /// The disc is made by macOS's own tool, so this checks the reader against someone else's UDF.
    func testReadsAUDFDisc() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("udf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let sources = folder.appendingPathComponent("in/sources")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let big = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 9) })
        try big.write(to: sources.appendingPathComponent("install.wim"))
        try Data("small".utf8).write(to: sources.appendingPathComponent("boot.txt"))
        let disc = folder.appendingPathComponent("disc.iso")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["makehybrid", "-quiet", "-udf", "-udf-volume-name", "TEST", "-o", disc.path, folder.appendingPathComponent("in").path]
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let udf = try UDFDisc(url: disc)
        let wim = try XCTUnwrap(try udf.file("Sources/INSTALL.WIM"))
        XCTAssertEqual(wim.size, 300_000)
        XCTAssertEqual(try udf.contents(of: wim, at: 0, count: 300_000), big)
        XCTAssertEqual(try udf.contents(of: wim, at: 123_457, count: 5000), big.subdata(in: 123_457..<128_457))
        XCTAssertNil(try udf.file("sources/missing.wim"))
        XCTAssertNil(try udf.file("sources"))
        XCTAssertThrowsError(try UDFDisc { _, count in Data(count: count) })
        XCTAssertThrowsError(try UDFDisc { _, _ in Data() })
        // A damaged disc is refused or misread, never a crash: one to three bytes changed in what describes the files.
        let good = try Data(contentsOf: disc)
        var seed: UInt64 = 2026
        func random(_ below: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) % below }
        let described = stride(from: 0, to: good.count - 2047, by: 2048).filter { [5, 6, 256, 257, 261, 266].contains(Int(good[$0]) | Int(good[$0 + 1]) << 8) }
        XCTAssertFalse(described.isEmpty)
        for _ in 0..<4000 {
            var bad = good
            for _ in 0...random(3) { bad[described[random(described.count)] + random(512)] = UInt8(random(256)) }
            let damaged = try? UDFDisc { offset, count in
                guard offset < UInt64(bad.count) else { return Data() }
                return bad.subdata(in: Int(offset)..<min(bad.count, Int(offset) + count))
            }
            if let found = try? damaged?.file("sources/install.wim") { _ = try? damaged?.contents(of: found, at: 0, count: 4096) }
        }
    }

    func testSizesForWindows() {
        let gib: UInt64 = 1 << 30
        let plan = ResourcePlan.windows(hostMemoryBytes: 32 * gib, hostCores: 10, otherVMsMemoryGiB: 0, freeDiskBytes: Int64(200 * gib), downloadBytes: WindowsDownload.typicalBytes)
        XCTAssertEqual(plan.memoryGiB, 8)
        XCTAssertEqual(plan.cores, 4)
        let full = ResourcePlan.windows(hostMemoryBytes: 32 * gib, hostCores: 10, otherVMsMemoryGiB: 0, freeDiskBytes: Int64(25 * gib), downloadBytes: WindowsDownload.typicalBytes)
        if case .notEnoughDisk = full.disk {} else { XCTFail("25 GB can't hold the download and Windows") }
        let small = ResourcePlan.windows(hostMemoryBytes: 8 * gib, hostCores: 8, otherVMsMemoryGiB: 0, freeDiskBytes: Int64(200 * gib), downloadBytes: 0)
        XCTAssertTrue(small.memoryGiB >= 4)
    }

    func testRefusesOtherDiscs() {
        let pro = [WindowsImage.Edition(index: 1, name: "Windows 11 Pro")]
        XCTAssertTrue(WindowsImage(editions: pro, architecture: "x64", build: "26300", language: nil).problem?.contains("Intel") == true)
        XCTAssertNotNil(WindowsImage(editions: pro, architecture: "arm64", build: "19045.1", language: nil).problem)
        XCTAssertNotNil(WindowsImage(editions: [], architecture: "arm64", build: "26300", language: nil).problem)
    }

    func testMicrosoftsLinkAndSums() {
        XCTAssertTrue(WindowsDownload.isDisc(URL(string: "https://software.download.prss.microsoft.com/dbazure/Win11_26H2_English_Arm64.iso?t=abc&P1=1")!))
        XCTAssertFalse(WindowsDownload.isDisc(URL(string: "https://microsoft.com.example.org/Win11.iso")!))
        XCTAssertFalse(WindowsDownload.isDisc(URL(string: "http://software.download.prss.microsoft.com/Win11.iso")!))
        XCTAssertFalse(WindowsDownload.isDisc(WindowsDownload.page))
        XCTAssertFalse(WindowsDownload.isMicrosofts(URL(string: "https://microsoft.com.example.org/Win11.iso")!))
        XCTAssertTrue(WindowsDownload.staysInPanel(WindowsDownload.page))
        XCTAssertFalse(WindowsDownload.staysInPanel(URL(string: "https://notmicrosoft.com/")!))
        XCTAssertEqual(WindowsDownload.name(for: URL(string: "https://a.microsoft.com/x/Win11_26H2_English_Arm64.iso?t=1")!), "Win11_26H2_English_Arm64")
        let sum = String(repeating: "8992F2D2", count: 8)
        XCTAssertEqual(WindowsDownload.checksums(in: "<tr><td>English 64-bit</td><td>\(sum)</td></tr><td>\(sum.lowercased())</td><td>\(sum)0</td>"), [sum])
    }

    // MARK: Answers

    func testNamesForWindows() {
        XCTAssertEqual(WindowsSetup.account(for: "Windows 11"), "windows11")
        XCTAssertEqual(WindowsSetup.account(for: "विंडोज"), "sparehost")
        XCTAssertEqual(WindowsSetup.account(for: "Guest"), "myguest")
        XCTAssertEqual(WindowsSetup.account(for: "A very long name for a machine").count, 20)
        XCTAssertEqual(WindowsSetup.computerName(for: "Windows 11"), "WINDOWS11-PC")
        for name in ["A very long name for a machine", "x", "विंडोज", "a-b-c-d-e-f-g-h-i", "windows-dev-pc", "my-windows11-pc", "a-pc"] {
            XCTAssertTrue(WindowsSetup.computerName(for: name).count <= 15)
            XCTAssertTrue(WindowsSetup.computerName(for: name).lowercased() != WindowsSetup.account(for: name))
        }
        XCTAssertEqual(WindowsSetup.timeZone(for: "Asia/Kolkata"), "India Standard Time")
        XCTAssertEqual(WindowsSetup.timeZone(for: "Mars/Base"), "UTC")
    }

    func testAnswerFilesAreWellFormedAndHoldNoNote() throws {
        for account in ["windows11", nil] {
            let setup = WindowsSetup(imageIndex: 6, language: "en-GB", account: account, computerName: "WINDOWS11-PC", timeZone: "India Standard Time")
            let files = setup.files(drivers: [FATImage.File(path: "NetKVM/netkvm.inf", data: Data("x".utf8))], companion: try companionFiles())
            for file in files where file.path.hasSuffix(".xml") {
                _ = try XMLDocument(data: file.data)
            }
            let script = String(decoding: files.first { $0.path == "sparehost/install.cmd" }!.data, as: UTF8.self)
            XCTAssertTrue(script.contains("/Index:6 "))
            XCTAssertTrue(script.contains("\r\n") && !script.contains("\r\r"))
            let ready = String(decoding: files.first { $0.path == "sparehost/ready.cmd" }!.data, as: UTF8.self)
            XCTAssertTrue(ready.contains("reg add %AU% /v AUOptions /t REG_DWORD /d 3 /f\r\n") && ready.contains("HKLM\\SOFTWARE\\Policies"))
            XCTAssertTrue(ready.contains("net accounts /maxpwage:unlimited\r\nif exist %1\\companion\\setup.cmd call %1\\companion\\setup.cmd %1\r\n"))
            XCTAssertTrue(files.contains { $0.path == "companion/setup.cmd" })
            let answers = String(decoding: files.first { $0.path == "sparehost/unattend.xml" }!.data, as: UTF8.self)
            XCTAssertEqual(answers.contains("<AutoLogon>"), account != nil)
            XCTAssertEqual(WindowsSetup.note(in: try FATImage.make(files, label: WindowsSetup.diskLabel)), .none)
        }
    }

    func testReadsTheNotes() {
        XCTAssertEqual(WindowsSetup.note(in: Data("..SPAREHOST-COPIED \r\n".utf8)), .copied)
        XCTAssertEqual(WindowsSetup.note(in: Data("SPAREHOST-COPIED SPAREHOST-READY".utf8)), .ready)
        XCTAssertEqual(WindowsSetup.note(in: Data("xSPAREHOST-FAILED:copying Windows \r\n\0\0".utf8)), .failed("copying Windows"))
        XCTAssertEqual(WindowsSetup.note(in: Data("SPAREHOST-FAILED:".utf8)), .failed(""))
    }

    /// macOS itself reads the disk: names, folders and contents, and fsck finds nothing wrong.
    func testMacOSReadsTheAnswerDisk() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let big = Data((0..<1_300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let files = [FATImage.File(path: "autounattend.xml", data: Data("<a/>".utf8)), FATImage.File(path: "autounattend2.xml", data: Data("<b/>".utf8)),
                     FATImage.File(path: "drivers/NetKVM/netkvmco.exe", data: big), FATImage.File(path: "drivers/NetKVM/empty.txt", data: Data()),
                     FATImage.File(path: "drivers/viogpudo/a rather long name.inf", data: Data("inf".utf8))]
            + (0..<40).map { FATImage.File(path: "many/file number \($0).txt", data: Data("\($0)".utf8)) }
        let image = folder.appendingPathComponent("answers.img"), mount = folder.appendingPathComponent("mount")
        try FATImage.make(files, label: "SPAREHOST", megabytes: 40).write(to: image)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        func run(_ tool: String, _ arguments: [String]) throws -> (Int32, String) {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: tool); process.arguments = arguments
            process.standardOutput = pipe; process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let (code, text) = try run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-imagekey", "diskimage-class=CRawDiskImage", "-mountpoint", mount.path, image.path])
        XCTAssertEqual(code, 0, text)
        guard code == 0, let device = text.split(whereSeparator: \.isWhitespace).first.map(String.init) else { return }
        for file in files { XCTAssertTrue((try? Data(contentsOf: mount.appendingPathComponent(file.path))) == file.data, file.path) }
        let check = try run("/sbin/fsck_msdos", ["-n", device])
        XCTAssertTrue(check.0 == 0 && !check.1.contains("FIX"), check.1)
        _ = try run("/usr/bin/hdiutil", ["detach", "-force", device])
    }

    // MARK: Sparehost Companion for Windows

    private var companionFolder: URL {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("windows-companion")   // the tests run in the repo's folder
    }
    private func companionFiles() throws -> [FATImage.File] {
        try WindowsCompanionLine.diskFiles { try Data(contentsOf: companionFolder.appendingPathComponent($0)) }
    }

    func testCompanionFilesFitWindowsAndThisSparehost() throws {
        let files = try companionFiles()
        XCTAssertEqual(files.map(\.path), ["companion/SparehostCompanion.cs", "companion/setup.cmd", "companion/add.cmd"])
        let source = String(decoding: files[0].data, as: UTF8.self)
        XCTAssertTrue(files[0].data.starts(with: [0xEF, 0xBB, 0xBF]))
        XCTAssertTrue(source.contains("const int Build = \(WindowsCompanionLine.build);"))
        XCTAssertTrue(source.contains("Global\\\(WindowsCompanionLine.port)"))
        for file in files {
            let text = String(decoding: file.data, as: UTF8.self)
            XCTAssertTrue(text.contains("\r\n") && !text.contains("\r\r"))
            XCTAssertFalse(text.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        }
        XCTAssertTrue(WindowsCompanionLine.command.count < 259)   // the Run box takes no more
        // Nothing on the disk looks like a note before the scripts ran.
        XCTAssertEqual(WindowsCompanionLine.note(in: try FATImage.make(files, label: "SPAREHOST")), .none)
    }

    func testCompanionNotesAndTheInstallersDontMix() {
        func image(_ text: String) -> Data { Data(count: 900) + Data(text.utf8) + Data(count: 900) }
        XCTAssertEqual(WindowsCompanionLine.note(in: image("SPAREHOST-COMPANION-ASKING \r\n")), .asking)
        XCTAssertEqual(WindowsCompanionLine.note(in: image("SPAREHOST-COMPANION-ASKING SPAREHOST-COMPANION-REFUSED")), .refused)
        XCTAssertEqual(WindowsCompanionLine.note(in: image("SPAREHOST-COMPANION-ASKING SPAREHOST-COMPANION-RUNNING")), .running)
        XCTAssertEqual(WindowsCompanionLine.note(in: image("SPAREHOST-COMPANION-RUNNING SPAREHOST-COMPANION-ADDED")), .added)
        let failed = image("SPAREHOST-COMPANION-RUNNING SPAREHOST-COMPANION-FAILED:building Sparehost Companion \r\n")
        XCTAssertEqual(WindowsCompanionLine.note(in: failed), .failed("building Sparehost Companion"))
        XCTAssertEqual(WindowsSetup.note(in: failed), .none)   // a new Windows is still ready without it
    }

    func testTheLinesWords() {
        XCTAssertEqual(String(decoding: WindowsCompanionLine.ask("awake", ["on": "true"], id: "a"), as: UTF8.self), "{\"do\":\"awake\",\"id\":\"a\",\"on\":\"true\"}\n")
        let good = WindowsCompanionLine.answer(Data(#"{"id":"a","ok":"true","awake":"true"}"#.utf8))
        XCTAssertEqual(good?.id, "a")
        XCTAssertEqual(try good?.result.get()["awake"], "true")
        let bad = WindowsCompanionLine.answer(Data(#"{"id":"b","ok":"false","error":"That password was not accepted."}"#.utf8))
        if case .failure(let why)? = bad?.result { XCTAssertEqual(why.localizedDescription, "That password was not accepted.") } else { XCTFail("not a failure") }
        XCTAssertNil(WindowsCompanionLine.answer(Data("half a li".utf8)))
    }

    func testAWindowsMachinesSettings() {
        XCTAssertEqual(SettingsCatalog.machine(.windows).map(\.name), ["clipboard", "sound", "microphone", "passwordless", "awake", "memory", "storage"])
        XCTAssertTrue(SettingsCatalog.macOnly("unlocked").hasSuffix("A Windows machine has: awake, clipboard, memory, microphone, passwordless, sound, storage."))
    }

    func testTheMicrophoneIsOffUntilTurnedOn() throws {
        let microphone = try SettingsCatalog.named("microphone", scope: .machine)
        XCTAssertEqual(SettingsCatalog.kept(microphone, by: .windows).kind, .pref(key: "microphone", fallback: false))
        for guest in [GuestOS.macOS, .ubuntu] { XCTAssertEqual(SettingsCatalog.kept(microphone, by: guest), microphone) }
        let sound = try SettingsCatalog.named("sound", scope: .machine)
        XCTAssertEqual(SettingsCatalog.kept(sound, by: .windows), sound)
    }

    // MARK: Sync clipboard

    func testWhatWindowsCanUseOfACopy() {
        let text = "public.utf8-plain-text"
        XCTAssertEqual(WindowsClipboard.kinds(of: ["NSStringPboardType", "public.html", text, "com.apple.webarchive"]), [text, "public.html"])
        XCTAssertEqual(WindowsClipboard.kinds(of: ["public.url", "public.url-name"]), ["public.url"])
        XCTAssertEqual(WindowsClipboard.kinds(of: ["public.tiff", "public.png", "public.url"]), ["public.url", "public.png"])
        XCTAssertEqual(WindowsClipboard.kinds(of: ["public.tiff"]), ["public.tiff"])
        XCTAssertEqual(WindowsClipboard.kinds(of: [text, "public.rtf", "public.tiff", "com.adobe.pdf"]), [text, "public.rtf"])   // Word's picture of the text
        XCTAssertEqual(WindowsClipboard.kinds(of: [text, "org.nspasteboard.ConcealedType"]), [text, "org.nspasteboard.ConcealedType"])   // still marked as a password
        XCTAssertEqual(WindowsClipboard.kinds(of: ["com.figma.own"]), [])
    }

    func testAMessageIsToldFromTheFirmwaresNoise() {
        let frame = Line.frame(["t": "ping"])!
        XCTAssertEqual(WindowsClipboard.start(frame.prefix(12)), .message)
        XCTAssertEqual(WindowsClipboard.start(frame.dropFirst(4).prefix(12)), .noise)   // the middle of one
        XCTAssertEqual(WindowsClipboard.start(frame.prefix(7)), .tooShort)
        XCTAssertEqual(WindowsClipboard.start(Data("\u{1b}[2J\u{1b}[01;01H".utf8)), .noise)
        XCTAssertEqual(WindowsClipboard.start(Data("BdsDxe: loading".utf8)), .noise)
    }

    // MARK: QEMU

    func testTheCommand() {
        let machine = Machine(name: "w", cpu: 4, memoryGiB: 6, diskGiB: 64, width: 1440, height: 900, os: .windows)
        func line(_ mode: QEMUCommand.Mode) -> String {
            QEMUCommand(machine: machine, mode: mode, share: "/a b/share", control: "/t/q", screen: "/t/v", line: "/t/l", clipboard: "/t/c", sound: true).arguments.joined(separator: "|")
        }
        let run = line(.run), install = line(.install(disc: "/Volumes/x/a,b.iso"))
        XCTAssertTrue(run.contains("virtio-gpu-pci,xres=1440,yres=900"))
        XCTAssertTrue(run.contains("coreaudio"))
        XCTAssertFalse(run.contains("answers.img"))
        XCTAssertFalse(run.contains("tcp"))
        XCTAssertTrue(run.contains("exit-with-parent=on"))
        XCTAssertTrue(install.contains("file=/Volumes/x/a,,b.iso"))
        XCTAssertTrue(install.contains("ramfb"))
        // On the firmware's start list: it wakes no other USB disk, and startup.nsh is on this one (2026-12-17).
        XCTAssertTrue(install.contains("drive=answers,removable=on,bootindex=2"))
        // The line to Sparehost Companion: after the network card, which must stay where an installed Windows knows it.
        let port = "virtserialport,bus=line.0,chardev=companion,name=com.sparehost.0,id=companion"
        XCTAssertTrue(run.range(of: "virtio-net-pci")!.lowerBound < run.range(of: "virtio-serial-pci")!.lowerBound)
        XCTAssertTrue(run.contains("unix") && run.contains("path=/t/l,server=on,wait=off") && run.contains(port))
        // Sync clipboard's own port, on the same device: an installed Windows sees no new hardware.
        XCTAssertTrue(run.contains("path=/t/c,server=on,wait=off") && run.contains("virtserialport,bus=line.0,chardev=clipboard,name=com.sparehost.clipboard,id=clipboard"))
        XCTAssertEqual(run.components(separatedBy: "virtio-serial-pci").count, 2)
        XCTAssertTrue(line(.firstStart).contains(port) && !install.contains("virtio-serial"))
        XCTAssertTrue(line(.firstStart).contains("answers.img") && !line(.firstStart).contains("ramfb"))
        var offline = machine; offline.network = false
        XCTAssertTrue(QEMUCommand(machine: offline, mode: .run, share: "s", control: "c", screen: "v", line: "l", clipboard: "p", sound: false).arguments.contains("-nic"))
    }

    func testTheMicrophone() {
        let machine = Machine(name: "w", cpu: 4, memoryGiB: 6, diskGiB: 64, width: 1440, height: 900, os: .windows)
        func arguments(_ microphone: QEMUCommand.Microphone, sound: Bool = true, mode: QEMUCommand.Mode = .run) -> [String] {
            QEMUCommand(machine: machine, mode: mode, share: "s", control: "c", screen: "v", line: "l", clipboard: "p", sound: sound, microphone: microphone).arguments
        }
        let off = QEMUCommand(machine: machine, mode: .run, share: "s", control: "c", screen: "v", line: "l", clipboard: "p", sound: true).arguments
        XCTAssertEqual(arguments(.off), off)
        XCTAssertFalse(off.joined(separator: "|").contains("hda"))
        // Everything else stays as it is, in the same order: Windows sees one new card, after all it knows.
        func added(_ list: [String]) -> [String] {
            let from = off.firstIndex(of: "-qmp")!, count = list.count - off.count
            XCTAssertEqual(Array(list[..<from] + list[(from + count)...]), off)
            return Array(list[from..<(from + count)])
        }
        XCTAssertEqual(added(arguments(.mac)), ["-device", "intel-hda,id=hda", "-device", "hda-micro,bus=hda.0,audiodev=sound"])
        XCTAssertEqual(added(arguments(.silence)), ["-audiodev", "none,id=mic", "-device", "intel-hda,id=hda", "-device", "hda-micro,bus=hda.0,audiodev=mic"])
        // No microphone without the sound, and none while Windows is being installed.
        XCTAssertEqual(arguments(.mac, sound: false), arguments(.off, sound: false))
        XCTAssertEqual(arguments(.mac, mode: .firstStart), arguments(.off, mode: .firstStart))
    }

    func testControlMessages() {
        var cutter = LineCutter()
        XCTAssertEqual(cutter.feed(Data("{\"QMP\": {}}\r\n{\"ret".utf8)).map { QMPMessage.parse($0) }, [.greeting])
        XCTAssertEqual(cutter.feed(Data("urn\": {\"running\": true, \"status\": \"running\"}, \"id\": 3}\n".utf8)).map { QMPMessage.parse($0) },
                       [.reply(id: 3, values: ["running": "true", "status": "running"])])
        XCTAssertEqual(QMPMessage.parse(Data(#"{"event":"SHUTDOWN","data":{"guest":true,"reason":"guest-shutdown"}}"#.utf8)),
                       .event("SHUTDOWN", ["guest": "true", "reason": "guest-shutdown"]))
        XCTAssertEqual(QMPMessage.parse(Data(#"{"id":4,"error":{"class":"GenericError","desc":"no"}}"#.utf8)), .failure(id: 4, message: "no"))
        XCTAssertEqual(String(decoding: QMPMessage.command("quit", id: 2), as: UTF8.self), "{\"execute\":\"quit\",\"id\":2}\n")
    }

    // MARK: The screen

    private func hello(_ width: UInt8, _ height: UInt8) -> Data {
        Data("RFB 003.008\n".utf8) + Data([1, 1, 0, 0, 0, 0, 0, width, 0, height]) + Data(count: 16) + Data([0, 0, 0, 4]) + Data("QEMU".utf8)
    }

    /// The whole conversation, in one piece and cut into single bytes: the same picture either way.
    func testScreenInAnyPieces() {
        var stream = hello(4, 2)
        stream += Data([0, 0, 0, 2])                                          // two rectangles
        stream += Data([0, 1, 0, 0, 0, 2, 0, 2, 0, 0, 0, 0]) + Data(1...16)   // 2 x 2 pixels at 1,0
        stream += Data([0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFE, 0xFE])       // keys go by their place
        stream += Data([2, 3, 0, 0, 0, 0, 0, 0, 3, 65, 66, 67])               // a bell and a clipboard, let go
        stream += Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 8, 0, 1, 0xFF, 0xFF, 0xFF, 0x21])   // now 8 x 1
        for size in [stream.count, 1, 3, 7] {
            let session = RFBSession()
            var events: [RFBSession.Event] = [], picture: [UInt8] = []
            var at = 0
            while at < stream.count {
                for event in session.receive(stream.subdata(in: at..<min(stream.count, at + size))) {
                    events.append(event)
                    if event == .updated(true), picture.isEmpty, session.width == 4 { picture = session.pixels }
                }
                at += size
            }
            if size < stream.count { XCTAssertEqual(picture, [0, 0, 0, 0] + Array(1...8) + [0, 0, 0, 0, 0, 0, 0, 0] + Array(9...16) + [0, 0, 0, 0]) }
            XCTAssertEqual(events, [.ready, .updated(true), .resized, .updated(false)])
            XCTAssertTrue(session.hasExtendedKeys)
            XCTAssertEqual(session.width, 8)
        }
    }

    func testPointerShape() {
        let session = RFBSession()
        _ = session.receive(hello(4, 2))
        let events = session.receive(Data([0, 0, 0, 1, 0, 1, 0, 0, 0, 2, 0, 1, 0xFF, 0xFF, 0xFF, 0x11, 1, 2, 3, 0, 4, 5, 6, 0, 0b0100_0000]))
        XCTAssertEqual(events, [.cursor(.init(width: 2, height: 1, hotX: 1, hotY: 0, pixels: [0, 0, 0, 0, 4, 5, 6, 255])), .updated(false)])
    }

    func testBadScreensStop() {
        let outside = RFBSession()
        _ = outside.receive(hello(4, 2))
        let events = outside.receive(Data([0, 0, 0, 1, 0, 3, 0, 0, 0, 2, 0, 2, 0, 0, 0, 0]) + Data(count: 16))
        XCTAssertEqual(events, [.failed("QEMU's screen drew outside itself")])
        XCTAssertEqual(RFBSession().receive(Data("HTTP/1.1 400".utf8)).count, 1)
    }

    func testWhatItSends() {
        let session = RFBSession()
        _ = session.receive(hello(100, 50)); _ = session.takeOutgoing()
        session.key(0xDB, down: true); session.pointer(x: 500, y: -3, buttons: 1); session.requestUpdate()
        XCTAssertEqual(Array(session.takeOutgoing()), [255, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0xDB, 5, 1, 0, 99, 0, 0, 3, 1, 0, 0, 0, 0, 0, 100, 0, 50])
        XCTAssertEqual(PCKeys.code(mac: 0x37), 0xDB)   // Command is the Windows key
        XCTAssertEqual(PCKeys.code(mac: 0x00), 0x1E)
    }

    // MARK: Setup

    func testProgressWords() {
        var progress = SetupProgress(macOS: "Windows 11")
        XCTAssertTrue(progress.read("Downloading Windows: 31% (2.6 / 8.5 GB)"))
        XCTAssertEqual(progress.status, "Step 1 of 2: downloading Windows 11")
        XCTAssertEqual(progress.amount, "2.6 GB of 8.5 GB · 31%")
        XCTAssertTrue(progress.read("Installing Windows: 40%"))
        XCTAssertEqual(progress.percent, 40)
        XCTAssertTrue(progress.read("Windows is installed."))
        XCTAssertEqual(progress.percent, 100)
    }

    func testKeptDiscsAreListed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cache-\(UUID().uuidString)")
        let cache = InstallerCache(root: root)
        try FileManager.default.createDirectory(at: cache.folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: cache.folder.appendingPathComponent("macOS-25G72.ipsw"))
        try Data([1]).write(to: cache.folder.appendingPathComponent(InstallerCache.discName("Win11_26H2_English_Arm64")))
        try Data([1]).write(to: cache.folder.appendingPathComponent("Windows-Win11_x.iso.part"))
        XCTAssertEqual(cache.items().map(\.title).sorted(), ["Windows 11", "Windows 11", "macOS Tahoe"])
        XCTAssertEqual(cache.removeStoppedDownloads().map(\.build), ["Win11_x"])
        XCTAssertEqual(cache.items().count, 2)
    }
}
