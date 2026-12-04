//
//  InstallationVerifierTests.swift
//  SwanBarTests
//

import Foundation
import XCTest
@testable import SwanBarCore

final class InstallationVerifierTests: XCTestCase {
    private var temp: TempDirectory!
    private let me = getuid()

    override func setUpWithError() throws {
        temp = try TempDirectory()
        chmod(temp.path, 0o755)
    }

    override func tearDown() {
        temp.remove()
    }

    func testSoundTreeHasNoProblems() throws {
        _ = try temp.file("bin/tool", "x", mode: 0o755)
        chmod(temp.url.appendingPathComponent("bin").path, 0o755)
        XCTAssertEqual(InstallationVerifier.problems(at: temp.path, owner: me), [])
    }

    func testFindsWrongOwnerAndWritableFiles() throws {
        let writable = try temp.file("config", "x", mode: 0o666)
        XCTAssertFalse(InstallationVerifier.problems(at: temp.path, owner: me).filter { $0.contains(writable) }.isEmpty)
        XCTAssertFalse(InstallationVerifier.problems(at: temp.path, owner: me &+ 1).isEmpty)
    }

    func testFindsSymlinkLeavingTheTree() throws {
        let link = temp.url.appendingPathComponent("escape").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/etc/hosts")
        XCTAssertFalse(InstallationVerifier.problems(at: temp.path, owner: me).filter { $0.contains("escape") }.isEmpty)
    }

    func testMissingPath() {
        XCTAssertEqual(InstallationVerifier.problems(atFile: temp.url.appendingPathComponent("nope").path, owner: me).count, 1)
    }
}
