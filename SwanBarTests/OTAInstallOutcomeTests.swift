import XCTest
@testable import SwanBarCore

final class OTAInstallOutcomeTests: XCTestCase {
    private let replacing = OTAInstallOutcome.replacingMarker
    private let restored = OTAInstallOutcome.restoredMarker

    func testCancelledAuthorizationNeverClaimsRestoration() {
        XCTAssertEqual(OTAInstallOutcome.classify("0:180: execution error: User canceled. (-128)"),
                       .notStarted(cancelled: true))
    }

    func testPreflightAndVerificationFailuresAreNotStarted() {
        XCTAssertEqual(OTAInstallOutcome.classify("SwanBar OTA: Disconnect the VPN before updating."),
                       .notStarted(cancelled: false))
        XCTAssertEqual(OTAInstallOutcome.classify("SwanBar OTA: artifactSizeMismatch"),
                       .notStarted(cancelled: false))
        XCTAssertEqual(OTAInstallOutcome.classify(""), .notStarted(cancelled: false))
    }

    func testRestorationIsOnlyReportedWhenTheCoordinatorSaysSo() {
        XCTAssertEqual(OTAInstallOutcome.classify("\(replacing)\n\(restored)\nSwanBar OTA: did not confirm"), .restored)
        XCTAssertEqual(OTAInstallOutcome.classify("\(replacing)\n"), .unknown)
        // A restore line without replacement is not trusted as a restore.
        XCTAssertEqual(OTAInstallOutcome.classify(restored), .notStarted(cancelled: false))
    }

    func testPendingRecoveryWins() {
        XCTAssertEqual(OTAInstallOutcome.classify("\(replacing)\nUpdate failed: x\nRecovery remains pending: y"),
                       .recoveryPending)
    }
}
