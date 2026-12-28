import Foundation

/// What a virtual machine runs. macOS runs on Apple's Virtualization framework; Windows 11 (Arm) runs on QEMU, a program
/// inside the app (1.2.0); Ubuntu runs on Apple's framework too (1.5.0). A machine.json from before 1.2.0 says nothing,
/// which means macOS.
public enum GuestOS: String, Codable, Equatable, Sendable {
    case macOS = "macos"
    case windows
    /// Apple's iOS Simulator, from the person's own Xcode (update 10): not a virtual machine but a simulated iPhone or iPad.
    case ios
    /// An Android phone on Google's own Android Emulator (update 12), with Google Play.
    case android
    /// Ubuntu Desktop for Arm64 (1.5.0), on Apple's Virtualization framework like macOS, from Canonical's ready-made disk.
    case ubuntu
}

extension Machine {
    public var guest: GuestOS { os ?? .macOS }
    public var isWindows: Bool { guest == .windows }
    public var isIOS: Bool { guest == .ios }
    public var isAndroid: Bool { guest == .android }
    public var isUbuntu: Bool { guest == .ubuntu }
    /// A phone or tablet: its screen is a phone's, and it has no pointer.
    public var isPhone: Bool { isIOS || isAndroid }
}

/// "Windows 11 26H2" from a build number such as "26300.9457".
public enum WindowsName {
    public static let title = "Windows 11"
    static let releases: [Int: String] = [22000: "21H2", 22621: "22H2", 22631: "23H2", 26100: "24H2", 26200: "25H2", 26300: "26H2", 28000: "26H1"]
    public static func full(build: String?) -> String {
        guard let build, let major = Int(build.split(separator: ".").first ?? ""), let release = releases[major] else { return title }
        return "\(title) \(release)"
    }
}

/// A socket's path is at most 103 bytes on macOS, and a machine's folder can be deeper than that, so its sockets live in a
/// short folder of their own.
public enum SocketPath {
    public static let limit = 103
    public static func fits(_ path: String) -> Bool { path.utf8.count <= limit }
}
