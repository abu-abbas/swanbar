import Foundation
import XCTest
@testable import SwanBarCore

final class DiagnosticsHTTPSFixtureTests: XCTestCase {
    func testCurlOutcomesBoundsTrustSingleTargetAndCancellation() async throws {
        guard let directory = ProcessInfo.processInfo.environment["SWANBAR_DIAGNOSTICS_TEST_FIXTURE"] else {
            throw XCTSkip("Use bash ci/ota-test-fixture.sh swift test to supply a loopback HTTPS fixture")
        }
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let cert = root.appendingPathComponent("ca.pem")
        let marker = root.appendingPathComponent("request")
        let portFile = root.appendingPathComponent("port")
        let payloads = root.appendingPathComponent("payloads")
        try FileManager.default.createDirectory(at: payloads, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: payloads) }
        let port = try XCTUnwrap(Int(String(contentsOf: portFile, encoding: .utf8)))
        func endpoint(_ path: String) throws -> URL {
            try XCTUnwrap(URL(string: "https://127.0.0.1:\(port)\(path)"))
        }

        func download(_ path: String, mebibytes: Int = 1, trusted: Bool = true) async throws -> TransferResult {
            try await VPNDiagnostics.transfer(endpoint(path), upload: false, seconds: 4, mebibytes: mebibytes,
                                              caCertificate: trusted ? cert : nil)
        }

        let untrusted = try await download("/normal", trusted: false)
        XCTAssertEqual(untrusted.outcome, .tlsFailure)
        XCTAssertNil(untrusted.httpStatus)
        let glob = try await download("/sample[1-2]")
        XCTAssertEqual(glob.bytes, 1024)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8).removingPercentEncoding, "/sample[1-2]")
        let oversized = try await download("/chunked")
        XCTAssertEqual(oversized.outcome, .byteLimitExceeded)
        let declaredTooLarge = try await download("/large")
        XCTAssertEqual(declaredTooLarge.outcome, .byteLimitExceeded)
        let slow = try await download("/slow")
        XCTAssertEqual(slow.outcome, .timedOut)
        XCTAssertEqual(slow.curlExitCode, 28)

        // Issue #21: a small JSON answer that ignores Range is a completed transfer, labelled as too
        // small to estimate capacity, with the production arguments and the real /usr/bin/curl.
        let json = try await download("/json-small", mebibytes: 8)
        XCTAssertEqual(json.outcome, .completed)
        XCTAssertEqual(json.httpStatus, 200)
        XCTAssertEqual(json.bytes, 1_046)
        XCTAssertEqual(json.quality, .insufficient)
        XCTAssertNotNil(json.rateMbps)
        let normal = try await download("/normal")
        XCTAssertEqual(normal.outcome, .completed)
        XCTAssertEqual(normal.httpStatus, 200)
        let media = try await download("/media", mebibytes: 8)
        XCTAssertEqual(media.outcome, .completed)
        XCTAssertEqual(media.httpStatus, 206)
        XCTAssertEqual(media.bytes, 301_208)
        XCTAssertEqual(media.quality, .lowConfidence)

        for status in [401, 403, 404, 416, 429, 500] {
            let failed = try await download("/status/\(status)")
            XCTAssertEqual(failed.outcome, .httpFailure(status))
            XCTAssertEqual(failed.httpStatus, status)
            XCTAssertEqual(failed.curlExitCode, 22)
            XCTAssertNil(failed.rateMbps)
        }
        let redirect = try await download("/redirect")
        XCTAssertEqual(redirect.outcome, .redirectRejected)
        XCTAssertEqual(redirect.httpStatus, 302)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "/redirect", "the redirect must not be followed")
        let partial = try await download("/truncated")
        XCTAssertEqual(partial.outcome, .curlStopped(18))
        XCTAssertNil(partial.rateMbps)

        let refused = try await VPNDiagnostics.transfer(XCTUnwrap(URL(string: "https://127.0.0.1:9/")), upload: false,
                                                       seconds: 4, mebibytes: 1, caCertificate: cert)
        XCTAssertEqual(refused.outcome, .connectFailure)
        let unresolved = try await VPNDiagnostics.transfer(XCTUnwrap(URL(string: "https://swanbar-fixture.invalid/")),
                                                          upload: false, seconds: 4, mebibytes: 1, caCertificate: cert)
        XCTAssertEqual(unresolved.outcome, .dnsFailure)
        let missing = try await VPNDiagnostics.transfer(endpoint("/normal"), upload: false, seconds: 4, mebibytes: 1,
                                                       caCertificate: cert, executable: "/nonexistent/curl")
        XCTAssertEqual(missing.outcome, .processFailure)

        let uploaded = try await VPNDiagnostics.transfer(endpoint("/upload"), upload: true, seconds: 4, mebibytes: 1,
                                                        temporaryRoot: payloads, caCertificate: cert)
        XCTAssertEqual(uploaded.outcome, .completed)
        XCTAssertEqual(uploaded.httpStatus, 201)
        XCTAssertEqual(uploaded.bytes, VPNDiagnostics.uploadBytes)
        let refusedUpload = try await VPNDiagnostics.transfer(endpoint("/status/403"), upload: true, seconds: 4,
                                                             mebibytes: 1, temporaryRoot: payloads, caCertificate: cert)
        XCTAssertEqual(refusedUpload.outcome, .httpFailure(403))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: payloads.path), [])

        for upload in [false, true] {
            try FileManager.default.removeItem(at: marker)
            let url = try endpoint("/slow")
            let transfer = Task {
                try await VPNDiagnostics.transfer(url, upload: upload, seconds: 12, mebibytes: 1,
                                                  temporaryRoot: payloads, caCertificate: cert)
            }
            defer { transfer.cancel() }
            try await waitForFile(marker)
            transfer.cancel()
            do {
                _ = try await transfer.value
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: payloads.path), [])
        }
    }

    private func waitForFile(_ path: URL) async throws {
        for _ in 0..<100 {
            if let data = try? Data(contentsOf: path), !data.isEmpty {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CocoaError(.fileReadNoSuchFile)
    }
}
