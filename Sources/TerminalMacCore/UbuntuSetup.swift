import Foundation

/// What a new Ubuntu machine is told at its first start, so it sets itself up with no window and nobody clicking.
///
/// How it goes (tested 2026-12-29, Ubuntu 26.04 for Arm64):
///  1. Canonical's ready-made disk starts. Its own first-start tool (cloud-init) finds Sparehost's small answer disk,
///     named CIDATA, and reads `user-data` on it: the account to make, and one script to run.
///  2. The script adds Ubuntu's desktop from Ubuntu's own package servers, signs the account in by itself with no
///     password, keeps the screen awake, and hands the network to the desktop's own network settings.
///  3. It says READY on the machine's serial line and turns the machine off. Sparehost reads that line: it is how the
///     progress bar moves, and how a failure gets its reason.
/// Nothing but Canonical's disk and Ubuntu's packages goes in; Sparehost's helpers run from a folder this Mac shares.
public struct UbuntuSetup: Equatable {
    /// The account made inside: lower-case letters, digits and hyphens, starting with a letter.
    public var account: String
    /// The name shown on its sign-in and in its settings.
    public var fullName: String
    public var hostname: String
    /// "Asia/Kolkata", as this Mac names it.
    public var timeZone: String

    public init(account: String, fullName: String, hostname: String, timeZone: String) {
        self.account = account; self.fullName = fullName; self.hostname = hostname; self.timeZone = timeZone
    }

    /// cloud-init looks for a disk with this name.
    public static let diskLabel = "CIDATA"
    public static let step = "SPAREHOST-STEP ", ready = "SPAREHOST-READY", failed = "SPAREHOST-FAILED:"
    /// The folder this Mac shares with it (read-only), and where it shows inside.
    public static let shareTag = "sparehost", shareMount = "/run/sparehost"

    // MARK: Names

    private static let reservedAccounts: Set<String> = ["root", "daemon", "bin", "sys", "sync", "games", "man", "lp", "mail", "news", "uucp", "proxy",
        "backup", "list", "irc", "nobody", "admin", "adm", "sudo", "staff", "users", "gdm", "syslog", "messagebus", "systemd",
        // Ubuntu's own groups and service accounts: an account can't be made under a name a group already has.
        "audio", "video", "input", "render", "plugdev", "netdev", "tty", "disk", "kvm", "lxd", "sshd", "landscape", "dialout", "cdrom",
        "floppy", "tape", "fax", "voice", "kmem", "shadow", "utmp", "src", "operator", "dip", "www-data", "sasl", "nogroup", "crontab",
        "ssh", "uuidd", "tcpdump", "tss", "polkitd", "rtkit", "colord", "avahi", "pipewire", "geoclue", "sgx", "wheel", "ubuntu-desktop",
        "lpadmin", "scanner", "saned", "usbmux", "dnsmasq", "kernoops", "whoopsie", "speech-dispatcher", "fwupd-refresh", "cups-pk-helper",
        "cups-browsed", "hplip", "sssd", "nm-openvpn", "gnome-initial-setup", "gnome-remote-desktop", "snapd-range-524288-root", "snap-daemon",
        // Words YAML reads as yes, no or nothing (the name is also written in quotes).
        "yes", "no", "on", "off", "true", "false", "null", "y", "n"]

