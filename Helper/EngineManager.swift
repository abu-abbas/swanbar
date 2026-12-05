//
//  EngineManager.swift
//  SwanBarHelper
//
//  The root-owned strongSwan engine under /Library/SwanBar: checking it's intact, and
//  starting and stopping charon through launchd. Installing and updating engines is the
//  installer's job (and later the updater's); this only ever runs what's already in place.
//

import Foundation
import SwanBarCore

enum EngineError: Error, CustomStringConvertible {
    case notInstalled
    case compromised([String])
    case charonDidNotStart(String)
    case charonDidNotStop
    case portsInUse([IKEPortHolders.Holder])
    case selfTestFailed(String)

    var description: String {
        switch self {
        case .notInstalled:
            return "The VPN engine isn't installed. Reinstall it from SwanBar's Settings."
        case .compromised(let problems):
            return "The VPN engine install can be changed by someone other than root, so SwanBar won't run it:\n"
                + problems.prefix(5).joined(separator: "\n")
        case .charonDidNotStart(let details):
            return "The VPN engine didn't start" + (details.isEmpty ? "" : ": \(details)")
        case .charonDidNotStop:
            return "The VPN engine didn't stop"
        case .portsInUse(let holders):
            return "Another program is using the VPN ports (UDP 500/4500): "
                + holders.map(\.description).joined(separator: ", ")
                + ". If it's the strongSwan an older SwanBar used, run Reinstall Engine in SwanBar's Settings."
        case .selfTestFailed(let reason):
            return "The VPN engine failed its self-test: \(reason)"
        }
    }
}

enum EngineManager {
    /// Only system tools are on the path for anything the helper runs.
    static let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C"]
    private static let launchctl = "/bin/launchctl"
    private static let installationLock = "/var/run/io.github.abu-abbas.SwanBar.install.lock"

    private static let lockState = NSLock()
    private static var lockToken: UUID?
    private static var lockIdentity: (dev_t, ino_t)?

    static func acquireInstallationLock(allowPendingOTA: Bool = false) throws -> UUID {
        lockState.lock()
        defer { lockState.unlock() }
        guard lockIdentity == nil else { throw HelperFailure("A VPN operation already holds the installer lock.") }
        let result = try ProcessRunner.run(
            "/usr/bin/shlock", ["-f", installationLock, "-p", String(getpid())],
            timeout: 10, environment: environment
        )
        guard result.exitCode == 0 else {
            throw HelperFailure("SwanBar setup or a VPN operation is already in progress.")
        }
        lockIdentity = installationLockIdentity()
        guard lockIdentity != nil else { throw HelperFailure("Cannot verify installer lock ownership.") }
        let token = UUID()
        lockToken = token
        if !allowPendingOTA {
            do {
                guard try OTAInstallState.system.pending() == nil else {
                    throw HelperFailure("SwanBar is verifying or recovering an update.")
                }
            } catch {
                releaseOwnedInstallationLock()
                throw error
            }
        }
        return token
    }

    static func releaseInstallationLock(_ token: UUID) {
        lockState.lock()
        defer { lockState.unlock() }
        if lockToken == token { releaseOwnedInstallationLock() }
    }

    private static func installationLockIdentity() -> (dev_t, ino_t)? {
        var info = stat()
        guard lstat(installationLock, &info) == 0, info.st_uid == 0, info.st_mode & S_IFMT == S_IFREG,
              let contents = try? String(contentsOfFile: installationLock, encoding: .utf8),
              contents.trimmingCharacters(in: .whitespacesAndNewlines) == String(getpid()) else { return nil }
        return (info.st_dev, info.st_ino)
    }

    private static func releaseOwnedInstallationLock() {
        defer { lockIdentity = nil; lockToken = nil }
        if let owned = lockIdentity, let current = installationLockIdentity(), owned == current {
            unlink(installationLock)
        }
    }

