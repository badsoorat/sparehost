// Sync clipboard: Sparehost's one toggle that shares the clipboard between this Mac and the virtual Mac, both ways.
// When it is on, anything copied on either desktop can be pasted into the other, passwords from a password manager included.
//
// Both sides run this same code: Sparehost on this Mac (side .host) and "Sparehost Companion" inside the virtual Mac
// (side .guest). Since 1.0.2 they talk over a direct line (TerminalMacCore's Line): Apple's virtio socket device, which
// joins this Mac's Sparehost and that one virtual Mac only. No network, no port another Mac or VM can reach, and no
// files: a copy goes from one clipboard to the other in memory.
//
// 1.0.0 and 1.0.1 passed copies through the shared folder under fixed file names (host-on, to-guest). The virtual Mac
// kept a stale view of a file replaced under the same name, so after the first copy it believed sync was off: only
// one copy crossed, and nothing came back (2026-12-11). Those files are deleted at start if a run left any.
//
// The line: Sparehost listens on port `port` of the virtual Mac's socket device; the companion connects to the host
// and tries again every 2 seconds, so either can start first. Messages (dictionaries, "t" says which):
//   hello  companion → Sparehost, once: its build
//   state  Sparehost → companion, on connecting and at every toggle: "on" true or false
//   clip   either way: every item and every type on the clipboard ("items")
//   ping   either way, every second; a side that hears nothing for 3.5 s counts the other as gone
//
//   files … fetch, file, done, failed   copied files (FileTransfer.swift): the list at the copy, the files at the paste
//
// What crosses: everything on the clipboard (when sync is on, both Macs share one clipboard, whatever is on it): text, links, formatted text, images, passwords, every type an app put there, up to
// 512 MB; and copied files and folders, of any size, which cross when they are pasted. Copies are never written to a
// log; logs say only how many and how big. Copied files wait in a private cache folder only until the next files copy,
// sync off, or quitting.
import AppKit
import TerminalMacCore
import Darwin

@MainActor
public final class ClipboardSync {
    public enum Side { case host, guest }

    /// The socket port Sparehost listens on, in each virtual Mac's own socket device.
    public static let port: UInt32 = 21328
    /// 1.0.1's folder in the control share; only cleaned up now.
    public static let folderName = "clipboard"
    public static let limit = 512 * 1024 * 1024
    static let fileURL = NSPasteboard.PasteboardType.fileURL.rawValue          // public.file-url
    static let quietAfter: TimeInterval = 3.5    // nothing heard for this long: the other side is gone
    static let dropAfter: TimeInterval = 10      // nothing heard for this long: close the line (the companion reconnects)

    public let side: Side
    let pasteboard: NSPasteboard
    let log: (String) -> Void
    let build: Int

    var line: Line? { didSet { wire.line = line } }
    var lastPing = Date.distantPast
    let wire = Wire()
    let inbox = DispatchQueue(label: "sparehost.clipboard.inbox")
    let sender: FileSender
    let receiver: FileReceiver
    /// The pasteboard's changeCount we already dealt with: sent, skipped, or written by us.
    var handled: Int
    /// Guest: what Sparehost last said about the toggle.
    var hostOn = false
    var connecting = false
    var nextConnect = Date.distantPast
    var timer: Timer?
    /// Host: the toggle. Guest: whether Sparehost is there with sync on.
    public private(set) var on = false
    /// Which of an item's kinds to read and send; all of them between two Macs. Windows uses a few (WindowsClipboard).
    public var kinds: ([String]) -> [String] = { $0 }
    /// Ubuntu: copied files never cross, either way, and what arrives is held to `kinds` too. Its line can be taken by any
    /// program inside it, so a file copied on this Mac must not be offered there.
    public var noFiles = false
    /// Windows: its helper forgets everything when the line ends (a restart, another person signing in), and says by itself
    /// when it goes. So quiet is never taken for gone (a pause, this Mac asleep), and a new line gets this Mac's copy again.
    public var forgetful = false
    /// Who is at the other end, for the log.
    public var otherName = "Sparehost Companion"
    /// What is on the clipboard now was copied on this side.
    var copiedHere = false
    private var emptyLooks = 0
    /// Host: the companion's build, from its hello.
    public private(set) var otherBuild: Int?