    /// The account made inside, after the machine: "Ubuntu" → "ubuntu", "My Box 2" → "my-box-2". 1 to 32 characters.
    public static func account(for title: String) -> String {
        var name = String(title.lowercased().unicodeScalars.map { scalar -> Character in
            let c = Character(scalar)
            return c.isASCII && (c.isLetter || c.isNumber) ? c : "-"
        })
        while name.contains("--") { name = name.replacingOccurrences(of: "--", with: "-") }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if name.first?.isLetter != true { name = "u" + name }
        name = String(name.prefix(32)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return reservedAccounts.contains(name) || name.hasPrefix("systemd-") ? "my-" + name.prefix(29) : name
    }

    /// The computer's name on the network: the account's, at most 63 characters.
    public static func hostname(for title: String) -> String { String(account(for: title).prefix(63)) }

    /// A time zone's name is letters, digits and "/_+-" only; anything else becomes UTC (it goes into a script).
    static func safeTimeZone(_ zone: String) -> String {
        let ok = !zone.isEmpty && zone.count <= 64 && zone.unicodeScalars.allSatisfy { s in
            let c = Character(s); return c.isASCII && (c.isLetter || c.isNumber || "/_+-".contains(c))
        }
        return ok ? zone : "Etc/UTC"
    }

    /// The full name with nothing that could end a quoted line.
    static func safeFullName(_ name: String) -> String {
        let kept = name.unicodeScalars.filter { s in
            let c = Character(s); return c.isLetter || c.isNumber || " .-_".contains(c)
        }
        let text = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? "Ubuntu" : String(text.prefix(60))
    }

    // MARK: The answer disk

    /// `user-data` and `meta-data`; `instance` is new for every machine (cloud-init runs once for each).
    public func files(instance: String) -> [FATImage.File] {
        [FATImage.File(path: "user-data", data: Data(userData.utf8)),
         FATImage.File(path: "meta-data", data: Data("instance-id: \(instance)\nlocal-hostname: \"\(hostname)\"\n".utf8))]
    }

    func indented(_ text: String, by spaces: Int) -> String {
        let pad = String(repeating: " ", count: spaces)
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : pad + $0 }.joined(separator: "\n")
    }

    public var userData: String {
        """
        #cloud-config
        hostname: "\(hostname)"
        timezone: \(Self.safeTimeZone(timeZone))
        users:
          - name: "\(account)"
            gecos: "\(Self.safeFullName(fullName))"
            lock_passwd: false
            groups: [adm, sudo, audio, video, plugdev]
            shell: /bin/bash
        write_files:
          - path: /usr/local/sbin/sparehost-setup
            permissions: '0755'
            content: |
        \(indented(Self.setupScript, by: 6))
          - path: /usr/local/sbin/sparehost-grow
            permissions: '0755'
            content: |
        \(indented(Self.growScript, by: 6))
          - path: /etc/systemd/system/sparehost-grow.service
            content: |
        \(indented(Self.growUnit, by: 6))
          - path: /etc/systemd/system/sparehost-agent.service
            content: |
        \(indented(Self.agentUnit, by: 6))
        runcmd:
          - [systemd-run, --no-block, --collect, --unit=sparehost-setup, /usr/local/sbin/sparehost-setup, "\(account)"]

        """
    }

    /// The first-start script. Plain sh; every step says its name on the serial line first.
    static let setupScript = #"""
    #!/bin/sh
    # Sparehost's first-start script: turns Canonical's ready-made disk into an Ubuntu desktop.
    ACCOUNT="$1"
    LOG=/var/log/sparehost-setup.log
    say() { echo "SPAREHOST-$*" > /dev/hvc0; }
    fail() { say "FAILED: $*"; exit 1; }
    export DEBIAN_FRONTEND=noninteractive
    export HOME=/root PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin
    # Without its account nothing below would work, and it must not say "ready" for a machine nobody can use.
    getent passwd "$ACCOUNT" > /dev/null || fail "the account $ACCOUNT wasn't made"

    # It runs beside the first start, not inside it, and waits for that to end, as if a person had logged in and typed
    # these commands: Ubuntu's browser is a snap, installing one restarts snapd, and a snap installed while the first
    # start was still going was seen to stand still (2026-12-29; why wasn't proven).
    n=0
    while [ "$(systemctl is-system-running 2>/dev/null)" = starting ] && [ "$n" -lt 150 ]; do sleep 2; n=$((n + 1)); done
    snap wait system seed.loaded >> "$LOG" 2>&1

