import Foundation
import CoreGraphics
import Vision

/// Is the virtual Mac showing a logged-in desktop? (1.0.2.1)
///
/// Sparehost opens its companion inside the virtual Mac by typing (Spotlight, Terminal, one command). Typed at the
/// login or lock screen, those keys would land in the password box and count as wrong passwords, so it types only when
/// it is sure the desktop is there. 1.0.2 asked terminal-mac's guest helper, which only some virtual Macs have; one set
/// up in Sparehost has none, so the companion never opened there.
///
/// The sign used now is macOS's own menu bar: the app's name and its menus at the top left. A logged-in desktop has
/// it; the login and lock screens and Apple's setup screens before login don't (their top left is empty; the top right
/// holds the keyboard and power items, which is why only the left part is read). The text is read on this Mac with
/// Vision, from the picture Sparehost's window already shows; nothing is kept. Checked on 42 pictures of a test VM:
/// every desktop has it, no lock screen does. Right after login the bar takes a few seconds to appear, so callers
/// look again before giving up.
public enum DesktopCheck {
    /// The menu bar's height in points (24 on macOS 26 without a notch) plus a little room.
    public static let barPoints: CGFloat = 30
    /// The part of the width read: the app's menus, not the status items on the right or the lock screen's centred clock.
    public static let widthShare: CGFloat = 0.6
    /// How many separate words make a menu bar (the app's name and at least one menu).
    public static let wordsNeeded = 2

    /// The strip to read, in Vision's terms (0...1, origin at the bottom left), for a screen `pointsHigh` tall.
    public static func strip(pointsHigh: CGFloat) -> CGRect {
        let share = min(1, barPoints / max(pointsHigh, barPoints))
        return CGRect(x: 0, y: 1 - share, width: widthShare, height: share)
    }

    /// The menu bar's words in `image` (empty when it shows none). `scale` is the picture's pixels per point.
    public static func menuBarWords(_ image: CGImage, scale: CGFloat = 1) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        if #available(macOS 13, *) { request.automaticallyDetectsLanguage = true }   // menus in any language
        request.regionOfInterest = strip(pointsHigh: CGFloat(image.height) / max(scale, 1))
        do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return [] }
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Every line of text in `image` (for window titles: Terminal's reads "… — login — …" while its shell starts),
    /// with the pieces that sit side by side on one line joined (`lines`).
    public static func allText(_ image: CGImage) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.01   // Terminal's text on a 1x screen is about 1/70 of its height
        do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return [] }
        return lines((request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { TextPiece(text: $0.string, box: observation.boundingBox) }
        }, aspect: CGFloat(image.width) / CGFloat(max(image.height, 1)))
    }

    /// A piece of text read from the screen, and where: `box` in parts of the picture, from its bottom left.
    public struct TextPiece {
        public let text: String
        public let box: CGRect
        public init(text: String, box: CGRect) { self.text = text; self.box = box }
    }

    /// Joins the pieces that sit side by side on one line, left to right. Text recognition can read a shell prompt and
    /// the command typed after it as two pieces ("me@Mac ~ %" and "open -g …", in a virtual Mac on 2026-12-12), and
    /// the prompt check needs them as one line. Pieces join when they share a line and the gap between them is under
    /// eight letters' height (a dropped "~ % open" is about six), so text from a window further along stays apart.
    /// `aspect` is the picture's width over its height (boxes are in parts of each).
    public static func lines(_ pieces: [TextPiece], aspect: CGFloat = 1.6) -> [String] {
        var rows: [[TextPiece]] = []
        for piece in pieces.sorted(by: { $0.box.midY > $1.box.midY }) {
            if let index = rows.firstIndex(where: { row in
                abs(row[0].box.midY - piece.box.midY) < min(row[0].box.height, piece.box.height) / 2
            }) {
                rows[index].append(piece)
            } else {
                rows.append([piece])
            }
        }
        var result: [String] = []
        for row in rows {
            var line: TextPiece?
            for piece in row.sorted(by: { $0.box.minX < $1.box.minX }) {
                if let current = line, (piece.box.minX - current.box.maxX) * aspect < 8 * max(current.box.height, piece.box.height) {
                    line = TextPiece(text: current.text + " " + piece.text, box: current.box.union(piece.box))
                } else {
                    if let current = line { result.append(current.text) }
                    line = piece
                }
            }
            if let current = line { result.append(current.text) }
        }
        return result
    }

    /// True while a Terminal window's shell is still starting: its title names the `login` process, as in
    /// "Terminal — login — 120×30". Text typed then can be lost.
    public static func shellStarting(_ lines: [String]) -> Bool {
        lines.contains { $0.range(of: #"[—–-]\s*login\s*[—–-]"#, options: .regularExpression) != nil }
    }

    /// The front app's name from the menu bar's words: the first word that starts with a letter (the Apple menu's
    /// logo is sometimes read as a stray mark in front of it, as in "$* Chrome").
    public static func frontApp(_ words: [String]) -> String? {
        for line in words {
            for word in line.split(whereSeparator: { $0 == " " }) {
                let token = String(word)
                if token.count >= 2, token.first?.isLetter == true { return token }
            }
        }
        return nil
    }

    /// A 64×40 grey copy of `image`, to tell whether the screen is still moving (`difference`).
    public static func thumbnail(_ image: CGImage) -> [UInt8] {
        let width = 64, height = 40
        var pixels = [UInt8](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    /// How different two thumbnails are, from 0 (the same) to 1.
    public static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var total = 0
        for index in a.indices { total += abs(Int(a[index]) - Int(b[index])) }
        return Double(total) / Double(a.count * 255)
    }

    /// The screen counts as still below this: a blinking cursor or the clock's minute changing stays under it, a
    /// window opening or moving doesn't.
    public static let stillBelow = 0.004

    /// True when the typed command `open -g "<path ending in marker>" …` sits on a line after a shell prompt: the keys
    /// went into a Terminal window, not an address bar, a search field or a web page. It's found by `marker` (the app's
    /// name: text recognition reads it reliably). Text recognition can drop the small bits ("~ % open" was read as
    /// nothing on a virtual Mac on 2026-12-12, leaving "vm2@VM2s-Virtual-Machine" and `-g "/Volumes/…"`), so the
    /// prompt counts when what's before the command ends in %, $, # or >, or its last word names user@host, as
    /// macOS's own prompt does ("me@Mac ~ %").
    public static func typedAfterPrompt(_ lines: [String], marker: String) -> Bool {
        lines.contains { line in
            guard let markerAt = line.range(of: marker)?.lowerBound else { return false }
            let head = line[..<markerAt]
            let starts = ["open ", "-g ", "—g ", "–g ", "\"/", "/Volumes"].compactMap { head.range(of: $0)?.lowerBound }
            guard let start = starts.min() else { return false }
            let before = head[..<start].trimmingCharacters(in: .whitespaces)
            guard before.count >= 2, let last = before.last else { return false }
            if "%$#>".contains(last) { return true }
            let lastWord = before.split(separator: " ").last ?? ""
            return lastWord.contains("@") && lastWord.count >= 3
        }
    }

    /// True when `words`, read from the menu bar's strip, look like a menu bar.
    public static func isMenuBar(_ words: [String]) -> Bool { words.count >= wordsNeeded }

    public static func showsDesktop(_ image: CGImage, scale: CGFloat = 1) -> Bool { isMenuBar(menuBarWords(image, scale: scale)) }
}
