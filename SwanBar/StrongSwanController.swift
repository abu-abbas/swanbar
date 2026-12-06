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

struct VPNConnectionDetails: Equatable {
    var virtualIP: String?
    var publicIP: String?
    var dnsServers: [String]
    var internalTestHostname: String?
    var internalTestResult: String?
}

/// Drives SwanBar's own strongSwan engine for one profile, through the privileged helper.
/// The app never touches charon, its VICI socket or /etc/resolver itself: it hands the
/// helper a profile and its secrets, and reads back state. Commands the app still runs
/// itself (ping, scutil, dscacheutil, ifconfig, netstat) are read-only system tools.
actor StrongSwanController {
    private let helper = HelperClient.shared

    /// Returns the DNS servers the gateway pushed via mode-config. The helper loads the
    /// profile and secrets into charon through a root-only file it deletes right away;
    /// charon keeps them in memory until it's stopped on disconnect.
    @discardableResult
    func connect(profile: VPNProfile) async throws -> [String] {
        guard let psk = try VPNKeychainStore.get(profile.id, kind: .psk),
              let xauthPassword = try VPNKeychainStore.get(profile.id, kind: .xauthPassword) else {
            throw StrongSwanError.missingSecrets
        }
        // Rendered here too so a bad profile is reported before anything starts.
        _ = try SwanctlConfigRenderer.render(profile: profile, psk: psk, xauthPassword: xauthPassword)
        return try await helper.connect(profile: profile, psk: psk, xauthPassword: xauthPassword)
    }

    /// Takes the tunnel down, then the helper removes split DNS and stops charon, which
    /// drops the credentials. Throws if the tunnel is still up or something stayed behind.
    func disconnect(profile: VPNProfile) async throws {
        defer { helper.release() }
        try await helper.disconnect(connectionName: profile.connectionName)
    }

    func applySplitDNS(domains: [String], servers: [String]) async -> [String] {
        guard !servers.isEmpty else { return [] }
        return (try? await helper.applySplitDNS(domains: domains, servers: servers)) ?? domains
    }

    @discardableResult
    func removeSplitDNS() async -> [String] {
        (try? await helper.removeSplitDNS()) ?? ["(helper not reachable)"]
    }

    /// After a quit, crash or dropped tunnel, when no tunnel is up: the helper stops charon
    /// (dropping its credentials) and removes split DNS. Returns what couldn't be cleaned up.
    func cleanUpStaleState(profile: VPNProfile) async -> String? {
        defer { helper.release() }
        do {
            try await helper.cleanUpStaleState(connectionName: profile.connectionName)
            return nil
        } catch {
            return "\(error)"
        }
    }

    func isTunnelEstablished(profile: VPNProfile) async -> Bool {
        // `try?` flattens the helper's String? into one optional.
        guard let output = try? await helper.listSAs(connectionName: profile.connectionName) else { return false }
        return output.contains("ESTABLISHED")
    }

    /// Returns nil when the IKE_SA is no longer established (e.g. dropped by the gateway).
    /// Callers check `EngineSetup.state()` first; it isn't repeated here because this runs
    /// every second while connected.
    func fetchCounters(profile: VPNProfile) async -> VPNTrafficCounters? {
        guard let output = try? await helper.listSAs(connectionName: profile.connectionName),
              output.contains("ESTABLISHED") else {
            return nil
        }
        // CHILD_SA lines look like: "in  c3b656fd, 150552 bytes, 368 packets, 2s ago"
        let bytesIn = firstMatch(in: output, pattern: #"\bin\s+[0-9a-f]+(?:_i)?,\s+(\d+) bytes"#)
        let bytesOut = firstMatch(in: output, pattern: #"\bout\s+[0-9a-f]+(?:_o)?,\s+(\d+) bytes"#)
        guard let bytesIn, let bytesOut else { return nil }
        return VPNTrafficCounters(bytesIn: bytesIn, bytesOut: bytesOut)
    }

    func helperStatus() async throws -> HelperStatus {
        try await helper.status()
    }

    func selfTest() async throws -> String {
        defer { helper.release() }
        return try await helper.selfTest()
    }

    /// Informational only — many gateways block ICMP by policy, so a failed ping doesn't
    /// necessarily mean the IKE port is unreachable. Never blocks `connect()`.
    func isGatewayReachable(profile: VPNProfile) async -> Bool {
        guard let result = try? ProcessRunner.run("/sbin/ping", ["-c", "1", "-t", "2", profile.gateway], timeout: 10) else {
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

        if let output = try? await helper.listSAs(connectionName: profile.connectionName) {
            // Virtual IP is the bracketed address after the local endpoint:
            // "local  'id' @ 192.0.2.10[4500] [10.0.0.5]"
            details.virtualIP = firstStringMatch(in: output, pattern: #"local\s+'[^']*'\s+@\s+\S+\s+\[([\d.]+)\]"#)
        }

        if let result = try? ProcessRunner.run("/usr/sbin/scutil", ["--dns"]),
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
            if let result = try? ProcessRunner.run("/usr/bin/dscacheutil", ["-q", "host", "-a", "name", hostname]) {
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
        let engine: String
        do {
            engine = try await helper.diagnostics(connectionName: profile.connectionName)
        } catch {
            engine = "VPN engine: \(error)"
        }
        let sections = [
            engine,
            runCapturing("/sbin/ifconfig", []),
            runCapturing("/usr/sbin/netstat", ["-rn"])
        ]
        return DiagnosticsRedactor.redact(header + divider + sections.joined(separator: divider), profile: profile)
    }

    private func runCapturing(_ executablePath: String, _ arguments: [String]) -> String {
        let commandLine = "$ \(executablePath) \(arguments.joined(separator: " "))"
        do {
            let result = try ProcessRunner.run(executablePath, arguments)
            return "\(commandLine)\n(exit \(result.exitCode))\n\(result.combinedOutput)"
        } catch {
            return "\(commandLine)\nfailed to run: \(error)"
        }
    }

    private func allMatches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    private func firstMatch(in text: String, pattern: String) -> UInt64? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return UInt64(text[range])
    }

}
