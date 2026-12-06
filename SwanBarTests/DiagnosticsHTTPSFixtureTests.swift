import Foundation
import XCTest
@testable import SwanBarCore

final class DiagnosticsHTTPSFixtureTests: XCTestCase {
    func testCurlBoundsTrustSingleTargetAndCancellation() async throws {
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

        let untrusted = try await VPNDiagnostics.transfer(endpoint("/normal"), upload: false, seconds: 4, mebibytes: 1)
        XCTAssertEqual(untrusted.outcome, "TLS verification or negotiation failed")
        let glob = try await VPNDiagnostics.transfer(endpoint("/sample[1-2]"), upload: false, seconds: 4,
                                                      mebibytes: 1, caCertificate: cert)
        XCTAssertEqual(glob.bytes, 1024)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8).removingPercentEncoding, "/sample[1-2]")
        let oversized = try await VPNDiagnostics.transfer(endpoint("/chunked"), upload: false, seconds: 4,
                                                           mebibytes: 1, caCertificate: cert)
        XCTAssertEqual(oversized.outcome, "Transfer exceeded the byte limit")
        let slow = try await VPNDiagnostics.transfer(endpoint("/slow"), upload: false, seconds: 4,
                                                      mebibytes: 1, caCertificate: cert)
        XCTAssertEqual(slow.outcome, "Timed out or unavailable")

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
