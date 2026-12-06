import Foundation

nonisolated struct DiagnosticReport: Codable, Identifiable, Sendable {
    struct Check: Codable, Sendable {
        let name: String
        let outcome: String
    }

    var id = UUID()
    var date = Date()
    let connected: Bool
    var checks: [Check] = []
    var latency: Double?
    var loss: Double?
    var jitter: Double?
    var downloadMbps: Double?

    // Only typed metrics and fixed status strings enter the report. Probe output,
    // credentials, profile identifiers, addresses and destinations stay in memory.
    var summary: String {
        let metrics = [
            latency.map { String(format: "Latency: %.1f ms", $0) },
            loss.map { String(format: "Packet loss: %.0f%%", $0) },
            jitter.map { String(format: "Jitter: %.1f ms", $0) },
            downloadMbps.map { String(format: "Download: %.2f Mbps (route unverified)", $0) },
        ].compactMap { $0 }
        return (["SwanBar VPN Diagnostics", date.ISO8601Format(), connected ? "VPN connected" : "VPN inactive"]
            + checks.map { "\($0.name): \($0.outcome)" } + metrics).joined(separator: "\n")
    }
}

nonisolated enum VPNDiagnostics {
    static func target(_ input: String) -> String? {
        guard !input.isEmpty, input.utf8.count <= 253, input.first != "-",
              input.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || [45, 46, 58].contains($0) }) else { return nil }
        return input
    }

    static func pingMetrics(_ output: String) -> (latency: Double?, loss: Double?, jitter: Double?) {
        let samples = output.split(separator: "\n").compactMap { line -> Double? in
            guard let suffix = line.range(of: "time=").map({ line[$0.upperBound...] }),
                  let end = suffix.firstIndex(of: " ") else { return nil }
            return Double(suffix[..<end])
        }
        let latency = samples.isEmpty ? nil : samples.reduce(0, +) / Double(samples.count)
        let differences = zip(samples.dropFirst(), samples).map { abs($0.0 - $0.1) }
        let jitter = differences.isEmpty ? nil : differences.reduce(0, +) / Double(differences.count)
        let loss = output.split(separator: "\n").compactMap { line -> Double? in
            guard let end = line.range(of: "% packet loss") else { return nil }
            return line[..<end.lowerBound].split(separator: " ").last.flatMap { Double($0) }
        }.first
        return (latency, loss, jitter)
    }

    static func run(gateway: String, hostname: String, connected: Bool) async throws -> DiagnosticReport {
        var report = DiagnosticReport(connected: connected)
        if let gateway = target(gateway) {
            let ipv6 = gateway.contains(":")
            let ping = try await command(ipv6 ? "/sbin/ping6" : "/sbin/ping",
                                         ["-n", "-c", "4", gateway], seconds: 6)
            let metrics = pingMetrics(ping?.stdout ?? "")
            report.latency = metrics.latency
            report.loss = metrics.loss
            report.jitter = metrics.jitter
            report.checks.append(.init(name: "Gateway ICMP", outcome: metrics.latency == nil
                ? "No reply observed. ICMP may be filtered." : "Reply received"))
            let route = try await command("/sbin/route", ["-n", "get", ipv6 ? "-inet6" : "-inet", gateway], seconds: 3)
            report.checks.append(.init(name: "Gateway route", outcome: route?.exitCode == 0
                ? "Route found. IPsec traversal unverified." : "No route confirmed"))
        } else {
            report.checks.append(.init(name: "VPN gateway", outcome: "No supported gateway configured"))
        }

        if connected, let hostname = target(hostname) {
            let lookup = try await command("/usr/bin/dscacheutil", ["-q", "host", "-a", "name", hostname], seconds: 4)
            let resolved = lookup?.exitCode == 0 && lookup?.stdout.contains("ip_address:") == true
            report.checks.append(.init(name: "Internal DNS", outcome: resolved ? "Address resolved" : "No address confirmed"))
        } else {
            report.checks.append(.init(name: "Internal DNS", outcome: "Skipped. Requires VPN and a configured hostname."))
        }
        return report
    }

    static func throughputURL(_ input: String) -> URL? {
        guard let components = URLComponents(string: input), components.scheme == "https",
              let host = components.host, !host.isEmpty, components.user == nil,
              components.password == nil, components.query == nil, components.fragment == nil,
              input.utf8.count <= 2048 else { return nil }
        return components.url
    }

    static func download(_ url: URL) async throws -> Double? {
        let result = try await command("/usr/bin/curl", [
            "--disable", "--silent", "--fail", "--proto", "=https", "--noproxy", "*",
            "--connect-timeout", "4", "--max-time", "12", "--max-filesize", "8388608",
            "--range", "0-8388607", "--output", "/dev/null", "--write-out", "%{http_code} %{speed_download}",
            "--url", url.absoluteString,
        ], seconds: 14)
        guard let result, result.exitCode == 0 else { return nil }
        let fields = result.stdout.split(separator: " ")
        guard fields.count == 2, ["200", "206"].contains(fields[0]),
              let rate = Double(fields[1]), rate.isFinite, rate > 0 else { return nil }
        return rate * 8 / 1_000_000
    }

    private static func command(_ path: String, _ arguments: [String], seconds: TimeInterval) async throws -> ProcessResult? {
        try Task.checkCancellation()
        let worker = Task.detached {
            try? ProcessRunner.run(path, arguments, timeout: seconds,
                                   environment: ["LC_ALL": "C"], outputLimit: 8_192,
                                   cancellation: { Task.isCancelled })
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        return result
    }
}
