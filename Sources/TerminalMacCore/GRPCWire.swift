import Foundation

/// The little of gRPC that Android's emulator needs (its screen, touch and keys): HTTP/2 frames without TLS to this Mac's own
/// 127.0.0.1, and Google's message format (protobuf). Written here because Apple's URLSession speaks HTTP/2 only over TLS, and a
/// whole gRPC library would be larger than Sparehost. Plain logic only; AndroidLink holds the connection.
public enum GRPCWire {
    // MARK: HTTP/2

    public enum Kind: UInt8 { case data = 0, headers = 1, reset = 3, settings = 4, ping = 6, goAway = 7, window = 8, continuation = 9 }
    public static let endStream: UInt8 = 0x1, ack: UInt8 = 0x1, endHeaders: UInt8 = 0x4, padded: UInt8 = 0x8
    /// The most one frame may carry, as Sparehost asks for: whole pictures arrive in few pieces.
    public static let maxFrame = 4 * 1024 * 1024

    public struct Frame: Equatable {
        public var kind: UInt8, flags: UInt8, stream: UInt32, payload: Data
        public init(kind: UInt8, flags: UInt8, stream: UInt32, payload: Data) { self.kind = kind; self.flags = flags; self.stream = stream; self.payload = payload }
    }

    public static func frame(_ kind: Kind, flags: UInt8 = 0, stream: UInt32, _ payload: Data = Data()) -> Data {
        var out = Data(capacity: 9 + payload.count)
        let n = payload.count
        out.append(contentsOf: [UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF), kind.rawValue, flags])
        out.append(be32(stream & 0x7FFF_FFFF))
        out.append(payload)
        return out
    }

    /// A frame's first nine bytes: (length, kind, flags, stream).
    public static func header(_ b: [UInt8]) -> (length: Int, kind: UInt8, flags: UInt8, stream: UInt32)? {
        guard b.count == 9 else { return nil }
        let stream = (UInt32(b[5]) << 24 | UInt32(b[6]) << 16 | UInt32(b[7]) << 8 | UInt32(b[8])) & 0x7FFF_FFFF
        return (Int(b[0]) << 16 | Int(b[1]) << 8 | Int(b[2]), b[3], b[4], stream)
    }

    /// What a client says first: no header compression table, large frames, and room for a stream of pictures.
    public static func hello() -> Data {
        var settings = Data()
        for (id, value) in [(UInt16(1), UInt32(0)), (2, 0), (4, 0x7FFF_FFFF), (5, UInt32(maxFrame))] {
            settings.append(contentsOf: [UInt8(id >> 8), UInt8(id & 0xFF)])
            settings.append(be32(value))
        }
        return Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8) + frame(.settings, stream: 0, settings) + windowUpdate(stream: 0, 0x3FFF_FFFF)
    }

    public static func windowUpdate(stream: UInt32, _ bytes: UInt32) -> Data { frame(.window, stream: stream, be32(bytes & 0x7FFF_FFFF)) }

    /// The headers that open one call, each written out in full (HPACK literals, never indexed).
    public static func headers(path: String, authority: String, token: String?) -> Data {
        var list = [(":method", "POST"), (":scheme", "http"), (":path", path), (":authority", authority),
                    ("content-type", "application/grpc"), ("te", "trailers"), ("user-agent", "sparehost")]
        if let token { list.append(("authorization", "Bearer \(token)")) }
        var out = Data()
        for (name, value) in list {
            out.append(0x10)
            out.append(string(name)); out.append(string(value))
        }
        return out
    }
    private static func string(_ s: String) -> Data {
        let bytes = Data(s.utf8)
        var out = Data()
        // An HPACK number with a 7-bit first part (the top bit, Huffman, stays 0).
        if bytes.count < 127 { out.append(UInt8(bytes.count)) } else {
            out.append(127)
            var rest = bytes.count - 127
            while rest >= 128 { out.append(UInt8(rest % 128 + 128)); rest /= 128 }
            out.append(UInt8(rest))
        }
        return out + bytes
    }

    /// A gRPC message: not compressed, its length, its bytes.
    public static func message(_ body: Data) -> Data { Data([0]) + be32(UInt32(body.count)) + body }

    /// Takes whole messages off the front of what has arrived on a stream.
    public static func takeMessages(_ buffer: inout Data) -> [Data] {
        var out: [Data] = []
        while buffer.count >= 5 {
            let s = buffer.startIndex
            let n = Int(buffer[s + 1]) << 24 | Int(buffer[s + 2]) << 16 | Int(buffer[s + 3]) << 8 | Int(buffer[s + 4])
            guard buffer.count >= 5 + n else { break }
            out.append(buffer.subdata(in: (s + 5)..<(s + 5 + n)))
            buffer = buffer.subdata(in: (s + 5 + n)..<buffer.endIndex)
        }
        return out
    }

    public static func be32(_ v: UInt32) -> Data { Data([UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }

    // MARK: Protobuf

    public struct Message {
        public private(set) var data = Data()
        public init() {}
        private mutating func varint(_ v: UInt64) {
            var v = v
            while v >= 0x80 { data.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
            data.append(UInt8(v))
        }
        /// A number; 0 is the default and is left out, as protobuf does.
        public mutating func int(_ field: Int, _ value: Int) {
            guard value != 0 else { return }
            varint(UInt64(field) << 3); varint(UInt64(bitPattern: Int64(value)))
        }
        public mutating func string(_ field: Int, _ value: String) { if !value.isEmpty { bytes(field, Data(value.utf8)) } }
        /// Bytes, a text or a message inside this one.
        public mutating func bytes(_ field: Int, _ value: Data) { varint(UInt64(field) << 3 | 2); varint(UInt64(value.count)); data.append(value) }
    }

    public enum Field: Equatable { case number(UInt64), bytes(Data) }
    /// Every field of a message in order; stops at anything malformed.
    public static func fields(_ data: Data) -> [(Int, Field)] {
        var out: [(Int, Field)] = [], i = data.startIndex
        func varint() -> UInt64? {
            var v: UInt64 = 0, shift: UInt64 = 0
            while i < data.endIndex, shift < 64 {
                let b = data[i]; i += 1
                v |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { return v }
                shift += 7
            }
            return nil
        }
        while i < data.endIndex, let key = varint() {
            let field = Int(key >> 3)
            switch key & 7 {
            case 0: guard let v = varint() else { return out }; out.append((field, .number(v)))
            case 1: guard data.endIndex - i >= 8 else { return out }; i += 8
            case 2:
                guard let n = varint(), n <= UInt64(data.endIndex - i) else { return out }
                out.append((field, .bytes(data.subdata(in: i..<(i + Int(n)))))); i += Int(n)
            case 5: guard data.endIndex - i >= 4 else { return out }; i += 4
            default: return out
            }
        }
        return out
    }
}
