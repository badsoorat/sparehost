// The camera's set-up as the person sees it (1.1.5): a button, then a bar with four steps that says what
// it is doing, not a switch, because it downloads and installs. These are the rules only: from what Sparehost knows now (CameraFacts) to what it shows
// (CameraView). The app collects the facts and draws the view (Camera.swift, SparehostSettings.swift); tested by
// scripts/test.sh.
import Foundation

public enum CameraStep: Int, CaseIterable, Comparable {
    case download, install, allow, check
    public static func < (a: CameraStep, b: CameraStep) -> Bool { a.rawValue < b.rawValue }

    public func title(_ machine: String) -> String {
        switch self {
        case .download: return "Download OBS"
        case .install: return "Install it inside “\(machine)”"
        // 1.1.6: the name says who acts. "Allow its camera" read like an order to the person, while Sparehost does it.
        case .allow: return "Sparehost allows the camera inside “\(machine)”"
        case .check: return "Check the picture"
        }
    }
}

/// What only the person can do. The set-up waits, then carries on by itself.
public enum CameraTurn: Equatable {
    /// macOS's box inside asks for the virtual Mac's password (Sparehost never types one).
    case password
    /// It is locked, not logged in, or on Apple's setup screens.
    case login
    /// Something covers System Settings inside it (macOS's Welcome screen, another app).
    case covered
    /// It started with no speakers (Sound off), and OBS doesn't open in a Mac with no sound device.
    case restart
}

public struct CameraProgress: Equatable {
    public var step: CameraStep
    /// 0 to 1, over all four steps.
    public var fraction: Double
    /// Right of the step's name: "96 of 210 MB"; "" when there is nothing to count.
    public var amount: String
    /// Sparehost clicks or types inside the virtual Mac now, so the person should leave it alone for a moment.
    public var handsInside: Bool
    /// The virtual Mac was started a moment ago and isn't at its desktop yet.
    public var starting = false
    public init(step: CameraStep, fraction: Double, amount: String = "", handsInside: Bool = false) {
        self.step = step; self.fraction = fraction; self.amount = amount; self.handsInside = handsInside
    }

    /// The line under the steps.
    public func foot(_ machine: String) -> String {
        // 1.1.6: Settings is a window of its own and covers nothing, so nothing here tells the person to close it.
        if starting { return "“\(machine)” is starting. It carries on by itself, with this window open or closed." }
        guard handsInside else { return "It carries on by itself, with this window open or closed." }
        if step == .allow || step == .check { return "Sparehost is clicking inside “\(machine)” now: System Settings opens and closes there. Please don't click inside it until this step is done." }
        return "Sparehost is working inside “\(machine)” now: a Terminal window opens and closes there. Please don't click inside it until this step is done."
    }
}

/// What Sparehost knows about one virtual Mac's camera now.
public struct CameraFacts: Equatable {
    /// Its Camera is on (the person clicked Set Up Camera or Turn On).
    public var wanted = false
    /// Its set-up reached the end once, so turning it on later is no set-up.
    public var finished = false
    /// On, or being started for this.
    public var running = false
    /// It started less than a minute ago, so its Sparehost Companion may still open by itself.
    public var justStarted = false
    /// Why its camera can't be set up now; nil when it can.
    public var unavailable: String?
    /// OBS's checked disk image is on this Mac.
    public var obsHere = false
    /// This set-up began without it, so the bar gives the download its half.
    public var downloads = true
    /// Bytes so far and in all, while it downloads; `checking` once they are here.
    public var got: Int64 = 0
    public var total: Int64 = CameraLink.obsBytes
    public var checking = false
    /// What Sparehost Companion says from inside.
    public var connected = false
    public var obs: CameraLink.ObsState?
    public var ext: ExtensionState = .missing
    public var live = false
    /// OBS reads the picture Sparehost sends (CameraGuest's picture server).
    public var picture = false
    /// Sparehost's clicks for the yes are still going: they end by closing System Settings, after macOS says allowed.
    public var clicking = false
    public var turn: CameraTurn?
    public var problem: String?
    public init() {}
}

