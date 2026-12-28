// Sparehost's side of the three switches Sparehost Companion changes inside the virtual Mac (1.0.2): Make it
// passwordless, Keep it unlocked and Keep it awake. Used by the Settings window and by `sparehost set`, so both ask for
// the same things in the same order.
//
// Passwords: a virtual Mac with no password asks nothing. Keep it unlocked is only for one that has a password.
// When a password is needed, the Settings window asks in a sheet and the command line asks only on
// a real terminal, for the person to type: agents never type passwords.
import AppKit
import Darwin
import TerminalMacCore
import ClipboardSync

@MainActor
enum GuestSwitches {
    enum Name: String, CaseIterable { case passwordless, unlocked, awake }

    /// The first companion build that knows everything Sparehost asks of it.
    static let neededBuild = 9   // 7: the clipboard's direct line (1.0.2); 8: Mute microphone (1.1.4.1); 9: Camera (1.1.5)

    struct State {
        var passwordless = false
        var unlocked = false
        var awake = false
        var hasPassword = true
        var build = 0
        /// Mute microphone, live (build 8); not one of the three switches above.
        var micMuted = false
        /// nil on a virtual Mac; on Windows whose account it is: "local", "microsoft", "work" or "none".
        var windowsAccount: String?
        /// An Ubuntu machine: Sparehost's helper there is the system itself, so no change needs the old password.
        var ubuntu = false
        func isOn(_ name: Name) -> Bool {
            switch name { case .passwordless: return passwordless; case .unlocked: return unlocked; case .awake: return awake }
        }
    }
}

extension GuestSwitches.State {
    /// As Sparehost Companion in Windows says it.
    init(windows values: [String: String]) {
        self.init(passwordless: values["passwordless"] == "true", awake: values["awake"] == "true", hasPassword: values["hasPassword"] != "false",
                  build: Int(values["build"] ?? "") ?? 0, windowsAccount: values["account"] ?? "local")
    }
}

extension GuestSwitches.State {
    /// As Sparehost's helper in Ubuntu says it.
    init(ubuntu values: [String: String]) {
        self.init(passwordless: values["passwordless"] == "true", awake: values["awake"] == "true", hasPassword: values["hasPassword"] == "true",
                  build: Int(values["build"] ?? "") ?? 0, ubuntu: true)
    }
}

extension GuestSwitches {

    static func state(_ exchange: URL) async -> State? {
        if let ubuntu = UbuntuGuest(exchange) { return await ubuntu.state().map(State.init(ubuntu:)) }
        if let windows = WindowsGuest(exchange) { return await windows.state().map(State.init(windows:)) }
        guard let values = await Companion.state(exchange) else { return nil }
        return State(passwordless: values["passwordless"] == "true", unlocked: values["unlocked"] == "true",
                     awake: values["awake"] == "true", hasPassword: values["hasPassword"] != "false",
                     build: Int(values["build"] ?? "") ?? 0, micMuted: values["micMuted"] == "true")
    }

    /// `notYet`: it can't be opened now (locked or not logged in, or its screen can't be seen): Companion.notYet says
    /// what to do.
    enum Readiness { case ready(State), notYet(Companion.Outcome), failed(String) }