    /// The Mac's clipboard. A test names one of its own (SPAREHOST_CLIPBOARD_TEST), so it never reads or changes what
    /// the person has copied.
    public nonisolated static var standard: NSPasteboard {
        guard let name = ProcessInfo.processInfo.environment["SPAREHOST_CLIPBOARD_TEST"], !name.isEmpty else { return .general }
        return NSPasteboard(name: NSPasteboard.Name(name))
    }

    /// `legacyFolder`: 1.0.1's clipboard folder, emptied of anything a run left there.
    public init(side: Side, legacyFolder: URL? = nil, build: Int = 0, pasteboard: NSPasteboard = ClipboardSync.standard,
                log: @escaping (String) -> Void) {
        self.side = side
        self.pasteboard = pasteboard
        self.log = log
        self.build = build
        handled = pasteboard.changeCount
        let logger: @Sendable (String) -> Void = { message in DispatchQueue.main.async { log(message) } }
        sender = FileSender(log: logger)
        // Each process's copies wait in a folder named after it, so a second Sparehost process (a `sparehost start`
        // beside the app) never deletes the first one's.
        receiver = FileReceiver(base: Self.cacheRoot().appendingPathComponent("\(getpid())-\(UUID().uuidString)"),
                                wire: wire, log: logger)
        if !Self.cacheCleaned {
            Self.cacheCleaned = true
            Self.removeLeftovers()
        }
        if let legacyFolder {
            for name in ["host-on", "guest-alive", "to-guest", "to-host"] {
                unlink(legacyFolder.appendingPathComponent(name).path)
            }
        }
    }

    /// On the host: whether Sparehost Companion is on the line. On the guest: whether Sparehost is.
    public var otherSideThere: Bool {
        guard let line, line.isOpen else { return false }
        return Date().timeIntervalSince(line.lastHeard) < Self.quietAfter
    }