/// Why the download of OBS stopped, in plain words (it carries on from where it stopped at Try Again).
public enum CameraDownload {
    public static func problem(_ code: URLError.Code) -> String {
        switch code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            return "The download didn't finish: this Mac is offline."
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost:
            return "The download didn't start: OBS's download page on GitHub couldn't be reached."
        default:
            return "The download didn't finish: the connection was lost."
        }
    }
}

public enum CameraView: Equatable {
    /// Set Up Camera (`start`: it is off, so the button starts it first; `downloads`: OBS isn't on this Mac yet).
    case notSetUp(start: Bool, downloads: Bool)
    case unavailable(String)
    case working(CameraProgress)
    case yourTurn(CameraTurn, CameraProgress)
    case failed(String)
    /// Begun, then the virtual Mac was shut down: it carries on at its next start.
    case unfinished
    /// Set up before; the virtual Mac started a moment ago.
    case starting
    case ready(running: Bool)
    /// Set up, and turned off.
    case off(running: Bool)

    public static func from(_ f: CameraFacts) -> CameraView {
        if f.finished {
            guard f.wanted else { return .off(running: f.running) }
            guard f.running else { return .ready(running: false) }
            // The picture can be there a moment before Sparehost's last clicks inside: Ready waits for them.
            if f.live { return f.clicking ? .working(progress(f)) : .ready(running: true) }
            if let problem = f.problem { return .failed(problem) }
            // Not logged in yet is an ordinary start, not something to ask for.
            if let turn = f.turn, turn != .login { return .yourTurn(turn, progress(f)) }
            return .starting
        }
        guard f.wanted else {
            if let why = f.unavailable { return .unavailable(why) }
            return .notSetUp(start: !f.running, downloads: !f.obsHere)
        }
        if let problem = f.problem { return .failed(problem) }
        guard f.running else { return f.unavailable.map { .unavailable($0) } ?? .unfinished }
        if let turn = f.turn { return .yourTurn(turn, progress(f)) }
        return .working(progress(f))
    }

    /// Which step it is at, and how far the bar is. Only the download can be counted; the other steps move the bar as
    /// each part of them ends, so it never pretends.
    public static func progress(_ f: CameraFacts) -> CameraProgress {
        // Where each step begins: the download takes half the bar when there is one.
        let starts: [CameraStep: Double] = f.downloads ? [.download: 0, .install: 0.5, .allow: 0.7, .check: 0.9]
                                                       : [.download: 0, .install: 0.04, .allow: 0.45, .check: 0.8]
        func at(_ step: CameraStep, _ part: Double, _ amount: String = "", hands: Bool = false) -> CameraProgress {
            let next = CameraStep(rawValue: step.rawValue + 1).flatMap { starts[$0] } ?? 1
            return CameraProgress(step: step, fraction: starts[step]! + (next - starts[step]!) * min(max(part, 0), 1), amount: amount, handsInside: hands)
        }
        let inside = f.obs == .installed || f.obs == .running
        if !f.obsHere, !inside {
            if f.checking { return at(.download, 1, "Checking it…") }
            return at(.download, f.total > 0 ? Double(f.got) / Double(f.total) : 0, megabytes(f.got, of: f.total))
        }
        // OBS is opened again once after the yes: that is already the last step.
        if inside, f.ext == .enabled { return at(.check, f.live ? 0.7 : 0.3, hands: f.clicking) }
        guard f.obs == .running else {
            guard f.connected else {
                var p = at(.install, 0.1, hands: !f.justStarted)
                p.starting = f.justStarted
                return p
            }
            switch f.obs {
            case .copying?: return at(.install, 0.4)
            case .installed?: return at(.install, 0.8)
            default: return at(.install, 0.2)
            }
        }
        return at(.allow, f.ext == .waiting ? 0.5 : 0.2, hands: true)
    }

