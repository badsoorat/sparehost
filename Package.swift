// swift-tools-version: 6.0
import PackageDescription
import Foundation

// Sparkle, the updater, is linked from its ready-made framework: scripts/fetch-sparkle.sh fetches and checks it (run it
// once before a plain `swift build`); build.sh passes its folder in SPARKLE_FRAMEWORKS.
let sparkle = ProcessInfo.processInfo.environment["SPARKLE_FRAMEWORKS"]
    ?? "\(ProcessInfo.processInfo.environment["HOME"] ?? "~")/Library/Caches/sparehost-build/vendor/Sparkle-2.10.1/x"

let package = Package(
    name: "terminal-mac",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "terminal-mac", targets: ["TerminalMac"]),
               .executable(name: "sparehost-companion", targets: ["SparehostCompanion"])],
    targets: [
        .target(name: "TerminalMacCore"),
        .target(name: "CPhoneShim"),
        // Sparehost: Sync clipboard and Make Sparehost passwordless. ClipboardSync runs in
        // Sparehost and, inside the VM, in Sparehost Companion.
        .target(name: "ClipboardSync", dependencies: ["TerminalMacCore"], linkerSettings: [.linkedFramework("AppKit")]),
        .executableTarget(name: "SparehostCompanion", dependencies: ["ClipboardSync", "TerminalMacCore"],
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("ServiceManagement")]),
        .target(name: "TerminalUI", dependencies: ["CPhoneShim"]),
        .executableTarget(name: "TerminalMac", dependencies: ["TerminalMacCore", "TerminalUI", "CPhoneShim", "ClipboardSync"],
            swiftSettings: [.unsafeFlags(["-F", sparkle])],
            linkerSettings: [.linkedFramework("Virtualization"), .linkedFramework("AppKit"),
                             .linkedFramework("ScreenCaptureKit"), .linkedFramework("ApplicationServices"), .linkedFramework("ServiceManagement"), .linkedFramework("CoreMedia"), .linkedFramework("AVFoundation"),
                             .unsafeFlags(["-F", sparkle, "-framework", "Sparkle", "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .testTarget(name: "TerminalMacCoreTests", dependencies: ["TerminalMacCore"])
    ],
    swiftLanguageModes: [.v5]
)