    /// Where copied files from the other side wait to be pasted: this app's own cache folder.
    static func cacheRoot() -> URL {
        if let cacheOverride { return cacheOverride }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "sparehost").appendingPathComponent("clipboard")
    }
    static var cacheCleaned = false

    /// Deletes what processes that have ended left in the cache folder.
    static func removeLeftovers() {
        let root = cacheRoot()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] {
            if let pid = Int32(name.prefix { $0 != "-" }), pid > 0, kill(pid, 0) == 0 || errno == EPERM { continue }
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }
    /// Tests only: a cache folder of their own.
    public static var cacheOverride: URL?

    // MARK: Running

    /// Host: the toggle. On sends what is on this Mac's clipboard now (the usual order is copy, then remember the
    /// toggle); off tells the companion to stop.
    public func setOn(_ value: Bool) {
        guard side == .host, value != on else { return }
        on = value
        if value { handled = -1 } else { sender.offer(nil); receiver.clear() }
        line?.send(["t": "state", "on": value])
        log("clipboard: sync \(value ? "on" : "off")")
        if value { tick() }
    }

    /// Host: a new connection from the companion (VZVirtioSocketListener). It replaces any earlier one.
    /// (The guest connects by itself; tests attach both sides to a socket pair.)
    public func attach(fd: Int32, close: (() -> Void)? = nil) {
        open(makeLine(fd: fd, close: close))
        if side == .host {
            if forgetful, copiedHere { handled = -1 }
            line?.send(["t": "state", "on": on])
            log("clipboard: \(otherName) is on the line")
        } else {
            line?.send(["t": "hello", "build": build])
        }
    }

    /// Host: the other end of the line has gone, though the line itself still stands (a Windows machine's port).
    public func dropLine() { line?.close() }

    /// Host and guest: the clock that watches this Mac's clipboard and the line. Host: from the virtual Mac's start.
    /// Guest: from the companion's launch, connecting to Sparehost and trying again every 2 seconds.
    public func run() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    /// Ends the line and the clock (the virtual Mac stopped, or Sparehost quits).
    public func stop() {
        timer?.invalidate(); timer = nil
        line?.close(); line = nil
        sender.offer(nil); receiver.clear()
    }

    private func open(_ new: Line) {
        line?.close()
        line = new
    }

    /// A line whose messages arrive on `inbox`: copied files are handled there (the main thread may be waiting for
    /// them, in a paste), everything else goes on to the main thread.
    private func makeLine(fd: Int32, close: (() -> Void)?) -> Line {
        let toMain: @Sendable ([String: Any]) -> Void = { [weak self] message in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(message) } }
        }
        let closed: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.lineClosed() } }
        }
        return Line(fd: fd, closeSocket: close, queue: inbox,
                    onMessage: Self.router(sender: sender, receiver: receiver, wire: wire, main: toMain),
                    onClose: { [receiver] in receiver.lineClosed(); closed() })
    }

    nonisolated static func router(sender: FileSender, receiver: FileReceiver, wire: Wire,
                                   main: @escaping @Sendable ([String: Any]) -> Void) -> ([String: Any]) -> Void {
        { message in
            switch message["t"] as? String {
            case "file", "done", "failed": receiver.handle(message)
            case "fetch": if let id = message["id"] as? String, let line = wire.line { sender.stream(id, over: line) }
            default: main(message)
            }
        }
    }

    private func lineClosed() {
        guard let line, !line.isOpen else { return }
        self.line = nil
        otherBuild = nil
        hostOn = false
        if side == .guest && on { on = false; sender.offer(nil); receiver.clear(); log("clipboard: the line to Sparehost closed") }
        if side == .host { log("clipboard: \(otherName) left the line") }
    }

    func tick() {
        let now = Date()
        if side == .guest { connectIfNeeded(now) }
        guard let line, line.isOpen else { return }
        if now.timeIntervalSince(lastPing) >= 1 { lastPing = now; line.send(["t": "ping"]) }
        if !forgetful, now.timeIntervalSince(line.lastHeard) > Self.dropAfter, !sender.busy {
            log("clipboard: nothing heard on the line for \(Int(Self.dropAfter)) s; closing it")
            line.close(); return
        }
        if side == .guest {
            // On while Sparehost says so and the line is up (a quiet spell, such as a big copy being packed, isn't off).
            let nowOn = hostOn && line.isOpen
            if nowOn != on {
                on = nowOn
                // What was on the virtual Mac's clipboard before sync was on stays here.
                if nowOn { handled = pasteboard.changeCount; log("clipboard: Sparehost turned sync on") }
                else { sender.offer(nil); receiver.clear(); log("clipboard: sync off") }
            }
        }
        guard on else { return }
        // A new copy here: send it while the other side is there (else wait; it goes as soon as the other side is).
        let change = pasteboard.changeCount
        guard change != handled, line.isOpen, !forgetful || otherSideThere else { return }
        // Empty: an app clears the clipboard, then fills it, and this look may have come in between. The filling isn't a new
        // change, so look again for 5 seconds before calling it empty (2026-12-18).
        if pasteboard.pasteboardItems?.isEmpty ?? true, emptyLooks < 20 { emptyLooks += 1; return }
        emptyLooks = 0
        handled = change
        // Our own promise of the other side's files: nothing to send back.
        if pasteboard.pasteboardItems?.first?.string(forType: FileReceiver.marker) != nil { return }
        copiedHere = true
        switch Self.snapshot(pasteboard, kinds: kinds) {
        case .skip(let why):
            log("clipboard: not sent (\(why))")
        case .files(let urls):
            if noFiles { log("clipboard: not sent (copied files don't cross to this machine)") } else { offerFiles(urls) }
        case .items(let items):
            if line.send(["t": "clip", "items": items]) { log("clipboard: sent \(Self.describe(items))") }
            else { log("clipboard: not sent (the line just closed)") }
        }
    }

    /// Copied files: their list goes now (walked off the main thread); the files go when the other side pastes.
    private func offerFiles(_ urls: [URL]) {
        let id = UUID().uuidString
        sender.offer(id, urls)
        let (sender, wire, log) = (sender, wire, log)
        Task.detached {
            let list = FileSender.manifest(urls)
            await MainActor.run {
                guard !list.items.isEmpty, sender.isOffered(id) else { return }
                if wire.line?.send(["t": "files", "id": id, "items": list.items, "total": list.total]) == true {
                    log("clipboard: sent a list of \(list.items.count) copied item\(list.items.count == 1 ? "" : "s"), \(ByteCountFormatter.string(fromByteCount: list.total, countStyle: .file)); they cross when pasted")
                }
            }
        }
    }

    private func receive(_ message: [String: Any]) {
        switch message["t"] as? String {
        case "hello":
            otherBuild = message["build"] as? Int
        case "state":
            hostOn = message["on"] as? Bool ?? false
            tick()
        case "clip":
            // Only while sync is on: on the host the toggle, on the guest what Sparehost last said.
            // A kind that points at a file is refused: the next copy from here would otherwise offer that file as ours.
            guard side == .host ? on : hostOn, let sent = message["items"] as? [[String: Data]] else { return }
            var items = sent.map { item in item.filter { !ClipFiles.namesFiles($0.key, $0.value) } }.filter { !$0.isEmpty }
            if noFiles { items = items.map { item in let kept = Set(kinds(Array(item.keys))); return item.filter { kept.contains($0.key) } }.filter { !$0.isEmpty } }
            guard !items.isEmpty else { return }
            Self.write(items, to: pasteboard)
            handled = pasteboard.changeCount; copiedHere = false
            log("clipboard: received \(Self.describe(items))")
        case "files":
            guard !noFiles, side == .host ? on : hostOn, let id = message["id"] as? String, ClipFiles.isID(id),
                  let list = message["items"] as? [[String: Any]] else { return }
            // Each name must be a plain name (ClipFiles); the files themselves come at the paste.
            let names = list.compactMap { $0["name"] as? String }.filter { ClipFiles.safeComponents($0)?.count == 1 }
            guard !names.isEmpty else { return }
            let total = (message["total"] as? NSNumber)?.int64Value ?? 0
            pasteboard.clearContents()
            pasteboard.writeObjects(receiver.items(for: id, names: names, total: total))
            handled = pasteboard.changeCount; copiedHere = false
            log("clipboard: received a list of \(names.count) copied item\(names.count == 1 ? "" : "s"), \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)); they cross when pasted")
        default:
            break
        }
    }

    // MARK: The guest's side of the line

    private func connectIfNeeded(_ now: Date) {
        guard line == nil, !connecting, now >= nextConnect else { return }
        connecting = true
        nextConnect = now.addingTimeInterval(2)
        Task.detached { [port = Self.port] in
            let fd = Self.connectToHost(port)
            await MainActor.run { [weak self] in
                guard let self else { if fd >= 0 { Darwin.close(fd) }; return }
                self.connecting = false
                guard fd >= 0 else { return }
                self.open(self.makeLine(fd: fd, close: nil))
                self.line?.send(["t": "hello", "build": self.build])
                self.log("clipboard: on the line to Sparehost")
            }
        }
    }

    /// A socket to Sparehost on this virtual Mac's socket device (the host is CID 2), or -1.
    nonisolated public static func connectToHost(_ port: UInt32) -> Int32 {
        let fd = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var address = sockaddr_vm()
        address.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        address.svm_family = sa_family_t(AF_VSOCK)
        address.svm_port = port
        address.svm_cid = UInt32(VMADDR_CID_HOST)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_vm>.size)) }
        }
        if result != 0 { Darwin.close(fd); return -1 }
        return fd
    }

    // MARK: The clipboard's contents

    public enum Snapshot: Equatable { case items([[String: Data]]), files([URL]), skip(String) }

    /// Everything on the clipboard: copied files (as their places on disk), or every item and every type.
    public static func snapshot(_ pasteboard: NSPasteboard, kinds: ([String]) -> [String] = { $0 }) -> Snapshot {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else { return .skip("the clipboard is empty") }
        if items.contains(where: { $0.types.contains { $0.rawValue == fileURL } }) {
            let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            return urls.isEmpty ? .skip("copied files that aren't on this Mac's disk") : .files(urls)
        }
        var out: [[String: Data]] = []
        var total = 0
        for item in items {
            var types: [String: Data] = [:]
            for type in kinds(item.types.map(\.rawValue)).map(NSPasteboard.PasteboardType.init(rawValue:)) {
                guard let data = item.data(forType: type) else { continue }
                total += data.count
                if total > limit { return .skip("over 512 MB; copy it as a file instead") }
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

    /// For the log: how many types and how big. Never the contents.
    public static func describe(_ items: [[String: Data]]) -> String {
        let types = items.reduce(0) { $0 + $1.count }
        let bytes = items.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } }
        return "\(types) type\(types == 1 ? "" : "s"), \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
    }
}
