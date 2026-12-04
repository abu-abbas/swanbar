//
//  DiagnosticsLogger.swift
//  SwanBar
//

import Foundation

/// Writes point-in-time tunnel diagnostics (SAs, policies, interfaces, routes) to a log
/// file so the strongSwan "connects but no internal access" issue can actually be
/// diagnosed instead of guessed at.
nonisolated enum DiagnosticsLogger {
    static func write(_ contents: String) throws -> URL {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/SwanBar", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime]
        let timestamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")

        let url = dir.appendingPathComponent("diagnostic-\(timestamp).log")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
