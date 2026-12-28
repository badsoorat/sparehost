import Foundation

/// Every switch in Sparehost ▸ Settings, by the name `sparehost settings` and `sparehost set` use (1.0.2), so an agent
/// can read and change them all without Sparehost's windows: General, Updates and each virtual Mac's own.
public struct SettingInfo: Equatable {
    public enum Scope: Equatable { case app, machine }
    public enum Kind: Equatable {
        /// Kept by Sparehost in its settings (vm.<name>.<key> for a virtual Mac's).
        case pref(key: String, fallback: Bool)
        /// The updater's own setting (Sparkle), in the same settings domain; its default comes from Info.plist.
        case updater(key: String)
        /// Changed inside the virtual Mac by Sparehost Companion: it must be running.
        case guest
        /// Sharp (2x) or standard (1x) screen: only while the virtual Mac is off.
        case screen
        /// Its memory in whole GB (1.2.2), read when it starts.
        case memory
        /// Its storage in whole GB (an Android phone's in 1.4.3, macOS and Windows in 1.4.4), read when it starts. It only grows.
        case storage
        /// Changed while the virtual Mac runs, by the process that runs it (1.1.4.1: Mute microphone; 1.1.5: Share
        /// camera); back to off at every start.
        case live
    }
    public let name: String
    public let scope: Scope
    public let title: String
    public let kind: Kind
    /// What `set` takes: on/off for switches, sharp/standard for the screen, a number of GB for the memory and storage.
    public var values: [String] { kind == .screen ? ["sharp", "standard"] : kind == .memory || kind == .storage ? ["GB"] : ["on", "off"] }
}

public enum SettingsCatalog {
    public static let all: [SettingInfo] = [
        SettingInfo(name: "toolbar-in-full-screen", scope: .app, title: "Keep toolbar in full screen", kind: .pref(key: "fullScreenBar", fallback: true)),
        SettingInfo(name: "ask-before-closing-tab", scope: .app, title: "Ask before closing a tab", kind: .pref(key: "askBeforeShutDown", fallback: true)),
        SettingInfo(name: "check-updates", scope: .app, title: "Check for updates automatically", kind: .updater(key: "SUEnableAutomaticChecks")),
        SettingInfo(name: "install-updates", scope: .app, title: "Install updates automatically", kind: .updater(key: "SUAutomaticallyUpdate")),
        SettingInfo(name: "clipboard", scope: .machine, title: "Sync clipboard", kind: .pref(key: "syncClipboard", fallback: false)),
        // 1.1.4: Apple's sound device, read when the virtual Mac starts (so a change applies at its next start).
        SettingInfo(name: "sound", scope: .machine, title: "Sound", kind: .pref(key: "sound", fallback: true)),
        SettingInfo(name: "microphone", scope: .machine, title: "Microphone", kind: .pref(key: "microphone", fallback: true)),
        // 1.1.4.1: the toolbar's Mute microphone, live: Sparehost Companion mutes the microphone inside it at once.
        SettingInfo(name: "mute", scope: .machine, title: "Mute microphone", kind: .live),
        // 1.1.5: a camera through OBS, set up by Sparehost (the Set Up Camera button; off until then), and the
        // toolbar's Share camera, live (off at every start).
        SettingInfo(name: "camera", scope: .machine, title: "Camera", kind: .pref(key: "camera", fallback: false)),
        SettingInfo(name: "share-camera", scope: .machine, title: "Share camera", kind: .live),
        SettingInfo(name: "passwordless", scope: .machine, title: "Make it passwordless", kind: .guest),
        SettingInfo(name: "unlocked", scope: .machine, title: "Keep it unlocked", kind: .guest),
        SettingInfo(name: "awake", scope: .machine, title: "Keep it awake", kind: .guest),
        SettingInfo(name: "screen", scope: .machine, title: "Screen", kind: .screen),
        SettingInfo(name: "memory", scope: .machine, title: "Memory", kind: .memory),
        SettingInfo(name: "storage", scope: .machine, title: "Storage", kind: .storage),
    ]

