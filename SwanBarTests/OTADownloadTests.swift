import CryptoKit
import Foundation
import XCTest
@testable import SwanBarCore

final class OTADownloadTests: XCTestCase {
    func testProductionDownloaderAgainstLoopbackHTTPS() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = root.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        let bytes = Data(repeating: 0x61, count: 6_025_882)
        try bytes.write(to: root.appendingPathComponent("update.zip"))
        let release = try authenticatedRelease(bytes)
        let cert = root.appendingPathComponent("cert.pem")
        let key = root.appendingPathComponent("key.pem")
        let der = root.appendingPathComponent("cert.der")
        let config = root.appendingPathComponent("tls.cnf")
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
        try ProcessRunner.runChecked("/usr/bin/openssl", ["x509", "-in", cert.path, "-outform", "DER", "-out", der.path])
        let anchor = try Data(contentsOf: der)
        let portFile = root.appendingPathComponent("port")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        server.arguments = ["python3", repo.appendingPathComponent("ci/ota-http-fixture.py").path,
                            root.path, portFile.path, cert.path, key.path]
        server.standardOutput = FileHandle.nullDevice
        let serverErrors = root.appendingPathComponent("server-stderr")
        XCTAssertTrue(FileManager.default.createFile(atPath: serverErrors.path, contents: nil))
        let errorOutput = try FileHandle(forWritingTo: serverErrors)
        defer { try? errorOutput.close() }
        server.standardError = errorOutput
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }
        var readyPort: Int?
        for _ in 0..<100 {
            if let text = try? String(contentsOf: portFile, encoding: .utf8), let port = Int(text) {
                readyPort = port
                break
            }
            if !server.isRunning { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let port = try XCTUnwrap(readyPort, (try? String(contentsOf: serverErrors, encoding: .utf8)) ?? "No fixture port")
        func fetch(_ path: String, budget: Double = 10, idle: Double = 2, trusted: Bool = true,
                   progress: @Sendable @escaping (OTADownload.Progress) -> Void = { _ in }) async throws -> FileHandle {
            let url = try XCTUnwrap(URL(string: "https://127.0.0.1:\(port)\(path)"))
            return try await OTADownload.artifact(release, from: url, allows: {
                $0.scheme == "https" && $0.host == "127.0.0.1" && $0.port == port && $0.path != "/prohibited"
            }, root: staging, budget: budget, idleTimeout: idle, trustAnchor: trusted ? anchor : nil, progress: progress)
        }
        for route in ["/update.zip", "/chunked", "/redirect", "/retry"] {
            let snapshot = try await fetch(route)
            XCTAssertEqual(try snapshot.readToEnd(), bytes, route)
            try snapshot.close()
        }

        for (route, code) in [("/missing?token=SECRET", "http-response"), ("/deny", "redirect-policy"),
                              ("/oversized", "size-limit"), ("/wrong-hash", "hash-mismatch")] {
            do {
                _ = try await fetch(route)
                XCTFail("Unexpected success for \(route)")
            } catch let failure as OTADownload.Failure {
                XCTAssertEqual(failure.code, code)
                XCTAssertEqual(failure.attempt, 1)
                XCTAssertFalse(failure.description.contains("SECRET"))
                XCTAssertFalse(failure.description.contains("127.0.0.1"))
            }
        }

        do {
            _ = try await fetch("/update.zip", trusted: false)
            XCTFail("Unexpected acceptance of untrusted TLS")
        } catch let failure as OTADownload.Failure {
            XCTAssertTrue(failure.code.hasPrefix("network--12"))
            XCTAssertEqual(failure.attempt, 1)
        }

        for route in ["/interrupted", "/truncated", "/stall"] {
            let start = ContinuousClock.now
            do {
                _ = try await fetch(route, budget: 2, idle: 0.5)
                XCTFail("Incomplete response accepted: \(route)")
            } catch let failure as OTADownload.Failure {
                XCTAssertLessThanOrEqual(failure.attempt, 3)
                XCTAssertLessThan(start.duration(to: .now), .seconds(5))
            }
        }

        do {
            _ = try await fetch("/unavailable")
            XCTFail("Expected bounded retries")
        } catch let failure as OTADownload.Failure {
            XCTAssertEqual(failure.attempt, 3)
            XCTAssertEqual(failure.status, 503)
        }

        for route in ["/stall", "/unavailable"] {
            let (events, continuation) = AsyncStream.makeStream(of: OTADownload.Progress.self)
            let worker = Task {
                defer { continuation.finish() }
                return try await fetch(route, budget: 8, idle: 4) { continuation.yield($0) }
            }
            defer { worker.cancel() }
            for await event in events where (route == "/stall" ? event.received > 0 : event.retrying) {
                break
            }
            worker.cancel()
            do {
                _ = try await worker.value
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
        }
    }

    private func authenticatedRelease(_ artifact: Data) throws -> OTARelease {
        let key = Curve25519.Signing.PrivateKey()
        let hash = SHA256.hash(data: artifact).map { String(format: "%02x", $0) }.joined()
        let manifest = Data("""
        {"schemaVersion":1,"version":"2.0.0","build":20,"bundleIdentifier":"io.github.abu-abbas.SwanBar",
         "architecture":"arm64","minimumMacOS":"27.0.0","artifactFilename":"SwanBar-2.0.0-ota.zip",
         "artifactURL":"https://github.com/abu-abbas/swanbar/releases/download/v2.0.0/SwanBar-2.0.0-ota.zip",
         "artifactSize":\(artifact.count),"sha256":"\(hash)","expiresAt":"2030-01-01T00:00:00Z","releaseNotes":""}
        """.utf8)
        func verify(_ payload: Data, signature: Data) throws -> OTARelease {
            try OTARelease.authenticate(payload, signature: signature, key: key.publicKey, buildFloor: 19,
                                        installedVersion: "1.0", architecture: "arm64",
                                        osVersion: .init(majorVersion: 27, minorVersion: 0, patchVersion: 0))
        }
        let signature = try key.signature(for: manifest)
        XCTAssertThrowsError(try verify(manifest + Data([0]), signature: signature)) {
            XCTAssertEqual($0 as? OTARelease.VerificationError, .invalidSignature)
        }
        return try verify(manifest, signature: signature)
    }
}
