//
//  HelperService.swift
//  SwanBarHelper
//
//  The operations SwanBar may ask for. Each one is narrow: the app can't pass a command, a
//  path or raw swanctl arguments, only a profile (validated by the same renderer the app
//  uses) and connection names (checked against a strict pattern).
//

import Foundation
import SwanBarCore

final class HelperService: NSObject, SwanBarHelperProtocol {
    static let shared = HelperService()
    static let version = "\(PrivilegedPaths.protocolVersion)"

    /// One operation at a time: they all touch charon or /etc/resolver.
    private let queue = DispatchQueue(label: "io.github.abu-abbas.SwanBar.helper.operations")
    private let splitDNS = SplitDNS()

    private func isValidConnectionName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9._-]{1,64}$"#, options: .regularExpression) != nil
    }

    /// Whether an IKE SA is up, for one connection or (nil) any.
    private func isEstablished(_ connectionName: String?) -> Bool {
        guard EngineManager.isCharonRunning(),
              let result = try? EngineManager.swanctl(["--list-sas"] + (connectionName.map { ["--ike", $0] } ?? [])) else {
            return false
        }
        return result.exitCode == 0 && result.stdout.contains("ESTABLISHED")
    }

    /// Cleanup needs a positive answer that no SA is established. A VICI
    /// failure must not turn into permission to stop a potentially active VPN.
    private func hasEstablishedSession() throws -> Bool {
        guard EngineManager.isCharonRunning() else { return false }
        return try EngineManager.swanctlChecked(["--list-sas"]).contains("ESTABLISHED")
    }

    // MARK: - On-demand lifetime

    /// launchd starts the helper when the app connects to it. Once no app is connected and
    /// nothing is in flight for `idleTimeout` seconds, it cleans up and exits; launchd
    /// starts it again on the next request.
    private let idleTimeout: TimeInterval = 30
    private var clients = 0
    private var idleTimer: DispatchSourceTimer?

    func clientConnected() {
        queue.async {
            self.clients += 1
            self.idleTimer?.cancel()
            self.idleTimer = nil
        }
    }

    func clientDisconnected() {
        queue.async {
            self.clients = max(0, self.clients - 1)
            self.scheduleIdleExit()
        }
    }

    /// Called on start too, so a helper launched by a stray message still exits.
    func scheduleIdleExit() {
        queue.async {
            guard self.clients == 0, self.idleTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.idleTimeout)
            timer.setEventHandler { [weak self] in self?.exitIfIdle() }
            self.idleTimer = timer
            timer.resume()
        }
    }

    /// Runs on `queue`, so no operation is in flight. Before exiting, a charon that holds
    /// no established tunnel (left by an app that quit or crashed while connecting) is
    /// stopped with SwanBar's resolver files, so no credentials, routes or DNS changes
    /// outlive the app. A tunnel that is up stays up: the app reattaches to it on launch.
    private func exitIfIdle() {
        idleTimer = nil
        guard clients == 0 else { return }
        // The installer owns engine and resolver state while replacing the app.
        // Idle shutdown can exit without mutating that state.
        guard let lease = try? EngineManager.acquireInstallationLock() else { exit(0) }
        if EngineManager.isCharonRunning(), (try? hasEstablishedSession()) == false {
            _ = try? EngineManager.stopCharon()
            _ = splitDNS.removeAll()
        }
        if !EngineManager.isCharonRunning() {
            SecretFile.remove(atPath: PrivilegedPaths.connectionConfig)
        }
        EngineManager.releaseInstallationLock(lease)
        exit(0)
    }

    // MARK: - SwanBarHelperProtocol

    func status(reply: @escaping (Data?, String?) -> Void) {
        queue.async {
            let status = HelperStatus(
                helperVersion: Self.version,
                engineID: EngineManager.engineID(),
                charonRunning: EngineManager.isCharonRunning(),
                integrityProblems: EngineManager.integrityProblems(),
                portConflicts: EngineManager.portConflicts().map(\.description)
            )
            do {
                reply(try JSONEncoder().encode(status), nil)
            } catch {
                reply(nil, "\(error)")
            }
        }
    }

    func confirmOTAStartup(transaction: String, reply: @escaping (String?) -> Void) {
        queue.async {
            do {
                guard let id = UUID(uuidString: transaction) else {
                    throw HelperFailure("Invalid OTA startup transaction.")
                }
                try OTAReplacement.confirmStartup(id)
                reply(nil)
            } catch {
                // This stays in the authenticated reply. The public log carries
                // a fixed stage and does not include paths or installer output.
                NSLog("SwanBar OTA: startup check failed.")
                reply("\(error)")
            }
        }
    }

    func confirmPendingOTAStartup(reply: @escaping (String?) -> Void) {
        // The calling connection is only known while its message is dispatched.
        let caller = NSXPCConnection.current()?.effectiveUserIdentifier
        queue.async {
            do {
                guard let caller else { throw HelperFailure("Unauthenticated OTA startup confirmation.") }
                try OTAReplacement.confirmPendingStartup(caller: caller)
                reply(nil)
            } catch {
                NSLog("SwanBar OTA: pending startup check failed.")
                reply("\(error)")
            }
        }
    }

    func connect(profile profileData: Data, psk: String, xauthPassword: String, reply: @escaping ([String]?, String?) -> Void) {
        queue.async {
            let lease: UUID
            do {
                lease = try EngineManager.acquireInstallationLock()
            } catch {
                reply(nil, "\(error)")
                return
            }
            defer { EngineManager.releaseInstallationLock(lease) }
            do {
                let profile = try JSONDecoder().decode(VPNProfile.self, from: profileData)
                guard self.isValidConnectionName(profile.connectionName) else {
                    throw HelperFailure("Invalid connection name")
                }
                guard try !self.hasEstablishedSession() else {
                    throw HelperFailure("An existing VPN session is active. Disconnect it before connecting again.")
                }
                // Same validation and escaping as before, now done on the root side.
                let config = try SwanctlConfigRenderer.render(profile: profile, psk: psk, xauthPassword: xauthPassword)
                try EngineManager.startCharon()
                do {
                    // The file only exists while swanctl reads it, in a directory only root
                    // can open. charon keeps the credentials in memory from then on.
                    defer { SecretFile.remove(atPath: PrivilegedPaths.connectionConfig) }
                    try SecretFile.store(config, atPath: PrivilegedPaths.connectionConfig)
                    try EngineManager.swanctlChecked(["--load-all", "--file", PrivilegedPaths.connectionConfig])
                } catch {
                    try? EngineManager.stopCharon()
                    throw error
                }
                let initiated: String
                do {
                    initiated = try EngineManager.swanctlChecked(
                        ["--initiate", "--ike", profile.connectionName, "--child", "net", "--timeout", "20"],
                        timeout: 40
                    )
                } catch {
                    // Stopping charon drops the credentials it just loaded.
                    try? EngineManager.stopCharon()
                    throw error
                }
                reply(Self.matches(in: initiated, pattern: #"installing (\S+) as DNS server"#), nil)
            } catch {
                reply(nil, "\(error)")
            }
        }
    }

    func disconnect(connectionName: String, reply: @escaping (String?) -> Void) {
        queue.async {
            let lease: UUID
            do {
                lease = try EngineManager.acquireInstallationLock()
            } catch {
                reply("\(error)")
                return
            }
            defer { EngineManager.releaseInstallationLock(lease) }
            guard self.isValidConnectionName(connectionName) else {
                reply("Invalid connection name")
                return
            }
            var problems: [String] = []
            // 1. Routing: terminating the IKE SA removes its CHILD_SAs, IPsec policies,
            //    routes and the virtual IP while charon is still there to do it.
            if EngineManager.isCharonRunning() {
                _ = try? EngineManager.swanctl(["--terminate", "--ike", connectionName, "--timeout", "10"], timeout: 30)
                if self.isEstablished(connectionName) {
                    // Still up: leave everything as it is so DNS keeps matching the tunnel.
                    reply("The tunnel is still up")
                    return
                }
            }
            // 2. DNS: SwanBar's resolver files only.
            let leftoverDNS = self.splitDNS.removeAll()
            if !leftoverDNS.isEmpty {
                problems.append("Couldn't remove split DNS for \(leftoverDNS.joined(separator: ", "))")
            }
            // 3. Credentials: they only live in charon's memory, so stopping it drops them.
            SecretFile.remove(atPath: PrivilegedPaths.connectionConfig)
            do {
                try EngineManager.stopCharon()
            } catch {
                problems.append("\(error)")
            }
            reply(problems.isEmpty ? nil : problems.joined(separator: "\n"))
        }
    }

    func listSAs(connectionName: String, reply: @escaping (String?, String?) -> Void) {
        queue.async {
            guard self.isValidConnectionName(connectionName) else {
                reply(nil, "Invalid connection name")
                return
            }
            guard EngineManager.isCharonRunning() else {
                reply(nil, nil)
                return
            }
            do {
                let result = try EngineManager.swanctl(["--list-sas", "--ike", connectionName])
                reply(result.exitCode == 0 ? result.stdout : nil, nil)
            } catch {
                reply(nil, "\(error)")
            }
        }
    }

    func applySplitDNS(domains: [String], servers: [String], reply: @escaping ([String]) -> Void) {
        queue.async {
            guard let lease = try? EngineManager.acquireInstallationLock() else {
                reply(domains)
                return
            }
            defer { EngineManager.releaseInstallationLock(lease) }
            guard self.ensureResolverDirectory() else {
                reply(domains)
                return
            }
            reply(self.splitDNS.apply(domains: domains, servers: servers))
        }
    }

    func removeSplitDNS(reply: @escaping ([String]) -> Void) {
        queue.async {
            guard let lease = try? EngineManager.acquireInstallationLock() else {
                reply(["SwanBar setup is already in progress."])
                return
            }
            defer { EngineManager.releaseInstallationLock(lease) }
            reply(self.splitDNS.removeAll())
        }
    }

    func cleanUpStaleState(connectionName: String, reply: @escaping (String?) -> Void) {
        queue.async {
            guard let lease = try? EngineManager.acquireInstallationLock() else {
                reply("SwanBar setup is already in progress.")
                return
            }
            defer { EngineManager.releaseInstallationLock(lease) }
            guard self.isValidConnectionName(connectionName) else {
                reply("Invalid connection name")
                return
            }
            // Never tear down a tunnel that's still up; the app may just have lost track.
            do {
                guard try !self.hasEstablishedSession() else {
                    reply("An existing VPN session is active and was left alone.")
                    return
                }
            } catch {
                reply("Could not verify the existing VPN session. It was left alone.")
                return
            }
            var problems: [String] = []
            SecretFile.remove(atPath: PrivilegedPaths.connectionConfig)
            do {
                try EngineManager.stopCharon()
            } catch {
                problems.append("\(error)")
            }
            let leftover = self.splitDNS.removeAll()
            if !leftover.isEmpty {
                problems.append("Couldn't remove split DNS for \(leftover.joined(separator: ", "))")
            }
            reply(problems.isEmpty ? nil : problems.joined(separator: "\n"))
        }
    }

    func diagnostics(connectionName: String, reply: @escaping (String) -> Void) {
        queue.async {
            var sections: [String] = []
            sections.append("Engine: \(EngineManager.engineID() ?? "not installed")")
            let problems = EngineManager.integrityProblems()
            sections.append("Install integrity: " + (problems.isEmpty ? "OK" : problems.joined(separator: "\n")))
            sections.append("Split DNS files: " + self.splitDNS.managedDomains().joined(separator: ", "))
            guard EngineManager.isCharonRunning() else {
                sections.append("charon isn't running")
                reply(sections.joined(separator: "\n\n"))
                return
            }
            let name = self.isValidConnectionName(connectionName) ? connectionName : ""
            for arguments in [["--list-sas"] + (name.isEmpty ? [] : ["--ike", name]), ["--list-pols"], ["--list-conns"]] {
                let line = "$ swanctl \(arguments.joined(separator: " "))"
                if let result = try? EngineManager.swanctl(arguments) {
                    sections.append("\(line)\n(exit \(result.exitCode))\n\(result.combinedOutput)")
                } else {
                    sections.append("\(line)\nfailed to run")
                }
            }
            reply(sections.joined(separator: "\n\n"))
        }
    }

    func selfTest(reply: @escaping (String?, String?) -> Void) {
        queue.async {
            let lease: UUID
            do {
                lease = try EngineManager.acquireInstallationLock()
            } catch {
                reply(nil, "\(error)")
                return
            }
            defer { EngineManager.releaseInstallationLock(lease) }
            let wasRunning = EngineManager.isCharonRunning()
            do {
                try EngineManager.startCharon()
                let stats = try EngineManager.checkRunningCharon()
                if !wasRunning {
                    try EngineManager.stopCharon()
                }
                reply("Engine \(EngineManager.engineID() ?? "?") OK\n\(stats)", nil)
            } catch {
                if !wasRunning {
                    try? EngineManager.stopCharon()
                }
                reply(nil, "\(error)")
            }
        }
    }

    // MARK: - Helpers

    /// /etc/resolver stays as macOS expects it: owned by root and writable only by root.
    private func ensureResolverDirectory() -> Bool {
        let path = splitDNS.directory
        var info = stat()
        if lstat(path, &info) != 0 {
            guard mkdir(path, 0o755) == 0 else { return false }
            return true
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return false }
        // Undo what older SwanBar versions did (admin group, 775).
        if info.st_gid != 0 || info.st_mode & 0o022 != 0 {
            chown(path, 0, 0)
            chmod(path, 0o755)
        }
        return true
    }

    private static func matches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }
}
