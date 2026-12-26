import AppKit
import Accelerate
import Darwin
import IOSurface
import TerminalMacCore

/// What the phone view needs from a phone's screen and touch: Apple's simulator (SimulatorLink) or Android's emulator
/// (AndroidLink).
@MainActor
protocol PhoneLink: AnyObject {
    var onFrame: (() -> Void)? { get set }
    var surface: IOSurface? { get }
    /// `point`: 0–1 across and down the screen.
    func touch(_ point: CGPoint, _ phase: SimulatorLink.Phase, edge: UInt32)
    /// A key on a USB keyboard (usage page 7).
    func key(_ usage: UInt32, down: Bool)
    func picture() -> CGImage?
}
extension PhoneLink {
    func touch(_ point: CGPoint, _ phase: SimulatorLink.Phase) { touch(point, phase, edge: 0) }
}
extension SimulatorLink: PhoneLink {}

/// One connection to the emulator's control line (gRPC on this Mac's 127.0.0.1, with the emulator's own token). A thread
/// reads; writes go out in order on their own queue.
final class GRPCConnection: @unchecked Sendable {
    private let fd: Int32
    private let authority: String
    private let token: String?
    private let lock = NSLock()
    private let writes = DispatchQueue(label: "sparehost.android.write", qos: .userInteractive)
    private var nextStream: UInt32 = 1
    private struct Call { var buffer = Data(); var onMessage: (Data) -> Void; var onEnd: () -> Void }
    private var calls: [UInt32: Call] = [:]
    private var closed = false

    init?(port: Int, token: String?) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        authority = "127.0.0.1:\(port)"
        self.token = token
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
        guard ok else { Darwin.close(fd); return nil }
        write(GRPCWire.hello())
        Thread.detachNewThread { [self] in read() }
    }

    /// Opens a call and sends its first message. `more`: the call stays open for `send`.
    @discardableResult
    func call(_ method: String, _ message: Data?, more: Bool = false, onMessage: @escaping (Data) -> Void = { _ in }, onEnd: @escaping () -> Void = {}) -> UInt32 {
        lock.lock()
        let stream = nextStream
        nextStream += 2
        let dead = closed
        if !dead { calls[stream] = Call(onMessage: onMessage, onEnd: onEnd) }
        // Queued while the lock is held: streams must open in the order of their numbers.
        if !dead {
            var out = GRPCWire.frame(.headers, flags: GRPCWire.endHeaders, stream: stream,
                                     GRPCWire.headers(path: "/android.emulation.control.EmulatorController/\(method)", authority: authority, token: token))
            if let message { out += GRPCWire.frame(.data, flags: more ? 0 : GRPCWire.endStream, stream: stream, GRPCWire.message(message)) }
            write(out)
        }
        lock.unlock()
        if dead { onEnd() }
        return stream
    }
    func send(_ stream: UInt32, _ message: Data) { write(GRPCWire.frame(.data, stream: stream, GRPCWire.message(message))) }

    func close() {
        lock.lock(); let was = closed; closed = true; lock.unlock()
        if !was { shutdown(fd, SHUT_RDWR) }   // the reading thread ends and frees it
    }

    private func write(_ data: Data) {
        writes.async { [self] in
            lock.lock(); let dead = closed; lock.unlock()
            guard !dead else { return }
            data.withUnsafeBytes { raw in
                var done = 0
                while done < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress! + done, raw.count - done)
                    if n <= 0 { if errno == EINTR { continue }; shutdown(fd, SHUT_RDWR); return }
                    done += n
                }
            }
        }
    }

    private func readFully(_ count: Int) -> Data? {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            var done = 0
            while done < count {
                let n = Darwin.read(fd, raw.baseAddress! + done, count - done)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                done += n
            }
            return true
        }
        return ok ? data : nil
    }

    private func read() {
        while let head = readFully(9), let h = GRPCWire.header([UInt8](head)), h.length <= GRPCWire.maxFrame, let payload = readFully(h.length) {
            switch h.kind {
            case GRPCWire.Kind.settings.rawValue where h.flags & GRPCWire.ack == 0:
                write(GRPCWire.frame(.settings, flags: GRPCWire.ack, stream: 0))
            case GRPCWire.Kind.ping.rawValue where h.flags & GRPCWire.ack == 0:
                write(GRPCWire.frame(.ping, flags: GRPCWire.ack, stream: 0, payload))
            case GRPCWire.Kind.data.rawValue:
                if h.length > 0 {   // what was read is given back at once, so pictures never stop for want of room
                    write(GRPCWire.windowUpdate(stream: 0, UInt32(h.length)) + (h.flags & GRPCWire.endStream == 0 ? GRPCWire.windowUpdate(stream: h.stream, UInt32(h.length)) : Data()))
                }
                var body = payload
                if h.flags & GRPCWire.padded != 0, let pad = body.first { body = body.dropFirst().dropLast(min(Int(pad), max(0, body.count - 1))) }
                lock.lock()
                calls[h.stream]?.buffer.append(body)
                let messages = calls[h.stream].map { call -> [Data] in
                    var b = call.buffer
                    let m = GRPCWire.takeMessages(&b)
                    calls[h.stream]?.buffer = b
                    return m
                } ?? []
                let tell = calls[h.stream]?.onMessage
                lock.unlock()
                messages.forEach { tell?($0) }
                if h.flags & GRPCWire.endStream != 0 { end(h.stream) }
            case GRPCWire.Kind.headers.rawValue where h.flags & GRPCWire.endStream != 0: end(h.stream)
            case GRPCWire.Kind.reset.rawValue: end(h.stream)
            default: break
            }
        }
        lock.lock()
        closed = true
        let left = calls.values
        calls = [:]
        lock.unlock()
        writes.sync {}
        Darwin.close(fd)
        left.forEach { $0.onEnd() }
    }
    private func end(_ stream: UInt32) {
        lock.lock(); let call = calls.removeValue(forKey: stream); lock.unlock()
        call?.onEnd()
    }
}

