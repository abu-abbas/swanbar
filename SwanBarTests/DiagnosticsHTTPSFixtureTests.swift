import Foundation
import XCTest
@testable import SwanBarCore

final class DiagnosticsHTTPSFixtureTests: XCTestCase {
    func testCurlBoundsTrustSingleTargetAndCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let key = root.appendingPathComponent("key.pem")
        let cert = root.appendingPathComponent("cert.pem")
        let config = root.appendingPathComponent("tls.cnf")
        let marker = root.appendingPathComponent("request")
        let portFile = root.appendingPathComponent("port")
        let payloads = root.appendingPathComponent("payloads")
        try FileManager.default.createDirectory(at: payloads, withIntermediateDirectories: false)
        try """
        [req]
        distinguished_name = subject
        x509_extensions = tls
        prompt = no
        [subject]
        CN = localhost
        [tls]
        subjectAltName = IP:127.0.0.1
        basicConstraints = critical, CA:TRUE
        """.write(to: config, atomically: true, encoding: .utf8)
        try ProcessRunner.runChecked("/usr/bin/openssl", [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-config", config.path,
            "-keyout", key.path, "-out", cert.path,
        ])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        process.arguments = ["python3", repository.appendingPathComponent("ci/diagnostics-https-fixture.py").path, root.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        try await waitForFile(portFile)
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
            if let values = try? path.resourceValues(forKeys: [.fileSizeKey]), (values.fileSize ?? 0) > 0 {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CocoaError(.fileReadNoSuchFile)
    }
}
