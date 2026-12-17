// Copied files on Sync clipboard's direct line (1.0.2), the way Apple's Universal Clipboard does it: copying files sends
// only their list; the other Mac's clipboard holds a promise, and the files cross when something there pastes them
// (Finder, Mail, …). A copied folder that is never pasted costs nothing.
//
//   files   sender → receiver, at the copy: "id", "items" (one per copied file or folder: "name", "dir", "size"), "total"
//   fetch   receiver → sender, at the paste: "id"
//   file    sender → receiver: "id", "path" (relative, starts with a copied item's name), "kind" ("dir" or "file"),
//           for a file "data" (up to 4 MB), "first", "last", "mode", "mtime"
//   done / failed ("why")   sender → receiver, at the end
//
// The receiver writes into its own cache folder only, after ClipFiles checks every path. Symbolic links and extended
// attributes don't cross. Logs say how many and how big, never a name.
import AppKit
import TerminalMacCore
import Darwin

/// The line both sides use now, for the file classes that work off the main thread.
final class Wire: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Line?
    var line: Line? {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
}

// MARK: Sending

final class FileSender: @unchecked Sendable {
    static let piece = 4 * 1024 * 1024
    private let lock = NSLock()
    private var offered: (id: String, urls: [URL])?
    private var streams = 0
    let log: @Sendable (String) -> Void

    init(log: @escaping @Sendable (String) -> Void) { self.log = log }

    /// Streaming now: the line stays open even if the other side, busy pasting, is quiet.
    var busy: Bool { lock.lock(); defer { lock.unlock() }; return streams > 0 }

    /// The copy the other side may fetch (nil: none, for example after sync turns off).
    func offer(_ id: String?, _ urls: [URL] = []) {
        lock.lock(); offered = id.map { ($0, urls) }; lock.unlock()
    }

    func isOffered(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return offered?.id == id }

    /// The list sent at the copy. Walks folders for their size, so call it off the main thread.
    static func manifest(_ urls: [URL]) -> (items: [[String: Any]], total: Int64) {
        var items: [[String: Any]] = []
        var total: Int64 = 0
        for (url, name) in zip(urls, ClipFiles.different(urls.map(\.lastPathComponent))) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            let size = isDirectory.boolValue ? folderSize(url) : fileSize(url.path)
            total += size
            items.append(["name": name, "dir": isDirectory.boolValue, "size": size])
        }
        return (items, total)
    }

    static func fileSize(_ path: String) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func folderSize(_ url: URL) -> Int64 {
        var total: Int64 = 0
        guard let walk = FileManager.default.enumerator(atPath: url.path) else { return 0 }
        while let relative = walk.nextObject() as? String {
            let attributes = walk.fileAttributes
            if attributes?[.type] as? FileAttributeType == .typeRegular {
                total += (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            }
            _ = relative
        }
        return total
    }

    /// The other side pasted: stream that copy's files, off the main thread, one piece at a time.
    func stream(_ id: String, over line: Line) {
        lock.lock()
        let urls = offered?.id == id ? offered?.urls : nil
        if urls != nil { streams += 1 }
        lock.unlock()
        guard let urls else {
            line.send(["t": "failed", "id": id, "why": "that copy is no longer on the clipboard"]); return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { lock.lock(); streams -= 1; lock.unlock() }
            var files = 0
            var bytes: Int64 = 0
            do {
                for (url, name) in zip(urls, ClipFiles.different(urls.map(\.lastPathComponent))) {
                    var isDirectory: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                        throw Failure("a copied file is gone")
                    }
                    if isDirectory.boolValue {
                        try send(["kind": "dir", "path": name], id, line)
                        guard let walk = FileManager.default.enumerator(atPath: url.path) else { continue }
                        while let relative = walk.nextObject() as? String {
                            let path = name + "/" + relative
                            switch walk.fileAttributes?[.type] as? FileAttributeType {
                            case .typeDirectory?: try send(["kind": "dir", "path": path], id, line)
                            case .typeRegular?:
                                bytes += try sendFile(url.appendingPathComponent(relative), as: path, id, line); files += 1
                            default: continue      // symbolic links and anything else stay
                            }
                        }
                    } else {
                        bytes += try sendFile(url, as: name, id, line); files += 1
                    }
                }
                try send(["t": "done"], id, line)
                log("clipboard: sent \(files) file\(files == 1 ? "" : "s"), \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
            } catch {
                line.send(["t": "failed", "id": id, "why": error.localizedDescription])
                log("clipboard: files not sent (\(error.localizedDescription))")
            }
        }
    }

    private func send(_ fields: [String: Any], _ id: String, _ line: Line) throws {
        var message = fields
        message["id"] = id
        if message["t"] == nil { message["t"] = "file" }
        guard line.sendAndWait(message) else { throw Failure("the line closed") }
    }

    private func sendFile(_ url: URL, as path: String, _ id: String, _ line: Line) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
        let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var first = true
        var sent: Int64 = 0
        while true {
            let data = try handle.read(upToCount: Self.piece) ?? Data()
            let last = data.count < Self.piece
            try send(["kind": "file", "path": path, "data": data, "first": first, "last": last,
                      "mode": mode, "mtime": mtime], id, line)
            sent += Int64(data.count)
            first = false
            if last { return sent }
        }
    }
}

