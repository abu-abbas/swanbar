//
//  DiagnosticsLogger.swift
//  SwanBar
//

import Foundation

/// Writes point-in-time tunnel diagnostics (SAs, policies, interfaces, routes) to a log
/// file so the strongSwan "connects but no internal access" issue can actually be
/// diagnosed instead of guessed at.
///
/// The log can name internal addresses and the user's VPN identity, so it is kept private:
/// the folder is mode 0700, each file is created with mode 0600, and the user name, local
/// ID and gateway are replaced with placeholders before anything is written (see
/// `DiagnosticsRedactor`). Interface addresses and routes stay, since they're what the log
/// is for.
nonisolated enum DiagnosticsLogger {
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/SwanBar", isDirectory: true)
    }

    /// `prefix` names the kind of log ("diagnostic" for a capture, "connect-failure" for
    /// the engine log of a failed connect). Each kind keeps its own newest `maxLogs`, so
    /// repeated failed connects never push out a capture the user saved.
    static func write(_ contents: String, in directory: URL = defaultDirectory, date: Date = Date(), prefix: String = "diagnostic") throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Tighten a folder an earlier version created with default permissions.
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime]
        let timestamp = formatter.string(from: date).replacingOccurrences(of: ":", with: "-")

        let url = directory.appendingPathComponent("\(prefix)-\(timestamp).log")
        try SecretFile.store(contents, atPath: url.path)
        prune(directory, keeping: maxLogs, prefix: prefix)
        return url
    }

    /// Older logs are removed so the folder doesn't grow with every capture.
    static let maxLogs = 20

    /// Keeps the newest `count` logs of one kind (by name, which ends with the time).
    static func prune(_ directory: URL, keeping count: Int, prefix: String = "diagnostic") {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        let logs = names.filter { $0.hasPrefix("\(prefix)-") && $0.hasSuffix(".log") }.sorted()
        for name in logs.dropLast(count) {
            try? fileManager.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}

/// Replaces values that identify the user or their gateway with fixed placeholders.
nonisolated enum DiagnosticsRedactor {
    struct Replacement {
        let value: String
        let placeholder: String
    }

    static func replacements(for profile: VPNProfile) -> [Replacement] {
        [
            Replacement(value: profile.xauthUsername, placeholder: "<username>"),
            Replacement(value: profile.localID, placeholder: "<local-id>"),
            Replacement(value: profile.gateway, placeholder: "<gateway>"),
        ]
    }

    static func redact(_ text: String, profile: VPNProfile) -> String {
        redact(text, replacements: replacements(for: profile))
    }

    /// Longer values are replaced first so one value that contains another (an email
    /// address that contains the gateway's domain, say) is replaced whole.
    static func redact(_ text: String, replacements: [Replacement]) -> String {
        let usable = replacements
            .map { Replacement(value: $0.value.trimmingCharacters(in: .whitespaces), placeholder: $0.placeholder) }
            .filter { $0.value.count >= 3 }
            .sorted { $0.value.count > $1.value.count }
        var result = text
        for replacement in usable {
            result = result.replacingOccurrences(of: replacement.value, with: replacement.placeholder, options: .caseInsensitive)
        }
        return result
    }
}
