import Foundation
import Darwin
import TerminalMacCore

/// A macOS, Windows or (1.5.0) Ubuntu machine's storage (1.4.4). Settings writes down the size it is to have; its next start makes its disk that
/// long. The work is done on a copy that takes no space (APFS), which takes the disk's place only once it is finished, so a
/// power cut or an error leaves the machine as it was.
struct MachineStorage {
    let directory: URL
    let guest: GuestOS
    private static let gib: UInt64 = 1_073_741_824

    var disk: URL { directory.appendingPathComponent(guest == .windows ? QEMUCommand.disk : "disk.img") }
    private var copy: URL { directory.appendingPathComponent("disk-raising.img") }
    /// There until Windows has taken the added room for itself (Sparehost Companion asks it to).
    var waiting: URL { directory.appendingPathComponent("storage.raised") }

    /// Its disk's length now.
    var ownGiB: Int? { ((try? FileManager.default.attributesOfItem(atPath: disk.path))?[.size] as? UInt64).map { Int($0 / Self.gib) } }

    /// The sizes it can have now. One size: this Mac has no room for more, or its disk can't be raised.
    func choices(current: Int) -> [Int] {
        guard let own = ownGiB, layoutProblem == nil else { return [current] }
        return DiskGrowth.raisedSizes(own: own, current: current, freeBytes: DiskSpace.free(at: directory))
    }
    /// Why this disk can't be raised at all; nil when it can.
    var layoutProblem: String? {
        do { _ = try DiskGrowth.system(DiskGrowth.table(of: disk), guest); return nil } catch { return error.localizedDescription }
    }
    /// Why it can't have that storage; nil when it can.
    func refusal(storage size: Int, current: Int) -> String? {
        if size == current { return nil }
        guard let own = ownGiB else { return "Its disk is missing." }
        let least = DiskGrowth.minimumGiB(guest)
        if size < least { return "\(guest == .windows ? "Windows 11" : guest == .ubuntu ? "Ubuntu" : "A virtual Mac") needs at least \(least) GB." }
        if size < own { return "Its storage can't go below \(own) GB, the size it has. For less, make a new one." }
        if size == own { return nil }
        if let layoutProblem { return layoutProblem }
        return DiskGrowth.fits(size, over: own, freeBytes: DiskSpace.free(at: directory)) ? nil : "This Mac doesn't have enough free disk space for that."
    }
    func isPending(_ machine: Machine) -> Bool { ownGiB.map { machine.diskGiB > $0 } ?? false }

    /// Before a start: raises its disk when Settings asked for more.
    func raise(_ machine: Machine, log: (String) -> Void) async throws {
        try? FileManager.default.removeItem(at: copy)   // left when the power was cut while raising
        guard machine.installed, let own = ownGiB, machine.diskGiB > own else { return }
        let lock = try RuntimeLock.take(directory)
        defer { close(lock) }
        log("storage: raising it from \(own) to \(machine.diskGiB) GB")
        do {
            guard clonefile(disk.path, copy.path, 0) == 0 else { throw Failure("its disk couldn't be copied (\(String(cString: strerror(errno)))).") }
            let (from, to, guest) = (disk, copy, guest)
            let before = try DiskGrowth.system(DiskGrowth.table(of: from), guest)
            try await Task.detached { try DiskGrowth.grow(to, from: from, to: UInt64(machine.diskGiB) * Self.gib) }.value
            if guest == .windows {
                try Data("\(machine.diskGiB)\n".utf8).write(to: waiting, options: .atomic)
            } else if guest == .ubuntu {
                // Ubuntu takes the added room itself as it starts (sparehost-grow, UbuntuSetup).
                let after = try DiskGrowth.system(DiskGrowth.table(of: copy), guest)
                guard after.first == before.first else { throw Failure("Ubuntu's part of the disk moved.") }
            } else {
                try await enlargeMacOS(part: before.index + 1)
                let after = try DiskGrowth.system(DiskGrowth.table(of: copy), guest)
                guard after.first == before.first, after.bytes > before.bytes else { throw Failure("macOS's part of the disk didn't grow.") }
            }
            guard rename(copy.path, disk.path) == 0 else { throw Failure("its new disk couldn't be put in place (\(String(cString: strerror(errno)))).") }
        } catch {
            try? FileManager.default.removeItem(at: copy)
            if guest == .windows { try? FileManager.default.removeItem(at: waiting) }
            log("storage: not raised: \(error.localizedDescription)")
            throw NotRaised(own: own)
        }
        log("storage: it has \(machine.diskGiB) GB")
    }
    struct NotRaised: LocalizedError {
        let own: Int
        var errorDescription: String? { "Its storage couldn't be raised. Nothing in it changed, and it still has \(own) GB. Start it again to use it as before." }
    }

    /// Apple's diskutil checks the disk, then gives macOS the room behind it. The copy is attached to this Mac for those
    /// seconds, and none of its volumes are opened.
    private func enlargeMacOS(part: Int) async throws {
        let attached = await Self.run("/usr/bin/hdiutil", ["attach", "-plist", "-nomount", "-nobrowse", "-noverify", "-imagekey", "diskimage-class=CRawDiskImage", copy.path])
        guard attached.status == 0, let plist = try? PropertyListSerialization.propertyList(from: attached.output, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let device = entities.first(where: { $0["content-hint"] as? String == "GUID_partition_scheme" })?["dev-entry"] as? String else {
            throw Failure("its disk couldn't be opened on this Mac.")
        }
        let resized = await Self.run("/usr/sbin/diskutil", ["apfs", "resizeContainer", "\(device)s\(part)", "0"])
        var detached = false
        for attempt in 0..<10 where !detached {
            detached = await Self.run("/usr/bin/hdiutil", ["detach", device] + (attempt == 9 ? ["-force"] : [])).status == 0
            if !detached { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        guard resized.status == 0 else {
            throw Failure("diskutil: " + String(decoding: resized.output, as: UTF8.self).split(separator: "\n").suffix(2).joined(separator: " "))
        }
        guard detached else { throw Failure("its disk couldn't be closed on this Mac.") }
    }

    private static func run(_ tool: String, _ arguments: [String]) async -> (status: Int32, output: Data) {
        await Task.detached {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: tool); process.arguments = arguments
            process.standardOutput = pipe; process.standardError = tool.hasSuffix("diskutil") ? pipe : FileHandle.nullDevice; process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch { return (-1, Data(error.localizedDescription.utf8)) }
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, output)
        }.value
    }
}
