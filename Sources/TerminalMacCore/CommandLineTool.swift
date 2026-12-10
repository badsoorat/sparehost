import Foundation
import Darwin

/// The `sparehost` command: HOME/.local/bin/sparehost pointing at a Sparehost app. Sparehost adds it by itself when it
/// starts (`installAtStart`); Settings ▸ General shows it and can remove it.
/// `pointTerminalMacHere` can point terminal-mac's own command here too, for scripts written for terminal-mac.
/// It only ever swaps links it recognises (a Sparehost's or terminal-mac's own), in one step; anything else is left
/// alone.
public struct CommandLineTool {
    public enum LinkState: Equatable { case missing, here, sparehost, terminalMac, foreign }
    public let executable: URL
    public let home: URL
    public init(executable: URL, home: URL) {
        self.executable = executable.standardizedFileURL.resolvingSymlinksInPath()
        self.home = home
    }
    public var bin: URL { home.appendingPathComponent(".local/bin") }
    public var sparehost: URL { bin.appendingPathComponent("sparehost") }
    public var terminalMac: URL { bin.appendingPathComponent("terminal-mac") }
    /// Where terminal-mac's own link is written down before it is pointed here, so it can be put back.
    public var record: URL { home.appendingPathComponent(".local/lib/sparehost/original-link.txt") }

    public func display(_ url: URL) -> String { url.path.replacingOccurrences(of: home.path, with: "~") }

    public func state(_ link: URL) -> LinkState {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: link.path) else { return .missing }
        guard attributes[.type] as? FileAttributeType == .typeSymbolicLink,
              let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else { return .foreign }
        let resolved = URL(fileURLWithPath: target, relativeTo: link.deletingLastPathComponent()).standardizedFileURL.resolvingSymlinksInPath()
        if resolved.path == executable.path { return .here }
        if target.hasSuffix(".app/Contents/MacOS/sparehost") { return .sparehost }
        if target.hasSuffix("/TerminalMac.app/Contents/MacOS/terminal-mac") && target.contains("/lib/terminal-mac/") { return .terminalMac }
        return .foreign
    }
    public var terminalMacState: LinkState { state(terminalMac) }

    /// Installs `sparehost`, or points a link left by another copy of Sparehost here.
    public func installSparehost() throws -> String {
        switch state(sparehost) {
        case .here: return "\(display(sparehost)) already runs this Sparehost."
        case .foreign, .terminalMac: throw Failure("There is already a different file at \(display(sparehost)). Sparehost left it as it is.")
        case .missing, .sparehost:
            try point(sparehost)
            return "\(display(sparehost)) → this Sparehost"
        }
    }

    public func pointTerminalMacHere() throws -> String {
        switch state(terminalMac) {
        case .here: return "\(display(terminalMac)) already runs this Sparehost."
        case .missing, .foreign: throw Failure("\(display(terminalMac)) is not terminal-mac's own link. Sparehost left it as it is.")
        case .terminalMac:
            // Written once: the first link found is terminal-mac's own copy.
            if !FileManager.default.fileExists(atPath: record.path) {
                try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: terminalMac.path)
                try Data((target + "\n").utf8).write(to: record, options: .atomic)
            }
            try point(terminalMac)
            return "\(display(terminalMac)) → this Sparehost (its old link is written down in \(display(record)))"
        case .sparehost:
            try point(terminalMac)
            return "\(display(terminalMac)) → this Sparehost"
        }
    }

    // MARK: Added by itself when Sparehost starts

    public enum StartResult: Equatable { case installed, alreadyHere, leftAlone, notFromHere, failed(String) }

    /// A copy opened from the disk image, or one macOS runs from a hidden spot because it hasn't been moved out of
    /// Downloads yet: a link to it would break once the disk is ejected or the app is moved, so nothing is added.
    public var runsFromTemporaryPlace: Bool {
        executable.path.hasPrefix("/Volumes/") || executable.path.contains("/AppTranslocation/")
    }

    /// True when a link leads to a program that is still there.
    func leadsToAnExistingApp(_ link: URL) -> Bool {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else { return false }
        return FileManager.default.fileExists(atPath: URL(fileURLWithPath: target, relativeTo: link.deletingLastPathComponent()).path)
    }

    /// Adds `sparehost` when nothing is there, or takes over a link left by a copy of Sparehost that is gone. A link to another copy that still exists belongs to that copy, and any other file is
    /// the user's: both are left alone.
    public func installAtStart() -> StartResult {
        guard !runsFromTemporaryPlace else { return .notFromHere }
        switch state(sparehost) {
        case .here: return .alreadyHere
        case .foreign, .terminalMac: return .leftAlone
        case .sparehost where leadsToAnExistingApp(sparehost): return .leftAlone
        case .missing, .sparehost:
            do { _ = try installSparehost(); return .installed } catch { return .failed(error.localizedDescription) }
        }
    }

    /// Removes the command, only when it is a link to a Sparehost.
    public func removeSparehost() throws {
        guard [.here, .sparehost].contains(state(sparehost)) else {
            throw Failure("\(display(sparehost)) is not Sparehost's link. Sparehost left it as it is.")
        }
        try FileManager.default.removeItem(at: sparehost)
    }

    /// A new link, then a rename over the old one: never a file's contents, never a half-written link.
    private func point(_ link: URL) throws {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let temporary = bin.appendingPathComponent(".\(link.lastPathComponent).sparehost-\(getpid())")
        try? FileManager.default.removeItem(at: temporary)
        try FileManager.default.createSymbolicLink(atPath: temporary.path, withDestinationPath: executable.path)
        guard rename(temporary.path, link.path) == 0 else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: temporary)
            throw Failure("Could not write \(display(link)): \(reason)")
        }
    }
}
