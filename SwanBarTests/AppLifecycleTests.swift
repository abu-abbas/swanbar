import Foundation
import Security
import XCTest
@testable import SwanBarCore

final class AppLifecycleTests: XCTestCase {
    func testInstanceLeaseSerializesAndReusesTheSameLock() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }

        try withExtendedLifetime(XCTUnwrap(AppInstanceLease.acquire(in: directory))) {
            XCTAssertNil(try AppInstanceLease.acquire(in: directory))
        }
        let successor = try XCTUnwrap(AppInstanceLease.acquire(in: directory))
        try withExtendedLifetime(successor) {
            XCTAssertNil(try AppInstanceLease.acquire(in: directory))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }

    func testHandoverReservationCoexistsWithPredecessorInterface() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }

        let handover = try XCTUnwrap(AppInstanceLease.acquire(in: directory, purpose: .handover))
        try withExtendedLifetime(handover) {
            try withExtendedLifetime(XCTUnwrap(AppInstanceLease.acquire(in: directory))) {
                XCTAssertNil(try AppInstanceLease.acquire(in: directory, purpose: .handover))
                XCTAssertNil(try AppInstanceLease.acquire(in: directory))
            }
            XCTAssertNil(try AppInstanceLease.acquire(in: directory, purpose: .handover))
            XCTAssertNotNil(try AppInstanceLease.acquire(in: directory))
        }
    }

    func testConnectionRoutesKeychainFailuresToActionableMessage() {
        let denied = VPNKeychainError.connectionMessage(for: VPNKeychainError.inaccessible)
        XCTAssertEqual(denied, VPNKeychainError.inaccessible.description)
        XCTAssertTrue(denied?.contains("Unlock the login Keychain") == true)
        XCTAssertNil(VPNKeychainError.connectionMessage(for: CocoaError(.fileReadNoSuchFile)))
        XCTAssertEqual(VPNKeychainError.connectionMessage(for: VPNKeychainError.invalidData),
                       VPNKeychainError.invalidData.description)
    }

    func testKeychainMissingIsDistinctFromDeniedOrInvalid() throws {
        XCTAssertNil(try VPNKeychainStore.decodeRead(status: errSecItemNotFound, data: nil))
        for status in [errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled] {
            XCTAssertThrowsError(try VPNKeychainStore.decodeRead(status: status, data: nil)) {
                guard case VPNKeychainError.inaccessible = $0 else { return XCTFail("Incorrect Keychain result") }
            }
        }
        XCTAssertThrowsError(try VPNKeychainStore.decodeRead(status: errSecSuccess, data: Data([0xff]))) {
            guard case VPNKeychainError.invalidData = $0 else { return XCTFail("Invalid credential treated as missing") }
        }
        XCTAssertEqual(try VPNKeychainStore.decodeRead(status: errSecSuccess, data: Data("fixture".utf8)), "fixture")
    }
}
