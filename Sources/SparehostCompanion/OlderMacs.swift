// (2026-12-10): Sparehost Companion runs on macOS 12 and later inside the virtual Mac, not only 14 and later.
// It is built for macOS 12 by its own small package (source/companion/Package.swift); Sparehost itself stays macOS 14.
// What differs on the older versions lives here:
//   GuestOS       which macOS this virtual Mac runs, for Sparehost (the "state" answer; it names tabs "macOS Sonoma 14.8")
//   LoginItem     open at every login: SMAppService on macOS 13 and later, a per-user LaunchAgent on macOS 12
//   SharedFolder  macOS 13 and later mount the shared folder by themselves; on macOS 12 the companion tries to
// Apple: macOS guests can use shared folders from macOS 13 (Ventura). A macOS 12 guest may have no virtio-fs at all;
// then SharedFolder says so in the log and Sparehost's clipboard and passwordless can't reach it.
import Foundation
import ServiceManagement
import Darwin
import ClipboardSync

/// A sysctl text value ("hw.model", "kern.osversion"), or nil.
func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var bytes = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
    return String(cString: bytes)
}

enum GuestOS {
    /// "14.8.0": major.minor.patch, always three parts.
    static var version: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
    /// "23J21": the build, as `sw_vers -buildVersion` shows it.
    static var build: String { sysctlString("kern.osversion") ?? "?" }
}

enum LoginItem {
    /// macOS 12's way: ~/Library/LaunchAgents/io.github.badsoorat.sparehost.companion.login.plist opens the installed copy at login.
    static let label = CompanionLink.bundleID + ".login"
    static var launchAgent: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    /// Open at every login. macOS 13 and later: SMAppService (macOS shows its own note once). macOS 12 has no
    /// SMAppService, so a per-user LaunchAgent runs `open` on this copy (the one in ~/Applications) at each login.
    static func register() throws {
        if #available(macOS 13, *) {
            try SMAppService.mainApp.register()
        } else {
            let job: [String: Any] = ["Label": label,
                                      "ProgramArguments": ["/usr/bin/open", Bundle.main.bundleURL.path],
                                      "RunAtLoad": true,
                                      "LimitLoadToSessionType": "Aqua",
                                      "ProcessType": "Interactive"]
            let data = try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
            try FileManager.default.createDirectory(at: launchAgent.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: launchAgent, options: .atomic)
        }
    }
}

enum SharedFolder {
    /// Where Sparehost's shared folders appear inside the virtual Mac (control/ and tools/ in it).
    static let mountPoint = "/Volumes/My Shared Files"
    /// VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag, the tag Sparehost gives the share.
    static let tag = "com.apple.virtio-fs.automount"
    static let tool = "/sbin/mount_virtiofs"

    /// Whether something is mounted at /Volumes/My Shared Files.
    static var isMounted: Bool {
        var info = statfs()
        guard statfs(mountPoint, &info) == 0 else { return false }
        let on = withUnsafeBytes(of: &info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return on == mountPoint
    }

    /// Ready to start: Sparehost's control folder is there, or the share is mounted (without control/ the companion
    /// says "Is this the virtual Mac Sparehost started?", as before).
    static func isReady(_ control: URL) -> Bool { FileManager.default.fileExists(atPath: control.path) || isMounted }

    /// macOS 13 and later mount it by themselves (at login it may take a moment): the companion only waits, so it
    /// never races macOS's own mount. macOS 12 doesn't, so the companion mounts it.
    static var mountsItself: Bool {
        if #available(macOS 13, *) { return false }
        return true
    }

    /// Whether this macOS can mount a virtio-fs share at all.
    static var canMount: Bool { FileManager.default.isExecutableFile(atPath: tool) }

    /// One try, off the main thread: makes the mount point and mounts the share there. /Volumes belongs to root, so
    /// it tries as this user first, then with `sudo -n` (works without a password only when Make Sparehost
    /// passwordless is on; it never asks). Returns nil when it is mounted, else why not, for the log.
    static func mount() async -> String? {
        await Task.detached { () -> String? in
            let script = #"""
            set -u
            mp=$1; tag=$2; made=0
            if [ ! -d "$mp" ]; then mkdir -p "$mp" || exit 1; made=1; fi
            "$3" "$tag" "$mp" && exit 0
            [ "$made" = 1 ] && rmdir "$mp" 2>/dev/null
            exit 1
            """#
            let arguments = ["/bin/sh", "-c", script, "sh", mountPoint, tag, tool]
            let plain = run(arguments)
            if plain.status == 0 || isMounted { return nil }
            let admin = run(["/usr/bin/sudo", "-n"] + arguments)
            if admin.status == 0 || isMounted { return nil }
            return "as this user: \(plain.message.isEmpty ? "failed" : plain.message); with admin rights: "
                + (admin.message.isEmpty ? "failed" : admin.message)
        }.value
    }

    /// Runs a command for at most `seconds`; its exit status and the last line it wrote to standard error.
    static func run(_ arguments: [String], seconds: Int = 20) -> (status: Int32, message: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        let errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        if done.wait(timeout: .now() + .seconds(seconds)) == .timedOut {
            process.terminate()
            return (-1, "no answer in \(seconds) s")
        }
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (process.terminationStatus, text.split(separator: "\n").last.map(String.init) ?? "")
    }
}
