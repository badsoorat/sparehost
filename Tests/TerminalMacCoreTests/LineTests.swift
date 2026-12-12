import XCTest
import Foundation
import Darwin
@testable import TerminalMacCore

/// The direct line Sync clipboard uses since 1.0.2 (Line.swift), over a socket pair instead of Apple's virtio socket.
final class LineTests: XCTestCase {
    private func pair() -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        return (fds[0], fds[1])
    }

    /// Messages are handed over on this queue (the test runner holds the main one); results are read on it too.
    private let queue = DispatchQueue(label: "line-tests")

    /// Waits until `done` (checked on `queue`) or 5 seconds.
    private func wait(_ done: () -> Bool) {
        let end = Date().addingTimeInterval(5)
        while !queue.sync(execute: done) && Date() < end { Thread.sleep(forTimeInterval: 0.01) }
    }

    func testAFrameIsItsLengthThenTheMessage() {
        let frame = Line.frame(["t": "ping"])!
        XCTAssertEqual(Line.length(frame.prefix(4)), frame.count - 4)
        XCTAssertEqual(Line.message(frame.dropFirst(4))?["t"] as? String, "ping")
    }

    func testEveryCopyArrivesInOrderNotJustTheFirst() {
        // 1.0.1's bug: only the first copy crossed. Ten different copies must all arrive, in order.
        let (a, b) = pair()
        var received: [String] = []
        let sender = Line(fd: a, queue: queue, onMessage: { _ in }, onClose: {})
        let receiver = Line(fd: b, queue: queue, onMessage: { message in
            if let items = message["items"] as? [[String: Data]], let text = items.first?["public.utf8-plain-text"] {
                received.append(String(decoding: text, as: UTF8.self))
            }
        }, onClose: {})
        for i in 1...10 { sender.send(["t": "clip", "items": [["public.utf8-plain-text": Data("copy \(i)".utf8)]]]) }
        wait { received.count == 10 }
        XCTAssertEqual(queue.sync { received }, (1...10).map { "copy \($0)" })
        sender.close(); receiver.close()
    }

    func testBothWays() {
        let (a, b) = pair()
        var atA: [String] = [], atB: [String] = []
        let left = Line(fd: a, queue: queue, onMessage: { atA.append($0["t"] as? String ?? "") }, onClose: {})
        let right = Line(fd: b, queue: queue, onMessage: { atB.append($0["t"] as? String ?? "") }, onClose: {})
        left.send(["t": "hello", "build": 7])
        right.send(["t": "state", "on": true])
        wait { atA.count == 1 && atB.count == 1 }
        XCTAssertEqual(queue.sync { atA }, ["state"])
        XCTAssertEqual(queue.sync { atB }, ["hello"])
        left.close(); right.close()
    }

    func testClosingOneSideTellsTheOther() {
        let (a, b) = pair()
        var closed = false
        let left = Line(fd: a, queue: queue, onMessage: { _ in }, onClose: {})
        let right = Line(fd: b, queue: queue, onMessage: { _ in }, onClose: { closed = true })
        left.close()
        wait { closed }
        XCTAssertTrue(queue.sync { closed })
        XCTAssertFalse(right.isOpen)
    }

    func testAnImpossibleLengthClosesTheLine() {
        let (a, b) = pair()
        var closed = false
        let right = Line(fd: b, queue: queue, onMessage: { _ in }, onClose: { closed = true })
        var huge = UInt32.max.bigEndian
        _ = Darwin.write(a, &huge, 4)
        wait { closed }
        XCTAssertTrue(queue.sync { closed })
        XCTAssertFalse(right.isOpen)
        Darwin.close(a)
    }
}
