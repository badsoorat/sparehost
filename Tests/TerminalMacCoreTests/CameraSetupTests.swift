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
        XCTAssertEqual(working(CameraView.from(f))?.foot("vm1"), "“vm1” is starting. You can close this window. It carries on by itself.")
        f.justStarted = false
        XCTAssertTrue(working(CameraView.from(f))?.foot("vm1").contains("a Terminal window opens and closes there") == true)
        f.connected = true; f.obs = .copying
        XCTAssertEqual(working(CameraView.from(f))?.foot("vm1"), "You can close this window. It carries on by itself.")
        f.obs = .running
        XCTAssertTrue(working(CameraView.from(f))?.foot("vm1").contains("clicks Allow there") == true)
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
