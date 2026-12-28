import Foundation
import XCTest
@testable import TerminalMacCore

final class KeyStrokesTests: XCTestCase {
    /// What Windows gets: QEMU's keyboard hands over one movement every 8 ms, and Windows repeats a key held for 500 ms.
    /// `sent`: when each message reaches QEMU, in milliseconds, and its movements.
    private func typed(_ sent: [(at: Int, steps: [KeyStrokes.Step])]) -> [(key: UInt8, shift: Bool)] {
        var out: [(key: UInt8, shift: Bool)] = [], shift = false, held: (key: UInt8, since: Int)?, free = 0
        for message in sent {
            for step in message.steps {
                let now = max(free, message.at)
                free = now + 8
                if step.code == KeyStrokes.shift { shift = step.down; continue }
                if step.down { out.append((step.code, shift)); held = (step.code, now) }
                else if let down = held {
                    if now - down.since >= 500 { for _ in 0...((now - down.since - 500) / 33) { out.append((down.key, shift)) } }
                    held = nil
                }
            }
        }
        return out
    }

    func testAPressIsWhole() {
        XCTAssertEqual(KeyStrokes.character(0x26, shift: false), [.init(0x26, down: true), .init(0x26, down: false)])
        XCTAssertEqual(KeyStrokes.character(0x26, shift: true),
                       [.init(0x2A, down: true), .init(0x26, down: true), .init(0x26, down: false), .init(0x2A, down: false)])
        XCTAssertEqual(KeyStrokes.chord([0x1D, 0x38, 0xD3]).map(\.code), [0x1D, 0x38, 0xD3, 0xD3, 0x38, 0x1D])
        XCTAssertEqual(KeyStrokes.chord([]).count, 0)
    }

    func testTheKeyboardKeepsUp() {
        for steps in [KeyStrokes.character(0x26, shift: false), KeyStrokes.character(0x26, shift: true)] {
            XCTAssertTrue(KeyStrokes.rest(after: steps) > UInt64(steps.count * 8))
        }
    }

    func testOneMessageForQEMU() {
        let session = RFBSession()
        session.keys(KeyStrokes.character(0x26, shift: false))
        XCTAssertEqual(session.takeOutgoing(), Data([255, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0x26, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x26]))
    }

    /// 500 characters, with this Mac stalling for longer than Windows' repeat takes, every few characters.
    func testAStallNeverRepeatsALetter() {
        var text: [(key: UInt8, shift: Bool)] = []
        for index in 0..<500 { text.append((key: UInt8(0x10 + (index / 2) % 10), shift: index % 7 == 0)) }   // every letter twice in a row
        var whole: [(at: Int, steps: [KeyStrokes.Step])] = [], apart = whole, at = 0
        for (index, character) in text.enumerated() {
            let steps = KeyStrokes.character(character.key, shift: character.shift)
            whole.append((at, steps))
            at += Int(KeyStrokes.rest(after: steps)) + (index % 9 == 0 ? 700 : 0)
        }
        let got = typed(whole)
        XCTAssertEqual(got.map(\.key), text.map(\.key))
        XCTAssertEqual(got.map(\.shift), text.map(\.shift))
        // As it was until 1.4.5, each movement by itself: a stall between down and up repeats the letter.
        at = 0
        for (index, character) in text.enumerated() {
            for step in KeyStrokes.character(character.key, shift: character.shift) {
                apart.append((at, [step]))
                at += 12 + (index % 9 == 0 ? 700 : 0)
            }
        }
        XCTAssertGreaterThan(typed(apart).count, 500)
    }
}
