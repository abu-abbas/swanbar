//
//  EngineSetup.swift
//  SwanBar
//
//  Decides whether the privileged helper and the bundled strongSwan engine need to be
//  installed (first run, an upgrade, or moving off the Homebrew strongSwan older versions
//  used), and runs the installer under one admin prompt.
//
//  The installer is copied into a root-only temporary folder before it runs, so nothing is
//  run as root from the user-writable place the app was opened from. It checks the app's
//  signature, the engine archive and the install itself, and puts the previous install back
//  if anything fails. Profiles and Keychain items aren't touched; they stay with the app's
//  bundle identifier.
//

import CryptoKit
import Foundation
import Security

nonisolated enum EngineSetup {
    enum State: Equatable {
        case ready
        /// Run from Xcode or `swift build` without the install resources.
        case notBundled
        case needsInstall(String)
    }

    enum InstallError: Error, CustomStringConvertible {
        case cancelled
        case engineRunning(String)
        case homebrewService(String)
        case rollbackFailed(String)
        case failed(String)
        /// A software update failed before the application was replaced.
        case updateNotStarted(String)
        /// The coordinator reported restoring the previous version.
        case updateRestored(String)

        var description: String {
            switch self {
            case .cancelled:
                return "Setup was cancelled."
            case .engineRunning:
                return "A VPN engine is still running. Disconnect, then set up again."
            case .homebrewService:
                return "Homebrew's strongSwan runs as a system service. Stop it in Terminal with "
                    + "\"sudo brew services stop strongswan\", then set up again. Homebrew's strongSwan stays installed."
            case .rollbackFailed:
                return "Setup failed and SwanBar couldn’t fully restore the previous installation. Recovery backups were kept."
            case .failed:
                return "SwanBar couldn’t set up the VPN engine."
            case .updateNotStarted:
                return "The update was not installed. Nothing was changed."
            case .updateRestored:
                return "The update failed and the installer restored the previous version."
            }
        }

        var details: String? {
            switch self {
            case .cancelled:
                return nil
            case .engineRunning(let output), .homebrewService(let output),
                 .rollbackFailed(let output), .failed(let output),
                 .updateNotStarted(let output), .updateRestored(let output):
                return output
            }
        }
    }

    static var installResources: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("Install", isDirectory: true),
              FileManager.default.fileExists(atPath: url.appendingPathComponent("install.sh").path) else {
            return nil
        }
        return url
    }

    static var bundledHelper: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchServices/\(PrivilegedPaths.machServiceName)")
    }

    /// Compares what this app carries with what's installed, without asking the helper.
    static func state() -> State {
        guard let resources = installResources else { return .notBundled }
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: PrivilegedPaths.helperExecutable),
              fileManager.fileExists(atPath: PrivilegedPaths.helperPlist),
              fileManager.fileExists(atPath: PrivilegedPaths.charonPlist) else {
            return .needsInstall("The VPN engine isn't installed yet.")
        }
        let bundledEngine = (try? String(contentsOf: resources.appendingPathComponent("engine-id"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let installedEngine = (try? fileManager.destinationOfSymbolicLink(atPath: PrivilegedPaths.engineCurrent))
            .map { URL(fileURLWithPath: $0).lastPathComponent }
        guard bundledEngine != nil, bundledEngine == installedEngine else {
            return .needsInstall("This version of SwanBar comes with a different VPN engine.")
        }
        guard let bundled = sha256(of: bundledHelper), bundled == sha256(of: URL(fileURLWithPath: PrivilegedPaths.helperExecutable)) else {
            return .needsInstall("This version of SwanBar comes with a different helper.")
        }
        let trusted = (try? String(contentsOfFile: PrivilegedPaths.trustedClient, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let own = ownCDHash(), own == trusted else {
            return .needsInstall("The helper was set up for another build of SwanBar.")
        }
        return .ready
    }

    /// Whether setting up would stop a running engine (and with it any tunnel that's up).
    static func runningEngines() -> [String] {
        var engines = LegacyStrongSwan().runningForeignEngines().map { "Homebrew strongSwan: \($0)" }
        if launchdJobIsRunning(PrivilegedPaths.charonLabel) {
            engines.append("SwanBar's VPN engine")
        }
        return engines
    }

    /// Runs the installer as root under one admin prompt. Long-running; call off the main actor.
    static func install(allowDisconnect: Bool) throws -> String {
        guard installResources != nil else {
            throw InstallError.failed("This build of SwanBar doesn't include the VPN engine.")
        }
        guard let expectedCDHash = ownCDHash() else {
            throw InstallError.failed("Couldn’t read the running app’s code signature.")
        }
        let command = InstallCommand.make(
            bundlePath: Bundle.main.bundlePath,
            expectedCDHash: expectedCDHash,
            allowDisconnect: allowDisconnect,
            isTranslocated: Bundle.main.bundleURL.pathComponents.contains("AppTranslocation")
        )
        let script = "do shell script \"\(appleScriptEscape(command))\" with administrator privileges "
            + "with prompt \"SwanBar needs to install its VPN engine.\""
        let result = try ProcessRunner.run("/usr/bin/osascript", ["-e", script], timeout: 900)
        if result.exitCode == 0 {
            // Older versions wrote this into Homebrew's folder, where it could hold secrets.
            LegacyStrongSwan().removeLeftoverConnectionConfigs()
            return result.stdout
        }
        let output = result.combinedOutput
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if output.hasSuffix("(-128)") { throw InstallError.cancelled }
        if output.hasSuffix("(3)") { throw InstallError.engineRunning(output) }
        if output.hasSuffix("(4)") { throw InstallError.homebrewService(output) }
        if output.hasSuffix("(5)") { throw InstallError.rollbackFailed(output) }
        throw InstallError.failed(output.isEmpty ? "The installer exited with status \(result.exitCode)." : output)
    }

    static func installUpdate(_ candidate: OTADownload.Candidate, snapshot: FileHandle) throws {
        guard state() == .ready, runningEngines().isEmpty else {
            throw InstallError.updateNotStarted("Disconnect the VPN and finish engine setup before updating.")
        }
        let request = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: request, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: request) }
        for (name, data) in [("manifest", candidate.manifest), ("signature", candidate.signature)] {
            let path = request.appendingPathComponent(name).path
            guard FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw InstallError.updateNotStarted("Could not stage the update metadata.")
            }
        }
        let path = request.appendingPathComponent("archive").path
        guard FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw InstallError.updateNotStarted("Could not stage the update archive.")
        }
        let output = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? output.close() }
        try snapshot.seek(toOffset: 0)
        while let data = try snapshot.read(upToCount: 1 << 20), !data.isEmpty {
            try output.write(contentsOf: data)
        }
        let quotedPath = "'" + request.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let command = "\(PrivilegedPaths.helperExecutable) --ota-install \(quotedPath) 2>&1"
        let script = "do shell script \"\(appleScriptEscape(command))\" with administrator privileges "
            + "with prompt \"SwanBar needs permission to install the verified software update.\""
        let result: ProcessResult
        do {
            result = try ProcessRunner.run("/usr/bin/osascript", ["-e", script], timeout: 900)
        } catch {
            // The coordinator may have run; only verification can tell.
            throw InstallError.failed(String(describing: error))
        }
        guard result.exitCode == 0 else {
            let output = result.combinedOutput
            switch OTAInstallOutcome.classify(output) {
            case .notStarted(cancelled: true): throw InstallError.cancelled
            case .notStarted: throw InstallError.updateNotStarted(output)
            case .restored: throw InstallError.updateRestored(output)
            case .recoveryPending: throw InstallError.rollbackFailed(output)
            case .unknown: throw InstallError.failed(output)
            }
        }
    }

    /// After a failed OTA transaction has been restored: is what Applications and the
    /// helper trust exactly this running build? A mismatch cannot be fixed by
    /// reconnecting or reopening, so recovery stops there.
    static func postRollbackIdentityProblem() -> String? {
        if case .needsInstall(let reason) = state() { return reason }
        guard let own = ownCDHash() else { return "SwanBar couldn’t read its own code signature." }
        guard let installed = installedAppCDHash() else {
            return "SwanBar couldn’t read the signature of the app in Applications."
        }
        guard installed == own else {
            return "Applications holds a different SwanBar build from the one running."
        }
        return nil
    }

    /// True only when both signatures are readable and differ, as while an
    /// update has replaced the app this process was started from.
    static func installedAppIsDifferentBuild() -> Bool {
        guard let own = ownCDHash(), let installed = installedAppCDHash() else { return false }
        return own != installed
    }

    private static func installedAppCDHash() -> String? {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: PrivilegedPaths.installedApp) as CFURL, [], &code) == errSecSuccess,
              let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any],
              let unique = dictionary[kSecCodeInfoUnique as String] as? Data else {
            return nil
        }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Helpers

    /// The CDHash of the running build. Signing information is read through
    /// the bundle on disk, so after an update replaces the bundle a later
    /// read would return the new build's hash. Read it once, at launch.
    private static let launchCDHash: String? = readOwnCDHash()

    static func ownCDHash() -> String? { launchCDHash }

    private static func readOwnCDHash() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any],
              let unique = dictionary[kSecCodeInfoUnique as String] as? Data else {
            return nil
        }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func launchdJobIsRunning(_ label: String) -> Bool {
        guard let result = try? ProcessRunner.run("/bin/launchctl", ["print", "system/\(label)"], timeout: 10),
              result.exitCode == 0 else {
            return false
        }
        return result.stdout.range(of: #"(?m)^\s*pid = \d+$"#, options: .regularExpression) != nil
    }

    private static func appleScriptEscape(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
