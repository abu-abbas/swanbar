// swift-tools-version: 6.0
//
// Builds the parts of SwanBar that don't need AppKit or the Keychain: the shared core
// (config rendering, secret files, process running, split DNS, install checks, the helper's
// XPC interface), the privileged helper, and their tests. The app itself is still built
// from SwanBar.xcodeproj, which compiles the same shared files from SwanBar/.

import PackageDescription

let package = Package(
    name: "SwanBarCore",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "SwanBarHelper", targets: ["SwanBarHelper"]),
    ],
    targets: [
        .target(
            name: "SwanBarCore",
            path: "SwanBar",
            exclude: ["Assets.xcassets"],
            sources: [
                "VPNProfile.swift",
                "VPNKeychainStore.swift",
                "SwanctlConfigRenderer.swift",
                "SecretFile.swift",
                "DiagnosticsLogger.swift",
                "VPNDiagnostics.swift",
                "ConnectFailure.swift",
                "ProcessRunner.swift",
                "SplitDNS.swift",
                "InstallationVerifier.swift",
                "HelperProtocol.swift",
                "LegacyStrongSwan.swift",
                "OTARelease.swift",
                "OTAArchive.swift",
                "OTAApplication.swift",
                "OTAReleaseTrust.swift",
                "OTADownload.swift",
                "OTAInstallState.swift",
                "AppInstanceLease.swift",
                "OTAWatchdogCleanup.swift",
                "OTAPrivilegedStaging.swift",
                "OTAPostRollbackRecovery.swift",
                "OTAInstallOutcome.swift",
            ]
        ),
        .target(
            name: "SwanBarPresentation",
            path: "SwanBar",
            exclude: ["Assets.xcassets"],
            sources: ["SwanMark.swift", "SwanMarkGeometry.swift", "SwanStatusImages.swift", "SwanBarLayout.swift"]
        ),
        .executableTarget(
            name: "SwanBarHelper",
            dependencies: ["SwanBarCore"],
            path: "Helper",
            exclude: ["LaunchDaemons", "install.sh", "uninstall.sh"]
        ),
        .testTarget(
            name: "SwanBarTests",
            dependencies: ["SwanBarCore"],
            path: "SwanBarTests"
        ),
        .testTarget(
            name: "SwanBarPresentationTests",
            dependencies: ["SwanBarPresentation"],
            path: "SwanBarPresentationTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
