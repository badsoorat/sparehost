import Foundation

/// Keys pressed for an agent in a Windows machine, as whole presses: a key goes down and up in one message to QEMU, whose
/// keyboard then hands Windows one movement every 8 ms. Windows repeats a key that stays down for about half a second, so
/// nothing on this Mac (a busy main thread, a stretched sleep) may come between a key's down and its up.
public enum KeyStrokes {
    public struct Step: Equatable {
        public let code: UInt8, down: Bool
        public init(_ code: UInt8, down: Bool) { self.code = code; self.down = down }
    }
    public static let shift: UInt8 = 0x2A

    /// One typed character, Shift included.
    public static func character(_ key: UInt8, shift: Bool) -> [Step] { chord(shift ? [Self.shift, key] : [key]) }

    /// Keys pressed together: down in order, up in the opposite order.
    public static func chord(_ codes: [UInt8]) -> [Step] {
        codes.map { Step($0, down: true) } + codes.reversed().map { Step($0, down: false) }
    }

    /// The rest after a press, in milliseconds: longer than the keyboard takes to hand it over, so its queue never fills.
    public static func rest(after steps: [Step], each: UInt64 = 12) -> UInt64 { UInt64(steps.count) * each }
}

extension RFBSession {
    /// Several key movements as one run of bytes.
    public func keys(_ steps: [KeyStrokes.Step]) { for step in steps { key(step.code, down: step.down) } }
}
