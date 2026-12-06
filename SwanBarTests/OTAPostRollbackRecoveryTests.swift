import XCTest
@testable import SwanBarCore

final class OTAPostRollbackRecoveryTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        var barrierChecks = 0
        var failuresBeforeSuccess = 0

        func record(_ event: String) { lock.withLock { storage.append(event) } }
        var events: [String] { lock.withLock { storage } }
        func nextBarrier(until: Int) -> Bool {
            lock.withLock {
                barrierChecks += 1
                return barrierChecks <= until
            }
        }
        func probe() throws {
            let fail: Bool = lock.withLock {
                storage.append("probe")
                if failuresBeforeSuccess > 0 {
                    failuresBeforeSuccess -= 1
                    return true
                }
                return false
            }
            if fail { throw HelperFailure("code signing requirement rejected (-67050)") }
        }
    }

    private func recovery(_ trace: Trace, barrierChecks: Int = 0, identity: String? = nil,
                          attempts: Int = 4, limit: Duration = .seconds(150)) -> OTAPostRollbackRecovery {
        OTAPostRollbackRecovery(
            recoveryJobPresent: { trace.nextBarrier(until: barrierChecks) },
            identityProblem: {
                trace.record("identity")
                return identity
            },
            dropConnection: { trace.record("drop") },
            probeHelper: { try trace.probe() },
            sleep: { trace.record("sleep \($0)") },
            barrierLimit: limit,
            attempts: attempts
        )
    }

    func testWaitsForTheRecoveryBarrierBeforeAFreshConnection() async throws {
        let trace = Trace()
        let outcome = try await recovery(trace, barrierChecks: 3).run()
        XCTAssertEqual(outcome, .recovered(attempt: 1))
        // The stale connection is dropped before waiting and again right before
        // the probe, so nothing opened during the transaction is reused.
        XCTAssertEqual(trace.events.first, "drop")
        let identity = try XCTUnwrap(trace.events.firstIndex(of: "identity"))
        XCTAssertEqual(trace.events.filter { $0.hasPrefix("sleep") }.count, 3)
        XCTAssertTrue(trace.events[..<identity].allSatisfy { $0 == "drop" || $0.hasPrefix("sleep") })
        XCTAssertEqual(Array(trace.events[identity...]), ["identity", "drop", "probe"])
    }

    func testRetriesRejectedConnectionsWithFreshConnections() async throws {
        let trace = Trace()
        trace.failuresBeforeSuccess = 2
        let outcome = try await recovery(trace).run()
        XCTAssertEqual(outcome, .recovered(attempt: 3))
        XCTAssertEqual(trace.events.filter { $0 == "probe" }.count, 3)
        // Every probe follows its own connection reset.
        for (index, event) in trace.events.enumerated() where event == "probe" {
            XCTAssertEqual(trace.events[index - 1], "drop")
        }
    }

    func testPersistentRejectionWithMatchingIdentityRequiresRelaunch() async throws {
        let trace = Trace()
        trace.failuresBeforeSuccess = 10
        let outcome = try await recovery(trace, attempts: 3).run()
        XCTAssertEqual(outcome, .relaunchRequired)
        XCTAssertEqual(trace.events.filter { $0 == "probe" }.count, 3)
        XCTAssertEqual(trace.events.last, "drop")
    }

    func testIdentityMismatchNeverProbesOrRelaunches() async throws {
        let trace = Trace()
        let outcome = try await recovery(trace, identity: "The helper was set up for another build of SwanBar.").run()
        XCTAssertEqual(outcome, .identityMismatch("The helper was set up for another build of SwanBar."))
        XCTAssertFalse(trace.events.contains("probe"))
    }

    func testUnsettledTransactionIsReportedWithoutTouchingTheHelper() async throws {
        let trace = Trace()
        let outcome = try await recovery(trace, barrierChecks: .max, limit: .seconds(2)).run()
        XCTAssertEqual(outcome, .recoveryPending)
        XCTAssertFalse(trace.events.contains("identity"))
        XCTAssertFalse(trace.events.contains("probe"))
        XCTAssertEqual(trace.events.filter { $0.hasPrefix("sleep") }.count, 4)
    }

    func testCancellationStopsRecovery() async throws {
        let trace = Trace()
        let task = Task {
            try await OTAPostRollbackRecovery(
                recoveryJobPresent: { true },
                identityProblem: { nil },
                dropConnection: {},
                probeHelper: { XCTFail("Cancelled recovery must not probe.") },
                sleep: { try await Task.sleep(for: $0) }
            ).run()
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(trace.events.isEmpty)
    }
}