    /// The installed engine's ID, e.g. "strongswan-6.1.0-1", from where `current` points.
    static func engineID() -> String? {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: PrivilegedPaths.engineCurrent) else {
            return nil
        }
        let id = URL(fileURLWithPath: target).lastPathComponent
        return id.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil ? id : nil
    }

    /// Everything that would let a non-root user change what runs as root. Empty when the
    /// install is sound.
    static func integrityProblems() -> [String] {
        var problems: [String] = []
        problems += InstallationVerifier.problems(atFile: PrivilegedPaths.root)
        problems += InstallationVerifier.problems(at: "\(PrivilegedPaths.root)/engine")
        problems += InstallationVerifier.problems(at: PrivilegedPaths.config)
        problems += InstallationVerifier.problems(atFile: PrivilegedPaths.state)
        problems += InstallationVerifier.problems(atFile: PrivilegedPaths.updates)
        problems += InstallationVerifier.problems(atFile: PrivilegedPaths.helperExecutable)
        problems += InstallationVerifier.problems(atFile: PrivilegedPaths.helperPlist)
        problems += InstallationVerifier.problems(atFile: PrivilegedPaths.charonPlist)
        for path in [PrivilegedPaths.state, PrivilegedPaths.updates] {
            var info = stat()
            if lstat(path, &info) == 0, info.st_mode & 0o077 != 0 {
                problems.append("\(path) is accessible by others")
            }
        }
        return problems
    }

    /// Refuses to go on unless the engine is installed and only root can change it.
    static func verify() throws {
        guard engineID() != nil,
              FileManager.default.isExecutableFile(atPath: PrivilegedPaths.charon()),
              FileManager.default.isExecutableFile(atPath: PrivilegedPaths.swanctl()) else {
            throw EngineError.notInstalled
        }
        let problems = integrityProblems()
        guard problems.isEmpty else { throw EngineError.compromised(problems) }
    }

    /// charon's pid while launchd has it running.
    static func charonPID() -> Int32? {
        guard let result = try? ProcessRunner.run(launchctl, ["print", "system/\(PrivilegedPaths.charonLabel)"], timeout: 10, environment: environment),
              result.exitCode == 0,
              let range = result.stdout.range(of: #"(?m)^\s*pid = (\d+)$"#, options: .regularExpression) else {
            return nil
        }
        return Int32(result.stdout[range].filter(\.isNumber))
    }

    static func isCharonRunning() -> Bool { charonPID() != nil }

    /// Programs other than SwanBar's charon holding UDP 500/4500.
    static func portConflicts() -> [IKEPortHolders.Holder] {
        let own = charonPID()
        return IKEPortHolders.current().filter { $0.pid != own }
    }

    /// The plugins SwanBar needs, as the installed engine lists them.
    static func requiredPlugins() -> [String] {
        guard let text = try? String(contentsOfFile: PrivilegedPaths.requiredPlugins, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Checks the running charon is the installed engine with every plugin SwanBar needs,
    /// and has nothing open from Homebrew or /usr/local. Returns its `--stats` output.
    static func checkRunningCharon() throws -> String {
        let stats = try swanctlChecked(["--stats"])
        let loaded = stats.split(whereSeparator: \.isNewline)
            .first { $0.hasPrefix("loaded plugins: ") }
            .map { $0.dropFirst("loaded plugins: ".count).split(separator: " ").map(String.init) } ?? []
        let missing = requiredPlugins().filter { !loaded.contains($0) }
        guard missing.isEmpty else {
            throw EngineError.selfTestFailed("plugins not loaded: \(missing.joined(separator: ", "))")
        }
        guard let pid = charonPID() else { throw EngineError.selfTestFailed("charon isn't running") }
        let realEngine = (try? FileManager.default.destinationOfSymbolicLink(atPath: PrivilegedPaths.engineCurrent))
            .map { "\(PrivilegedPaths.root)/engine/\($0)/" } ?? "\(PrivilegedPaths.engineVersions)/"
        guard let path = ProcessPath.of(pid), path.hasPrefix(realEngine) else {
            throw EngineError.selfTestFailed("the running charon isn't the installed engine")
        }
        if let files = try? ProcessRunner.run("/usr/sbin/lsof", ["-p", "\(pid)", "-Fn"], timeout: 15, environment: environment) {
            let outside = files.stdout.split(whereSeparator: \.isNewline)
                .filter { $0.hasPrefix("n/opt/homebrew/") || $0.hasPrefix("n/usr/local/") || $0.hasPrefix("n/opt/local/") }
            guard outside.isEmpty else {
                throw EngineError.selfTestFailed("charon opened \(outside.first!.dropFirst())")
            }
        }
        return stats
    }

    /// Starts charon (if it isn't running) and waits until its VICI socket answers.
    static func startCharon() throws {
        try verify()
        if !isCharonRunning() {
            let conflicts = portConflicts()
            guard conflicts.isEmpty else { throw EngineError.portsInUse(conflicts) }
            try ProcessRunner.runChecked(launchctl, ["kickstart", "system/\(PrivilegedPaths.charonLabel)"], timeout: 15, environment: environment)
        }
        var lastError = ""
        for _ in 0..<40 {
            if let result = try? swanctl(["--stats"], timeout: 5) {
                if result.exitCode == 0 { return }
                lastError = result.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw EngineError.charonDidNotStart(lastError)
    }

    /// Stops charon with SIGTERM, so it removes its SAs, policies, routes and virtual IP
    /// itself; every credential it held goes with it. SIGKILL is only the last resort.
    static func stopCharon() throws {
        guard isCharonRunning() else { return }
        _ = try? ProcessRunner.run(launchctl, ["kill", "SIGTERM", "system/\(PrivilegedPaths.charonLabel)"], timeout: 10, environment: environment)
        for _ in 0..<60 where isCharonRunning() {
            Thread.sleep(forTimeInterval: 0.25)
        }
        if isCharonRunning() {
            _ = try? ProcessRunner.run(launchctl, ["kill", "SIGKILL", "system/\(PrivilegedPaths.charonLabel)"], timeout: 10, environment: environment)
            Thread.sleep(forTimeInterval: 1)
        }
        guard !isCharonRunning() else { throw EngineError.charonDidNotStop }
    }

    /// Runs the engine's own swanctl against charon's root-only VICI socket.
    static func swanctl(_ arguments: [String], timeout: TimeInterval = 30) throws -> ProcessResult {
        try ProcessRunner.run(
            PrivilegedPaths.swanctl(),
            arguments + ["--uri", "unix://\(PrivilegedPaths.viciSocket)"],
            timeout: timeout,
            environment: environment
        )
    }

    @discardableResult
    static func swanctlChecked(_ arguments: [String], timeout: TimeInterval = 30) throws -> String {
        let result = try swanctl(arguments, timeout: timeout)
        guard result.exitCode == 0 else {
            throw ProcessRunnerError.failed(
                command: "swanctl \(arguments.first ?? "")",
                exitCode: result.exitCode,
                output: result.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return result.combinedOutput
    }
}
