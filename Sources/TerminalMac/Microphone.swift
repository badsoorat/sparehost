import AVFoundation
import Foundation

/// 1.1.4: this Mac's microphone for virtual Macs (their Microphone switch, on unless turned off). Apple's sound device
/// listens on Sparehost's behalf, so macOS asks once whether Sparehost may use the microphone. Sparehost asks before a
/// virtual Mac with the microphone starts: the box then comes up while someone starts it (or opens Sparehost), not
/// later in the middle of an agent's run. The answer stays with Sparehost across updates (same certificate).
@MainActor
enum MicrophoneAccess {
    enum State { case allowed, notAsked, refused }

    static var state: State {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .allowed
        case .notDetermined: return .notAsked
        default: return .refused
        }
    }

    /// Asks macOS, if it hasn't been asked yet, and waits for the answer for at most `limit` seconds, so a virtual Mac
    /// still starts when no one is there to answer (it then hears nothing until macOS has said yes and it starts again).
    static func settle(limit seconds: Double = 15) async {
        guard state == .notAsked else { return }
        stderr("Asking macOS whether Sparehost may use the microphone (for the virtual Macs' Microphone switch).")
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let once = Once()
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                once.run { stderr("Microphone for Sparehost: \(granted ? "allowed" : "not allowed")."); done.resume() }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                once.run { stderr("No answer about the microphone within \(Int(seconds)) s; starting anyway."); done.resume() }
            }
        }
    }

    /// System Settings ▸ Privacy & Security ▸ Microphone.
    static let privacyPage = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
}

/// Runs its body the first time only (the answer and the time limit race).
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }
        done = true
        body()
    }
}
