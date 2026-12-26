import AppKit
import Darwin
import TerminalMacCore
import ClipboardSync

/// Sync clipboard with an Android phone (1.4.2): text and links, both ways, through the emulator's own clipboard call, so
/// nothing is added to the phone. It plays the part Sparehost Companion plays inside a virtual Mac: ClipboardSync talks to it
/// over two joined sockets in the same messages, and the toggle, the menus and the settings are the ones every machine has.
/// While sync is off, nothing on the phone's clipboard is read.
@MainActor
final class AndroidClipboard {
    let sync: ClipboardSync
    private let port: Int
    private let token: String?
    private let log: (String) -> Void
    private var line: Line?
    private var timer: Timer?
    /// The control line of its own that tells what is copied on the phone; there only while sync is on.
    private var connection: GRPCConnection?
    private var on = false
    /// What the phone's clipboard held when sync was turned on: that stays there. Nil: not asked yet.
    private var held: String?
    /// The text last sent to the phone or copied on it.
    private var known: String?
    /// Nothing has come on this connection yet: the emulator starts with what is there now, unless that is empty.
    private var first = true

    init?(port: Int, token: String?, log: @escaping (String) -> Void) {
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { return nil }
        ends.forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }
        self.port = port
        self.token = token
        self.log = log
        sync = ClipboardSync(side: .host, log: log)
        sync.kinds = AndroidEmulator.clipboardKinds
        sync.otherName = "Android"
        // A copy waits until the phone can take it, and silence never closes the line.
        sync.forgetful = true
        line = Line(fd: ends[1], onMessage: { [weak self] message in MainActor.assumeIsolated { self?.receive(message) } }, onClose: {})
        sync.attach(fd: ends[0])
        sync.run()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        on = false
        connection?.close(); connection = nil
        sync.setOn(false); sync.stop()
        line?.close(); line = nil
    }

    /// Puts a text on the phone's clipboard, for Sync clipboard and for typing what a US keyboard doesn't have (é, emoji,
    /// Hindi). It never comes back as a copy made on the phone.
    func put(_ text: String) async {
        known = text
        guard let c = connection ?? GRPCConnection(port: port, token: token) else { return }
        var clip = GRPCWire.Message()
        clip.string(1, text)
        await withCheckedContinuation { done in c.call("setClipboard", clip.data, onEnd: { done.resume() }) }
        if c !== connection { c.close() }
    }

    private func receive(_ message: [String: Any]) {
        switch message["t"] as? String {
        case "state":
            on = message["on"] as? Bool ?? false
            held = nil
            known = nil
            connection?.close(); connection = nil
            tick()
        case "clip":
            guard on, let text = AndroidEmulator.clipboardText(message["items"] as? [[String: Data]] ?? []) else { return }
            guard text.utf16.count <= AndroidEmulator.clipboardLimit else { return log("clipboard: that text is too long for Android's clipboard") }
            Task { @MainActor in await put(text) }
        case "files": log("clipboard: copied files don't go to an Android phone; text and links do")
        default: break
        }
    }

    /// Every second: listens to the phone, again if the line broke, and says it is there.
    private func tick() {
        guard on else { return }
        if connection == nil { listen() }
        if connection != nil { line?.send(["t": "ping"]) }
    }

    private func listen() {
        guard let c = GRPCConnection(port: port, token: token) else { return }
        connection = c
        first = true
        guard held == nil else { return follow(c) }   // the line broke: a copy made since then is a new one
        let answer = Answer()
        c.call("getClipboard", Data(), onMessage: { answer.text = AndroidEmulator.clipboardText(message: $0) }, onEnd: { [weak self, weak c] in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, let c, self.connection === c else { return }
                self.held = answer.text
                self.follow(c)
            } }
        })
    }
    /// Written and then read by the connection's own thread before the main one looks.
    private final class Answer: @unchecked Sendable { var text = "" }

    private func follow(_ c: GRPCConnection) {
        c.call("streamClipboard", Data(), onMessage: { [weak self, weak c] data in
            let text = AndroidEmulator.clipboardText(message: data)
            DispatchQueue.main.async { MainActor.assumeIsolated { if let self, let c, self.connection === c { self.copied(text) } } }
        }, onEnd: { [weak self, weak c] in
            DispatchQueue.main.async { MainActor.assumeIsolated { if let self, self.connection === c { self.connection = nil } } }
        })
    }

    /// The emulator says what was copied on the phone; what this connection put there itself, it leaves out.
    private func copied(_ text: String) {
        let old = first && (text == held || text == known)
        first = false
        guard !text.isEmpty, !old else { return }   // empty: Android clears it an hour after a copy
        known = text
        line?.send(["t": "clip", "items": [[AndroidEmulator.plainText: Data(text.utf8)]]])
    }
}
