import Foundation

/// The virtual machine's screen over QEMU's VNC socket: the protocol (RFB 3.8) as bytes in, bytes out, with no socket of its
/// own, so it can be tested. Asks for plain pixels (the socket is on this Mac, so nothing needs squeezing), size changes, the
/// mouse pointer's shape, and QEMU's own key message, which carries a key's place and not its letter.
public final class RFBSession {
    public struct Cursor: Equatable {
        public let width: Int, height: Int, hotX: Int, hotY: Int
        /// Blue, green, red, alpha for each pixel.
        public let pixels: [UInt8]
        public init(width: Int, height: Int, hotX: Int, hotY: Int, pixels: [UInt8]) {
            self.width = width; self.height = height; self.hotX = hotX; self.hotY = hotY; self.pixels = pixels
        }
    }
    public enum Event: Equatable {
        /// Connected: the screen's size is known and the first picture is asked for.
        case ready
        case resized
        /// One whole update has arrived. True when it changed pixels.
        case updated(Bool)
        case cursor(Cursor)
        case failed(String)
    }

    public private(set) var width = 0
    public private(set) var height = 0
    /// Blue, green, red, unused for each pixel, row by row from the top.
    public private(set) var pixels: [UInt8] = []
    public private(set) var hasExtendedKeys = false
    /// Bytes to send; the owner takes them with takeOutgoing().
    private var outgoing = Data()

    private enum Step {
        case version, securityCount, securityTypes(Int), securityResult, failureLength, failureText
        case serverInit, name
        case message, update, rect, raw(x: Int, y: Int, width: Int, height: Int, done: Int), cursor(x: Int, y: Int, width: Int, height: Int)
        case colours, cutText, skip
        case dead
    }
    private var step = Step.version
    private var need = 12
    private var buffer: [UInt8] = []
    private var rects = 0
    private var changed = false
    static let largest = 16384

    public init() {}

    public func takeOutgoing() -> Data { defer { outgoing = Data() }; return outgoing }

    // MARK: What Sparehost sends

    /// Asks for what changed, or for everything.
    public func requestUpdate(everything: Bool = false) {
        outgoing += [3, everything ? 0 : 1]
        put16(0); put16(0); put16(width); put16(height)
    }
    /// `buttons`: 1 left, 2 middle, 4 right, 8 wheel up, 16 wheel down.
    public func pointer(x: Int, y: Int, buttons: UInt8) {
        outgoing += [5, buttons]
        put16(min(max(x, 0), max(width - 1, 0))); put16(min(max(y, 0), max(height - 1, 0)))
    }
    /// A key by its place (PCKeys).
    public func key(_ code: UInt8, down: Bool) {
        outgoing += [255, 0]; put16(down ? 1 : 0); put32(0); put32(UInt32(code))
    }
    /// QEMU looks at the screen ever more rarely while it stays still, down to every 3 seconds; any message like this one (an
    /// empty clipboard, which goes nowhere) makes it look 30 times a second again.
    public func stayQuick() { outgoing += [6, 0, 0, 0, 0, 0, 0, 0] }