// MARK: Receiving

final class FileReceiver: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    /// A private type on every promised item: whose promise it is (so the sync never sends it back).
    static let marker = NSPasteboard.PasteboardType("io.github.badsoorat.sparehost.clipboard-files")
    static let quiet: TimeInterval = 30        // a fetch with no new piece for this long has failed

    enum State { case waiting, fetching, done, failed }

    let base: URL
    let wire: Wire
    let log: @Sendable (String) -> Void
    private let lock = NSCondition()
    private var expected: (id: String, names: [String], total: Int64)?
    private var state = State.waiting
    private var progress = Date()
    private var output: Int32 = -1
    private var outputPath = ""
    private var received: Int64 = 0

    init(base: URL, wire: Wire, log: @escaping @Sendable (String) -> Void) {
        self.base = base
        self.wire = wire
        self.log = log
    }

    var currentID: String? { lock.lock(); defer { lock.unlock() }; return expected?.id }

    /// A list arrived: forget the last copy's files, and give the clipboard one promised item per copied file or folder.
    func items(for id: String, names: [String], total: Int64) -> [NSPasteboardItem] {
        clear()
        lock.lock(); expected = (id, names, total); state = .waiting; lock.unlock()
        return names.map { name in
            let item = NSPasteboardItem()
            item.setString(name, forType: .string)
            item.setString(id, forType: Self.marker)
            item.setDataProvider(self, forTypes: [.fileURL])
            return item
        }
    }

    /// Deletes the copies' files and forgets the copy (sync off, a new copy, or quitting).
    func clear() {
        lock.lock()
        if output >= 0 { Darwin.close(output); output = -1 }
        if state == .fetching { state = .failed; lock.broadcast() }
        expected = nil
        lock.unlock()
        try? FileManager.default.removeItem(at: base)
    }

    // NSPasteboardItemDataProvider: something pasted. Runs on the main thread, which waits here for the files.
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .fileURL, let id = item.string(forType: Self.marker), let name = item.string(forType: .string),
              let folder = fetch(id) else { return }
        item.setString(folder.appendingPathComponent(name).absoluteString, forType: .fileURL)
    }
    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {}

    /// The copy's files, fetched once: the folder they are in, or nil if they couldn't come.
    func fetch(_ id: String) -> URL? {
        let folder = base.appendingPathComponent(id)
        lock.lock()
        defer { lock.unlock() }
        guard let expected, expected.id == id else { return nil }
        if state == .waiting {
            let available = (try? FileManager.default.homeDirectoryForCurrentUser
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
            guard ClipFiles.fits(expected.total, available: available) else {
                log("clipboard: files not pasted: they need \(ByteCountFormatter.string(fromByteCount: expected.total, countStyle: .file)) and 1 GB to spare on the disk")
                state = .failed; return nil
            }
            guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])) != nil,
                  let line = wire.line, line.send(["t": "fetch", "id": id]) else { state = .failed; return nil }
            state = .fetching
            received = 0
            progress = Date()
            log("clipboard: fetching \(expected.names.count) copied item\(expected.names.count == 1 ? "" : "s"), \(ByteCountFormatter.string(fromByteCount: expected.total, countStyle: .file))")
        }
        while state == .fetching {
            if !lock.wait(until: Date().addingTimeInterval(1)) {
                if Date().timeIntervalSince(progress) > Self.quiet || wire.line?.isOpen != true {
                    state = .failed
                    log("clipboard: the files stopped coming; paste again to try again")
                }
            }
        }
        if state == .failed { state = .waiting; return nil }      // a later paste tries again
        return folder
    }

    /// The line closed: a fetch in progress has failed.
    func lineClosed() {
        lock.lock()
        if state == .fetching { state = .failed; lock.broadcast() }
        lock.unlock()
    }

    /// A piece of the files, "done" or "failed" (on the line's own queue, never the main thread).
    func handle(_ message: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        guard let expected, message["id"] as? String == expected.id, state == .fetching else { return }
        progress = Date()
        switch message["t"] as? String {
        case "done":
            if output >= 0 { Darwin.close(output); output = -1 }
            state = .done; lock.broadcast()
            log("clipboard: received the copied files")
        case "failed":
            if output >= 0 { Darwin.close(output); output = -1 }
            state = .failed; lock.broadcast()
            log("clipboard: the other side couldn't send the files (\(message["why"] as? String ?? "no reason given"))")
        case "file":
            if !write(message, under: base.appendingPathComponent(expected.id), names: expected.names) {
                if output >= 0 { Darwin.close(output); output = -1 }
                state = .failed; lock.broadcast()
                log("clipboard: refused a copied file that would land outside the clipboard's folder, or couldn't write it")
            }
        default:
            break
        }
    }

    /// Writes one piece. Only paths ClipFiles allows, under a copied item's name, inside `folder`; never through a link.
    private func write(_ message: [String: Any], under folder: URL, names: [String]) -> Bool {
        guard let path = message["path"] as? String, let parts = ClipFiles.safeComponents(path),
              let top = parts.first, names.contains(top) else { return false }
        let target = parts.reduce(folder) { $0.appendingPathComponent($1) }
        switch message["kind"] as? String {
        case "dir":
            return (try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true,
                                                              attributes: [.posixPermissions: 0o755])) != nil
        case "file":
            guard let data = message["data"] as? Data else { return false }
            if message["first"] as? Bool == true {
                if output >= 0 { Darwin.close(output) }
                try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                output = open(target.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
                outputPath = target.path
                guard output >= 0 else { return false }
            }
            guard output >= 0, outputPath == target.path else { return false }
            // More than it said, and well over: the room on the disk was checked for what it said.
            received += Int64(data.count)
            guard let expected, received - expected.total < ClipFiles.spare / 2 else { return false }
            let written = data.withUnsafeBytes { bytes -> Bool in
                var offset = 0
                while offset < bytes.count {
                    let count = Darwin.write(output, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { return false }
                    offset += count
                }
                return true
            }
            guard written else { return false }
            if message["last"] as? Bool == true {
                fchmod(output, mode_t((message["mode"] as? Int ?? 0o644) & 0o777))
                if let mtime = message["mtime"] as? Double, mtime.isFinite, abs(mtime) < 1e11 {   // Int() stops the app on others
                    var times = [timeval(tv_sec: Int(mtime), tv_usec: 0), timeval(tv_sec: Int(mtime), tv_usec: 0)]
                    futimes(output, &times)
                }
                Darwin.close(output); output = -1
            }
            return true
        default:
            return false
        }
    }
}