    /// Opens the companion if it isn't running, then waits for a copy new enough: an older one updates itself from the
    /// shared folder within about 30 seconds of Sparehost being updated.
    static func ready(_ exchange: URL, note: @escaping (String) -> Void, quitTerminal: Bool = false) async -> Readiness {
        if let ubuntu = UbuntuGuest(exchange) { return await ubuntu.ready(note: note) }
        if let windows = WindowsGuest(exchange) { return await windows.ready(note: note) }
        if await Companion.state(exchange) == nil {
            note("Looking for Sparehost Companion inside it…")
            switch await Companion.open(exchange, note: note, quitTerminal: quitTerminal) {
            case .running: break
            case .loginScreen: return .notYet(.loginScreen)
            case .unseen: return .notYet(.unseen)
            case .interrupted: return .notYet(.interrupted)
            case .failed: return .failed("Sparehost couldn't open its Companion there. \(Companion.byHand)")
            }
        }
        for attempt in 0..<45 {
            if let state = await state(exchange), state.build >= neededBuild { return .ready(state) }
            if attempt == 0 { note("Updating Sparehost Companion inside it…") }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        return .failed("Sparehost Companion inside it didn't update. \(Companion.byHand)")
    }

    struct WrongPassword: LocalizedError { var errorDescription: String? { "That password was not accepted." } }

    /// What a change needs from the person: the current password (only when it has one), and for passwordless off a
    /// new one.
    struct Needs { var current: Bool; var new: Bool }
    static func needs(_ name: Name, on: Bool, _ state: State) throws -> Needs {
        if name == .unlocked, !state.hasPassword {
            throw Failure("It has no password, so there's nothing to unlock. Keep it unlocked is for a virtual Mac with a password.")
        }
        if state.ubuntu {
            if name == .unlocked { throw Failure(SettingsCatalog.refusal("unlocked", .ubuntu) ?? "An Ubuntu machine has no such switch.") }
            return Needs(current: false, new: name == .passwordless && !on)
        }
        if let account = state.windowsAccount {
            if name == .passwordless, account == "microsoft" {
                throw Failure("This Windows signs in with a Microsoft account, and its password is Microsoft's. In Windows, choose Settings ▸ Accounts ▸ Your info ▸ Sign in with a local account instead, then try again.")
            }
            if name == .passwordless, account == "work" {
                throw Failure("This Windows signs in with a work or school account, and its password isn't this Windows' to change.")
            }
            // Sparehost Companion runs as Windows itself: only a change of the password needs the old one.
            return Needs(current: state.hasPassword && name == .passwordless, new: name == .passwordless && !on)
        }
        return Needs(current: state.hasPassword, new: name == .passwordless && !on)
    }

    /// Makes the change; returns the new state and one line per step ("✓ …" done, "! …" to look at).
    static func change(_ name: Name, on: Bool, exchange: URL, password: String, newPassword: String = "") async throws -> (State, [String]) {
        let values: [String: String]
        do {
            if let ubuntu = UbuntuGuest(exchange) {
                values = try await ubuntu.change(name, on: on, newPassword: newPassword)
                return (State(ubuntu: values), steps(values))
            }
            if let windows = WindowsGuest(exchange) {
                values = try await windows.change(name, on: on, password: password, newPassword: newPassword)
                return (State(windows: values), steps(values))
            }
            guard let box = Companion.box(exchange) else { throw Failure("The shared folder is missing") }
            values = try await box.call(Request(action: name.rawValue,
                                               arguments: ["on": String(on), "password": password, "newPassword": newPassword], timeout: 120)).values
        } catch let error where error.localizedDescription == WrongPassword().errorDescription {
            throw WrongPassword()
        }
        let state = State(passwordless: values["passwordless"] == "true", unlocked: values["unlocked"] == "true",
                          awake: values["awake"] == "true", hasPassword: values["hasPassword"] != "false", build: neededBuild)
        return (state, steps(values))
    }
    private static func steps(_ values: [String: String]) -> [String] {
        (values["steps"] ?? "").split(separator: "\n").map { line -> String in
            let parts = line.split(separator: "|", maxSplits: 1).map(String.init)
            return (parts.first == "OK" ? "✓ " : "! ") + (parts.last ?? "")
        }
    }

    // MARK: Words (the Settings window and the command line say the same)

    static func title(_ name: Name) -> String {
        switch name {
        case .passwordless: return "Make it passwordless"
        case .unlocked: return "Keep it unlocked"
        case .awake: return "Keep it awake"
        }
    }

    /// The ones a Windows machine has (SettingsCatalog.onWindows).
    static let onWindows: [Name] = [.passwordless, .awake]
    /// The ones an Ubuntu machine has (SettingsCatalog.onUbuntu).
    static let onUbuntu: [Name] = [.passwordless, .awake]

    static func detail(_ name: Name, _ state: State?, windows: Bool = false, ubuntu: Bool = false) -> String {
        if ubuntu {
            return name == .awake ? "Its screen stays on, and it never locks or sleeps." : "Removes its password: it logs in by itself, and admin commands don't ask."
        }
        if windows {
            return name == .awake ? "Its display stays on, and it never sleeps." : "Removes its password: it signs in by itself when it starts."
        }
        switch name {
        case .passwordless:
            return "Removes its password: it logs in by itself, and admin commands and most password boxes don't ask."
        case .unlocked:
            if let state, !state.hasPassword { return "It has no password, so there's nothing to unlock." }
            return "Never asks for its password after sleep or the screen saver, and never logs out by itself."
        case .awake:
            return "Never sleeps, its display stays on and the screen saver never starts."
        }
    }

    // MARK: The command line's password prompt

    /// Only on a real terminal, for the person to type; echo off. Agents get told to ask the person instead.
    static func readSecret(_ prompt: String, retry command: String) throws -> String {
        guard isatty(STDIN_FILENO) == 1 else {
            throw Failure("This needs its password, and agents never type passwords. Ask the user to run `\(command)` in Terminal themselves, or to use Sparehost ▸ Settings.")
        }
        var buffer = [CChar](repeating: 0, count: 1024)
        guard let read = readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) else { throw Failure("No password read") }
        let text = String(cString: read)
        buffer.withUnsafeMutableBufferPointer { pointer in
            if let base = pointer.baseAddress { memset_s(base, pointer.count, 0, pointer.count) }
        }
        return text
    }
}
