import Foundation
import XCTest
@testable import SwanBarCore

final class VPNDiagnosticsTests: XCTestCase {
    func testGatewayMetricsAndFilteredICMP() {
        let measured = VPNDiagnostics.pingMetrics("""
            64 bytes from 192.0.2.1: icmp_seq=0 ttl=64 time=12.000 ms
            64 bytes from 192.0.2.1: icmp_seq=1 ttl=64 time=16.000 ms
            4 packets transmitted, 2 packets received, 50.0% packet loss
            """)
        XCTAssertEqual(measured.latency, 14)
        XCTAssertEqual(measured.loss, 50)
        XCTAssertEqual(measured.jitter, 4)
        let filtered = VPNDiagnostics.pingMetrics("4 packets transmitted, 0 packets received, 100.0% packet loss")
        XCTAssertNil(filtered.latency)
        XCTAssertNil(filtered.jitter)
        XCTAssertEqual(filtered.loss, 100)
    }

    func testLocalRouteOnlySuppliesNumericGateway() {
        XCTAssertEqual(VPNDiagnostics.numericGateway(in: "gateway: 192.0.2.1"), "192.0.2.1")
        XCTAssertNil(VPNDiagnostics.numericGateway(in: "gateway: link#18"))
        XCTAssertNil(VPNDiagnostics.numericGateway(in: "gateway: 999.0.2.1"))
    }

    func testProbeValidation() {
        XCTAssertEqual(VPNDiagnostics.target("office.example"), "office.example")
        XCTAssertNil(VPNDiagnostics.target("-t"))
        XCTAssertNil(VPNDiagnostics.target("office.example\n-o"))
        XCTAssertNotNil(VPNDiagnostics.throughputURL("https://example.com/test"))
        for url in ["http://example.com", "https://user@example.com",
                    "https://example.com/test?token=private", "https://example.com/#fragment"] {
            XCTAssertNil(VPNDiagnostics.throughputURL(url))
        }
    }

    func testInvalidTransferLimitsAreRejectedBeforeNetworkUse() async throws {
        let endpoint = try XCTUnwrap(VPNDiagnostics.throughputURL("https://example.invalid/"))
        let result = try await VPNDiagnostics.transfer(endpoint, upload: true, seconds: 200, mebibytes: 8)
        XCTAssertNil(result.rate)
        XCTAssertEqual(result.outcome, "Unsupported transfer limits")
        XCTAssertEqual(VPNDiagnostics.curlFailure(6), "DNS resolution failed")
        XCTAssertEqual(VPNDiagnostics.curlFailure(60), "TLS verification or negotiation failed")
    }

    func testQuickDeadlineRetainsCompletedEvidence() async throws {
        var clock = ContinuousClock.now
        var budgets: [TimeInterval] = []
        let internet = try XCTUnwrap(URL(string: "https://example.invalid"))
        let report = try await VPNDiagnostics.run(gateway: "192.0.2.1", hostname: "", connected: false,
                                                  internet: internet, now: { clock }) { _, _, timeout in
            budgets.append(timeout)
            switch budgets.count {
            case 1: return ProcessResult(exitCode: 0, stdout: "gateway: 192.0.2.1", stderr: "")
            case 2:
                clock = clock.advanced(by: .seconds(12))
                return ProcessResult(exitCode: 0, stdout: "64 bytes time=4.0 ms", stderr: "")
            default:
                clock = clock.advanced(by: .seconds(3))
                return nil
            }
        }
        XCTAssertEqual(budgets, [3, 4, 3])
        XCTAssertEqual(report.localGatewayMilliseconds, 4)
        XCTAssertEqual(report.durationSeconds, 15)
        XCTAssertTrue(report.checks.contains { $0.outcome.contains("Internet HTTPS timed out") })
    }

    func testExportUsesMeasurementAndUnverifiedRoute() throws {
        var report = DiagnosticReport(connected: true)
        report.downloadMbps = 12
        XCTAssertTrue(report.summary.contains("route unverified"))
        let decoded = try JSONDecoder().decode(DiagnosticReport.self, from: JSONEncoder().encode(report))
        XCTAssertEqual(decoded.downloadMbps, 12)
    }
}
