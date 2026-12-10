// "Make the virtual Mac passwordless": one toggle in Sparehost's settings, so an agent driving the virtual Mac is never
// stopped by a password box. Runs inside the virtual Mac.
//
// On: 1. sudo needs no password (/etc/sudoers.d/sparehost-nopasswd)  2. logs in by itself at every start
//     3. no password after sleep or the screen saver  4. most "wants to make changes" boxes say yes by themselves
//     (macOS's authorization rules, each original kept in /Library/Application Support/Sparehost/authdb-backup).
// Off: all four back as they were.
// The password arrives once from Sparehost's toggle, is handed to the script on its standard input, and is never
// written to a file or a log here. The script prints one line per step: "OK|…", "WARN|…" or "FAIL|…".
import Foundation

enum Passwordless {
    static let sudoers = "/etc/sudoers.d/sparehost-nopasswd"

    /// On when the sudoers file is there (the step that makes the rest possible).
    static var isOn: Bool { FileManager.default.fileExists(atPath: sudoers) }

    static let common = #"""
    set -u
    IFS= read -r PW
    U=$(id -un)
    r() { printf '%s|%s\n' "$1" "$2"; }
    S() { printf '%s\n' "$PW" | sudo -S -p '' "$@"; }
    case "$(sysctl -n hw.model 2>/dev/null)" in VirtualMac*) ;; *) r FAIL "This only runs inside Sparehost's virtual Mac."; exit 1 ;; esac
    printf '%s\n' "$PW" | sudo -S -k -v -p '' 2>/dev/null || { r FAIL "That password was not accepted."; exit 1; }
    dseditgroup -o checkmember -m "$U" admin >/dev/null 2>&1 || { r FAIL "The account $U is not an administrator."; exit 1; }
    B="/Library/Application Support/Sparehost/authdb-backup"
    F=/etc/sudoers.d/sparehost-nopasswd
    TMP=$(mktemp)
    trap 'rm -f "$TMP" "$TMP.r"' EXIT
    """#

    static let on = common + #"""

    printf '# Sparehost: admin commands need no password. Turn it off in Sparehost Settings.\n%s ALL=(ALL) NOPASSWD: ALL\n' "$U" > "$TMP"
    if S visudo -cf "$TMP" >/dev/null 2>&1 && S install -m 0440 -o root -g wheel "$TMP" "$F" 2>/dev/null; then
      sudo -k; sudo -n true 2>/dev/null && r OK "Admin commands need no password" || r WARN "Admin commands still ask"
    else r WARN "Admin commands still ask (could not add the rule)"; fi

    if fdesetup status 2>/dev/null | grep -q "FileVault is On"; then
      r WARN "Can't log in by itself while FileVault is on"
    elif S sysadminctl -autologin set -userName "$U" -password "$PW" >/dev/null 2>&1 \
         && [ "$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null)" = "$U" ]; then
      r OK "Logs in by itself"
    else r WARN "macOS did not take logging in by itself"; fi

    if sysadminctl -screenLock off -password "$PW" >/dev/null 2>&1; then r OK "No password after sleep"
    else r WARN "Still asks after sleep"; fi

    S mkdir -p "$B" 2>/dev/null
    rights="system.privilege.admin system.preferences system.preferences.accounts system.preferences.datetime
    system.preferences.energysaver system.preferences.network system.preferences.printing system.preferences.security
    system.preferences.sharing system.preferences.softwareupdate system.preferences.startupdisk system.preferences.timemachine
    system.preferences.parental-controls system.preferences.nvram system.services.systemconfiguration.network
    system.install.apple-software system.install.software system.install.app-store-software
    com.apple.SoftwareUpdate.modify-settings com.apple.SoftwareUpdate.scan"
    n=0; m=0
    for x in $rights; do
      security authorizationdb read "$x" > "$TMP.r" 2>/dev/null || continue
      m=$((m+1))
      [ -f "$B/$x.plist" ] || S cp "$TMP.r" "$B/$x.plist" 2>/dev/null
      S security authorizationdb write "$x" allow >/dev/null 2>&1 && n=$((n+1))
    done
    [ "$n" -gt 0 ] && r OK "$n of $m password boxes say yes by themselves" || r WARN "Password boxes unchanged"
    PW=
    """#

    static let off = common + #"""

    n=0
    if [ -d "$B" ]; then
      for f in "$B"/*.plist; do
        [ -e "$f" ] || continue
        x=$(basename "$f" .plist)
        S /bin/sh -c 'security authorizationdb write "$1" < "$2"' _ "$x" "$f" >/dev/null 2>&1 && n=$((n+1))
      done
      S rm -rf "/Library/Application Support/Sparehost" 2>/dev/null
    fi
    r OK "$n password boxes back as they were"
    sysadminctl -screenLock immediate -password "$PW" >/dev/null 2>&1 && r OK "Password after sleep" || r WARN "Screen lock unchanged"
    S sysadminctl -autologin off >/dev/null 2>&1 && r OK "Login screen back" || r WARN "Still logs in by itself"
    S rm -f "$F" 2>/dev/null && r OK "Admin commands ask again" || r WARN "Admin commands still need no password"
    sudo -k
    PW=
    """#

    /// Runs the script off the main thread; returns its lines ("OK|…", "WARN|…", "FAIL|…").
    static func run(turnOn: Bool, password: String) async -> [String] {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", turnOn ? on : off]
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return ["FAIL|Could not start: \(error.localizedDescription)"] }
            input.fileHandleForWriting.write(Data((password + "\n").utf8))
            try? input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
                .filter { $0.hasPrefix("OK|") || $0.hasPrefix("WARN|") || $0.hasPrefix("FAIL|") }
            return lines.isEmpty ? ["FAIL|The change did not run"] : lines
        }.value
    }
}