    /// What a Windows machine has of them; the others are not there for Windows yet, or are about macOS.
    public static let onWindows: Set<String> = ["clipboard", "sound", "microphone", "passwordless", "awake", "memory", "storage"]
    public static func macOnly(_ name: String) -> String { "\(name) is only for a virtual Mac. A Windows machine has: \(onWindows.sorted().joined(separator: ", "))." }
    /// What an Ubuntu machine has of them (1.5.0): everything but the camera, macOS's lock screen and the 2x switch.
    public static let onUbuntu: Set<String> = ["clipboard", "sound", "microphone", "passwordless", "awake", "memory", "storage"]
    /// What an Android phone has of them; an iPhone or iPad has none.
    public static let onAndroid: Set<String> = ["clipboard", "sound", "microphone", "camera", "memory", "storage"]
    /// The setting as this kind of machine keeps it. Every reader and writer of a phone's Microphone and Camera goes through here,
    /// so the Settings window, the command line and the start agree. Both are off until someone turns them on: a phone made
    /// before they existed must not start listening after an update. The camera has a key of its own because "camera" means
    /// OBS inside a virtual Mac (CameraSetup), which must not begin for a phone.
    /// A Windows machine's Microphone is off until turned on for the same reason; it has no Camera setting.
    public static func kept(_ setting: SettingInfo, by guest: GuestOS?) -> SettingInfo {
        if guest == .windows, setting.name == "microphone" {
            return SettingInfo(name: setting.name, scope: setting.scope, title: setting.title, kind: .pref(key: "microphone", fallback: false))
        }
        guard guest == .android else { return setting }
        switch setting.name {
        case "microphone": return SettingInfo(name: setting.name, scope: setting.scope, title: setting.title, kind: .pref(key: "microphone", fallback: false))
        case "camera": return SettingInfo(name: setting.name, scope: setting.scope, title: setting.title, kind: .pref(key: "androidCamera", fallback: false))
        default: return setting
        }
    }
    /// The settings a machine has.
    public static func machine(_ guest: GuestOS) -> [SettingInfo] {
        all.filter { $0.scope == .machine && refusal($0.name, guest) == nil }
    }
    /// Why this machine doesn't have that setting; nil when it does.
    public static func refusal(_ name: String, _ guest: GuestOS) -> String? {
        switch guest {
        case .macOS: return nil
        case .windows: return onWindows.contains(name) ? nil : macOnly(name)
        case .ios: return "An iPhone or iPad in Sparehost has no settings yet."
        case .ubuntu: return onUbuntu.contains(name) ? nil : "An Ubuntu machine in Sparehost has: \(onUbuntu.sorted().joined(separator: ", "))."
        case .android: return onAndroid.contains(name) ? nil : "An Android phone in Sparehost has: \(onAndroid.sorted().joined(separator: ", "))."
        }
    }

    public static func named(_ name: String, scope: SettingInfo.Scope) throws -> SettingInfo {
        if let found = all.first(where: { $0.name == name.lowercased() && $0.scope == scope }) { return found }
        let names = all.filter { $0.scope == scope }.map(\.name).joined(separator: ", ")
        throw Failure(scope == .app ? "Unknown Sparehost setting '\(name)'. Settings: \(names)"
                                    : "Unknown setting '\(name)'. Settings: \(names)")
    }

    /// on/off (also true/false, yes/no, 1/0) for a switch; sharp/standard for the screen; a number for the memory and storage. Returns the canonical value.
    public static func value(_ raw: String, for setting: SettingInfo) throws -> String {
        let word = raw.lowercased()
        if setting.kind == .screen {
            switch word {
            case "sharp", "retina", "2x", "hidpi": return "sharp"
            case "standard", "1x": return "standard"
            default: throw Failure("\(setting.name) takes sharp or standard")
            }
        }
        if setting.kind == .memory || setting.kind == .storage {
            let number = word.replacingOccurrences(of: "gb", with: "").trimmingCharacters(in: .whitespaces)
            guard let gigabytes = Int(number), (1...1024).contains(gigabytes) else { throw Failure("\(setting.name) takes a whole number of GB, such as 8") }
            return String(gigabytes)
        }
        switch word {
        case "on", "true", "yes", "1": return "on"
        case "off", "false", "no", "0": return "off"
        default: throw Failure("\(setting.name) takes on or off")
        }
    }

    /// `sparehost set KEY VALUE` (a Sparehost setting) or `sparehost set NAME KEY VALUE` (a virtual Mac's).
    public static func parseSet(_ positionals: [String]) throws -> (machine: String?, setting: SettingInfo, value: String) {
        switch positionals.count {
        case 2:
            let setting = try named(positionals[0], scope: .app)
            return (nil, setting, try value(positionals[1], for: setting))
        case 3:
            try validateName(positionals[0])
            let setting = try named(positionals[1], scope: .machine)
            return (positionals[0], setting, try value(positionals[2], for: setting))
        default:
            throw Failure("Usage: sparehost set NAME SETTING on|off (a virtual Mac's) or sparehost set SETTING on|off (Sparehost's). sparehost settings lists them.")
        }
    }
}