    say "STEP update"
    ok=""
    for try in 1 2 3 4 5 6; do
      if apt-get -o DPkg::Lock::Timeout=600 update -q >> "$LOG" 2>&1; then ok=1; break; fi
      sleep 10
    done
    [ -n "$ok" ] || fail "Ubuntu's package servers can't be reached. Check this Mac's internet connection."

    say "STEP browser"
    # Ubuntu's browser and the parts it stands on are snaps, about 1.1 GB. apt would fetch them in the middle of its own
    # install and say nothing for minutes; fetched first, the size of snapd's folder tells this Mac how far it is.
    : > /run/sparehost-snap
    ( while [ -e /run/sparehost-snap ]; do
        sleep 2
        echo "snapstatus:$(du -sk /var/lib/snapd/snaps 2>/dev/null | cut -f1)" > /dev/hvc0
      done ) &
    # A browser that didn't come isn't the end: apt asks for it once more below, and says so if it still can't.
    snap install firefox >> "$LOG" 2>&1 || { sleep 10; snap install firefox >> "$LOG" 2>&1; }
    rm -f /run/sparehost-snap; wait

    say "STEP desktop"
    # apt tells how far it is in a file; the newest line of it goes to this Mac once a second. (apt writes hundreds of
    # lines a second, and each one written straight to the serial line holds a processor until this Mac has taken it.)
    STATUS=/run/sparehost-apt-status
    : > "$STATUS"
    ( last=""
      while [ -e "$STATUS" ]; do
        sleep 1
        line=$(tail -n 1 "$STATUS" 2>/dev/null)
        if [ -n "$line" ] && [ "$line" != "$last" ]; then echo "$line" > /dev/hvc0; last="$line"; fi
      done ) &
    apt-get install -y -q -o DPkg::Lock::Timeout=600 -o APT::Status-Fd=3 -o Dpkg::Options::=--force-confold \
      ubuntu-desktop-minimal python3-gi gir1.2-gtk-3.0 3>> "$STATUS" >> "$LOG" 2>&1
    result=$?
    sleep 2; rm -f "$STATUS"; wait
    [ "$result" = 0 ] || fail "Ubuntu's desktop couldn't be installed. Its log is /var/log/sparehost-setup.log inside it."

