//
//  LegacyStrongSwanTests.swift
//  SwanBarTests
//

import Foundation
import XCTest
@testable import SwanBarCore

final class LegacyStrongSwanTests: XCTestCase {
    private var temp: TempDirectory!
    private var legacy = LegacyStrongSwan()

    override func setUpWithError() throws {
        temp = try TempDirectory()
        legacy = LegacyStrongSwan()
        legacy.homebrewPrefixes = [temp.url.appendingPathComponent("brew").path, temp.url.appendingPathComponent("local").path]
        legacy.launchDaemonsDirectory = temp.url.appendingPathComponent("LaunchDaemons").path
        legacy.resolverDirectory = temp.url.appendingPathComponent("resolver").path
    }

    override func tearDown() {
        temp.remove()
    }

    func testReportsInstalledFormulaeWithoutTouchingThem() throws {
        XCTAssertEqual(legacy.installedFormulae(), [])
        let keg = try temp.file("brew/opt/strongswan/bin/swanctl", "#!/bin/sh\n", mode: 0o755)
        XCTAssertEqual(legacy.installedFormulae(), [legacy.homebrewPrefixes[0]])
        XCTAssertTrue(FileManager.default.fileExists(atPath: keg))
    }

    func testRemovesOnlyTheCurrentUsersLeftoverConfig() throws {
        let config = try temp.file("brew/etc/swanctl/conf.d/swanbar.conf", "secrets {}\n", mode: 0o600)
        let other = try temp.file("brew/etc/swanctl/conf.d/other.conf", "connections {}\n")
        XCTAssertEqual(legacy.leftoverConnectionConfigs(), [config])
        XCTAssertTrue(legacy.needsMigrationIgnoringProcesses)

        XCTAssertEqual(legacy.removeLeftoverConnectionConfigs(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: config))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other), "other configs are Homebrew's, not SwanBar's")
        XCTAssertEqual(legacy.leftoverConnectionConfigs(), [])
    }

    func testDoesNotFollowASymlinkedLeftoverConfig() throws {
        let target = try temp.file("elsewhere/important.conf", "keep me\n")
        let directory = temp.url.appendingPathComponent("local/etc/swanctl/conf.d")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let link = directory.appendingPathComponent("swanbar.conf").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

        XCTAssertEqual(legacy.removeLeftoverConnectionConfigs(), [link])
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "keep me\n")
    }

    func testDetectsBrewService() throws {
        XCTAssertFalse(legacy.hasBrewService)
        _ = try temp.file("LaunchDaemons/homebrew.mxcl.strongswan.plist", "<plist/>")
        XCTAssertTrue(legacy.hasBrewService)
    }

    func testResolverDirectoryOnlyCountsWhenRootOwnedAdmin775() throws {
        // A directory the test user owns is never the one older SwanBar versions changed.
        try FileManager.default.createDirectory(atPath: legacy.resolverDirectory, withIntermediateDirectories: true)
        chmod(legacy.resolverDirectory, 0o775)
        XCTAssertFalse(legacy.resolverOpenedByOldSwanBar)
    }

    func testParsesIKEPortHolders() {
        let output = "p123\nccharon\np123\nccharon\np456\ncracoon\n"
        XCTAssertEqual(IKEPortHolders.parse(output), [
            IKEPortHolders.Holder(pid: 123, command: "charon"),
            IKEPortHolders.Holder(pid: 456, command: "racoon"),
        ])
        XCTAssertEqual(IKEPortHolders.parse(""), [])
    }

    func testProcessPathOfThisProcess() {
        let path = ProcessPath.of(getpid())
        XCTAssertNotNil(path)
        XCTAssertTrue(path?.hasPrefix("/") == true)
    }
}

private extension LegacyStrongSwan {
    var needsMigrationIgnoringProcesses: Bool {
        resolverOpenedByOldSwanBar || !leftoverConnectionConfigs().isEmpty
    }
}