/// The live screen, touch and keys of an Android phone, through the emulator's own control line. Pictures come through a file
/// both programs hold in memory, so nothing large is sent; each is copied into a surface the view shows.
@MainActor
final class AndroidLink: PhoneLink {
    var onFrame: (() -> Void)?
    /// The control line closed (the emulator stopped).
    var onClosed: (() -> Void)?
    /// The first picture came.
    var onLive: (() -> Void)?
    private(set) var surface: IOSurface?
    private let connection: GRPCConnection
    private let frames: Frames
    private var input: UInt32 = 0
    let pixels: (width: Int, height: Int)

    init?(port: Int, token: String?, width: Int, height: Int, shared: URL) {
        guard let c = GRPCConnection(port: port, token: token), let f = Frames(width: width, height: height, file: shared) else { return nil }
        connection = c
        frames = f
        pixels = (width, height)
        f.arrived = { [weak self] s in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                let first = self.surface == nil
                self.surface = s
                self.onFrame?()
                if first { self.onLive?() }
            } }
        }
        input = c.call("streamInputEvent", nil, more: true)
        c.call("streamScreenshot", f.request, onMessage: { f.message($0) }, onEnd: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onClosed?() } }
        })
    }

    func close() { onClosed = nil; onFrame = nil; onLive = nil; connection.close(); surface = nil }

    // MARK: Touch and keys

    private func event(_ field: Int, _ body: Data) {
        var e = GRPCWire.Message()
        e.bytes(field, body)
        connection.send(input, e.data)
    }

    func touch(_ point: CGPoint, _ phase: SimulatorLink.Phase, edge: UInt32) {
        var t = GRPCWire.Message()
        t.int(1, Int(min(1, max(0, point.x)) * Double(pixels.width - 1)))
        t.int(2, Int(min(1, max(0, point.y)) * Double(pixels.height - 1)))
        t.int(4, phase == .up ? 0 : 512)   // pressure; 0 lifts the finger
        var e = GRPCWire.Message()
        e.bytes(1, t.data)
        event(2, e.data)
    }

    func key(_ usage: UInt32, down: Bool) {
        // The Mac's Command is Android's Control: Command-C copies in the phone as it does on the Mac.
        let usage: UInt32 = usage == 0xE3 ? 0xE0 : usage == 0xE7 ? 0xE4 : usage
        var k = GRPCWire.Message()
        k.int(2, down ? 0 : 1)
        k.int(3, 0x70000 | Int(usage))
        event(1, k.data)
    }
    /// One of Android's own keys by its name in the emulator's interface: GoHome, GoBack, AppSwitch, Power.
    func named(_ key: String) async {
        for up in [0, 1] {
            var k = GRPCWire.Message()
            k.int(2, up)
            k.string(4, key)
            event(1, k.data)
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
    }
    /// Types letters, digits and signs of a US keyboard, return and tab; the emulator does the keys.
    func type(_ text: String) {
        var k = GRPCWire.Message()
        k.string(5, text)
        event(1, k.data)
    }
    /// Puts text on the phone's clipboard, for what a US keyboard doesn't have (é, emoji, Hindi).
    func setClipboard(_ text: String) async {
        var c = GRPCWire.Message()
        c.string(1, text)
        await withCheckedContinuation { done in connection.call("setClipboard", c.data, onEnd: { done.resume() }) }
    }

    /// The screen as a picture, for cards and agents.
    func picture() -> CGImage? {
        guard let surface else { return nil }
        let image = CIImage(ioSurface: surface)
        return CIContext(options: [.useSoftwareRenderer: false]).createCGImage(image, from: image.extent)
    }

    // MARK: Pictures

    /// Runs on the connection's thread: the emulator says a picture is in the shared file; it is copied into the next of three
    /// surfaces, so the one on screen is never written to.
    private final class Frames: @unchecked Sendable {
        let width: Int, height: Int
        private let memory: UnsafeMutableRawPointer
        private let size: Int
        private var ring: [IOSurface] = []
        private var next = 0
        private let path: String
        var arrived: (IOSurface) -> Void = { _ in }

        init?(width: Int, height: Int, file: URL) {
            self.width = width; self.height = height
            path = file.path
            size = width * height * 4
            unlink(path)
            let fd = open(path, O_CREAT | O_RDWR | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }
            guard ftruncate(fd, off_t(size)) == 0, let m = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), m != MAP_FAILED else { return nil }
            memory = m
        }
        deinit { munmap(memory, size); unlink(path) }

        /// ImageFormat: RGBA, this size, through the shared file.
        var request: Data {
            var transport = GRPCWire.Message()
            transport.int(1, 1)
            transport.string(2, "file://" + path)
            var f = GRPCWire.Message()
            f.int(1, 1); f.int(3, width); f.int(4, height)
            f.bytes(6, transport.data)
            return f.data
        }

        func message(_ data: Data) {
            var w = 0, h = 0
            for case let (1, .bytes(format)) in GRPCWire.fields(data) {
                for case let (field, .number(n)) in GRPCWire.fields(format) { if field == 3 { w = Int(n) } else if field == 4 { h = Int(n) } }
            }
            guard w > 0, h > 0, w * h * 4 <= size else { return }   // an empty picture: the screen is off
            guard let s = surface(w, h) else { return }
            IOSurfaceLock(s, [], nil)
            var from = vImage_Buffer(data: memory, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
            var to = vImage_Buffer(data: IOSurfaceGetBaseAddress(s), height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: IOSurfaceGetBytesPerRow(s))
            vImagePermuteChannels_ARGB8888(&from, &to, [2, 1, 0, 3], vImage_Flags(kvImageNoFlags))   // RGBA to BGRA
            IOSurfaceUnlock(s, [], nil)
            arrived(s)
        }
        private func surface(_ w: Int, _ h: Int) -> IOSurface? {
            if ring.first.map({ IOSurfaceGetWidth($0) != w || IOSurfaceGetHeight($0) != h }) ?? true {
                ring = (0..<3).compactMap { _ in
                    IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: 0x42475241 /* BGRA */])
                }
                next = 0
            }
            guard ring.count == 3 else { return nil }
            defer { next = (next + 1) % 3 }
            return ring[next]
        }
    }
}