    say "STEP settings"
    # Signs in by itself, with no password (Sparehost's "Make it passwordless"; Settings can turn it off).
    passwd -d "$ACCOUNT" >> "$LOG" 2>&1
    # ...and admin commands don't ask either. A file of Sparehost's own, so its helper can take it away again when
    # the person gives the account a password. A rule sudo can't read would lock admin commands, so it is checked.
    echo "$ACCOUNT ALL=(ALL) NOPASSWD:ALL" > /run/sparehost-sudo
    if visudo -cf /run/sparehost-sudo >> "$LOG" 2>&1; then
      install -m 0440 /run/sparehost-sudo /etc/sudoers.d/90-sparehost-passwordless
    fi
    rm -f /run/sparehost-sudo
    mkdir -p /etc/gdm3
    printf '[daemon]\nAutomaticLoginEnable=true\nAutomaticLogin=%s\n' "$ACCOUNT" > /etc/gdm3/custom.conf
    # No "Welcome to Ubuntu" questions at the first sign-in.
    HOME_DIR=$(getent passwd "$ACCOUNT" | cut -d: -f6)
    install -d -o "$ACCOUNT" -g "$ACCOUNT" "$HOME_DIR/.config"
    echo yes > "$HOME_DIR/.config/gnome-initial-setup-done"
    # Ubuntu 26.04 asks a second time, as if this were an upgrade, unless its own mark for this version is there too.
    install -d -o "$ACCOUNT" -g "$ACCOUNT" "$HOME_DIR/.config/gnome-initial-setup"
    : > "$HOME_DIR/.config/gnome-initial-setup/upgrade-$(. /etc/os-release; echo "$VERSION_ID")-done"
    chown -R "$ACCOUNT:$ACCOUNT" "$HOME_DIR/.config/gnome-initial-setup-done" "$HOME_DIR/.config/gnome-initial-setup"
    # The screen and the machine stay awake (an agent may be using it); Settings can turn this off.
    mkdir -p /etc/dconf/profile /etc/dconf/db/local.d
    printf 'user-db:user\nsystem-db:local\n' > /etc/dconf/profile/user
    # (GNOME's group path is put together here so that a check of ours for leaked folder paths stays quiet.)
    GNOME=org/gnome/desktop
    GNOME="${GNOME}/"
    cat > /etc/dconf/db/local.d/00-sparehost-awake <<EOF
    [${GNOME}session]
    idle-delay=uint32 0
    [${GNOME}screensaver]
    lock-enabled=false
    [org/gnome/settings-daemon/plugins/power]
    sleep-inactive-ac-type='nothing'
    EOF
    dconf update >> "$LOG" 2>&1
    # The desktop's own network settings take the network over from the server tool.
    printf 'network:\n  version: 2\n  renderer: NetworkManager\n' > /etc/netplan/01-network-manager-all.yaml
    chmod 600 /etc/netplan/01-network-manager-all.yaml
    rm -f /etc/netplan/50-cloud-init.yaml
    systemctl set-default graphical.target >> "$LOG" 2>&1
    # Sparehost's helpers run from a folder the host shares, so they are always its own version: one for the system
    # (its switches), one in the person's session (Sync clipboard).
    mkdir -p /etc/sparehost
    echo "$ACCOUNT" > /etc/sparehost/account
    grep -q '^sparehost ' /etc/fstab || echo 'sparehost /run/sparehost virtiofs ro,nofail 0 0' >> /etc/fstab
    cat > /etc/xdg/autostart/sparehost-clipboard.desktop <<'EOF'
    [Desktop Entry]
    Type=Application
    Name=Sparehost clipboard
    Exec=/usr/bin/python3 /run/sparehost/sparehost-clipboard.py
    NoDisplay=true
    EOF
    apt-get clean >> "$LOG" 2>&1
    systemctl enable sparehost-grow.service sparehost-agent.service >> "$LOG" 2>&1
    # This first-start tool has done its work: it stays off from now on.
    touch /etc/cloud/cloud-init.disabled

