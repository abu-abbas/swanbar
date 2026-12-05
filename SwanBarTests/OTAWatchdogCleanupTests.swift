import XCTest
@testable import SwanBarCore

final class OTAWatchdogCleanupTests: XCTestCase {
    func testBootoutFailureAndRegistrationRaceRetainAssets() throws {
        var removed = false
        XCTAssertThrowsError(try OTAWatchdogCleanup.run(registration: { 0 }, unregister: {
            throw HelperFailure("injected bootout failure")
        }, removeAssets: { removed = true }))
        XCTAssertFalse(removed)
        XCTAssertThrowsError(try OTAWatchdogCleanup.run(registration: { 0 }, unregister: {},
                                                       removeAssets: { removed = true }))
        XCTAssertFalse(removed)
        XCTAssertThrowsError(try OTAWatchdogCleanup.run(registration: { 5 }, unregister: {
            XCTFail("Uncertain registration must fail closed.")
        }, removeAssets: { removed = true }))
        XCTAssertFalse(removed)
    }

    func testConfirmedDeregistrationAndRestartAfterBootout() throws {
        var status: Int32 = 0
        var removals = 0
        try OTAWatchdogCleanup.run(registration: { status }, unregister: {
            status = 113
        }, removeAssets: {
            XCTAssertEqual(status, 113)
            removals += 1
        })
        try OTAWatchdogCleanup.run(registration: { status }, unregister: {
            XCTFail("The previous process already unregistered the watchdog.")
        }, removeAssets: { removals += 1 })
        XCTAssertEqual(removals, 2)
    }
}
