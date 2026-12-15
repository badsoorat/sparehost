import XCTest
import Foundation
@testable import TerminalMacCore

/// Set Up Camera (1.1.5): what the settings show at each moment of the set-up.
final class CameraSetupTests: XCTestCase {
    func facts(_ change: (inout CameraFacts) -> Void) -> CameraFacts { var f = CameraFacts(); change(&f); return f }
    func working(_ view: CameraView) -> CameraProgress? { if case .working(let p) = view { return p }; return nil }

    func testBeforeSetUp() {
        XCTAssertEqual(CameraView.from(facts { $0.running = true }), .notSetUp(start: false, downloads: true))
        XCTAssertEqual(CameraView.from(facts { $0.obsHere = true }), .notSetUp(start: true, downloads: false))
        XCTAssertEqual(CameraView.from(facts { $0.unavailable = "Two run." }), .unavailable("Two run."))
    }

    func testTheWholeSetUpMovesForward() {
        var f = facts { $0.wanted = true; $0.running = true }
        var seen: [CameraProgress] = []
        func look() { if let p = working(CameraView.from(f)) { seen.append(p) } else { XCTFail("not working: \(CameraView.from(f))") } }
        look()
        f.got = 96_000_000; look()
        XCTAssertEqual(seen.last?.amount, "96 of 210 MB")
        f.got = CameraLink.obsBytes; f.checking = true; look()
        f.checking = false; f.obsHere = true; look()
        f.connected = true; look()
        f.obs = .missing; look()
        f.obs = .copying; look()
        f.obs = .installed; look()
        f.obs = .running; look()
        f.ext = .waiting; look()
        f.ext = .enabled; look()
        f.obs = .installed; look()      // OBS opened again after the yes: still the last step
        f.obs = .running; look()
        f.live = true; look()           // on, but OBS hasn't read the picture yet
        XCTAssertEqual(seen.map(\.step.rawValue), [0, 0, 0, 1, 1, 1, 1, 1, 2, 2, 3, 3, 3, 3])
        for (a, b) in zip(seen, seen.dropFirst()) { XCTAssertTrue(a.fraction <= b.fraction, "the bar went back: \(a) \(b)") }
        XCTAssertTrue(seen.allSatisfy { $0.fraction >= 0 && $0.fraction < 1 })
        f.picture = true; f.finished = true
        XCTAssertEqual(CameraView.from(f), .ready(running: true))
    }

    func testWithOBSAlreadyHereItStartsAtInstall() {
        let p = working(CameraView.from(facts { $0.wanted = true; $0.running = true; $0.obsHere = true; $0.downloads = false }))
        XCTAssertEqual(p?.step, .install)
        XCTAssertTrue((p?.fraction ?? 1) < 0.15)
    }

    func testTheLineUnderTheSteps() {
        var f = facts { $0.wanted = true; $0.running = true; $0.obsHere = true; $0.justStarted = true }
        XCTAssertEqual(working(CameraView.from(f))?.foot("vm1"), "“vm1” is starting. It carries on by itself, with this window open or closed.")
        f.justStarted = false
        XCTAssertTrue(working(CameraView.from(f))?.foot("vm1").contains("a Terminal window opens and closes there") == true)
        f.connected = true; f.obs = .copying
        XCTAssertEqual(working(CameraView.from(f))?.foot("vm1"), "It carries on by itself, with this window open or closed.")
        f.obs = .running
        XCTAssertTrue(working(CameraView.from(f))?.foot("vm1").contains("Sparehost is clicking inside “vm1” now") == true)
        // 1.1.6: nothing tells the person to close a window, and the step's name says who acts.
        XCTAssertFalse(working(CameraView.from(f))?.foot("vm1").contains("close this window") == true)
        XCTAssertEqual(CameraStep.allow.title("vm1"), "Sparehost allows the camera inside “vm1”")
    }