    static func megabytes(_ got: Int64, of total: Int64) -> String {
        let mb: (Int64) -> Int64 = { ($0 + 500_000) / 1_000_000 }
        return "\(min(mb(got), mb(total))) of \(mb(total)) MB"
    }

    /// One line for `sparehost settings NAME` (camera-state) and the toolbar's tip.
    public func sentence(_ machine: String, sharing: Bool) -> String {
        switch self {
        case .notSetUp: return "Not set up."
        case .unavailable(let why): return "Not set up. \(why)"
        case .working(let p):
            return "Setting up, step \(p.step.rawValue + 1) of 4: \(p.step.title(machine))" + (p.amount.isEmpty ? "." : " (\(p.amount)).")
        case .yourTurn(let turn, _): return "Setting up, waiting for you. \(turn.title(machine)). \(turn.detail(machine))"
        case .failed(let why): return "Setup stopped: \(why)"
        case .unfinished: return "Setup isn't finished; it carries on the next time it starts."
        case .starting: return "Starting the camera…"
        case .ready(let running):
            if !running { return "Set up; ready soon after it starts." }
            return sharing ? "Ready: this Mac's camera is shared (OBS Virtual Camera)." : "Ready: Share camera is off, so apps see a “Camera off” picture."
        case .off: return "Off (set up before; turning it on needs no download)."
        }
    }
}

extension CameraTurn {
    public func title(_ machine: String) -> String {
        switch self {
        case .password: return "Your turn: type the password inside “\(machine)”"
        case .login: return "Your turn: bring “\(machine)” to its desktop"
        case .covered: return "Your turn: look inside “\(machine)”"
        case .restart: return "Your turn: shut “\(machine)” down and start it again"
        }
    }
    public func detail(_ machine: String) -> String {
        switch self {
        case .password: return "macOS asks for it there, to allow the camera. Then it carries on."
        case .login: return "Log in, or finish macOS's setup screens. Then it carries on."
        case .covered: return "Finish or close what's on its screen. Then it carries on."
        case .restart: return "It started with Sound off, and OBS needs its speakers. Then it carries on."
        }
    }
}

/// The strip on a virtual Mac's own window while its camera is set up (1.1.6): what moves on its screen is explained
/// where it is seen, with Settings open or closed.
public struct CameraStrip: Equatable {
    public enum Kind: Equatable { case working, yourTurn, stopped, done }
    public var kind: Kind
    public var title: String
    public var detail: String
    /// The small bar; nil when there is nothing to count.
    public var fraction: Double?

    /// `justDone`: this set-up ended a moment ago, so Ready is said once. A camera that was set up before starts with
    /// its virtual Mac and says nothing.
    public static func from(_ view: CameraView, machine: String, justDone: Bool) -> CameraStrip? {
        switch view {
        case .working(let p):
            let detail = p.handsInside ? "Sparehost is clicking inside. Please keep your hands off until this step is done."
                : p.starting ? "“\(machine)” is starting. Nothing for you to do."
                : "Nothing for you to do. You can keep working."
            return CameraStrip(kind: .working, title: "Setting up the camera · step \(p.step.rawValue + 1) of 4", detail: detail, fraction: p.fraction)
        case .yourTurn(let turn, _):
            return CameraStrip(kind: .yourTurn, title: turn.title(machine), detail: turn.detail(machine), fraction: nil)
        case .failed(let why):
            return CameraStrip(kind: .stopped, title: "Camera setup stopped", detail: why, fraction: nil)
        case .ready(running: true) where justDone:
            return CameraStrip(kind: .done, title: "Camera is ready", detail: "In your meeting app, choose “OBS Virtual Camera”.", fraction: nil)
        default:
            return nil
        }
    }

    /// A set-up is under way: when this turns to Ready, Ready is said once.
    public static func isSetup(_ view: CameraView) -> Bool {
        switch view {
        case .working, .yourTurn: return true
        default: return false
        }
    }
}
