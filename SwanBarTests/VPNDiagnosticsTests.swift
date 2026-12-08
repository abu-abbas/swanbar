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
        XCTAssertNil(result.rateMbps)
        XCTAssertEqual(result.outcome, .unsupportedLimits)
        XCTAssertEqual(result.summary, "Unsupported transfer limits")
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

    // MARK: Throughput classification (issue #21)

    private func finished(_ exit: Int32, _ writeOut: String, upload: Bool = false) -> TransferResult {
        VPNDiagnostics.classify(.finished(ProcessResult(exitCode: exit, stdout: writeOut, stderr: "private detail")),
                                upload: upload, limit: 8 * 1_048_576)
    }

    func testSmallHTTP200IsACompletedTransferWithAnInsufficientSample() {
        // The 1,046-byte JSON answer from issue #21, with curl's own numbers from the owner's terminal.
        let result = finished(0, "200 1046 2672 0.391433")
        XCTAssertEqual(result.outcome, .completed)
        XCTAssertEqual(result.httpStatus, 200)
        XCTAssertNil(result.curlExitCode)
        XCTAssertEqual(result.bytes, 1_046)
        XCTAssertEqual(try XCTUnwrap(result.rateMbps), 0.021376, accuracy: 0.000001)
        XCTAssertEqual(result.quality, .insufficient)
        XCTAssertTrue(result.summary.hasPrefix("Transfer complete (HTTP 200)."))
    }

    func testSampleQualityThresholds() {
        XCTAssertEqual(SampleQuality(bytes: 65_535, seconds: 5), .insufficient)
        XCTAssertEqual(SampleQuality(bytes: 301_208, seconds: 0.552313), .lowConfidence)
        XCTAssertEqual(SampleQuality(bytes: 8 * 1_048_576, seconds: 0.5), .lowConfidence)
        XCTAssertEqual(SampleQuality(bytes: 1_048_576, seconds: 1), .adequate)
        // The JPEG positive control: a valid 206 stays measured.
        let media = finished(0, "206 301208 545357 0.552313")
        XCTAssertEqual(media.outcome, .completed)
        XCTAssertEqual(media.quality, .lowConfidence)
        XCTAssertEqual(try XCTUnwrap(media.rateMbps), 4.362856, accuracy: 0.000001)
    }

    func testFailuresKeepKnownCodesAndNeverInventOne() {
        let forbidden = finished(22, "403 0 0 0.090000")
        XCTAssertEqual(forbidden.outcome, .httpFailure(403))
        XCTAssertEqual(forbidden.httpStatus, 403)
        XCTAssertEqual(forbidden.curlExitCode, 22)
        XCTAssertNil(forbidden.rateMbps)
        XCTAssertEqual(forbidden.summary, "Endpoint answered HTTP 403 (forbidden). Nothing was measured.")
        XCTAssertEqual(finished(22, "416 0 0 0.1").summary, "Endpoint answered HTTP 416 (range not satisfiable). Nothing was measured.")
        XCTAssertEqual(finished(22, "").outcome, .curlStopped(22))
        let oddStatus = finished(22, "200 0 0 0.1")
        XCTAssertEqual(oddStatus.outcome, .curlStopped(22))
        XCTAssertEqual(oddStatus.httpStatus, 200)
        XCTAssertEqual(oddStatus.curlExitCode, 22)
        XCTAssertEqual(finished(22, "302 0 0 0.1").outcome, .curlStopped(22))
        XCTAssertEqual(finished(22, "000 0 0 0.1").outcome, .curlStopped(22))

        let redirect = finished(0, "302 0 0 0.05")
        XCTAssertEqual(redirect.outcome, .redirectRejected)
        XCTAssertEqual(redirect.httpStatus, 302)
        XCTAssertNil(redirect.bytes)

        let partial = finished(18, "200 100 25549 0.01")
        XCTAssertEqual(partial.outcome, .curlStopped(18))
        XCTAssertEqual(partial.summary, "curl stopped with exit code 18 (partial transfer)")
        XCTAssertNil(partial.rateMbps)
        XCTAssertEqual(finished(99, "000 0 0 0").summary, "curl stopped with exit code 99. Reason unknown.")
        XCTAssertNil(finished(99, "000 0 0 0").httpStatus)

        XCTAssertEqual(finished(6, "000 0 0 0").outcome, .dnsFailure)
        XCTAssertEqual(finished(7, "000 0 0 0").outcome, .connectFailure)
        XCTAssertEqual(finished(60, "000 0 0 0").outcome, .tlsFailure)
        XCTAssertEqual(finished(28, "200 4096 1000 4").outcome, .timedOut)
        XCTAssertEqual(finished(63, "200 0 0 0").outcome, .byteLimitExceeded)
        XCTAssertEqual(VPNDiagnostics.classify(.timedOut, upload: false, limit: 1_048_576).outcome, .timedOut)
        XCTAssertEqual(VPNDiagnostics.classify(.failedToRun, upload: false, limit: 1_048_576).outcome, .processFailure)
        XCTAssertEqual(finished(0, "204 0 0 0.01").outcome, .unexpectedResponse)
        XCTAssertEqual(finished(0, "garbage").outcome, .unexpectedResponse)
        XCTAssertEqual(finished(0, "200 1048575 9000 1.2", upload: true).outcome, .unexpectedResponse)
        XCTAssertEqual(finished(0, "201 1048576 900000 1.2", upload: true).quality, .adequate)
        XCTAssertEqual(VPNDiagnostics.curlFailure(22), "curl stopped with exit code 22. Reason unknown.")
    }

    func testReportKeepsSafeMetadataAndOldReportsStillDecode() throws {
        var report = DiagnosticReport(connected: true)
        report.record(finished(0, "200 1046 2672 0.391433"), upload: false)
        XCTAssertNotNil(report.downloadMbps)
        XCTAssertEqual(report.quality, .insufficient)
        XCTAssertEqual(report.throughputMessage, "Transfer complete. Sample too small to estimate capacity.")
        XCTAssertEqual(report.throughputListing, "0.02 Mbps (small sample)")
        XCTAssertTrue(report.summary.contains("Measured payload: 1046 bytes (1.0 KiB)"))
        XCTAssertTrue(report.summary.contains("HTTP status: 200"))
        XCTAssertFalse(report.summary.contains("private detail"))

        var failed = DiagnosticReport(connected: true)
        failed.record(finished(22, "403 0 0 0.09"), upload: false)
        XCTAssertEqual(failed.throughputMessage, "Transfer stopped at HTTP 403.")
        XCTAssertEqual(failed.throughputListing, "HTTP 403")
        XCTAssertTrue(failed.summary.contains("curl exit code: 22"))
        var unknown = DiagnosticReport(connected: true)
        unknown.record(finished(18, "200 100 1 0.01"), upload: false)
        XCTAssertEqual(unknown.throughputMessage, "Measurement unavailable.")
        XCTAssertEqual(unknown.throughputListing, "Unavailable")

        // A v1.3.3 report has none of the new keys.
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(DiagnosticReport(connected: false))) as? [String: Any])
        legacy["downloadMbps"] = 4.11
        for key in ["httpStatus", "curlExitCode", "sampleQuality"] { legacy.removeValue(forKey: key) }
        let decoded = try JSONDecoder().decode(DiagnosticReport.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded.downloadMbps, 4.11)
        XCTAssertNil(decoded.quality)
        XCTAssertEqual(decoded.throughputListing, "4.11 Mbps")
        var future = legacy
        future["sampleQuality"] = "someday"
        XCTAssertNil(try JSONDecoder().decode(DiagnosticReport.self, from: JSONSerialization.data(withJSONObject: future)).quality)
    }

    func testBinaryPayloadUnits() {
        XCTAssertEqual(VPNDiagnostics.binaryBytes(1_023), "1023 bytes")
        XCTAssertEqual(VPNDiagnostics.binaryBytes(301_208), "294.1 KiB")
        XCTAssertEqual(VPNDiagnostics.binaryBytes(8_388_608), "8.00 MiB")
    }
}
