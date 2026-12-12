// "Make it passwordless": one switch in Sparehost's settings, so an agent driving the virtual Mac is never stopped by
// a password box. Runs inside the virtual Mac.
//
// On: 1. sudo needs no password (/etc/sudoers.d/sparehost-nopasswd)  2. the account's password becomes blank, the way
//     the account changes its own (so its secure token stays valid), and the login keychain's with it (1.0.2)
//     3. logs in by itself at every start  4. no password after sleep or the screen saver  5. most "wants to make
//     changes" boxes say yes by themselves (macOS's authorization rules, each original kept in
//     /Library/Application Support/Sparehost/authdb-backup; on macOS 26 Users & Groups needs
//     system.services.directory.configure). Privacy & Security's permission switches still show an unlock box, which
//     opens with an empty field once the password is blank (vm1, 2026-12-11).
// Off: a new password (keychain too), then the rest back as it was.
// Keep it awake and Keep it unlocked (KeepSwitches.swift) use the same start: GuestScript.common.
// Passwords arrive from Sparehost's switch or `sparehost set`, are handed to the script on its standard input, and are
// never written to a file or a log here. The script prints one line per step: "OK|…", "WARN|…" or "FAIL|…".
import Foundation

enum GuestScript {
    /// Reads the current password (and, for passwordless off, the new one), checks this is a virtual Mac and the
    /// password is right, then defines S: admin commands, with no password when passwordless's rule is there, else
    /// with sudo and the password, else (a blank password, which sudo may refuse) through macOS's own authorization.
    static let common = #"""
    set -u
    IFS= read -r PW || PW=
    IFS= read -r NPW || NPW=
    U=$(id -un)
    r() { printf '%s|%s\n' "$1" "$2"; }
    case "$(sysctl -n hw.model 2>/dev/null)" in VirtualMac*) ;; *) r FAIL "This only runs inside Sparehost's virtual Mac."; exit 1 ;; esac
    dscl . -authonly "$U" "$PW" >/dev/null 2>&1 || { r FAIL "That password was not accepted."; exit 1; }
    dseditgroup -o checkmember -m "$U" admin >/dev/null 2>&1 || { r FAIL "The account $U is not an administrator."; exit 1; }
    A() { /usr/bin/osascript - "$PW" "$@" >/dev/null 2>&1 <<'OSA'
    on run argv
      set command to ""
      repeat with i from 2 to count of argv
        set command to command & quoted form of (item i of argv) & " "
      end repeat
      do shell script command password (item 1 of argv) with administrator privileges
    end run
    OSA
    }
    if sudo -n true 2>/dev/null; then S() { sudo -n "$@"; }
    elif [ -n "$PW" ] && printf '%s\n' "$PW" | sudo -S -k -v -p '' 2>/dev/null; then S() { printf '%s\n' "$PW" | sudo -S -p '' "$@"; }
    elif A /usr/bin/true; then S() { A "$@"; }
    else r FAIL "macOS didn't allow admin commands with that password."; exit 1; fi
    B="/Library/Application Support/Sparehost/authdb-backup"
    F=/etc/sudoers.d/sparehost-nopasswd
    K="$HOME/Library/Keychains/login.keychain-db"
    D="$HOME/Library/Application Support/Sparehost Companion"
    mkdir -p "$D"
    TMP=$(mktemp)
    trap 'rm -f "$TMP" "$TMP.r"' EXIT
    # Changes the account's own password from $1 to $2 as the account would (keeps its secure token), then the login
    # keychain's to match. Prints nothing; returns 1 if macOS refused.
    newpassword() {
      sysadminctl -newPassword "$2" -oldPassword "$1" >/dev/null 2>&1 || dscl . -passwd "/Users/$U" "$1" "$2" >/dev/null 2>&1 || true
      dscl . -authonly "$U" "$2" >/dev/null 2>&1 || return 1
      [ -f "$K" ] && { security set-keychain-password -o "$1" -p "$2" "$K" >/dev/null 2>&1 || KEYCHAIN=kept; }
      return 0
    }
    """#
}

enum Passwordless {
    static let sudoers = "/etc/sudoers.d/sparehost-nopasswd"

    /// On when the sudoers file is there (the step that makes the rest possible).
    static var isOn: Bool { FileManager.default.fileExists(atPath: sudoers) }

    static let on = GuestScript.common + #"""

    printf '# Sparehost: admin commands need no password. Turn it off in Sparehost Settings.\n%s ALL=(ALL) NOPASSWD: ALL\n' "$U" > "$TMP"
    if S /usr/sbin/visudo -cf "$TMP" >/dev/null 2>&1 && S /usr/bin/install -m 0440 -o root -g wheel "$TMP" "$F" 2>/dev/null; then
      sudo -k; sudo -n true 2>/dev/null && { r OK "Admin commands need no password"; S() { sudo -n "$@"; }; } || r WARN "Admin commands still ask"
    else r WARN "Admin commands still ask (could not add the rule)"; fi

    if [ -z "$PW" ]; then r OK "No password (it had none)"
    else
      KEYCHAIN=changed
      if newpassword "$PW" ""; then
        PW=
        [ "$KEYCHAIN" = changed ] && r OK "No password (the login keychain's too)" || r WARN "No password, but the login keychain kept the old one"
      else r WARN "macOS kept its password"; fi
    fi

    if fdesetup status 2>/dev/null | grep -q "FileVault is On"; then
      r WARN "Can't log in by itself while FileVault is on"
    elif S /usr/sbin/sysadminctl -autologin set -userName "$U" -password "$PW" >/dev/null 2>&1 \
         && [ "$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null)" = "$U" ]; then
      r OK "Logs in by itself"
    else r WARN "macOS did not take logging in by itself"; fi

    if sysadminctl -screenLock off -password "$PW" >/dev/null 2>&1; then r OK "No password after sleep"
    else r WARN "Still asks after sleep"; fi

    S /bin/mkdir -p "$B" 2>/dev/null
    rights="system.privilege.admin system.preferences system.preferences.accounts system.preferences.datetime
    system.preferences.energysaver system.preferences.network system.preferences.printing system.preferences.security
    system.preferences.sharing system.preferences.softwareupdate system.preferences.startupdisk system.preferences.timemachine
    system.preferences.parental-controls system.preferences.nvram system.services.systemconfiguration.network
    system.install.apple-software system.install.software system.install.app-store-software
    com.apple.SoftwareUpdate.modify-settings com.apple.SoftwareUpdate.scan system.services.directory.configure"
    n=0; m=0
    for x in $rights; do
      security authorizationdb read "$x" > "$TMP.r" 2>/dev/null || continue
      m=$((m+1))
      [ -f "$B/$x.plist" ] || S /bin/cp "$TMP.r" "$B/$x.plist" 2>/dev/null
      S /usr/bin/security authorizationdb write "$x" allow >/dev/null 2>&1 && n=$((n+1))
    done
    [ "$n" -gt 0 ] && r OK "$n of $m password boxes say yes by themselves" || r WARN "Password boxes unchanged"
    PW=; NPW=
    """#

    /// NPW is the new password (Sparehost refuses a blank one here).
    static let off = GuestScript.common + #"""

    [ -n "$NPW" ] || { r FAIL "Turning passwordless off needs a new password."; exit 1; }
    KEYCHAIN=changed
    newpassword "$PW" "$NPW" || { r FAIL "macOS didn't take the new password. Nothing was changed."; exit 1; }
    PW=$NPW
    [ "$KEYCHAIN" = changed ] && r OK "New password set (the login keychain's too)" || r WARN "New password set, but the login keychain kept the old one"

    n=0
    if [ -d "$B" ]; then
      for f in "$B"/*.plist; do
        [ -e "$f" ] || continue
        x=$(basename "$f" .plist)
        S /bin/sh -c 'security authorizationdb write "$1" < "$2"' _ "$x" "$f" >/dev/null 2>&1 && n=$((n+1))
      done
      S /bin/rm -rf "/Library/Application Support/Sparehost" 2>/dev/null
    fi
    r OK "$n password boxes back as they were"
    sysadminctl -screenLock immediate -password "$PW" >/dev/null 2>&1 && r OK "Password after sleep" || r WARN "Screen lock unchanged"
    S /usr/sbin/sysadminctl -autologin off >/dev/null 2>&1 && r OK "Login screen back" || r WARN "Still logs in by itself"
    S /bin/rm -f "$F" 2>/dev/null && r OK "Admin commands ask again" || r WARN "Admin commands still need no password"
    sudo -k
    PW=; NPW=
    """#
}

enum GuestScriptRunner {
    /// Runs a script off the main thread; returns its lines ("OK|…", "WARN|…", "FAIL|…"). The passwords go in on its
    /// standard input, one per line, and nowhere else.
    static func run(_ script: String, password: String, newPassword: String = "") async -> [String] {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", script]
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return ["FAIL|Could not start: \(error.localizedDescription)"] }
            input.fileHandleForWriting.write(Data((password + "\n" + newPassword + "\n").utf8))
            try? input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
                .filter { $0.hasPrefix("OK|") || $0.hasPrefix("WARN|") || $0.hasPrefix("FAIL|") }
            return lines.isEmpty ? ["FAIL|The change did not run"] : lines
        }.value
    }
}
