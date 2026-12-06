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
    var durationSeconds: Double?
    var latency: Double?
    var loss: Double?
    var jitter: Double?
    var downloadMbps: Double?
    var uploadMbps: Double?
    var dnsMilliseconds: Double?
    var serviceMilliseconds: Double?
    var localGatewayMilliseconds: Double?
    var internetMilliseconds: Double?
    var serviceTCPMilliseconds: Double?
    var serviceTLSMilliseconds: Double?
    var serviceFirstByteMilliseconds: Double?
    var transferredBytes: Int?
    var appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    var platformVersion = ProcessInfo.processInfo.operatingSystemVersionString

    // Only typed metrics and fixed status strings enter the report. Probe output,
    // credentials, profile identifiers, addresses and destinations stay in memory.
    var summary: String {
        let metrics = [
            localGatewayMilliseconds.map { String(format: "Local gateway RTT: %.1f ms", $0) },
            internetMilliseconds.map { String(format: "Internet HTTPS HEAD: %.1f ms", $0) },
            serviceTCPMilliseconds.map { String(format: "Internal TCP setup: %.1f ms", $0) },
            serviceTLSMilliseconds.map { String(format: "Internal TLS handshake: %.1f ms", $0) },
            serviceFirstByteMilliseconds.map { String(format: "Internal time to first byte: %.1f ms", $0) },
            transferredBytes.map { "Measured payload: \($0) bytes" },
            latency.map { String(format: "Latency: %.1f ms", $0) },
            loss.map { String(format: "Packet loss: %.0f%%", $0) },
            jitter.map { String(format: "Jitter: %.1f ms", $0) },
            durationSeconds.map { String(format: "Test duration: %.1f s", $0) },
            dnsMilliseconds.map { String(format: "DNS lookup: %.1f ms", $0) },
            serviceMilliseconds.map { String(format: "HTTPS HEAD: %.1f ms", $0) },
            uploadMbps.map { String(format: "Upload: %.2f Mbps (route unverified)", $0) },
            downloadMbps.map { String(format: "Download: %.2f Mbps (route unverified)", $0) },
        ].compactMap { $0 }
        return (["SwanBar VPN Diagnostics", date.ISO8601Format(), "SwanBar \(appVersion) · \(platformVersion)", connected ? "VPN connected" : "VPN inactive"]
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

    static func elapsed(since start: ContinuousClock.Instant) -> Double {
        let value = start.duration(to: .now).components
        return Double(value.seconds) + Double(value.attoseconds) / 1e18
    }

    private enum QuickDeadline: Error { case expired(String) }

    static func run(gateway: String, hostname: String, connected: Bool, internet: URL?,
                    now: () -> ContinuousClock.Instant = { .now },
                    execute: (String, [String], TimeInterval) async throws -> ProcessResult? = {
                        try await command($0, $1, seconds: $2)
                    }) async throws -> DiagnosticReport {
        let started = now()
        let deadline = started.advanced(by: .seconds(15))
        var report = DiagnosticReport(connected: connected)
        func probe(_ name: String, _ path: String, _ arguments: [String], seconds: TimeInterval) async throws -> ProcessResult? {
            try Task.checkCancellation()
            let remaining = now().duration(to: deadline).components
            let budget = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
            guard budget > 0 else { throw QuickDeadline.expired("Skipped \(name) and remaining checks.") }
            let result = try await execute(path, arguments, min(seconds, budget))
            try Task.checkCancellation()
            if result == nil && now() >= deadline {
                throw QuickDeadline.expired("\(name) timed out. Remaining checks were skipped.")
            }
            return result
        }

        do {
            let local = try await probe("local route", "/sbin/route", ["-n", "get", "default"], seconds: 3)
            if local?.exitCode == 0, let gateway = numericGateway(in: local?.stdout ?? "") {
                let ping = try await probe("local gateway ICMP", "/sbin/ping", ["-n", "-c", "2", gateway], seconds: 4)
                report.localGatewayMilliseconds = pingMetrics(ping?.stdout ?? "").latency
                report.checks.append(.init(name: "Local gateway ICMP", outcome: report.localGatewayMilliseconds == nil
                    ? "No reply observed. ICMP may be filtered." : "Reply received"))
            } else {
                report.checks.append(.init(name: "Local network", outcome: "No IPv4 next hop confirmed"))
            }
            if let internet {
                let check = try await probeHTTPS(internet) { try await probe("Internet HTTPS", $0, $1, seconds: $2) }
                report.internetMilliseconds = check.total
                report.checks.append(.init(name: "Internet HTTPS", outcome: check.outcome))
            } else {
                report.checks.append(.init(name: "Internet HTTPS", outcome: "Skipped. No endpoint configured."))
            }
            if let gateway = target(gateway) {
                let ipv6 = gateway.contains(":")
                let ping = try await probe("gateway ICMP", ipv6 ? "/sbin/ping6" : "/sbin/ping",
                                             ["-n", "-c", "4", gateway], seconds: 6)
                let metrics = pingMetrics(ping?.stdout ?? "")
                report.latency = metrics.latency
                report.loss = metrics.loss
                report.jitter = metrics.jitter
                report.checks.append(.init(name: "Gateway ICMP", outcome: metrics.latency == nil
                    ? "No reply observed. ICMP may be filtered." : "Reply received in a four-request sample"))
                let route = try await probe("gateway route", "/sbin/route", ["-n", "get", ipv6 ? "-inet6" : "-inet", gateway], seconds: 3)
                report.checks.append(.init(name: "Gateway route", outcome: route?.exitCode == 0
                    ? "Route found. IPsec traversal unverified." : "No route confirmed"))
            } else {
                report.checks.append(.init(name: "VPN gateway", outcome: "No supported gateway configured"))
            }

            if connected, let hostname = target(hostname) {
                let start = ContinuousClock.now
                let lookup = try await probe("internal DNS", "/usr/bin/dscacheutil", ["-q", "host", "-a", "name", hostname], seconds: 4)
                let resolved = lookup?.exitCode == 0 && lookup?.stdout.split(separator: "\n").contains(where: {
                    $0.hasPrefix("ip_address:") || $0.hasPrefix("ipv6_address:")
                }) == true
                report.checks.append(.init(name: "Internal DNS", outcome: resolved ? "Address resolved" : "No address confirmed"))
                if resolved {
                    report.dnsMilliseconds = elapsed(since: start) * 1_000
                    let tcp = try await probe("internal TCP", "/usr/bin/nc", ["-z", "-G", "3", hostname, "443"], seconds: 4)
                    let tcpOutcome: String
                    if tcp?.exitCode == 0 {
                        tcpOutcome = "Connected to TCP 443"
                    } else if tcp?.stderr.contains("Connection refused") == true {
                        tcpOutcome = "Connection refused"
                    } else if tcp?.stderr.contains("No route to host") == true {
                        tcpOutcome = "Host unreachable"
                    } else {
                        tcpOutcome = "Connection timed out or unavailable"
                    }
                    report.checks.append(.init(name: "Internal TCP", outcome: tcpOutcome))

                    var endpoint = URLComponents()
                    endpoint.scheme = "https"
                    endpoint.host = hostname
                    if let url = endpoint.url {
                        let service = try await probeHTTPS(url) { try await probe("internal HTTPS", $0, $1, seconds: $2) }
                        report.serviceMilliseconds = service.total
                        report.serviceTCPMilliseconds = service.tcp
                        report.serviceTLSMilliseconds = service.tls
                        report.serviceFirstByteMilliseconds = service.firstByte
                        report.checks.append(.init(name: "Internal HTTPS", outcome: service.outcome))
                    }
                }
            } else {
                report.checks.append(.init(name: "Internal DNS", outcome: "Skipped. Requires VPN and a configured hostname."))
            }
        } catch QuickDeadline.expired(let status) {
            report.checks.append(.init(name: "Quick test deadline", outcome: status))
        }
        let duration = started.duration(to: now()).components
        report.durationSeconds = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        if let loss = report.loss, loss > 0 {
            report.checks.append(.init(name: "Observation", outcome: "The gateway missed ICMP replies. Compare an authorized HTTPS probe for application reachability."))
        } else if report.latency == nil {
            report.checks.append(.init(name: "Observation", outcome: "The gateway latency sample is unavailable."))
        }
        return report
    }

    static func numericGateway(in output: String) -> String? {
        for line in output.split(separator: "\n") {
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count == 2, columns[0] == "gateway:" else { continue }
            let octets = columns[1].split(separator: ".", omittingEmptySubsequences: false)
            if octets.count == 4 && octets.allSatisfy({ UInt8($0) != nil }) { return String(columns[1]) }
        }
        return nil
    }

    private struct HTTPSProbe {
        var outcome: String
        var tcp: Double? = nil
        var tls: Double? = nil
        var firstByte: Double? = nil
        var total: Double? = nil
    }

    private static func probeHTTPS(_ url: URL,
                                   execute: (String, [String], TimeInterval) async throws -> ProcessResult?) async throws -> HTTPSProbe {
        let format = "%{http_code} %{time_namelookup} %{time_connect} %{time_appconnect} %{time_starttransfer} %{time_total}"
        let service = try await execute("/usr/bin/curl", curlOptions + [
            "--head", "--max-time", "6", "--write-out", format, "--url", url.absoluteString,
        ], 8)
        let fields = service?.stdout.split(separator: " ") ?? []
        guard service?.exitCode == 0, fields.count == 6, let code = Int(fields[0]), (100...599).contains(code) else {
            return HTTPSProbe(outcome: curlFailure(service?.exitCode))
        }
        let times = fields.dropFirst().compactMap { Double($0) }
        let outcome = "HTTP response \(code). IPsec traversal unverified."
        guard times.count == 5, times.allSatisfy({ $0.isFinite && $0 >= 0 }),
              times == times.sorted(), times[2] > 0 else { return HTTPSProbe(outcome: outcome) }
        return HTTPSProbe(outcome: outcome, tcp: (times[1] - times[0]) * 1_000,
                          tls: (times[2] - times[1]) * 1_000,
                          firstByte: times[3] * 1_000, total: times[4] * 1_000)
    }

    static func throughputURL(_ input: String) -> URL? {
        guard let components = URLComponents(string: input), components.scheme == "https",
              let host = components.host, !host.isEmpty, components.user == nil,
              components.password == nil, components.query == nil, components.fragment == nil,
              input.utf8.count <= 2048 else { return nil }
        return components.url
    }

    private static let curlOptions = [
        "--disable", "--globoff", "--silent", "--proto", "=https", "--noproxy", "*",
        "--connect-timeout", "4", "--output", "/dev/null",
    ]

    static func curlFailure(_ exit: Int32?) -> String {
        switch exit {
        case 6: return "DNS resolution failed"
        case 7: return "Connection refused or unreachable"
        case 28, nil: return "Timed out or unavailable"
        case 35, 51, 58, 59, 60, 77, 83, 90, 91: return "TLS verification or negotiation failed"
        case 63: return "Transfer exceeded the byte limit"
        default: return "No qualitative result"
        }
    }

    static func transfer(_ url: URL, upload: Bool, seconds: Int, mebibytes: Int, temporaryRoot: URL = FileManager.default.temporaryDirectory,
                         caCertificate: URL? = nil) async throws -> (rate: Double?, bytes: Int?, outcome: String) {
        guard (4...20).contains(seconds), (1...8).contains(mebibytes) else { return (nil, nil, "Unsupported transfer limits") }
        let limit = mebibytes * 1_048_576
        var arguments = curlOptions + ["--fail", "--max-time", String(seconds), "--max-filesize", String(limit)]
        if let caCertificate { arguments += ["--cacert", caCertificate.path] }
        let temporary = temporaryRoot.appendingPathComponent(UUID().uuidString)
        var created = false
        defer { if created { try? FileManager.default.removeItem(at: temporary) } }
        if upload {
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            created = true
            let payload = temporary.appendingPathComponent("sample")
            try Data(repeating: 0, count: 1_048_576).write(to: payload, options: .withoutOverwriting)
            arguments += ["--request", "PUT", "--header", "Content-Type: application/octet-stream",
                          "--data-binary", "@\(payload.path)", "--write-out", "%{http_code} %{size_upload} %{speed_upload}"]
        } else {
            arguments += ["--range", "0-\(limit - 1)", "--write-out", "%{http_code} %{size_download} %{speed_download}"]
        }
        let result = try await command("/usr/bin/curl", arguments + ["--url", url.absoluteString], seconds: TimeInterval(seconds + 2))
        guard let result, result.exitCode == 0 else { return (nil, nil, curlFailure(result?.exitCode)) }
        let fields = result.stdout.split(separator: " ")
        guard fields.count == 3, let code = Int(fields[0]),
              upload ? (200...299).contains(code) : [200, 206].contains(code),
              let bytes = Int(fields[1]), upload ? bytes == 1_048_576 : (1...limit).contains(bytes),
              let rate = Double(fields[2]), rate.isFinite, rate > 0 else {
            return (nil, nil, "Endpoint did not complete the bounded transfer")
        }
        return (rate * 8 / 1_000_000, bytes, "Measured. IPsec traversal unverified.")
    }

    private static func command(_ path: String, _ arguments: [String], seconds: TimeInterval) async throws -> ProcessResult? {
        try Task.checkCancellation()
        let worker = Task.detached {
            try? ProcessRunner.run(path, arguments, timeout: seconds,
                                   environment: ["LC_ALL": "C"], outputLimit: 8_192,
                                   cancellation: { Task.isCancelled }, terminationGrace: 0.15)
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