    /// 1.1.6: the strip on the virtual Mac's own window.
    func testTheStripOnTheWindow() {
        var f = facts { $0.wanted = true; $0.running = true }
        var strip = CameraStrip.from(CameraView.from(f), machine: "vm1", justDone: false)
        XCTAssertEqual(strip?.kind, .working)
        XCTAssertEqual(strip?.title, "Setting up the camera · step 1 of 4")
        XCTAssertEqual(strip?.detail, "Nothing for you to do. You can keep working.")
        XCTAssertNotNil(strip?.fraction)
        f.obsHere = true; f.connected = true; f.obs = .running     // Sparehost's hands are inside
        strip = CameraStrip.from(CameraView.from(f), machine: "vm1", justDone: false)
        XCTAssertEqual(strip?.title, "Setting up the camera · step 3 of 4")
        XCTAssertTrue(strip?.detail.contains("keep your hands off") == true)
        XCTAssertTrue(CameraStrip.isSetup(CameraView.from(f)))
        // Allowed, but Sparehost still closes System Settings inside (seen on a copy of vm2, 2026-12-15): hands off until
        // its last click, and only then "keep working".
        f.ext = .enabled; f.clicking = true
        strip = CameraStrip.from(CameraView.from(f), machine: "vm1", justDone: false)
        XCTAssertEqual(strip?.title, "Setting up the camera · step 4 of 4")
        XCTAssertTrue(strip?.detail.contains("keep your hands off") == true)
        guard case .working(let last) = CameraView.from(f) else { XCTFail("not working"); return }
        XCTAssertTrue(last.foot("vm1").contains("System Settings"))
        f.clicking = false
        XCTAssertEqual(CameraStrip.from(CameraView.from(f), machine: "vm1", justDone: false)?.detail, "Nothing for you to do. You can keep working.")
        f.ext = .waiting
        f.turn = .password
        strip = CameraStrip.from(CameraView.from(f), machine: "vm1", justDone: false)
        XCTAssertEqual(strip?.kind, .yourTurn)
        XCTAssertEqual(strip?.title, "Your turn: type the password inside “vm1”")
        f.turn = nil; f.problem = "The download didn't finish: this Mac is offline."
        XCTAssertEqual(CameraStrip.from(CameraView.from(f), machine: "vm1", justDone: false)?.kind, .stopped)
        f.problem = nil; f.finished = true; f.live = true
        f.ext = .enabled; f.clicking = true        // not Ready before Sparehost's last click inside
        XCTAssertEqual(CameraStrip.from(CameraView.from(f), machine: "vm1", justDone: true)?.kind, .working)
        f.clicking = false
        XCTAssertEqual(CameraView.from(f), .ready(running: true))
        XCTAssertEqual(CameraStrip.from(CameraView.from(f), machine: "vm1", justDone: true)?.kind, .done)
        // Set up before: an ordinary start says nothing, and neither does a camera that isn't being set up.
        XCTAssertNil(CameraStrip.from(CameraView.from(f), machine: "vm1", justDone: false))
        XCTAssertFalse(CameraStrip.isSetup(CameraView.from(f)))
        XCTAssertNil(CameraStrip.from(.starting, machine: "vm1", justDone: false))
        XCTAssertNil(CameraStrip.from(.notSetUp(start: false, downloads: true), machine: "vm1", justDone: false))
    }

    func testDownloadProblemsInPlainWords() {
        XCTAssertEqual(CameraDownload.problem(.notConnectedToInternet), "The download didn't finish: this Mac is offline.")
        XCTAssertEqual(CameraDownload.problem(.networkConnectionLost), "The download didn't finish: the connection was lost.")
        XCTAssertEqual(CameraDownload.problem(.cannotFindHost), "The download didn't start: OBS's download page on GitHub couldn't be reached.")
    }

    func testYourTurnAndProblems() {
        let turn = facts { $0.wanted = true; $0.running = true; $0.obsHere = true; $0.obs = .running; $0.ext = .waiting; $0.turn = .password }
        guard case .yourTurn(.password, let p) = CameraView.from(turn) else { XCTFail("no turn"); return }
        XCTAssertEqual(p.step, .allow)
        var failed = turn; failed.problem = "The download didn't finish: this Mac is offline."
        XCTAssertEqual(CameraView.from(failed), .failed("The download didn't finish: this Mac is offline."))
        // Shut down in the middle: it says so, and carries on later.
        XCTAssertEqual(CameraView.from(facts { $0.wanted = true }), .unfinished)
    }

    func testOnceSetUp() {
        XCTAssertEqual(CameraView.from(facts { $0.finished = true }), .off(running: false))
        XCTAssertEqual(CameraView.from(facts { $0.finished = true; $0.wanted = true }), .ready(running: false))
        XCTAssertEqual(CameraView.from(facts { $0.finished = true; $0.wanted = true; $0.running = true }), .starting)
        // At its login screen after a start: not a request, it is just starting.
        XCTAssertEqual(CameraView.from(facts { $0.finished = true; $0.wanted = true; $0.running = true; $0.turn = .login }), .starting)
        XCTAssertEqual(CameraView.from(facts { $0.finished = true; $0.wanted = true; $0.running = true; $0.live = true }), .ready(running: true))
    }

    func testSentences() {
        let view = CameraView.from(facts { $0.wanted = true; $0.running = true; $0.got = 96_000_000 })
        XCTAssertEqual(view.sentence("vm1", sharing: false), "Setting up, step 1 of 4: Download OBS (96 of 210 MB).")
        XCTAssertEqual(CameraView.ready(running: true).sentence("vm1", sharing: true), "Ready: this Mac's camera is shared (OBS Virtual Camera).")
    }
}
