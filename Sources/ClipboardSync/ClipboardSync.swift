// Sync clipboard: Sparehost's one toggle that shares the clipboard between this Mac and the virtual Mac, both ways.
// When it is on, anything copied on either desktop can be pasted into the other, passwords from a password manager included.
//
// Both sides run this same code: Sparehost on this Mac (side .host) and "Sparehost Companion" inside the virtual Mac
// (side .guest). They meet in a folder both can reach, the VM's control share: exchange/clipboard/ on this Mac,
// /Volumes/My Shared Files/control/clipboard inside the VM. Nothing goes over a network.
//
//   host-on      written by Sparehost every second while the toggle is on: a counter, so the guest needs no shared clock
//   guest-alive  written by Sparehost Companion every second while it runs: a counter, so Sparehost knows it is there
//   to-guest     the latest copy on this Mac, waiting for the virtual Mac (deleted as soon as it is pasted in)
//   to-host      the latest copy in the virtual Mac, waiting for this Mac (same)
//
// What crosses: everything an app put on the clipboard (text, links, formatted text, images, passwords), all types.
// What stays: copied files (Finder puts only a link to the file on the clipboard; the other Mac has no such file),
// and anything over 64 MB. Copies are never written to a log; logs say only how many types and how big.
// Safety: a copy waits on disk only while the other side is there to take it, and never longer than 30 seconds;
// turning the toggle off, or Sparehost stopping, deletes whatever is waiting (the guest deletes it too when the
// host's counter stops).
import AppKit
import TerminalMacCore
import Darwin

@MainActor
public final class ClipboardSync {
    public enum Side { case host, guest }

    public static let folderName = "clipboard"
    public static let limit = 64 * 1024 * 1024
    static let fileURL = NSPasteboard.PasteboardType.fileURL.rawValue          // public.file-url
    static let quietAfter: TimeInterval = 3.5    // a counter that hasn't moved for this long means the other side is gone
    static let staleAfter: TimeInterval = 30     // a copy nobody picked up is deleted after this

    public let side: Side
    let box: Mailbox
    let boxPath: String
    let pasteboard: NSPasteboard
    let log: (String) -> Void

    /// The pasteboard's changeCount we already dealt with: sent, skipped, or written by us.
    var handled: Int
    var counter = 0
    var lastBeat = Date.distantPast
    var otherCounter: String?
    var otherMoved = Date.distantPast
    var sentAt: Date?
    var timer: Timer?
    /// Host: the toggle. Guest: whether the host's counter is moving.
    public private(set) var on = false

    public init(side: Side, folder: URL, pasteboard: NSPasteboard = .general, log: @escaping (String) -> Void) throws {
        self.side = side
        self.pasteboard = pasteboard
        self.log = log
        if !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        box = try Mailbox(folder)
        boxPath = folder.path
        handled = pasteboard.changeCount
    }

    var mine: String { side == .host ? "host-on" : "guest-alive" }
    var theirs: String { side == .host ? "guest-alive" : "host-on" }
    var outgoing: String { side == .host ? "to-guest" : "to-host" }
    var incoming: String { side == .host ? "to-host" : "to-guest" }

    /// Whether the other side's counter moved recently: on the host, whether Sparehost Companion runs in the VM.
    public var otherSideThere: Bool { Date().timeIntervalSince(otherMoved) < Self.quietAfter }

    // MARK: Running

    /// Host: the toggle. On sends what is on this Mac's clipboard now (the usual order is copy, then remember the
    /// toggle); off deletes anything waiting.
    public func setOn(_ value: Bool) {
        guard side == .host, value != on else { return }
        on = value
        if value {
            handled = -1
            startTimer()
            log("clipboard: sync on")
        } else {
            clear()
            stopTimer()
            log("clipboard: sync off")
        }
    }

    /// Guest: always runs, quietly, waiting for the host's counter.
    public func runAsGuest() {
        guard side == .guest else { return }
        startTimer()
    }

    func startTimer() {
        guard timer == nil else { return }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }
    func stopTimer() { timer?.invalidate(); timer = nil }

