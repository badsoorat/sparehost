// The camera's row in a virtual Mac's settings (1.1.5): Set Up Camera, then a bar with its four steps, then Ready
// to turn on and off. It only draws a CameraView (TerminalMacCore) and reports the button pressed: CameraSetup does the work. No other part of the app is used here,
// so the same file draws every state for a design check.
import SwiftUI
import TerminalMacCore

enum CameraButton { case setUp, startAndSetUp, stop, tryAgain, turnOn, turnOff, show, privacy }

struct CameraRow: View {
    let view: CameraView
    let machine: String
    let press: (CameraButton) -> Void

    var body: some View {
        switch view {
        case .notSetUp(let start, let downloads):
            let does = start ? "Sparehost starts “\(machine)” and puts a free virtual camera (OBS) inside it"
                             : "Sparehost puts a free virtual camera (OBS) inside “\(machine)” for you"
            let takes = downloads ? "a 210 MB download, then about 2 minutes" : "about 2 minutes"
            line("Camera", "Be seen in meetings. \(does): \(takes).") {
                Button(start ? "Start and Set Up" : "Set Up Camera") { press(start ? .startAndSetUp : .setUp) }.buttonStyle(.borderedProminent)
            }
        case .unavailable(let why):
            line("Camera", why) { Button("Set Up Camera") {}.disabled(true) }
        case .working(let progress):
            steps(progress, turn: nil)
        case .yourTurn(let turn, let progress):
            steps(progress, turn: turn)
        case .failed(let why):
            line("Camera setup stopped", why, icon: "exclamationmark.triangle.fill", tint: .orange) {
                Button("Stop") { press(.stop) }.help("Turns the camera off. What is done so far is kept.")
                Button("Try Again") { press(.tryAgain) }.buttonStyle(.borderedProminent)
            }
        case .unfinished:
            line("Camera setup isn't finished", "It carries on the next time “\(machine)” starts.") {
                Button("Stop") { press(.stop) }
                Button("Start and Finish") { press(.startAndSetUp) }.buttonStyle(.borderedProminent)
            }
        case .starting:
            line("Camera", "Getting ready inside “\(machine)”…") {
                ProgressView().controlSize(.small)
                Button("Turn Off") { press(.turnOff) }
            }
        case .ready(let running):
            line(running ? "Camera is ready" : "Camera is set up",
                 running ? "In your meeting app, choose “OBS Virtual Camera”. To be seen, click the camera button in the window's toolbar."
                         : "It's ready soon after “\(machine)” starts. In your meeting app, choose “OBS Virtual Camera”.",
                 icon: "checkmark.circle.fill", tint: .green) {
                Button("Turn Off") { press(.turnOff) }
            }
        case .off:
            line("Camera", "Off. It's already set up, so turning it on needs no download.") { Button("Turn On") { press(.turnOn) } }
        }
    }

    private func line<Buttons: View>(_ title: String, _ text: String, icon: String? = nil, tint: Color = .primary,
                                     @ViewBuilder buttons: @escaping () -> Buttons) -> some View {
        CameraLine(title: title, text: text, icon: icon, tint: tint, buttons: buttons)
    }

    private func steps(_ progress: CameraProgress, turn: CameraTurn?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Setting up the camera")
                // 1.1.6: said at once, so nobody wonders whether a step is theirs.
                Text(turn == nil ? "Nothing for you to do" : "Needs you")
                    .font(.caption).padding(.horizontal, 8).padding(.vertical, 2)
                    .background((turn == nil ? Color.green : Color.orange).opacity(0.2), in: Capsule())
                Spacer()
                Button("Stop") { press(.stop) }
            }
            CameraBar(value: progress.fraction, tint: turn == nil ? .accentColor : .orange)
            if let turn {
                CameraStepLine(mark: .you, text: turn.title(machine))
                HStack(alignment: .firstTextBaseline) {
                    Text(turn.detail(machine)).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Show “\(machine)”") { press(.show) }.buttonStyle(.borderedProminent)
                }
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(CameraStep.allCases, id: \.self) { step in
                        CameraStepLine(mark: step < progress.step ? .done : step == progress.step ? .now : .next,
                                       text: step.title(machine), amount: step == progress.step ? progress.amount : "")
                    }
                }
                Text(progress.foot(machine)).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }
}

/// macOS doesn't let Sparehost use this Mac's camera: the set-up goes on, and this stays under it until it's allowed.
struct CameraBlockedRow: View {
    let press: (CameraButton) -> Void
    var body: some View {
        CameraLine(title: "This Mac's camera is blocked", text: "macOS doesn't let Sparehost use it, so people in a meeting can't see you.",
                   icon: "video.slash.fill", tint: .orange) {
            Button("Open Privacy Settings") { press(.privacy) }
        }
    }
}

/// A title and what it means on the left, its buttons on the right.
private struct CameraLine<Buttons: View>: View {
    let title: String
    let text: String
    let icon: String?
    let tint: Color
    @ViewBuilder let buttons: () -> Buttons
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let icon { Image(systemName: icon).font(.system(size: 20)).foregroundStyle(tint).frame(width: 26).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            HStack(spacing: 8, content: buttons).fixedSize()
        }
        .padding(.vertical, 2)
    }
}

/// Apple's bar turns grey whenever its window isn't the active one, which is most of a set-up; this one keeps its colour.
struct CameraBar: View {
    let value: Double
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        GeometryReader { place in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                Capsule().fill(tint).frame(width: max(6, place.size.width * value))
            }
            .animation(still ? nil : .easeOut(duration: 0.3), value: value)
        }
        .frame(height: 6)
        .accessibilityRepresentation { ProgressView("Camera setup", value: value) }
    }
}

private struct CameraStepLine: View {
    enum Mark { case done, now, next, you }
    let mark: Mark
    let text: String
    var amount = ""
    var body: some View {
        HStack(spacing: 8) {
            Group {
                switch mark {
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .now: Image(systemName: "arrow.right.circle.fill").foregroundStyle(Color.accentColor)
                case .next: Image(systemName: "circle").foregroundStyle(.tertiary)
                case .you: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                }
            }
            .frame(width: 18)
            Text(text).foregroundStyle(mark == .next ? .secondary : .primary).fontWeight(mark == .now || mark == .you ? .medium : .regular)
            Spacer()
            Text(amount).foregroundStyle(.secondary).monospacedDigit()
        }
        .font(.callout)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityValue([mark == .done ? "done" : mark == .now ? "now" : mark == .next ? "to do" : "waiting for you", amount]
            .filter { !$0.isEmpty }.joined(separator: ", "))
    }
}
