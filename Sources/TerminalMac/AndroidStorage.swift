import Foundation
import TerminalMacCore

/// A phone's storage (1.4.3). Android's own disk keeps the size it was made with: it is encrypted, and Android never grows it.
/// More storage is a second disk that Android itself joins to its internal storage ("adopted storage"), once per phone; it
/// can't be taken away again without erasing the phone, so storage only grows.
extension AndroidFolder {
    /// The added disk. The phone has it from its next start on once this file is here.
    var added: URL { avd.appendingPathComponent("sparehost-storage.qcow2") }
    /// Written once Android has joined it; it holds Android's own name for it. Joining erases a disk, so never again after this.
    private var joined: URL { avd.appendingPathComponent("sparehost-storage.joined") }

    /// What Android's own disk was made with.
    var ownDiskGiB: Int? { (try? String(contentsOf: config, encoding: .utf8)).flatMap(AndroidEmulator.ownDiskGiB) }
    var hasStarted: Bool { FileManager.default.fileExists(atPath: avd.appendingPathComponent("userdata-qemu.img").path) }
    var hasAdded: Bool { FileManager.default.fileExists(atPath: added.path) }

    /// The sizes this phone can have now. One size: it can't change (it was raised already, or this Mac has no room).
    func storageChoices(current: Int) -> [Int] {
        guard !hasAdded, let own = ownDiskGiB else { return [current] }
        let free = DiskSpace.empty(at: machine)
        return hasStarted ? AndroidEmulator.raisedSizes(own: own, current: current, freeBytes: free)
            : Set(AndroidEmulator.newSizes(freeBytes: free) + [current]).sorted()
    }

    /// Why this phone can't have that storage; nil when it can.
    func refusal(storage size: Int, current: Int) -> String? {
        if size == current { return nil }
        if hasAdded { return "Its storage was raised once already, to \(current) GB, and Android joins added storage only once. For more, make a new phone." }
        guard let own = ownDiskGiB else { return "This phone's settings file is missing." }
        let free = DiskSpace.empty(at: machine)
        if size < AndroidEmulator.minimumDiskGiB { return "An Android phone needs at least \(AndroidEmulator.minimumDiskGiB) GB." }
        guard hasStarted else {
            return AndroidEmulator.fitsNew(size, freeBytes: free) ? nil : "This Mac doesn't have enough free disk space for that."
        }
        if size < own { return "Its storage can't go below \(own) GB, the size it was made with: Android can't give storage back. For less, make a new phone." }
        return size == own || AndroidEmulator.fitsRaised(size, own: own, freeBytes: free) ? nil : "This Mac doesn't have enough free disk space for that."
    }

    /// Makes the added disk, before the start that brings it. It takes almost no space until it is used.
    func addStorage(_ gigabytes: Int) async throws {
        let fresh = avd.appendingPathComponent("sparehost-storage.new")
        try? FileManager.default.removeItem(at: fresh)
        let tool = AndroidSDK.root.appendingPathComponent("emulator/qemu-img")
        let r = await AndroidSDK.run(tool, ["create", "-q", "-f", "qcow2", fresh.path, "\(gigabytes)G"])
        guard r.status == 0 else { throw Failure("Couldn't make the added storage. Check the free disk space and try again.") }
        try FileManager.default.moveItem(at: fresh, to: added)
    }

    /// For the emulator's command line, last on it. On the PCI bus: on the usual one it takes the place of Android's own disks
    /// and the phone doesn't start.
    var addedArguments: [String] {
        guard hasAdded else { return [] }
        return ["-qemu", "-blockdev", "driver=qcow2,node-name=sparehost-storage,discard=unmap,file.driver=file,file.filename=" + QEMUCommand.escaped(added.path),
                "-device", "virtio-blk-pci,drive=sparehost-storage"]
    }

    /// Once Android runs: joins the added disk to its internal storage the first time, and moves the phone's files there.
    /// Whatever didn't finish goes on at the next start.
    func joinStorage(_ serial: String, log: @escaping (String) -> Void) async {
        guard hasAdded else { return }
        func shell(_ words: String..., seconds: Double = 30) async -> String { await AndroidSDK.adb(serial, ["shell"] + words, seconds: seconds).text }
        func volume(_ tries: Int) async -> String? {
            for i in 0..<tries {
                if i > 0 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                if let id = AndroidEmulator.joinedVolume(await shell("sm", "list-volumes", "private")) { return id }
            }
            return nil
        }
        var id = await volume(10)
        if id == nil, !FileManager.default.fileExists(atPath: joined.path) {
            // Joining erases the disk. One that Android knows already, only not ready yet, is left alone.
            let volumes = await shell("sm", "list-volumes", "private")
            guard volumes.contains("private mounted"), !AndroidEmulator.hasAddedVolume(volumes) else { return log("Android: the added storage isn't ready yet. It is used from the next start.") }
            guard let disk = AndroidEmulator.addedDisk(await shell("sm", "list-disks")) else { return log("Android: the added storage isn't there yet.") }
            _ = await shell("sm", "partition", disk, "private", seconds: 120)
            id = await volume(20)
        }
        guard let id else { return log("Android: the added storage didn't join. Shut the phone down and start it again.") }
        if !FileManager.default.fileExists(atPath: joined.path) {
            try? (id + "\n").write(to: joined, atomically: true, encoding: .utf8)
            log("Android: the added storage joined.")
        }
        guard await shell("sm", "get-primary-storage-uuid") != id else { return }
        let moved = await shell("pm", "move-primary-storage", id, seconds: 1800)
        log(moved.contains("Success") ? "Android: the phone's files are on the added storage now." : "Android: the phone's files stay where they were. \(moved)")
    }
}
