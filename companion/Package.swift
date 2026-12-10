// swift-tools-version: 6.0
// Sparehost Companion on its own, for macOS 12 and later inside the virtual Mac (2026-12-10).
// The main package (../Package.swift) builds Sparehost itself for macOS 14, and SwiftPM has one minimum per package,
// so the companion is built from this small package instead. Its Sources/ are links to the same folders in
// ../Sources (one copy of the code); build.sh builds the companion from here.
import PackageDescription

let package = Package(
    name: "sparehost-companion",
    platforms: [.macOS(.v12)],
    products: [.executable(name: "sparehost-companion", targets: ["SparehostCompanion"])],
    targets: [
        .target(name: "TerminalMacCore"),
        .target(name: "ClipboardSync", dependencies: ["TerminalMacCore"], linkerSettings: [.linkedFramework("AppKit")]),
        .executableTarget(name: "SparehostCompanion", dependencies: ["ClipboardSync", "TerminalMacCore"],
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("ServiceManagement")])
    ],
    swiftLanguageModes: [.v5]
)