    private func put16(_ value: Int) { outgoing += [UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)] }
    private func put32(_ value: UInt32) { outgoing += [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)] }

    // MARK: What QEMU sends

    public func receive(_ data: Data) -> [Event] {
        var events: [Event] = []
        data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            var at = 0
            while at < input.count {
                switch step {
                case .dead: return
                case .raw(let x, let y, let w, let h, let done):
                    // Straight into the picture, however the rows are cut up.
                    let total = w * h * 4, row = w * 4
                    var done = done
                    while done < total, at < input.count {
                        let inRow = done % row, count = min(row - inRow, input.count - at)
                        let start = ((y + done / row) * width + x) * 4 + inRow
                        pixels.withUnsafeMutableBytes { $0.baseAddress!.advanced(by: start).copyMemory(from: input.baseAddress!.advanced(by: at), byteCount: count) }
                        done += count; at += count
                    }
                    if done == total { changed = true; nextRect(&events) } else { step = .raw(x: x, y: y, width: w, height: h, done: done) }
                case .skip:
                    let count = min(need, input.count - at)
                    at += count; need -= count
                    if need == 0 { expect(.message, 1) }
                default:
                    let count = min(need - buffer.count, input.count - at)
                    buffer.append(contentsOf: input[at..<(at + count)])
                    at += count
                    if buffer.count == need {
                        let piece = buffer
                        buffer.removeAll(keepingCapacity: true)
                        handle(piece, &events)
                    }
                }
            }
        }
        return events
    }

    private func expect(_ next: Step, _ count: Int) { step = next; need = count }
    private func fail(_ message: String, _ events: inout [Event]) { step = .dead; events.append(.failed(message)) }
    private func u16(_ b: [UInt8], _ at: Int) -> Int { Int(b[at]) << 8 | Int(b[at + 1]) }
    private func u32(_ b: [UInt8], _ at: Int) -> Int { u16(b, at) << 16 | u16(b, at + 2) }

    private func handle(_ b: [UInt8], _ events: inout [Event]) {
        switch step {
        case .version:
            guard b.starts(with: Array("RFB 003.".utf8)) else { return fail("QEMU's screen didn't answer as expected", &events) }
            outgoing += Data("RFB 003.008\n".utf8)
            expect(.securityCount, 1)
        case .securityCount:
            b[0] == 0 ? expect(.failureLength, 4) : expect(.securityTypes(Int(b[0])), Int(b[0]))
        case .securityTypes:
            guard b.contains(1) else { return fail("QEMU's screen asks for a password", &events) }
            outgoing += [1]
            expect(.securityResult, 4)
        case .securityResult:
            guard u32(b, 0) == 0 else { return expect(.failureLength, 4) }
            outgoing += [1]   // shared
            expect(.serverInit, 24)
        case .failureLength:
            let count = min(u32(b, 0), 4096)
            count == 0 ? fail("QEMU's screen refused", &events) : expect(.failureText, count)
        case .failureText:
            fail("QEMU's screen refused: \(String(decoding: b, as: UTF8.self))", &events)
        case .serverInit:
            guard resize(u16(b, 0), u16(b, 2)) else { return fail("The screen's size makes no sense", &events) }
            let count = u32(b, 20)
            guard count <= 4096 else { return fail("QEMU's screen didn't answer as expected", &events) }
            count == 0 ? begin(&events) : expect(.name, count)
        case .name: begin(&events)
        case .message:
            switch b[0] {
            case 0: expect(.update, 3)
            case 1: expect(.colours, 5)
            case 2: expect(.message, 1)   // bell
            case 3: expect(.cutText, 7)
            default: fail("QEMU's screen sent something unknown (\(b[0]))", &events)
            }
        case .update:
            rects = u16(b, 1); changed = false
            if rects == 0 { events.append(.updated(false)); expect(.message, 1) } else { expect(.rect, 12) }
        case .rect: rectangle(b, &events)
        case .cursor(let x, let y, let w, let h):
            var shape = [UInt8](repeating: 0, count: w * h * 4)
            let stride = (w + 7) / 8
            for row in 0..<h { for column in 0..<w where b[w * h * 4 + row * stride + column / 8] & (0x80 >> UInt8(column % 8)) != 0 {
                let i = (row * w + column) * 4
                shape[i] = b[i]; shape[i + 1] = b[i + 1]; shape[i + 2] = b[i + 2]; shape[i + 3] = 255
            } }
            events.append(.cursor(Cursor(width: w, height: h, hotX: x, hotY: y, pixels: shape)))
            nextRect(&events)
        case .colours: let count = u16(b, 3) * 6; count == 0 ? expect(.message, 1) : expect(.skip, count)
        case .cutText: let count = u32(b, 3); count == 0 ? expect(.message, 1) : expect(.skip, count)
        case .raw, .skip, .dead: break
        }
    }

    private func begin(_ events: inout [Event]) {
        // 32 bits a pixel, little-endian, red 16, green 8, blue 0: what macOS draws fastest.
        outgoing += [0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0]
        let kinds: [Int32] = [0, -223, -239, -257, -258]   // plain pixels; size; pointer shape; pointer kind; key places
        outgoing += [2, 0]; put16(kinds.count)
        kinds.forEach { put32(UInt32(bitPattern: $0)) }
        requestUpdate(everything: true)
        events.append(.ready)
        expect(.message, 1)
    }

    private func rectangle(_ b: [UInt8], _ events: inout [Event]) {
        let x = u16(b, 0), y = u16(b, 2), w = u16(b, 4), h = u16(b, 6)
        switch Int32(bitPattern: UInt32(u32(b, 8))) {
        case 0:
            guard x + w <= width, y + h <= height else { return fail("QEMU's screen drew outside itself", &events) }
            if w * h == 0 { nextRect(&events) } else { step = .raw(x: x, y: y, width: w, height: h, done: 0) }
        case -223:
            guard resize(w, h) else { return fail("The screen's size makes no sense", &events) }
            events.append(.resized)
            nextRect(&events)
        case -239:
            guard w <= 512, h <= 512 else { return fail("QEMU's pointer is too large", &events) }
            if w * h == 0 { events.append(.cursor(Cursor(width: 0, height: 0, hotX: 0, hotY: 0, pixels: []))); nextRect(&events) }
            else { expect(.cursor(x: x, y: y, width: w, height: h), w * h * 4 + (w + 7) / 8 * h) }
        case -257: nextRect(&events)
        case -258: hasExtendedKeys = true; nextRect(&events)
        case let other: fail("QEMU's screen used a format Sparehost didn't ask for (\(other))", &events)
        }
    }

    private func nextRect(_ events: inout [Event]) {
        rects -= 1
        if rects > 0 { expect(.rect, 12) } else { events.append(.updated(changed)); expect(.message, 1) }
    }

    private func resize(_ w: Int, _ h: Int) -> Bool {
        guard w > 0, h > 0, w <= Self.largest, h <= Self.largest else { return false }
        width = w; height = h
        pixels = [UInt8](repeating: 0, count: w * h * 4)
        return true
    }
}
