//
//  DiagnosticsLoggerTests.swift
//  SwanBarTests
//

import Foundation
import XCTest
@testable import SwanBarCore

final class DiagnosticsLoggerTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("Logs", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
    }

    private func permissions(_ path: String) throws -> Int {
        try (FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testLogIsPrivate() throws {
        let url = try DiagnosticsLogger.write("log", in: directory)
        XCTAssertEqual(try permissions(directory.path), 0o700)
        XCTAssertEqual(try permissions(url.path), 0o600)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "log")
    }

    func testTightensAnExistingFolder() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        _ = try DiagnosticsLogger.write("log", in: directory)
        XCTAssertEqual(try permissions(directory.path), 0o700)
    }

    func testRedactsIdentityAndGateway() {
        var profile = VPNProfile.default
        profile.xauthUsername = "alice"
        profile.localID = "alice@corp.example.com"
        profile.gateway = "vpn.corp.example.com"
        let log = """
        swanbar: #1, ESTABLISHED, IKEv1
          local  'alice@corp.example.com' @ 192.168.1.5[4500] [10.0.0.5]
          remote 'VPN.CORP.EXAMPLE.COM' @ vpn.corp.example.com[4500]
          xauth user alice
        """
        let redacted = DiagnosticsRedactor.redact(log, profile: profile)
        XCTAssertFalse(redacted.lowercased().contains("alice"))
        XCTAssertFalse(redacted.lowercased().contains("vpn.corp.example.com"))
        XCTAssertTrue(redacted.contains("local  '<local-id>' @ 192.168.1.5[4500] [10.0.0.5]"))
        XCTAssertTrue(redacted.contains("remote '<gateway>' @ <gateway>[4500]"))
        XCTAssertTrue(redacted.contains("xauth user <username>"))
    }

    func testIgnoresEmptyAndVeryShortValues() {
        let replacements = [
            DiagnosticsRedactor.Replacement(value: "", placeholder: "<x>"),
            DiagnosticsRedactor.Replacement(value: "a", placeholder: "<y>"),
        ]
        XCTAssertEqual(DiagnosticsRedactor.redact("a b c", replacements: replacements), "a b c")
    }
}
