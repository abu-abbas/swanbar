//
//  SecretFileTests.swift
//  SwanBarTests
//

import Foundation
import XCTest
@testable import SwanBarCore

final class SecretFileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func permissions(_ path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testStoresContentsReadableByOwnerOnly() throws {
        let path = directory.appendingPathComponent("swanbar.conf").path
        try SecretFile.store("secret contents\n", atPath: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "secret contents\n")
        XCTAssertEqual(try permissions(path), 0o600)
    }

    func testReplacesWorldReadableFileWithPrivateOne() throws {
        let path = directory.appendingPathComponent("swanbar.conf").path
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data("old".utf8), attributes: [.posixPermissions: 0o644]))
        try SecretFile.store("new", atPath: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "new")
        XCTAssertEqual(try permissions(path), 0o600)
    }

    func testDoesNotWriteThroughSymlink() throws {
        let target = directory.appendingPathComponent("target").path
        let link = directory.appendingPathComponent("swanbar.conf").path
        XCTAssertTrue(FileManager.default.createFile(atPath: target, contents: Data("untouched".utf8)))
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        try SecretFile.store("secret", atPath: link)
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "untouched")
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link))
        XCTAssertEqual(try String(contentsOfFile: link, encoding: .utf8), "secret")
    }

    func testRemoveDeletesFileAndIgnoresMissingFile() throws {
        let path = directory.appendingPathComponent("swanbar.conf").path
        try SecretFile.store("secret", atPath: path)
        SecretFile.remove(atPath: path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        SecretFile.remove(atPath: path)
    }
}