    /// Host: when Sparehost quits for any reason (Quit, the guest shutting down, a forced stop), whatever waits in the
    /// folder is deleted on the way out.
    /// runs two virtual Macs in one process, so every folder used is remembered (set on the main thread).
    nonisolated(unsafe) static var exitFolders: [String] = []
    public func clearOnExit() {
        guard side == .host, !Self.exitFolders.contains(boxPath) else { return }
        if Self.exitFolders.isEmpty {
            atexit {
                for folder in ClipboardSync.exitFolders {
                    for name in ["host-on", "to-guest", "to-host"] { unlink(folder + "/" + name) }
                }
            }
        }
        Self.exitFolders.append(boxPath)
    }

    /// Deletes everything this side may have left in the folder: its counter and both copies.
    public func clear() {
        for name in [mine, outgoing, incoming] { box.remove(name) }
        sentAt = nil
    }

    func tick() {
        let now = Date()
        // The other side's counter.
        let seen = (try? box.read(theirs, limit: 64)).flatMap { String(data: $0, encoding: .utf8) }
        if let seen, seen != otherCounter { otherCounter = seen; otherMoved = now }

        if side == .guest {
            let hostOn = otherSideThere
            if hostOn != on {
                on = hostOn
                if hostOn { handled = pasteboard.changeCount; log("clipboard: Sparehost turned sync on") }
                else { box.remove(outgoing); box.remove(incoming); sentAt = nil; log("clipboard: sync off") }
            }
        }
        // My counter: on the guest always (so Sparehost can tell it is installed), on the host while the toggle is on.
        if now.timeIntervalSince(lastBeat) >= 1 {
            lastBeat = now
            counter &+= 1
            try? box.write(Data(String(counter).utf8), named: mine)
        }
        guard on else { return }

        // A copy from the other side: put it on this Mac's clipboard, then delete it.
        if let data = try? box.read(incoming, limit: Self.limit) {
            box.remove(incoming)
            if let items = Self.decode(data) {
                Self.write(items, to: pasteboard)
                handled = pasteboard.changeCount
                log("clipboard: received \(Self.describe(items))")
            }
        }
        // A copy nobody picked up in time is deleted.
        if let sentAt, now.timeIntervalSince(sentAt) > Self.staleAfter {
            box.remove(outgoing); self.sentAt = nil
            log("clipboard: the last copy was not picked up in \(Int(Self.staleAfter)) s; deleted")
        }
        // A new copy here: send it while the other side is there (else wait; it goes as soon as the other side is).
        let change = pasteboard.changeCount
        guard change != handled, otherSideThere else { return }
        handled = change
        switch Self.snapshot(pasteboard) {
        case .skip(let why):
            log("clipboard: not sent (\(why))")
        case .items(let items):
            guard let data = Self.encode(items) else { log("clipboard: not sent (could not pack it)"); return }
            do {
                try box.write(data, named: outgoing)
                sentAt = now
                log("clipboard: sent \(Self.describe(items))")
            } catch { log("clipboard: not sent (\(error.localizedDescription))") }
        }
    }

    // MARK: The clipboard's contents

    public enum Snapshot: Equatable { case items([[String: Data]]), skip(String) }

    /// Everything on the clipboard, every item and every type, unless it is copied files, empty, or too big.
    public static func snapshot(_ pasteboard: NSPasteboard) -> Snapshot {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else { return .skip("the clipboard is empty") }
        var out: [[String: Data]] = []
        var total = 0
        for item in items {
            if item.types.contains(where: { $0.rawValue == fileURL }) { return .skip("copied files stay on their own Mac") }
            var types: [String: Data] = [:]
            for type in item.types {
                guard let data = item.data(forType: type) else { continue }
                total += data.count
                if total > limit { return .skip("over 64 MB") }
                types[type.rawValue] = data
            }
            if !types.isEmpty { out.append(types) }
        }
        return out.isEmpty ? .skip("nothing readable") : .items(out)
    }

    public static func write(_ items: [[String: Data]], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let objects: [NSPasteboardItem] = items.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: NSPasteboard.PasteboardType(type)) }
            return item
        }
        pasteboard.writeObjects(objects)
    }

    public static func encode(_ items: [[String: Data]]) -> Data? {
        try? PropertyListSerialization.data(fromPropertyList: items, format: .binary, options: 0)
    }
    public static func decode(_ data: Data) -> [[String: Data]]? {
        (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [[String: Data]]
    }

    /// For the log: how many types and how big. Never the contents.
    public static func describe(_ items: [[String: Data]]) -> String {
        let types = items.reduce(0) { $0 + $1.count }
        let bytes = items.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } }
        return "\(types) type\(types == 1 ? "" : "s"), \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
    }
}
