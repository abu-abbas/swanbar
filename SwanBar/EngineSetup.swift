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
        case failed(String)

        var description: String {
            switch self {
            case .cancelled:
                return "Setup was cancelled."
            case .engineRunning:
                return "A VPN engine is still running. Disconnect, then set up again."
            case .homebrewService:
                return "Homebrew's strongSwan runs as a system service. Stop it in Terminal with "
                    + "\"sudo brew services stop strongswan\", then set up again. Homebrew's strongSwan stays installed."
            case .failed:
                return "SwanBar couldn’t set up the VPN engine."
            }
        }

        var details: String? {
            switch self {
            case .cancelled:
                return nil
            case .engineRunning(let output), .homebrewService(let output), .failed(let output):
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
        let bundle = Bundle.main.bundlePath
        let translocationNote = Bundle.main.bundleURL.pathComponents.contains("AppTranslocation")
            ? "printf '%s\\n' 'SwanBar is running from App Translocation. Setup will use a private copy of the running app.'; "
            : ""
        // The app is copied into a folder only root can open, its signature is checked
        // there, and the installer runs from that copy.
        let command = """
        set -e; export LC_ALL=C; t=$(/usr/bin/mktemp -d /private/var/tmp/swanbar-install.XXXXXX); \
        trap '/bin/rm -rf "$t"' EXIT; \
        \(translocationNote)\
        /usr/bin/ditto \(shellQuote(bundle)) "$t/SwanBar.app"; \
        /usr/sbin/chown -RP root:wheel "$t/SwanBar.app"; \
        /usr/bin/codesign --verify --deep --strict "$t/SwanBar.app"; \
        signature=$(/usr/bin/codesign -dvvv "$t/SwanBar.app" 2>&1); \
        cdhash=$(printf '%s\\n' "$signature" | /usr/bin/sed -n 's/^CDHash=//p'); \
        if [ "$cdhash" != \(shellQuote(expectedCDHash)) ]; then \
            printf '%s\\n' 'The staged app does not match the running app’s code signature.' >&2; exit 1; \
        fi; \
        /bin/bash "$t/SwanBar.app/Contents/Resources/Install/install.sh" \(allowDisconnect ? "--allow-disconnect " : "")"$t/SwanBar.app" 2>&1
        """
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
        throw InstallError.failed(output.isEmpty ? "The installer exited with status \(result.exitCode)." : output)
    }

    // MARK: - Helpers

    static func ownCDHash() -> String? {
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

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func appleScriptEscape(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
