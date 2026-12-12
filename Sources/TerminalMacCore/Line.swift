import Foundation
import Darwin

/// A direct line between two processes over one connected socket: Sparehost and Sparehost Companion talk over Apple's
/// virtio socket (1.0.2), which joins this Mac's Sparehost and one virtual Mac only, with no network and no files.
/// Tests use a socket pair.
///
/// Each message is a dictionary sent as a 4-byte big-endian length, then a binary property list. A reader thread
/// takes messages off the socket and hands each to `onMessage` on its queue (the main queue unless told); `send` writes on its own queue,
/// so a big copy never holds up the main thread. When either side closes, or a read or write fails, `onClose`
/// runs once, on the main queue.
public final class Line: @unchecked Sendable {
    /// The largest message: a 512 MB copy plus room for its types (copied files go in 4 MB pieces).
    public static let maximum = 520 * 1024 * 1024

    private let fd: Int32
    private let closeSocket: () -> Void
    private let writer = DispatchQueue(label: "sparehost.line.writer")
    private let queue: DispatchQueue
    private let state = NSLock()
    private var closed = false
    private var onMessage: (([String: Any]) -> Void)?
    private var onClose: (() -> Void)?
    private var heard = Date()

    /// `closeSocket` closes the descriptor (a VZVirtioSocketConnection closes its own); the default closes `fd`.
    /// `queue`: where `onMessage` and `onClose` run (the main queue in Sparehost and the companion).
    public init(fd: Int32, closeSocket: (() -> Void)? = nil, queue: DispatchQueue = .main,
                onMessage: @escaping ([String: Any]) -> Void, onClose: @escaping () -> Void) {
        self.fd = fd
        self.queue = queue
        self.closeSocket = closeSocket ?? { Darwin.close(fd) }
        self.onMessage = onMessage
        self.onClose = onClose
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let thread = Thread { [self] in readLoop() }
        thread.name = "sparehost.line.reader"
        thread.start()
    }

    public var isOpen: Bool { state.lock(); defer { state.unlock() }; return !closed }
    /// When the last message arrived (set by the reader, so it stays true while the main thread is busy).
    public var lastHeard: Date { state.lock(); defer { state.unlock() }; return heard }

    /// Sends one message, packed and written on the line's own queue so a big copy never holds up the caller.
    /// False if the line is closed; a message that can't be packed is dropped, and a failed write closes the line.
    @discardableResult
    public func send(_ message: [String: Any]) -> Bool {
        guard isOpen else { return false }
        writer.async { [self] in
            guard isOpen, let frame = Self.frame(message) else { return }
            if !Self.writeAll(fd, frame) { close() }
        }
        return true
    }

    /// Sends one message and returns once it is written (for streaming files, so they never pile up in memory).
    /// Call it off the main thread. False if it can't be packed, or the line is closed or fails.
    @discardableResult
    public func sendAndWait(_ message: [String: Any]) -> Bool {
        guard let frame = Self.frame(message) else { return false }
        var written = false
        writer.sync { [self] in
            guard isOpen else { return }
            written = Self.writeAll(fd, frame)
            if !written { close() }
        }
        return written
    }

    /// Closes the line (once): the reader wakes, ends and closes the socket, and `onClose` runs on its queue.
    public func close() {
        state.lock()
        if closed { state.unlock(); return }
        closed = true
        let done = onClose
        onMessage = nil; onClose = nil
        state.unlock()
        shutdown(fd, SHUT_RDWR)      // wakes the reader, which closes the socket once the writer is done
        if let done { queue.async { done() } }
    }

    // MARK: Frames

    /// A message as it goes on the line: its length (4 bytes, big-endian), then the property list.
    public static func frame(_ message: [String: Any]) -> Data? {
        guard let body = try? PropertyListSerialization.data(fromPropertyList: message, format: .binary, options: 0),
              body.count <= maximum else { return nil }
        var length = UInt32(body.count).bigEndian
        var data = Data(bytes: &length, count: 4)
        data.append(body)
        return data
    }

    /// The message in a frame's body, or nil if it isn't a dictionary.
    public static func message(_ body: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: body, options: [], format: nil)) as? [String: Any]
    }

    static func length(_ header: Data) -> Int? {
        guard header.count == 4 else { return nil }
        let value = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return Int(UInt32(bigEndian: value))
    }

    // MARK: Reading and writing

    private func readLoop() {
        while true {
            guard let header = readExactly(4), let count = Self.length(header), count <= Self.maximum,
                  let body = readExactly(count), let message = Self.message(body) else { break }
            queue.async { [weak self] in
                guard let self else { return }
                self.state.lock(); let handler = self.onMessage; self.state.unlock()
                handler?(message)
            }
        }
        close()
        // Only the reader closes the descriptor, after any write in progress has failed or ended, so neither thread
        // ever uses a number the system has handed to something else.
        writer.sync {}
        closeSocket()
    }

    /// Every piece that arrives counts as hearing from the other side, so a long message (a big copy) never looks
    /// like silence.
    private func readExactly(_ count: Int) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let got = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: offset), count - offset) }
            if got < 0 && errno == EINTR { continue }
            guard got > 0 else { return nil }
            offset += got
            state.lock(); heard = Date(); state.unlock()
        }
        return data
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let sent = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { return false }
                offset += sent
            }
            return true
        }
    }
}
