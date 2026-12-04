//
//  StrongSwanController.swift
//  SwanBar
//

import Foundation

enum StrongSwanError: Error, CustomStringConvertible {
    case missingSecrets
    case commandFailed(String)
    case timedOut(command: String, seconds: Int)

    var description: String {
        switch self {
        case .missingSecrets:
            return "PSK/XAuth password not set in Settings yet"
        case .commandFailed(let message):
            return message
        case .timedOut(let command, let seconds):
            return "\(command) didn't finish within \(seconds) seconds and was stopped"
        }
    }
}

struct VPNTrafficCounters {
    var bytesIn: UInt64
    var bytesOut: UInt64
}

struct StrongSwanVersionInfo: Equatable {
    var installedVersion: String
    var latestVersion: String
    var isUpdateAvailable: Bool
}

struct VPNConnectionDetails: Equatable {
    var virtualIP: String?
    var publicIP: String?
    var dnsServers: [String]
    var internalTestHostname: String?
    var internalTestResult: String?
}

/// Drives the Homebrew strongSwan install (`swanctl`/`charon`) for one profile.
/// `charon` needs root to run, so the first connect of a session elevates once via
/// a native macOS authentication prompt, then relaxes the vici socket's group so
/// subsequent status/initiate/terminate calls run unprivileged.
actor StrongSwanController {
    private static let swanctlPath = "/opt/homebrew/opt/strongswan/bin/swanctl"
    private static let ipsecPath = "/opt/homebrew/opt/strongswan/bin/ipsec"
    private static let brewPath = "/opt/homebrew/bin/brew"
    private static let confPath = "/opt/homebrew/etc/swanctl/conf.d/swanbar.conf"
    private static let viciSocketPath = "/var/run/charon.vici"

    private func isDaemonRunning() -> Bool {
        FileManager.default.fileExists(atPath: Self.viciSocketPath)
    }

    private func isSocketAccessible() -> Bool {
        access(Self.viciSocketPath, R_OK | W_OK) == 0
    }

    /// Shell fragment that waits (up to ~10s) for charon to create the vici socket, then opens it
    /// to the admin group. A fixed sleep raced charon's startup and left the socket root:wheel.
    private static var relaxSocketCommand: String {
        "for i in $(seq 1 20); do [ -S \(viciSocketPath) ] && break; sleep 0.5; done; " +
        "sleep 0.5; chgrp admin \(viciSocketPath) && chmod 770 \(viciSocketPath)"
    }

    private static let resolverDirectory = "/etc/resolver"
    /// First line of every resolver file SwanBar writes, so cleanup never deletes files
    /// created by other tools.
    private static let resolverMarker = "# managed by SwanBar"

    private func isResolverDirectoryWritable() -> Bool {
        access(Self.resolverDirectory, W_OK) == 0
    }

    /// Opens /etc/resolver to the admin group once, so split DNS files can be written on every
    /// connect without another password prompt.
    private static var resolverSetupCommand: String {
        "mkdir -p \(resolverDirectory); chgrp admin \(resolverDirectory); chmod 775 \(resolverDirectory)"
    }

    /// Runs whatever privileged setup is still missing under a single admin prompt.
    private func ensureDaemonRunning() throws {
        var commands: [String] = []
        if !isDaemonRunning() {
            commands.append("\(Self.ipsecPath) start")
            commands.append(Self.relaxSocketCommand)
        } else if !isSocketAccessible() {
            commands.append(Self.relaxSocketCommand)
        }
        if !isResolverDirectoryWritable() {
            commands.append(Self.resolverSetupCommand)
        }
        guard !commands.isEmpty else { return }

        let script = """
        do shell script "\(commands.joined(separator: "; "))" \
        with administrator privileges with prompt "SwanBar needs permission to set up the VPN service."
        """
        try runOsascript(script)
        guard isDaemonRunning(), isSocketAccessible() else {
            throw StrongSwanError.commandFailed("Couldn't access the VPN service socket at \(Self.viciSocketPath)")
        }
    }

    /// Points each domain at the VPN's DNS servers via /etc/resolver/<domain>.
    /// Returns the domains that couldn't be set up, so the UI can say DNS for them still
    /// goes to the local network.
    func applySplitDNS(domains: [String], servers: [String]) async -> [String] {
        guard !servers.isEmpty else { return [] }
        guard isResolverDirectoryWritable() else { return domains }
        var failed: [String] = []
        let contents = ([Self.resolverMarker] + servers.map { "nameserver \($0)" }).joined(separator: "\n") + "\n"
        for domain in domains {
            let name = domain.trimmingCharacters(in: .whitespaces).lowercased()
            // Domain names only — never let a profile value escape the resolver directory.
            guard !name.isEmpty, name.range(of: #"^[a-z0-9.-]+$"#, options: .regularExpression) != nil,
                  !name.hasPrefix(".") else {
                failed.append(domain)
                continue
            }
            let path = "\(Self.resolverDirectory)/\(name)"
            if let existing = try? String(contentsOfFile: path, encoding: .utf8), !existing.hasPrefix(Self.resolverMarker) {
                // Another tool owns this domain's resolver file; leave it alone.
                failed.append(domain)
                continue
            }
            do {
                try contents.write(toFile: path, atomically: true, encoding: .utf8)
            } catch {
                failed.append(domain)
            }
        }
        return failed
    }

    /// Removes only resolver files SwanBar wrote. Returns the domains whose file couldn't be
    /// removed, which would keep sending those lookups to the VPN's DNS servers.
    @discardableResult
    func removeSplitDNS() async -> [String] {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: Self.resolverDirectory) else { return [] }
        var failed: [String] = []
        for name in names {
            let path = "\(Self.resolverDirectory)/\(name)"
            guard let contents = try? String(contentsOfFile: path, encoding: .utf8),
                  contents.hasPrefix(Self.resolverMarker) else { continue }
            do {
                try fileManager.removeItem(atPath: path)
            } catch {
                failed.append(name)
            }
        }
        return failed
    }

    private func writeConfig(profile: VPNProfile) throws {
        guard let psk = VPNKeychainStore.get(profile.id, kind: .psk),
              let xauthPassword = VPNKeychainStore.get(profile.id, kind: .xauthPassword) else {
            throw StrongSwanError.missingSecrets
        }
        let contents = try SwanctlConfigRenderer.render(profile: profile, psk: psk, xauthPassword: xauthPassword)
        try SecretFile.store(contents, atPath: Self.confPath)
    }

    /// Removes a swanbar.conf left on disk, e.g. by a version of SwanBar that kept it after
    /// connecting. charon keeps whatever it already loaded in memory, so a running tunnel
    /// isn't affected.
    func removeLeftoverConfig() async {
        SecretFile.remove(atPath: Self.confPath)
    }

    /// Cleans up after SwanBar quit or crashed without disconnecting, when no tunnel is up
    /// anymore: the config file, credentials charon may still hold, and split DNS files.
    /// Returns a description of anything that couldn't be cleaned up.
    func cleanUpStaleState() async -> String? {
        SecretFile.remove(atPath: Self.confPath)
        var problems: [String] = []
        if isDaemonRunning(), isSocketAccessible() {
            do {
                try unloadConfig()
            } catch {
                problems.append("\(error)")
            }
        }
        let leftoverDNS = await removeSplitDNS()
        if !leftoverDNS.isEmpty {
            problems.append("Couldn't remove split DNS for \(leftoverDNS.joined(separator: ", "))")
        }
        return problems.isEmpty ? nil : problems.joined(separator: "\n")
    }

    /// Reloads swanctl's config without swanbar.conf, so charon drops the connection and the
    /// PSK/XAuth password it loaded from it (`swanctl` unloads anything no longer in its config).
    private func unloadConfig() throws {
        SecretFile.remove(atPath: Self.confPath)
        do {
            try runChecked(Self.swanctlPath, ["--load-all"])
        } catch {
            throw StrongSwanError.commandFailed("Couldn't unload the VPN credentials from strongSwan: \(error)")
        }
    }

    /// Unloads after a failed connect, and reports a failed unload along with the original
    /// error instead of hiding it.
    private func failedConnect(_ error: Error) -> Error {
        do {
            try unloadConfig()
            return error
        } catch let unloadError {
            return StrongSwanError.commandFailed("\(error)\n\(unloadError)")
        }
    }

    /// Returns the DNS servers the gateway pushed via mode-config.
    ///
    /// swanbar.conf, which holds the PSK and XAuth password, only exists on disk while
    /// `swanctl --load-all` reads it. charon keeps its own copy of the config and secrets in
    /// memory, which is what rekeying, DPD restarts and IKEv1 reauthentication use, so the
    /// file isn't needed once it's loaded. The in-memory copy is unloaded again on disconnect
    /// or when connecting fails.
    @discardableResult
    func connect(profile: VPNProfile) async throws -> [String] {
        try ensureDaemonRunning()
        do {
            try writeConfig(profile: profile)
        } catch {
            SecretFile.remove(atPath: Self.confPath)
            throw error
        }
        do {
            try runChecked(Self.swanctlPath, ["--load-all"])
        } catch {
            throw failedConnect(error)
        }
        SecretFile.remove(atPath: Self.confPath)

        let initiated: String
        do {
            initiated = try runChecked(Self.swanctlPath, ["--initiate", "--ike", profile.connectionName, "--child", "net", "--timeout", "20"], timeout: 40)
        } catch {
            throw failedConnect(error)
        }
        return allMatches(in: initiated, pattern: #"installing (\S+) as DNS server"#)
    }

    private func allMatches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// Terminates the tunnel, then checks that it's really gone instead of trusting the exit
    /// code (`--terminate` also fails when the gateway already dropped the SA, which is fine),
    /// and unloads the credentials. Throws if the tunnel is still up or the credentials
    /// couldn't be unloaded.
    func disconnect(profile: VPNProfile) async throws {
        let terminated = try? run(Self.swanctlPath, ["--terminate", "--ike", profile.connectionName, "--timeout", "10"], timeout: 30)
        var problems: [String] = []
        if isTunnelEstablished(profile: profile) {
            let output = terminated?.output.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            problems.append("The tunnel is still up" + (output.isEmpty ? "" : ": \(output)"))
        }
        do {
            try unloadConfig()
        } catch {
            problems.append("\(error)")
        }
        guard problems.isEmpty else {
            throw StrongSwanError.commandFailed(problems.joined(separator: "\n"))
        }
    }

    func isTunnelEstablished(profile: VPNProfile) -> Bool {
        guard let (exitCode, output) = try? run(Self.swanctlPath, ["--list-sas", "--ike", profile.connectionName]) else {
            return false
        }
        return exitCode == 0 && output.contains("ESTABLISHED")
    }

    /// Returns nil when the IKE_SA is no longer established (e.g. dropped by the gateway).
    func fetchCounters(profile: VPNProfile) async -> VPNTrafficCounters? {
        guard let (exitCode, output) = try? run(Self.swanctlPath, ["--list-sas", "--ike", profile.connectionName]),
              exitCode == 0, output.contains("ESTABLISHED") else {
            return nil
        }
        // CHILD_SA lines look like: "in  c3b656fd, 150552 bytes, 368 packets, 2s ago"
        let bytesIn = firstMatch(in: output, pattern: #"\bin\s+[0-9a-f]+(?:_i)?,\s+(\d+) bytes"#)
        let bytesOut = firstMatch(in: output, pattern: #"\bout\s+[0-9a-f]+(?:_o)?,\s+(\d+) bytes"#)
        guard let bytesIn, let bytesOut else { return nil }
        return VPNTrafficCounters(bytesIn: bytesIn, bytesOut: bytesOut)
    }

    /// Informational only — many gateways block ICMP by policy, so a failed ping doesn't
    /// necessarily mean the IKE port is unreachable. Never blocks `connect()`.
    func isGatewayReachable(profile: VPNProfile) async -> Bool {
        guard let result = try? runProcess("/sbin/ping", ["-c", "1", "-t", "2", profile.gateway], timeout: 10) else {
            return false
        }
        return result.exitCode == 0
    }

    /// Post-connect visibility: virtual IP, pushed DNS servers, public IP, and (if configured)
    /// whether an internal-only hostname actually resolves — a concrete signal for whether
    /// internal access is working, not just whether the IKE_SA came up.
    /// The public IP comes from api.ipify.org, so it's only looked up when the user turned
    /// that on (`lookUpPublicIP`).
    func fetchConnectionDetails(profile: VPNProfile, lookUpPublicIP: Bool) async -> VPNConnectionDetails {
        var details = VPNConnectionDetails(virtualIP: nil, publicIP: nil, dnsServers: [], internalTestHostname: nil, internalTestResult: nil)

        if let result = try? runProcess(Self.swanctlPath, ["--list-sas", "--ike", profile.connectionName]) {
            // Virtual IP is the bracketed address after the local endpoint:
            // "local  'id' @ 192.0.2.10[4500] [10.0.0.5]"
            details.virtualIP = firstStringMatch(in: result.stdout, pattern: #"local\s+'[^']*'\s+@\s+\S+\s+\[([\d.]+)\]"#)
        }

        if let result = try? runProcess("/usr/sbin/scutil", ["--dns"]),
           let regex = try? NSRegularExpression(pattern: #"nameserver\[\d+\]\s*:\s*([\d.]+)"#) {
            let matches = regex.matches(in: result.stdout, range: NSRange(result.stdout.startIndex..., in: result.stdout))
            var seen = Set<String>()
            for match in matches {
                guard let range = Range(match.range(at: 1), in: result.stdout) else { continue }
                let ip = String(result.stdout[range])
                if seen.insert(ip).inserted {
                    details.dnsServers.append(ip)
                }
            }
        }

        let hostname = profile.internalTestHostname.trimmingCharacters(in: .whitespaces)
        if !hostname.isEmpty {
            details.internalTestHostname = hostname
            // dscacheutil goes through the system resolver (honoring /etc/resolver split DNS),
            // unlike dig, which only reads /etc/resolv.conf and would show the public answer.
            if let result = try? runProcess("/usr/bin/dscacheutil", ["-q", "host", "-a", "name", hostname]) {
                let addresses = allMatches(in: result.stdout, pattern: #"ip_address:\s*(\S+)"#)
                details.internalTestResult = addresses.isEmpty ? "did not resolve" : addresses.joined(separator: ", ")
            } else {
                details.internalTestResult = "lookup failed"
            }
        }

        if lookUpPublicIP {
            details.publicIP = await fetchPublicIP()
        }
        return details
    }

    private func fetchPublicIP() async -> String? {
        guard let url = URL(string: "https://api.ipify.org") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return nil }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty == false) ? text : nil
    }

    private func firstStringMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    /// Snapshot of SAs, policies, interfaces, and routes — the data needed to tell whether
    /// the virtual IP bound and the routing table picked up the negotiated selectors.
    func captureDiagnostics(profile: VPNProfile) async -> String {
        let header = "SwanBar diagnostic log — \(Date())\nConnection: \(profile.connectionName) (\(profile.displayName))\n"
        let divider = "\n" + String(repeating: "-", count: 60) + "\n\n"
        let sections = [
            runCapturing(Self.swanctlPath, ["--list-sas", "--ike", profile.connectionName]),
            runCapturing(Self.swanctlPath, ["--list-pols"]),
            runCapturing("/sbin/ifconfig", []),
            runCapturing("/usr/sbin/netstat", ["-rn"])
        ]
        return DiagnosticsRedactor.redact(header + divider + sections.joined(separator: divider), profile: profile)
    }

    private func runCapturing(_ executablePath: String, _ arguments: [String]) -> String {
        let commandLine = "$ \(executablePath) \(arguments.joined(separator: " "))"
        do {
            let (exitCode, output) = try run(executablePath, arguments)
            return "\(commandLine)\n(exit \(exitCode))\n\(output)"
        } catch {
            return "\(commandLine)\nfailed to run: \(error)"
        }
    }

    /// Checks the installed strongSwan (the "kernel" backing this app, same idea as ClashX
    /// checking its mihomo kernel) against what Homebrew has available.
    func checkForUpdate() async throws -> StrongSwanVersionInfo {
        let installed = installedVersion()
        let result = try runProcess(Self.brewPath, ["outdated", "--json=v2", "strongswan"], timeout: 120)
        guard result.exitCode == 0, let data = result.stdout.data(using: .utf8) else {
            throw StrongSwanError.commandFailed("brew outdated failed: \(result.combinedOutput)")
        }

        struct OutdatedFormula: Decodable {
            let current_version: String
        }
        struct OutdatedResponse: Decodable {
            let formulae: [OutdatedFormula]
        }

        let decoded = try JSONDecoder().decode(OutdatedResponse.self, from: data)
        if let outdated = decoded.formulae.first {
            return StrongSwanVersionInfo(installedVersion: installed, latestVersion: outdated.current_version, isUpdateAvailable: true)
        }
        return StrongSwanVersionInfo(installedVersion: installed, latestVersion: installed, isUpdateAvailable: false)
    }

    /// Upgrades the strongSwan formula, then restarts `charon` if it was already running so
    /// the new binary actually takes effect (an upgrade alone just replaces files on disk).
    func upgradeStrongSwan() async throws {
        let wasRunning = isDaemonRunning()
        let result = try runProcess(Self.brewPath, ["upgrade", "strongswan"], timeout: 900)
        guard result.exitCode == 0 else {
            throw StrongSwanError.commandFailed(result.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard wasRunning else { return }

        let script = """
        do shell script "\(Self.ipsecPath) restart; sleep 1; \(Self.relaxSocketCommand)" \
        with administrator privileges with prompt "SwanBar needs permission to restart the VPN service after updating."
        """
        _ = try runOsascript(script)
    }

    private func installedVersion() -> String {
        // swanctl --version tries to reach the vici socket and, when charon isn't running yet,
        // prints its usage/version banner to stderr instead of stdout — search both.
        guard let result = try? runProcess(Self.swanctlPath, ["--version"]),
              let match = try? NSRegularExpression(pattern: #"strongSwan (?:swanctl )?(\d[\w.]*)"#)
                .firstMatch(in: result.combinedOutput, range: NSRange(result.combinedOutput.startIndex..., in: result.combinedOutput)),
              let range = Range(match.range(at: 1), in: result.combinedOutput) else {
            return "unknown"
        }
        return String(result.combinedOutput[range])
    }

    private func firstMatch(in text: String, pattern: String) -> UInt64? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return UInt64(text[range])
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        /// For callers that just want everything for a human to read (error messages, logs).
        var combinedOutput: String {
            stderr.isEmpty ? stdout : stdout + (stdout.isEmpty ? "" : "\n") + stderr
        }
    }

    /// stdout and stderr are captured on separate pipes so structured output (e.g. `brew`'s
    /// `--json` commands) can't get corrupted by unrelated hint text Homebrew prints to stderr.
    /// Both pipes are drained at the same time, so a command that fills one pipe's buffer
    /// while we wait on the other can't deadlock, and a command that hangs is stopped after
    /// `timeout` seconds instead of blocking the controller forever.
    private func runProcess(_ executablePath: String, _ arguments: [String], timeout: TimeInterval = 30) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        let stdout = PipeReader(stdoutPipe.fileHandleForReading)
        let stderr = PipeReader(stderrPipe.fileHandleForReading)
        try process.run()

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
            stdout.finish(waitingUpTo: 1)
            stderr.finish(waitingUpTo: 1)
            let name = ([URL(fileURLWithPath: executablePath).lastPathComponent] + arguments.prefix(1)).joined(separator: " ")
            throw StrongSwanError.timedOut(command: name, seconds: Int(timeout))
        }
        // A child the command left running can keep the pipe open; don't wait on it forever.
        let stdoutData = stdout.finish(waitingUpTo: 5)
        let stderrData = stderr.finish(waitingUpTo: 5)
        return ProcessResult(
            exitCode: process.terminationStatus,
            stdout: String(data: stdoutData, encoding: .utf8) ?? "",
            stderr: String(data: stderrData, encoding: .utf8) ?? ""
        )
    }

    @discardableResult
    private func run(_ executablePath: String, _ arguments: [String], timeout: TimeInterval = 30) throws -> (exitCode: Int32, output: String) {
        let result = try runProcess(executablePath, arguments, timeout: timeout)
        return (result.exitCode, result.combinedOutput)
    }

    /// Like `run`, but a non-zero exit status is an error instead of something every caller
    /// has to remember to check.
    @discardableResult
    private func runChecked(_ executablePath: String, _ arguments: [String], timeout: TimeInterval = 30) throws -> String {
        let (exitCode, output) = try run(executablePath, arguments, timeout: timeout)
        guard exitCode == 0 else {
            let command = ([URL(fileURLWithPath: executablePath).lastPathComponent] + arguments.prefix(1)).joined(separator: " ")
            let details = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw StrongSwanError.commandFailed("\(command) failed (exit \(exitCode))" + (details.isEmpty ? "" : ": \(details)"))
        }
        return output
    }

    /// The admin prompt waits for the user, so this gets a long timeout.
    @discardableResult
    private func runOsascript(_ script: String) throws -> String {
        let result = try runProcess("/usr/bin/osascript", ["-e", script], timeout: 300)
        guard result.exitCode == 0 else {
            throw StrongSwanError.commandFailed(result.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result.stdout
    }
}

/// Drains a pipe on a background queue so reading it never blocks reading another one.
private nonisolated final class PipeReader: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var data = Data()

    init(_ handle: FileHandle) {
        DispatchQueue.global(qos: .utility).async { [self] in
            let read = handle.readDataToEndOfFile()
            lock.lock()
            data = read
            lock.unlock()
            done.signal()
        }
    }

    /// Returns what was read, waiting up to `seconds` for the writer to close the pipe.
    @discardableResult
    func finish(waitingUpTo seconds: TimeInterval) -> Data {
        _ = done.wait(timeout: .now() + seconds)
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}