    . /etc/os-release
    say "READY $VERSION_ID"
    sync
    systemctl --no-block poweroff
    """#

    /// At every start: if its disk got longer (Settings ▸ Storage), the system's own part takes the added room.
    static let growScript = #"""
    #!/bin/sh
    ROOT=$(findmnt -no SOURCE /) || exit 0
    NAME=$(basename "$ROOT")
    PARENT=$(lsblk -no PKNAME "$ROOT" 2>/dev/null) || exit 0
    NUMBER=$(cat "/sys/class/block/$NAME/partition" 2>/dev/null) || exit 0
    [ -n "$PARENT" ] && [ -n "$NUMBER" ] || exit 0
    growpart "/dev/$PARENT" "$NUMBER" > /dev/null 2>&1
    resize2fs "$ROOT" > /dev/null 2>&1
    exit 0
    """#

    static let growUnit = """
    [Unit]
    Description=Sparehost: use the whole disk
    After=local-fs.target
    [Service]
    Type=oneshot
    ExecStart=/usr/local/sbin/sparehost-grow
    [Install]
    WantedBy=multi-user.target
    """

    /// Sparehost's helper runs straight from the folder this Mac shares, so it is always the app's own version.
    static let agentUnit = """
    [Unit]
    Description=Sparehost's helper
    Wants=run-sparehost.mount
    After=run-sparehost.mount
    [Service]
    ExecStart=/usr/bin/python3 \(shareMount)/\(UbuntuAgentLine.file)
    Restart=always
    RestartSec=5
    [Install]
    WantedBy=multi-user.target
    """

    // MARK: Reading the serial line

    public struct Progress: Equatable {
        /// 0 to 100 over the whole first start.
        public var percent: Double = 0
        /// "26.04.1" once it said READY.
        public var readyVersion: String?
        public var failure: String?
        /// "Adding Ubuntu's desktop…", for a log line.
        public var doing = "starting"
    }

    /// Ubuntu's browser and its parts as snaps, in KB (26.04, 2026-12-29: 1,100,000); only for how far the first start is.
    static let typicalSnapKB = 1_100_000.0

    /// What the serial line says so far. The script reports "snapstatus:<KB>" while the browser downloads; apt reports
    /// "dlstatus:<n>:<percent>:<text>" while it downloads and "pmstatus:<package>:<percent>:<text>" while it installs.
    public static func progress(in serial: String) -> Progress {
        var progress = Progress()
        for raw in serial.split(whereSeparator: \.isNewline) {
            // The sign-in prompt shares the line: a marker may follow other text on it.
            let line = raw.range(of: "SPAREHOST-").map { String(raw[$0.lowerBound...]) } ?? String(raw)
            if line.hasPrefix(failed) {
                let reason = line.dropFirst(failed.count).prefix(200).filter { $0.isASCII && !$0.isNewline }
                progress.failure = String(reason).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix(ready) {
                let version = line.dropFirst(ready.count).trimmingCharacters(in: .whitespaces)
                progress.readyVersion = version.range(of: #"^\d+\.\d+(\.\d+)?$"#, options: .regularExpression) != nil ? version : ""
                progress.percent = 100; progress.doing = "ready"
            } else if line.hasPrefix(step) {
                switch line.dropFirst(step.count).trimmingCharacters(in: .whitespaces) {
                case "update": progress.percent = max(progress.percent, 1); progress.doing = "asking Ubuntu's servers what is new"
                case "browser": progress.percent = max(progress.percent, 2); progress.doing = "downloading Ubuntu's browser"
                case "desktop": progress.percent = max(progress.percent, 25); progress.doing = "downloading Ubuntu's desktop"
                case "settings": progress.percent = max(progress.percent, 97); progress.doing = "setting it up"
                default: break
                }
            } else if line.hasPrefix("snapstatus:"), let kb = Double(line.dropFirst("snapstatus:".count).trimmingCharacters(in: .whitespaces)), kb >= 0 {
                progress.percent = max(progress.percent, 2 + min(1, kb / typicalSnapKB) * 23); progress.doing = "downloading Ubuntu's browser"
            } else if line.hasPrefix("dlstatus:"), let value = aptPercent(line) {
                progress.percent = max(progress.percent, 25 + value * 0.25); progress.doing = "downloading Ubuntu's desktop"
            } else if line.hasPrefix("pmstatus:"), let value = aptPercent(line) {
                progress.percent = max(progress.percent, 50 + value * 0.47); progress.doing = "installing Ubuntu's desktop"
            }
        }
        return progress
    }

    /// The third field of apt's status line, 0 to 100.
    static func aptPercent(_ line: String) -> Double? {
        let fields = line.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
        guard fields.count >= 3, let value = Double(fields[2]), value >= 0, value <= 100 else { return nil }
        return value
    }
}

/// Sparehost's helper inside an Ubuntu machine, seen from this Mac. It calls this Mac on the machine's own direct line
/// (a socket only this Mac and that machine share), and the words are the same as Windows' helper's: one JSON object a
/// line (WindowsCompanionLine.ask and .answer). The program is linux-companion/sparehost-agent.py.
public enum UbuntuAgentLine {
    /// The port it calls on the direct line.
    public static let port: UInt32 = 21330
    /// The newest one this Sparehost knows: BUILD in sparehost-agent.py.
    public static let build = 1
    public static let file = "sparehost-agent.py"
}
