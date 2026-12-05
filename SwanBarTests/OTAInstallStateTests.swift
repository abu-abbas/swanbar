import Darwin
import Foundation
import XCTest
@testable import SwanBarCore

final class OTAInstallStateTests: XCTestCase {
    func testPendingIsPersistentAndRecoveryDoesNotAdvanceFloor() throws {
        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: location) }
        let state = OTAInstallState(directory: location, owner: geteuid())
        let reopened = OTAInstallState(directory: location, owner: geteuid())
        let first = try state.begin(build: 12, installedBuild: 10)
        XCTAssertEqual(try reopened.pending(), first)
        XCTAssertEqual(try reopened.floor(installedBuild: 10), 10)
        XCTAssertThrowsError(try reopened.begin(build: 13, installedBuild: 10)) {
            XCTAssertEqual($0 as? OTAInstallState.JournalError, .inProgress)
        }
        XCTAssertThrowsError(try reopened.commitHealthy(first)) {
            XCTAssertEqual($0 as? OTAInstallState.JournalError, .invalidPhase)
        }
        let replacing = try state.beginReplacement(first)
        XCTAssertEqual(try reopened.pending()?.phase, .replacing)
        let awaiting = try reopened.awaitHealth(replacing)
        XCTAssertThrowsError(try state.commitHealthy(awaiting)) {
            XCTAssertEqual($0 as? OTAInstallState.JournalError, .invalidPhase)
        }
        let healthy = try state.recordHealthy(awaiting)
        try reopened.commitHealthy(healthy)
        let committed = try XCTUnwrap(state.pending())
        XCTAssertEqual(committed.phase, .committedCleanup)
        try state.completeCleanup(committed)
        XCTAssertEqual(try state.floor(installedBuild: 10), 12)
        XCTAssertThrowsError(try state.begin(build: 12, installedBuild: 10)) {
            XCTAssertEqual($0 as? OTAInstallState.JournalError, .staleBuild)
        }
        let next = try state.begin(build: 13, installedBuild: 12)
        XCTAssertThrowsError(try state.recordRecovery(first)) {
            XCTAssertEqual($0 as? OTAInstallState.JournalError, .wrongTransaction)
        }
        let interrupted = try state.beginReplacement(next)
        XCTAssertEqual(try reopened.pending(), interrupted)
        let recovering = try reopened.beginRecovery(interrupted)
        try state.recordRecovery(recovering)
        let restored = try XCTUnwrap(reopened.pending())
        XCTAssertEqual(restored.phase, .restoredCleanup)
        try reopened.completeCleanup(restored)
        XCTAssertEqual(try state.floor(installedBuild: 10), 12)
        XCTAssertNil(try state.pending())
    }
}
