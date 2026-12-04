// swift-tools-version: 6.0
//
// Lets the parts of SwanBar that don't need AppKit or the Keychain (config rendering,
// secret file handling and diagnostic logs) be unit tested with `swift test`. The app itself is still built
// from SwanBar.xcodeproj; this package only compiles the files listed below.

import PackageDescription

let package = Package(
    name: "SwanBarCore",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "SwanBarCore",
            path: "SwanBar",
            exclude: ["Assets.xcassets"],
            sources: [
                "VPNProfile.swift",
                "SwanctlConfigRenderer.swift",
                "SecretFile.swift",
                "DiagnosticsLogger.swift",
            ]
        ),
        .testTarget(
            name: "SwanBarTests",
            dependencies: ["SwanBarCore"],
            path: "SwanBarTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
