// "Keep it awake" and "Keep it unlocked" (1.0.2): two switches in Sparehost's settings that change the virtual Mac's
// own System Settings, the same values a person would set there. Runs inside the virtual Mac.
//
// Keep it awake:    Lock Screen ▸ Start Screen Saver when inactive: Never (com.apple.screensaver idleTime 0, this user)
//                   Lock Screen ▸ Turn display off when inactive: Never (pmset displaysleep 0)
//                   Energy ▸ Prevent automatic sleeping when the display is off (pmset sleep 0)
// Keep it unlocked: Lock Screen ▸ Require password after screen saver begins or display is turned off: Never
//                   (sysadminctl -screenLock off, which needs the account's password)
//                   Privacy & Security ▸ Log out automatically after inactivity: off (com.apple.autologout.AutoLogOutDelay 0)
// Before a switch changes anything, the values it finds are kept in ~/Library/Application Support/Sparehost Companion
// (awake-before, unlocked-before); turning it off puts them back. Keep it unlocked is only for a virtual Mac that has a
// password: with none there is nothing to unlock, and Sparehost dims it.
import Foundation

enum KeepSwitches {
    static let awakeOn = GuestScript.common + #"""

    if [ ! -f "$D/awake-before" ]; then
      sl=$(pmset -g 2>/dev/null | awk '$1=="sleep"{print $2; exit}')
      ds=$(pmset -g 2>/dev/null | awk '$1=="displaysleep"{print $2; exit}')
      ss=$(defaults -currentHost read com.apple.screensaver idleTime 2>/dev/null || echo none)
      printf 'sleep=%s\ndisplaysleep=%s\nidleTime=%s\n' "${sl:-1}" "${ds:-10}" "$ss" > "$D/awake-before"
    fi
    S /usr/bin/pmset -a sleep 0 >/dev/null 2>&1 && r OK "Never sleeps by itself" || r WARN "Still sleeps by itself"
    S /usr/bin/pmset -a displaysleep 0 >/dev/null 2>&1 && r OK "The display never turns off" || r WARN "The display still turns off"
    defaults -currentHost write com.apple.screensaver idleTime -int 0 && r OK "No screen saver" || r WARN "The screen saver still starts"
    PW=; NPW=
    """#

    static let awakeOff = GuestScript.common + #"""

    v() { [ -f "$D/awake-before" ] && sed -n "s/^$1=//p" "$D/awake-before" | head -1; }
    sl=$(v sleep); ds=$(v displaysleep); ss=$(v idleTime)
    S /usr/bin/pmset -a sleep "${sl:-1}" >/dev/null 2>&1 && r OK "Sleeps as before" || r WARN "Sleep unchanged"
    S /usr/bin/pmset -a displaysleep "${ds:-10}" >/dev/null 2>&1 && r OK "The display turns off as before" || r WARN "Display sleep unchanged"
    if [ -z "$ss" ] || [ "$ss" = none ]; then defaults -currentHost delete com.apple.screensaver idleTime >/dev/null 2>&1; r OK "The screen saver starts as macOS sets it"
    else defaults -currentHost write com.apple.screensaver idleTime -int "$ss" && r OK "The screen saver starts as before" || r WARN "Screen saver unchanged"; fi
    rm -f "$D/awake-before"
    PW=; NPW=
    """#

    static let unlockedOn = GuestScript.common + #"""

    [ -n "$PW" ] || { r FAIL "It has no password, so there's nothing to unlock."; exit 1; }
    if [ ! -f "$D/unlocked-before" ]; then
      st=$(sysadminctl -screenLock status 2>&1)
      case "$st" in *"is off"*) lock=off ;; *immediate*) lock=immediate ;; *) lock=$(printf '%s' "$st" | grep -Eo '[0-9]+' | head -1) ;; esac
      al=$(defaults read /Library/Preferences/.GlobalPreferences com.apple.autologout.AutoLogOutDelay 2>/dev/null || echo none)
      printf 'screenLock=%s\nautologout=%s\n' "${lock:-immediate}" "$al" > "$D/unlocked-before"
    fi
    sysadminctl -screenLock off -password "$PW" >/dev/null 2>&1 && r OK "No password after sleep or the screen saver" || r WARN "Still asks for its password after sleep"
    S /usr/bin/defaults write /Library/Preferences/.GlobalPreferences com.apple.autologout.AutoLogOutDelay -int 0 >/dev/null 2>&1 \
      && r OK "Never logs out by itself" || r WARN "May still log out by itself"
    PW=; NPW=
    """#

    static let unlockedOff = GuestScript.common + #"""

    v() { [ -f "$D/unlocked-before" ] && sed -n "s/^$1=//p" "$D/unlocked-before" | head -1; }
    lock=$(v screenLock); al=$(v autologout)
    [ -n "$lock" ] && [ "$lock" != off ] || lock=immediate
    sysadminctl -screenLock "$lock" -password "$PW" >/dev/null 2>&1 && r OK "Asks for its password after sleep again" || r WARN "Screen lock unchanged"
    if [ -z "$al" ] || [ "$al" = none ]; then S /usr/bin/defaults delete /Library/Preferences/.GlobalPreferences com.apple.autologout.AutoLogOutDelay >/dev/null 2>&1; r OK "Logging out by itself as macOS sets it"
    else S /usr/bin/defaults write /Library/Preferences/.GlobalPreferences com.apple.autologout.AutoLogOutDelay -int "$al" >/dev/null 2>&1 && r OK "Logs out by itself as before" || r WARN "Log-out unchanged"; fi
    rm -f "$D/unlocked-before"
    PW=; NPW=
    """#

    // MARK: What the switches show (read from macOS's own settings, no password needed)

    static func output(_ path: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    static func succeeds(_ path: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Awake: no system sleep, no display sleep and no screen saver.
    static var isAwake: Bool {
        let power = output("/usr/bin/pmset", ["-g"]).split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace) }
        func value(_ key: String) -> String? { power.first { $0.first.map(String.init) == key }.flatMap { $0.count > 1 ? String($0[1]) : nil } }
        let idle = output("/usr/bin/defaults", ["-currentHost", "read", "com.apple.screensaver", "idleTime"]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value("sleep") == "0" && value("displaysleep") == "0" && idle == "0"
    }

    /// Unlocked: no password after sleep or the screen saver (what the Lock Screen setting shows).
    static var isUnlocked: Bool { output("/usr/sbin/sysadminctl", ["-screenLock", "status"]).contains("is off") }

    /// Whether the account has a password: a blank one is tried, the way the login window would. A blank one that works
    /// is checked again after a minute; one that doesn't (a failed try) only after ten, and after every change made here,
    /// so failed tries stay rare.
    @MainActor static var passwordChecked: (has: Bool, at: Date)?
    @MainActor static func hasPassword() -> Bool {
        if let passwordChecked, Date().timeIntervalSince(passwordChecked.at) < (passwordChecked.has ? 600 : 60) { return passwordChecked.has }
        let has = !succeeds("/usr/bin/dscl", [".", "-authonly", NSUserName(), ""])
        passwordChecked = (has, Date())
        return has
    }
}
