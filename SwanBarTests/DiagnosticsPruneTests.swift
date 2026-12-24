//
//  DiagnosticsPruneTests.swift
//  SwanBarTests
//

import Foundation
import XCTest
@testable import SwanBarCore

final class DiagnosticsPruneTests: XCTestCase {
    func testKeepsOnlyTheNewestLogs() throws {
        let temp = try TempDirectory()
        defer { temp.remove() }
        for day in 1...25 {
            _ = try temp.file(String(format: "diagnostic-2026-11-%02dT10-00-00.log", day), "x")
        }
        let unrelated = try temp.file("notes.txt", "keep")
        DiagnosticsLogger.prune(temp.url, keeping: 20)
        let logs = try FileManager.default.contentsOfDirectory(atPath: temp.path).filter { $0.hasPrefix("diagnostic-") }.sorted()
        XCTAssertEqual(logs.count, 20)
        XCTAssertEqual(logs.first, "diagnostic-2026-11-06T10-00-00.log")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated))
    }

    func testConnectFailureLogsDontPushOutCaptures() throws {
        let temp = try TempDirectory()
        defer { temp.remove() }
        for day in 1...3 {
            _ = try temp.file(String(format: "diagnostic-2026-11-%02dT10-00-00.log", day), "x")
        }
        for day in 1...25 {
            _ = try DiagnosticsLogger.write("engine log", in: temp.url,
                                            date: Date(timeIntervalSince1970: 1_800_000_000 + Double(day) * 86_400),
                                            prefix: "connect-failure")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: temp.path)
        XCTAssertEqual(names.filter { $0.hasPrefix("connect-failure-") }.count, DiagnosticsLogger.maxLogs)
        XCTAssertEqual(names.filter { $0.hasPrefix("diagnostic-") }.count, 3)
    }
}
