import Foundation
import XCTest
import CoreGraphics
import CoreText
@testable import TerminalMacCore

final class DesktopCheckTests: XCTestCase {
    /// A 1280×800 screen picture (1 pixel per point) with text drawn where macOS puts it. `top` is from the top edge.
    private func screen(_ texts: [(String, x: CGFloat, top: CGFloat, size: CGFloat)]) -> CGImage {
        let width = 1280, height = 800
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.55, green: 0.75, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (text, x, top, size) in texts {
            let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
            let attributes: [NSAttributedString.Key: Any] = [kCTFontAttributeName as NSAttributedString.Key: font,
                              kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 0, alpha: 1)]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            context.textPosition = CGPoint(x: x, y: CGFloat(height) - top - size)
            CTLineDraw(line, context)
        }
        return context.makeImage()!
    }

    func testTheStripIsTheMenuBarAtTheTopLeft() {
        let strip = DesktopCheck.strip(pointsHigh: 800)
        XCTAssertEqual(strip.minX, 0)
        XCTAssertEqual(strip.width, 0.6)
        XCTAssertTrue(abs(strip.maxY - 1) < 0.0001)
        XCTAssertTrue(abs(strip.height - 30.0 / 800) < 0.0001)
        // A tall screen still reads only the bar, not the lock screen's date under it.
        XCTAssertTrue(abs(DesktopCheck.strip(pointsHigh: 1600).height - 30.0 / 1600) < 0.0001)
    }

    func testAMenuBarNeedsTheAppAndAMenu() {
        XCTAssertTrue(DesktopCheck.isMenuBar(["Finder", "File"]))
        XCTAssertTrue(DesktopCheck.isMenuBar(["Terminal", "Shell", "Edit", "View", "Window", "Help"]))
        XCTAssertFalse(DesktopCheck.isMenuBar([]))
        XCTAssertFalse(DesktopCheck.isMenuBar(["Finder"]))
    }

    func testATerminalWindowWhoseShellIsStillStarting() {
        // Read from a test VM on 2026-12-12: Terminal had just opened, and its new window's shell wasn't up yet.
        XCTAssertTrue(DesktopCheck.shellStarting(["Terminal", "Terminal — login — 120×30", "Restore pages?"]))
        XCTAssertTrue(DesktopCheck.shellStarting(["Terminal - login - 120×30"]))
        XCTAssertFalse(DesktopCheck.shellStarting(["vm2 — -zsh — 120×30", "Last login: Sat Dec 12 12:15:44 on console"]))
        XCTAssertFalse(DesktopCheck.shellStarting(["Log in • Instagram"]))
    }

    func testTheFrontAppIsTheMenuBarsFirstWord() {
        // Read from a test VM on 2026-12-12.
        XCTAssertEqual(DesktopCheck.frontApp(["Terminal", "Shell", "Edit", "View"]), "Terminal")
        XCTAssertEqual(DesktopCheck.frontApp(["$* Chrome", "File", "Edit View"]), "Chrome")
        XCTAssertEqual(DesktopCheck.frontApp(["*", "Finder", "File"]), "Finder")
        XCTAssertNil(DesktopCheck.frontApp([]))
    }

    func testTheCommandMustFollowAShellPrompt() {
        let marker = "Sparehost Companion.app"
        let path = "\"/Volumes/My Shared Files/tools/Sparehost Companion.app\""
        // In Terminal, as read on 2026-12-12, including the reading that dropped "~ % open".
        XCTAssertTrue(DesktopCheck.typedAfterPrompt(["vm2@VM2s-Virtual-Machine ~ % open -g \(path) --args --from-sparehost"], marker: marker))
        XCTAssertTrue(DesktopCheck.typedAfterPrompt(["vm2@VM2s-Virtual-Machine -g \(path) -args -from-sparehost"], marker: marker))
        XCTAssertTrue(DesktopCheck.typedAfterPrompt(["vm2@VM2s-Virtual-Machine ~ % open —g \(path) —-args"], marker: marker))
        XCTAssertTrue(DesktopCheck.typedAfterPrompt(["Mac:~ me$ open -g \(path)"], marker: marker))
        // Elsewhere: Chrome's address bar (its icon read as "G"), its search page, a bare field, nothing typed.
        XCTAssertFalse(DesktopCheck.typedAfterPrompt(["G open -g \(path) --args"], marker: marker))
        XCTAssertFalse(DesktopCheck.typedAfterPrompt(["G open -g \"Nolumes/My Shared X"], marker: marker))
        XCTAssertFalse(DesktopCheck.typedAfterPrompt(["No results found for open -g \(path) --args"], marker: marker))
        XCTAssertFalse(DesktopCheck.typedAfterPrompt(["google.com/search?q=open+-g+\"%2FVolumes%2FMy+Shared+Files%2Ftools%2FSparehost+Companion.app\""], marker: marker))
        XCTAssertFalse(DesktopCheck.typedAfterPrompt(["open -g \(path)"], marker: marker))
        XCTAssertFalse(DesktopCheck.typedAfterPrompt(["vm2@VM2s-Virtual-Machine ~ %"], marker: marker))
    }

    func testAPromptAndTheCommandReadAsTwoPiecesMakeOneLine() {
        // As read from a virtual Mac on 2026-12-12: Terminal's prompt and the typed command came back as two pieces,
        // so 1.0.2.1 didn't press Return. Boxes in parts of a 1280×800 picture, from the bottom left.
        let prompt = DesktopCheck.TextPiece(text: "vm2@VM2s-Virtual-Machine ~ %", box: CGRect(x: 0.066, y: 0.822, width: 0.15, height: 0.016))
        let command = DesktopCheck.TextPiece(text: "open -g \"/Volumes/My Shared Files/tools/Sparehost Companion.app\" --args --from-sparehost",
                                             box: CGRect(x: 0.222, y: 0.823, width: 0.42, height: 0.015))
        let farAway = DesktopCheck.TextPiece(text: "Sign in", box: CGRect(x: 0.88, y: 0.822, width: 0.05, height: 0.016))
        let title = DesktopCheck.TextPiece(text: "vm2 — -zsh — 120×30", box: CGRect(x: 0.2, y: 0.9, width: 0.12, height: 0.016))
        let lines = DesktopCheck.lines([command, farAway, title, prompt])
        XCTAssertEqual(lines.first, "vm2 — -zsh — 120×30")
        XCTAssertTrue(lines.contains("vm2@VM2s-Virtual-Machine ~ % open -g \"/Volumes/My Shared Files/tools/Sparehost Companion.app\" --args --from-sparehost"))
        XCTAssertTrue(lines.contains("Sign in"))
        XCTAssertTrue(DesktopCheck.typedAfterPrompt(lines, marker: "Sparehost Companion.app"))
        // Apart, as 1.0.2.1 saw them, the check fails.
        XCTAssertFalse(DesktopCheck.typedAfterPrompt([prompt.text, command.text], marker: "Sparehost Companion.app"))
    }

    func testAStillScreenAndAMovedWindow() {
        let desktop = screen([("Finder", x: 30, top: 6, size: 13), ("File", x: 90, top: 6, size: 13)])
        let still = DesktopCheck.thumbnail(desktop)
        XCTAssertEqual(still.count, 64 * 40)
        XCTAssertTrue(DesktopCheck.difference(still, DesktopCheck.thumbnail(desktop)) < DesktopCheck.stillBelow)
        // The clock's minute changing stays under it.
        let clock = DesktopCheck.thumbnail(screen([("Finder", x: 30, top: 6, size: 13), ("File", x: 90, top: 6, size: 13),
                                                    ("12:54", x: 1200, top: 6, size: 13)]))
        let nextMinute = DesktopCheck.thumbnail(screen([("Finder", x: 30, top: 6, size: 13), ("File", x: 90, top: 6, size: 13),
                                                         ("12:55", x: 1200, top: 6, size: 13)]))
        XCTAssertTrue(DesktopCheck.difference(clock, nextMinute) < DesktopCheck.stillBelow)
        // A window opening doesn't.
        let context = CGContext(data: nil, width: 1280, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(desktop, in: CGRect(x: 0, y: 0, width: 1280, height: 800))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 200, y: 150, width: 700, height: 450))
        XCTAssertTrue(DesktopCheck.difference(still, DesktopCheck.thumbnail(context.makeImage()!)) > DesktopCheck.stillBelow)
    }

    func testADesktopWithItsMenuBarIsSeen() {
        let desktop = screen([("Finder", 40, 5, 13), ("File", 100, 5, 13), ("Edit", 140, 5, 13), ("View", 180, 5, 13),
                              ("Go", 225, 5, 13), ("Window", 255, 5, 13), ("Help", 320, 5, 13),
                              ("Some window's text further down", 300, 300, 13)])
        XCTAssertTrue(DesktopCheck.showsDesktop(desktop))
    }

    func testTheLockScreenIsNotADesktop() {
        // macOS 26's lock screen: keyboard name top right, date and a big clock in the middle, the name and the
        // password box at the bottom. Nothing at the top left.
        let lock = screen([("ABC – India", 1120, 6, 13), ("Sat 12 Dec", 580, 50, 22), ("12:07", 520, 80, 110),
                           ("VM1", 625, 640, 13), ("Enter Password", 570, 700, 13)])
        XCTAssertFalse(DesktopCheck.showsDesktop(lock))
    }

    func testAnEmptyPictureIsNotADesktop() {
        XCTAssertFalse(DesktopCheck.showsDesktop(screen([])))
    }

    func testA2xPictureReadsTheSameStrip() {
        // 2560×1600 pixels of a 1280×800-point screen: the bar is the top 60 pixels.
        let context = CGContext(data: nil, width: 2560, height: 1600, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(screen([("Finder", 40, 5, 13), ("File", 100, 5, 13), ("Edit", 140, 5, 13)]),
                     in: CGRect(x: 0, y: 0, width: 2560, height: 1600))
        XCTAssertTrue(DesktopCheck.showsDesktop(context.makeImage()!, scale: 2))
    }
}
