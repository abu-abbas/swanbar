import Darwin
import Foundation
import SwanBarCore

/// One root process owns the transaction. A temporary RunAtLoad job can recover
/// it after that process exits or after reboot. The journal decides which build
/// may be committed; the installer owns only the file replacement and backups.
enum OTAReplacement {
    private static let state = OTAInstallState.system
    private static let label = "io.github.abu-abbas.SwanBar.ota-recovery"
    private static let plist = "/Library/LaunchDaemons/\(label).plist"

    static func install(from request: URL) throws {
        guard geteuid() == 0 else { throw HelperFailure("OTA installation requires administrator authorization.") }
        try exclusively(wait: false) {
            try resumeCleanup()
            guard !FileManager.default.fileExists(atPath: plist) else {
                throw HelperFailure("A prior OTA recovery job is still present.")
            }
            let user = try consoleUser()
            var held = true
            let lease = try EngineManager.acquireInstallationLock()
            defer { if held { EngineManager.releaseInstallationLock(lease) } }
            guard !EngineManager.isCharonRunning() else { throw HelperFailure("Disconnect the VPN before updating.") }
            try EngineManager.verify()
            let previous = try OTAPrivilegedStaging.readInstalledRelease()
            let manifest = try input("manifest", from: request, owner: user)
            let signature = try input("signature", from: request, owner: user)
            let archive = try input("archive", from: request, owner: user)
            defer { try? manifest.close(); try? signature.close(); try? archive.close() }
            try OTAPrivilegedStaging.withVerifiedApplication(
                manifest: metadata(manifest, limit: 65_536), signature: metadata(signature, limit: 64),
                archive: archive
            ) { release, app in
                let id = UUID()
                let directory = workspace(id)
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                    try baselineBytes(previous).write(to: directory.appendingPathComponent("predecessor"),
                                                     options: .withoutOverwriting)
                    // Only this console user may confirm startup without the nonce.
                    try Data("\(user)\n".utf8).write(to: directory.appendingPathComponent("authorized-user"),
                                                     options: .withoutOverwriting)
                    let resources = URL(fileURLWithPath: PrivilegedPaths.installedApp)
                        .appendingPathComponent("Contents/Resources/Install")
                    try FileManager.default.copyItem(at: resources.appendingPathComponent("install.sh"),
                                                     to: directory.appendingPathComponent("installer"))
                    try FileManager.default.copyItem(at: URL(fileURLWithPath: PrivilegedPaths.helperExecutable),
                                                     to: directory.appendingPathComponent("recovery-helper"))
                    try installRecoveryJob(directory, id: id)
                    let transaction = try state.begin(build: release.build, installedBuild: previous.build, id: id)
                    let replacing = try state.beginReplacement(transaction)
                    EngineManager.releaseInstallationLock(lease)
                    held = false
                    report(OTAInstallOutcome.replacingMarker)
                    try installer(replacing, recovering: false, app: app)
                    let awaiting = try state.awaitHealth(replacing)
                    do {
                        try launch(user: user, transaction: awaiting.id)
                    } catch {
                        // A refused launch (for example by Gatekeeper) still
                        // leaves the same window for the user to open the
                        // candidate from Applications. Do not roll back early.
                        report("SwanBar OTA: the updated app could not be launched: \(error)")
                    }

                    for _ in 0..<120 {
                        if let current = try state.pending(), current.id == transaction.id, current.phase == .healthy {
                            try state.commitHealthy(current)
                            try finish(directory)
                            return
                        }
                        Thread.sleep(forTimeInterval: 0.5)
                    }
                    throw HelperFailure("The updated app did not confirm successful startup and engine health.")
                } catch {
                    if held {
                        EngineManager.releaseInstallationLock(lease)
                        held = false
                    }
                    do {
                        if try state.pending()?.id == id {
                            // The authenticated startup may have won the race
                            // with a timeout. Report the durable outcome.
                            if try recover() { return }
                            report(OTAInstallOutcome.restoredMarker)
                        } else {
                            try finish(directory)
                        }
                    }
                    catch let recovery { throw HelperFailure("Update failed: \(error)\nRecovery remains pending: \(recovery)\nRecovery files: \(directory.path)") }
                    throw error
                }
            }
        }
    }

    /// Progress for the app, which reads the coordinator's output.
    private static func report(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    static func watchdog(id: UUID) throws {
        guard geteuid() == 0 else { throw HelperFailure("OTA recovery requires root.") }
        try exclusively(wait: true) {
            if let pending = try state.pending() {
                guard pending.id == id else { return }
                _ = try recover(finalize: false)
            }
            // The ordinary helper belongs to a different launchd job. It can
            // unregister this watchdog after we release the coordinator lock.
            try ProcessRunner.runChecked("/bin/launchctl", [
                "kickstart", "-k", "system/\(PrivilegedPaths.machServiceName)"
            ], timeout: 15, environment: EngineManager.environment)
        }
    }

    static func cleanupAfterWatchdog() {
        do { try exclusively(wait: true) { try resumeCleanup() } }
        catch { NSLog("SwanBar OTA cleanup pending: %@", String(describing: error)) }
    }

    private static func resumeCleanup() throws {
        if let pending = try state.pending(), pending.phase == .committedCleanup || pending.phase == .restoredCleanup {
            try finish(workspace(pending.id))
        } else if try state.pending() == nil, FileManager.default.fileExists(atPath: plist) {
            let data = try Data(contentsOf: URL(fileURLWithPath: plist))
            let job = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            guard let args = job?["ProgramArguments"] as? [String], args.count == 3,
                  let id = UUID(uuidString: args[2]),
                  args[0] == workspace(id).appendingPathComponent("recovery-helper").path,
                  args[1] == "--ota-watch" else {
                throw HelperFailure("Unrecognized recovery job. Recovery files retained.")
            }
            try finish(workspace(id))
        }
    }

    /// Called only by the XPC listener after its code signing requirement has
    /// authenticated the newly installed SwanBar process.
    static func confirmStartup(_ identifier: UUID) throws {
        let lease = try EngineManager.acquireInstallationLock(allowPendingOTA: true)
        defer { EngineManager.releaseInstallationLock(lease) }
        guard let pending = try state.pending(), pending.id == identifier, pending.phase == .awaitingHealth,
              try OTAPrivilegedStaging.readInstalledRelease().build == pending.build else {
            throw HelperFailure("Startup confirmation does not match the pending update.")
        }
        try verifyComponents(build: pending.build)
        try checkEngine()
        _ = try state.recordHealthy(pending)
    }

    /// A user may open the installed candidate themselves, so the launch argument
    /// with the transaction nonce is not guaranteed to arrive. The XPC listener has
    /// already required the candidate's CDHash; the transaction must still await
    /// health and the caller must be the user who authorized the installation.
    static func confirmPendingStartup(caller: uid_t) throws {
        guard let pending = try state.pending(), pending.phase == .awaitingHealth,
              try authorizedUser(pending.id) == caller else {
            throw HelperFailure("No update is awaiting startup confirmation from this user.")
        }
        try confirmStartup(pending.id)
    }

    private static func authorizedUser(_ id: UUID) throws -> uid_t {
        let file = workspace(id).appendingPathComponent("authorized-user")
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == 0,
              info.st_mode & 0o022 == 0, info.st_size <= 16,
              let text = try? String(contentsOf: file, encoding: .ascii),
              let user = UInt32(text.trimmingCharacters(in: .newlines)), user >= 501 else {
            // Transactions begun by an older coordinator carry no record and
            // can only be confirmed with their launch nonce.
            throw HelperFailure("This update can only be confirmed by the app the installer launched.")
        }
        return user
    }

    @discardableResult
    private static func recover(finalize: Bool = true) throws -> Bool {
        // Acquire the engine lock before deciding whether a health check won
        // the race. Once recovering is durable, a late acknowledgement fails.
        let pending: OTAInstallState.Pending? = try withEngineLock {
            guard let current = try state.pending() else { return nil }
            if current.phase == .committedCleanup || current.phase == .restoredCleanup { return current }
            if current.phase == .healthy {
                try state.commitHealthy(current)
                return current
            }
            return try state.beginRecovery(current)
        }
        guard let pending else { return false }
        let directory = workspace(pending.id)
        if pending.phase == .recovering {
            let saved = try Data(contentsOf: directory.appendingPathComponent("predecessor"))
            let hasBackup = FileManager.default.fileExists(atPath: directory.appendingPathComponent("rollback-record").path)
            if hasBackup {
                try installer(pending, recovering: true, app: nil)
            }
            try withEngineLock {
                let restored = try OTAPrivilegedStaging.readInstalledRelease()
                guard baselineBytes(restored) == saved else {
                    throw HelperFailure("Recovery did not restore the exact preceding application identity.")
                }
                // Before the rollback record exists the installer has made no
                // replacements. A foreign VPN can safely keep using its ports.
                if hasBackup { try checkEngine() }
                try state.recordRecovery(pending)
            }
        }
        if finalize { try finish(directory) }
        return pending.phase == .healthy || pending.phase == .committedCleanup
    }

    private static func baselineBytes(_ baseline: OTAPrivilegedStaging.Baseline) -> Data {
        Data("\(baseline.build)\n\(baseline.version)\n\(baseline.cdhash)\n".utf8)
    }

    private static func withEngineLock<T>(_ operation: () throws -> T) throws -> T {
        // A terminated coordinator may have left its installer child running.
        // That child owns shlock until it exits. Never recover concurrently.
        let deadline = ProcessInfo.processInfo.systemUptime + 90
        let lease: UUID
        while true {
            do {
                lease = try EngineManager.acquireInstallationLock(allowPendingOTA: true)
                break
            } catch {
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw error }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        defer { EngineManager.releaseInstallationLock(lease) }
        return try operation()
    }

    private static func verifyComponents(build: UInt64) throws {
        let installed = try OTAPrivilegedStaging.readInstalledRelease()
        let app = URL(fileURLWithPath: PrivilegedPaths.installedApp, isDirectory: true)
        let expectedEngine = try String(contentsOf: app.appendingPathComponent("Contents/Resources/Install/engine-id"),
                                        encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let bundledHelper = app.appendingPathComponent("Contents/Library/LaunchServices/\(PrivilegedPaths.machServiceName)")
        try EngineManager.verify()
        guard installed.build == build, EngineManager.engineID() == expectedEngine,
              try FileManager.default.destinationOfSymbolicLink(atPath: PrivilegedPaths.engineCurrent) == "versions/\(expectedEngine)",
              try ProcessRunner.run("/usr/bin/cmp", ["-s", bundledHelper.path, PrivilegedPaths.helperExecutable],
                                    timeout: 10, environment: EngineManager.environment).exitCode == 0 else {
            throw HelperFailure("The candidate application, helper and engine disagree.")
        }
    }

    private static func checkEngine() throws {
        guard !EngineManager.isCharonRunning() else { throw HelperFailure("VPN engine is already running.") }
        do {
            try EngineManager.startCharon()
            _ = try EngineManager.checkRunningCharon()
        } catch {
            try? EngineManager.stopCharon()
            throw error
        }
        try EngineManager.stopCharon()
    }

    private static func installer(_ pending: OTAInstallState.Pending, recovering: Bool, app: URL?) throws {
        var args = [workspace(pending.id).appendingPathComponent("installer").path,
                    "--ota-\(recovering ? "recover" : "install")=\(pending.id.uuidString)"]
        if let app { args.append(app.path) }
        try ProcessRunner.runChecked("/bin/bash", args, timeout: 300, environment: EngineManager.environment)
    }

    private static func workspace(_ id: UUID) -> URL {
        URL(fileURLWithPath: PrivilegedPaths.updates, isDirectory: true)
            .appendingPathComponent("ota-\(id.uuidString)", isDirectory: true)
    }

    private static func exclusively(wait: Bool, _ operation: () throws -> Void) throws {
        guard InstallationVerifier.problems(atFile: PrivilegedPaths.updates).isEmpty else {
            throw HelperFailure("Unsafe OTA staging directory.")
        }
        let path = "\(PrivilegedPaths.updates)/ota-coordinator.lock"
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HelperFailure("Could not open the OTA coordinator lock.") }
        defer { _ = close(fd) }
        guard flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else {
            throw HelperFailure("Another OTA installation or recovery is already running.")
        }
        try operation()
    }

    private static func installRecoveryJob(_ directory: URL, id: UUID) throws {
        let config: [String: Any] = [
            "Label": label, "RunAtLoad": true,
            "StandardErrorPath": directory.appendingPathComponent("recovery.log").path,
            "ProgramArguments": [directory.appendingPathComponent("recovery-helper").path, "--ota-watch", id.uuidString]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: config, format: .xml, options: 0)
        guard !FileManager.default.fileExists(atPath: plist) else {
            throw HelperFailure("A prior OTA recovery job is still present.")
        }
        try data.write(to: URL(fileURLWithPath: plist), options: .atomic)
        guard chmod(plist, 0o644) == 0 else { throw HelperFailure("Could not secure the OTA recovery job.") }
        // The independent job and its executable must survive before a
        // transaction can be published or replacement is permitted.
        sync()
        try ProcessRunner.runChecked("/bin/launchctl", ["bootstrap", "system", plist], timeout: 15,
                                     environment: EngineManager.environment)
    }

    private static func finish(_ directory: URL) throws {
        let target = "system/\(label)"
        func registration() throws -> Int32 {
            try ProcessRunner.run("/bin/launchctl", ["print", target], timeout: 15,
                                  environment: EngineManager.environment).exitCode
        }
        try OTAWatchdogCleanup.run(registration: registration, unregister: {
            try ProcessRunner.runChecked("/bin/launchctl", ["bootout", target], timeout: 15,
                                         environment: EngineManager.environment)
        }, removeAssets: {
            let pending = try state.pending()
            if let pending, workspace(pending.id) == directory, pending.phase == .committedCleanup {
                try pruneCommittedEngines(pending)
            }
            try removeIfPresent(directory)
            if let pending, workspace(pending.id) == directory {
                try state.completeCleanup(pending)
            }
            // The user-facing process uses this root-owned marker as a barrier.
            // Keep it until the journal no longer blocks normal helper operations.
            try removeIfPresent(URL(fileURLWithPath: plist))
        })
    }

    private static func pruneCommittedEngines(_ pending: OTAInstallState.Pending) throws {
        try withEngineLock {
            let active = try OTAPrivilegedStaging.readInstalledRelease()
            let engine = URL(fileURLWithPath: PrivilegedPaths.installedApp)
                .appendingPathComponent("Contents/Resources/Install/engine-id")
            let expected = try String(contentsOf: engine, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard active.build == pending.build, EngineManager.engineID() == expected,
                  try FileManager.default.destinationOfSymbolicLink(atPath: PrivilegedPaths.engineCurrent) == "versions/\(expected)" else {
                throw HelperFailure("Committed application and active engine disagree. Recovery assets retained.")
            }
            try EngineManager.verify()
            let versions = URL(fileURLWithPath: PrivilegedPaths.engineVersions, isDirectory: true)
            let obsolete = try FileManager.default.contentsOfDirectory(at: versions, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent != expected }
            guard !obsolete.isEmpty else { return }
            let retired = workspace(pending.id).appendingPathComponent("retired-engines", isDirectory: true)
            if !FileManager.default.fileExists(atPath: retired.path) {
                try FileManager.default.createDirectory(at: retired, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            // Retire complete trees by same-volume rename. A process killed
            // during later deletion leaves no partial tree in engine/versions.
            for old in obsolete {
                let destination = retired.appendingPathComponent(old.lastPathComponent)
                guard rename(old.path, destination.path) == 0 else {
                    throw HelperFailure("Could not retire obsolete engine \(old.lastPathComponent).")
                }
            }
            sync()
        }
    }

    private static func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {}
    }

    private static func consoleUser() throws -> uid_t {
        var info = stat()
        guard lstat("/dev/console", &info) == 0, info.st_uid >= 501 else {
            throw HelperFailure("A signed-in macOS user is required to relaunch SwanBar.")
        }
        return info.st_uid
    }

    private static func launch(user: uid_t, transaction: UUID) throws {
        let arguments = [
            "asuser", String(user), "/usr/bin/sudo", "-n", "-u", "#\(user)", "/usr/bin/open", "-n", "-a",
            PrivilegedPaths.installedApp, "--args", "--ota-startup=\(transaction.uuidString)"
        ]
        // LaunchServices can briefly retain a reference to a replaced bundle.
        // Retry stale-path and busy errors only while the candidate remains
        // verified in Applications. Authorization failures still fail closed.
        for attempt in 0...4 {
            do {
                try ProcessRunner.runChecked("/bin/launchctl", arguments, timeout: 20,
                                             environment: EngineManager.environment)
                return
            } catch let failure as ProcessRunnerError {
                guard attempt < 4, case .failed(_, _, let output) = failure,
                      output.contains("NSPOSIXErrorDomain Code=16 ") ||
                      output.contains("NSPOSIXErrorDomain Code=2 ") else { throw failure }
                _ = try OTAPrivilegedStaging.readInstalledRelease()
                Thread.sleep(forTimeInterval: Double(attempt + 1))
            }
        }
    }

    private static func input(_ name: String, from request: URL, owner: uid_t) throws -> FileHandle {
        let directory = open(request.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw HelperFailure("Update input directory is unavailable.") }
        defer { _ = close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == owner, info.st_mode & 0o077 == 0 else {
            throw HelperFailure("Unsafe OTA input directory.")
        }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw HelperFailure("Missing OTA input.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fstat(fd, &info) == 0, info.st_uid == owner, info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0 else {
            throw HelperFailure("Unsafe OTA input file.")
        }
        return file
    }

    private static func metadata(_ file: FileHandle, limit: Int) throws -> Data {
        guard let data = try file.read(upToCount: limit + 1), (1...limit).contains(data.count) else {
            throw HelperFailure("Invalid OTA metadata size.")
        }
        return data
    }
}
