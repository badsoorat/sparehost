// End-to-end test of Sync clipboard (1.0.2) on this Mac: Sparehost's side and the Companion's side, each with its own
// private named pasteboard (never the general one), joined by a socket pair as the virtio socket would join them.
import AppKit
import Darwin
import ClipboardSync
import TerminalMacCore

let work = URL(fileURLWithPath: CommandLine.arguments[1])
var failures: [String] = []
var checks = 0
func check(_ ok: Bool, _ what: String) { checks += 1; if !ok { failures.append(what); print("FAIL " + what) } else { print("ok   " + what) } }

/// Lets the timers (0.25 s) and the line run until `done` or `seconds`.
@MainActor func waitFor(_ seconds: Double = 5, _ done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    return done()
}

@MainActor func run() {
    ClipboardSync.cacheOverride = work.appendingPathComponent("cache")
    let hostBoard = NSPasteboard(name: .init("sparehost-e2e-host-\(UUID().uuidString)"))
    let guestBoard = NSPasteboard(name: .init("sparehost-e2e-guest-\(UUID().uuidString)"))
    var logs: [String] = []
    let host = ClipboardSync(side: .host, pasteboard: hostBoard, log: { logs.append("host  " + $0) })
    let guest = ClipboardSync(side: .guest, build: 7, pasteboard: guestBoard, log: { logs.append("guest " + $0) })
    var fds: [Int32] = [0, 0]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    host.attach(fd: fds[0]); guest.attach(fd: fds[1])
    host.run(); guest.run()

    func copy(_ text: String, to board: NSPasteboard) { board.clearContents(); board.setString(text, forType: .string) }

    // 1. Sync off: nothing crosses.
    copy("before sync", to: hostBoard)
    _ = waitFor(1.5) { false }
    check(guestBoard.string(forType: .string) == nil, "sync off: a copy stays on its own Mac")
    check(host.otherSideThere && guest.otherSideThere, "both sides see each other on the line")

    // 2. On: the copy made just before turning it on crosses, then ten different copies, each one (1.0.1's bug).
    host.setOn(true)
    check(waitFor { guestBoard.string(forType: .string) == "before sync" }, "turning sync on sends what is on this Mac's clipboard")
    var all = true
    for i in 1...10 {
        copy("host copy \(i)", to: hostBoard)
        if !waitFor(5, { guestBoard.string(forType: .string) == "host copy \(i)" }) { all = false; print("     copy \(i) didn't cross") }
    }
    check(all, "ten different copies from this Mac all reach the virtual Mac, in turn")

    hostBoard.clearContents()
    _ = waitFor(1) { false }
    hostBoard.writeObjects(["filled late" as NSString])
    check(waitFor { guestBoard.string(forType: .string) == "filled late" }, "a clipboard filled a moment after it was cleared crosses")

    // 3. The other way.
    all = true
    for i in 1...5 {
        copy("guest copy \(i)", to: guestBoard)
        if !waitFor(5, { hostBoard.string(forType: .string) == "guest copy \(i)" }) { all = false }
    }
    check(all, "five copies from the virtual Mac all reach this Mac")

    // 4. Every type of an item: formatted text with its plain text, and an image.
    let rtf = NSAttributedString(string: "bold", attributes: [.font: NSFont.boldSystemFont(ofSize: 14)])
    let rtfData = try! rtf.data(from: NSRange(location: 0, length: rtf.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    hostBoard.clearContents()
    let item = NSPasteboardItem(); item.setData(rtfData, forType: .rtf); item.setString("bold", forType: .string)
    hostBoard.writeObjects([item])
    check(waitFor { guestBoard.data(forType: .rtf) == rtfData && guestBoard.string(forType: .string) == "bold" }, "formatted text crosses with its plain text")
    let image = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in NSColor.systemTeal.setFill(); rect.fill(); return true }
    let png = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
    guestBoard.clearContents(); guestBoard.setData(png, forType: .png)
    check(waitFor { hostBoard.data(forType: .png) == png }, "an image copied in the virtual Mac reaches this Mac")

    // 5. A big copy (100 MB, over 1.0.1's 64 MB limit).
    let big = Data((0..<100 * 1024 * 1024).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    let bigType = NSPasteboard.PasteboardType("io.github.badsoorat.test.big")
    hostBoard.clearContents(); hostBoard.setData(big, forType: bigType)
    check(waitFor(30) { guestBoard.data(forType: bigType)?.count == big.count }, "a 100 MB copy crosses")
    check(guestBoard.data(forType: bigType) == big, "the 100 MB copy arrives unchanged")

    // 6. Copied files and a folder, this Mac to the virtual Mac: the list at once, the files at the paste.
    let source = work.appendingPathComponent("source")
    try? FileManager.default.removeItem(at: source)
    let folder = source.appendingPathComponent("Project")
    try! FileManager.default.createDirectory(at: folder.appendingPathComponent("sub/deeper"), withIntermediateDirectories: true)
    try! Data("hello".utf8).write(to: folder.appendingPathComponent("a.txt"))
    let blob = Data((0..<9_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })      // three pieces of 4 MB
    try! blob.write(to: folder.appendingPathComponent("sub/deeper/blob.bin"))
    try! Data("#!/bin/sh\necho hi\n".utf8).write(to: folder.appendingPathComponent("run.sh"))
    chmod(folder.appendingPathComponent("run.sh").path, 0o755)
    try! Data().write(to: folder.appendingPathComponent("empty"))
    try? FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "/etc/hosts")
    let single = source.appendingPathComponent("Report.pdf")
    try! Data(repeating: 0x25, count: 1234).write(to: single)
    hostBoard.clearContents(); hostBoard.writeObjects([folder as NSURL, single as NSURL])
    check(waitFor { (guestBoard.pasteboardItems?.count ?? 0) == 2 }, "copied files: the virtual Mac's clipboard holds one item per copied file or folder")
    // Pasting: asking for the file URL is what Finder does; the files stream over the line now.
    let urls = (guestBoard.pasteboardItems ?? []).compactMap { $0.string(forType: .fileURL) }.compactMap { URL(string: $0) }
    check(urls.count == 2, "pasting gives a place on disk for each")
    if urls.count == 2 {
        let pasted = urls[0], pastedFile = urls[1]
        let fm = FileManager.default
        check(pasted.lastPathComponent == "Project" && pastedFile.lastPathComponent == "Report.pdf", "with the same names")
        check((try? Data(contentsOf: pasted.appendingPathComponent("a.txt"))) == Data("hello".utf8), "a small file arrives unchanged")
        check((try? Data(contentsOf: pasted.appendingPathComponent("sub/deeper/blob.bin"))) == blob, "a 9 MB file in a sub-folder arrives unchanged")
        let mode = (try? fm.attributesOfItem(atPath: pasted.appendingPathComponent("run.sh").path))?[.posixPermissions] as? Int
        check(mode == 0o755, "an executable stays executable")
        check(fm.fileExists(atPath: pasted.appendingPathComponent("empty").path), "an empty file arrives")
        check(!fm.fileExists(atPath: pasted.appendingPathComponent("link").path), "a symbolic link doesn't cross")
        check((try? Data(contentsOf: pastedFile)) == (try? Data(contentsOf: single)), "a single copied file arrives unchanged")
        check(pasted.path.hasPrefix(work.appendingPathComponent("cache").path), "pasted files wait in the clipboard's own cache folder")
        check(!(guestBoard.pasteboardItems?.isEmpty ?? true) && hostBoard.changeCount > 0, "the promise didn't bounce back")
    }

    // 7. Files the other way.
    let back = source.appendingPathComponent("from-vm.txt")
    try! Data("from the virtual Mac".utf8).write(to: back)
    guestBoard.clearContents(); guestBoard.writeObjects([back as NSURL])
    check(waitFor { hostBoard.pasteboardItems?.first?.types.contains(.fileURL) == true && hostBoard.pasteboardItems?.count == 1 }, "a file copied in the virtual Mac is offered on this Mac")
    if let s = hostBoard.pasteboardItems?.first?.string(forType: .fileURL), let u = URL(string: s) {
        check((try? Data(contentsOf: u)) == Data("from the virtual Mac".utf8), "and arrives when pasted")
    } else { check(false, "and arrives when pasted") }

    // 8. A hostile path from the other side is refused.
    check(ClipFiles.safeComponents("../../evil") == nil, "a path that climbs out is refused")

    let twin = source.appendingPathComponent("other/Report.pdf")
    try! FileManager.default.createDirectory(at: twin.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data("the other report".utf8).write(to: twin)
    hostBoard.clearContents(); hostBoard.writeObjects([single as NSURL, twin as NSURL])
    check(waitFor { guestBoard.pasteboardItems?.last?.string(forType: .string) == "Report 2.pdf" }, "two copied files with one name get two names")
    let twins = (guestBoard.pasteboardItems ?? []).compactMap { $0.string(forType: .fileURL) }.compactMap { URL(string: $0) }
    check(twins.count == 2 && (try? Data(contentsOf: twins[1])) == Data("the other report".utf8), "and both arrive")
    copy("x", to: hostBoard)

    // 9. Off again: copies stop, and the files waiting in the cache are deleted.
    host.setOn(false)
    _ = waitFor(1) { false }
    copy("after off", to: hostBoard)
    _ = waitFor(1.5) { false }
    check(guestBoard.string(forType: .string) != "after off", "sync off: copies stop crossing")
    let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: work.appendingPathComponent("cache").path)) ?? []
    check(leftovers.allSatisfy { (try? FileManager.default.contentsOfDirectory(atPath: work.appendingPathComponent("cache/\($0)").path))?.isEmpty ?? true }, "sync off: copied files waiting in the cache are deleted")

    // 10. The line closes (the Companion quits): both sides see it.
    guest.stop()
    check(waitFor { !host.otherSideThere }, "when the Companion quits, Sparehost sees it gone")
    host.stop()

    // 11. Harmful software in the virtual machine, speaking on the line itself.
    let badBoard = NSPasteboard(name: .init("sparehost-e2e-bad-\(UUID().uuidString)"))
    let mac = ClipboardSync(side: .host, pasteboard: badBoard, log: { logs.append("mac   " + $0) })
    mac.forgetful = true
    func join(_ heard: @escaping ([String: Any]) -> Void) -> Line {
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        mac.attach(fd: fds[0])
        return Line(fd: fds[1], onMessage: heard, onClose: {})
    }
    var fetches: [String] = [], files = 0, texts = 0
    let hear: ([String: Any]) -> Void = { message in
        if message["t"] as? String == "fetch" { fetches.append(message["id"] as? String ?? "") }
        if message["t"] as? String == "files" { files += 1 }
        if message["t"] as? String == "clip" { texts += 1 }
    }
    var bad = join(hear)
    mac.run(); copy("mine", to: badBoard); mac.setOn(true)
    check(waitFor { texts == 1 }, "a copy reaches it")
    let count = badBoard.changeCount
    bad.send(["t": "files", "id": "../../escape", "items": [["name": "evil.txt", "dir": false, "size": 1]], "total": 1])
    bad.send(["t": "clip", "items": [["public.file-url": Data("file:///etc/hosts".utf8)]]])
    _ = waitFor(1) { false }
    check(badBoard.changeCount == count, "a copy whose id leads out of the cache, and one that only names a file here, are refused")
    bad.send(["t": "clip", "items": [["public.file-url": Data("file:///etc/hosts".utf8), "public.utf8-plain-text": Data("hello".utf8)]]])
    check(waitFor { badBoard.string(forType: .string) == "hello" } && badBoard.pasteboardItems?.first?.types.contains(.fileURL) == false, "a file's address is taken out of a copy")
    mac.setOn(false); mac.setOn(true)
    _ = waitFor(1) { false }
    check(files == 0, "and that file is never offered back")
    for (name, mtime) in [("a", 1e300), ("b", Double.nan), ("c", -Double.infinity)] {
        let id = UUID().uuidString
        bad.send(["t": "files", "id": id, "items": [["name": name, "dir": false, "size": 1]], "total": 1])
        _ = waitFor { badBoard.string(forType: .string) == name }
        // The paste waits on this thread: the pieces are on their way before it asks.
        let line = bad
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            line.send(["t": "file", "id": id, "kind": "file", "path": name, "data": Data([1]), "first": true, "last": true, "mode": 0o644, "mtime": mtime])
            line.send(["t": "done", "id": id])
        }
        check(badBoard.pasteboardItems?.first?.string(forType: .fileURL) != nil, "a file with an impossible date (\(mtime)) arrives, and Sparehost lives")
    }

    // 12. A helper that starts afresh (Windows restarted) gets this Mac's last copy again, and never its own.
    copy("still mine", to: badBoard); texts = 0
    _ = waitFor { texts == 1 }
    bad.close(); _ = waitFor(0.5) { false }
    texts = 0; bad = join(hear)
    check(waitFor { texts == 1 }, "a new line gets this Mac's copy again")
    bad.send(["t": "clip", "items": [["public.utf8-plain-text": Data("theirs".utf8)]]])
    _ = waitFor { badBoard.string(forType: .string) == "theirs" }
    bad.close(); _ = waitFor(0.5) { false }
    texts = 0; bad = join(hear)
    _ = waitFor(1) { false }
    check(texts == 0, "but not its own copy")
    _ = waitFor(11) { false }
    check(bad.isOpen, "and quiet isn't taken for gone")
    bad.send(["t": "ping"]); mac.stop()
    badBoard.releaseGlobally()

    hostBoard.releaseGlobally(); guestBoard.releaseGlobally()
    print("--- log (no contents, only sizes) ---"); logs.forEach { print($0) }
    print("checks: \(checks), failures: \(failures.count)")
    exit(failures.isEmpty ? 0 : 1)
}
MainActor.assumeIsolated { run() }
