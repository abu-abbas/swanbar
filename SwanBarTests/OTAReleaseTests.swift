import CryptoKit
import Foundation
import XCTest
@testable import SwanBarCore

final class OTAReleaseTests: XCTestCase {
    func testAuthenticatesBeforeAcceptingManifestAndArtifact() throws {
        let key = Curve25519.Signing.PrivateKey()
        let artifact = Data("SwanBar fixture".utf8)
        let hash = SHA256.hash(data: artifact).map { String(format: "%02x", $0) }.joined()
        let payload = Data("""
        {"schemaVersion":1,"version":"2.0.0","build":20,"bundleIdentifier":"io.github.abu-abbas.SwanBar",
         "architecture":"arm64","minimumMacOS":"27.0.0","artifactFilename":"SwanBar-2.0.0-ota.zip",
         "artifactURL":"https://github.com/abu-abbas/swanbar/releases/download/v2.0.0/SwanBar-2.0.0-ota.zip",
         "artifactSize":\(artifact.count),"sha256":"\(hash)","expiresAt":"2030-01-01T00:00:00Z","releaseNotes":""}
        """.utf8)
        let signature = try key.signature(for: payload)
        func verify(_ bytes: Data = payload, key publicKey: Curve25519.Signing.PublicKey = key.publicKey,
                    floor: UInt64 = 19, installedVersion: String = "1.0", architecture: String = "arm64", major: Int = 27,
                    now: Date = Date(timeIntervalSince1970: 0)) throws -> OTARelease {
            try OTARelease.authenticate(bytes, signature: signature, key: publicKey, buildFloor: floor, installedVersion: installedVersion,
                                        architecture: architecture,
                                        osVersion: .init(majorVersion: major, minorVersion: 0, patchVersion: 0), now: now)
        }
        let release = try verify()
        assertFailure(.invalidSignature, try verify(payload + Data(" ".utf8)))
        assertFailure(.invalidSignature, try verify(key: Curve25519.Signing.PrivateKey().publicKey))
        assertFailure(.staleRelease, try verify(floor: 20))
        assertFailure(.staleRelease, try verify(floor: 21))
        assertFailure(.staleRelease, try verify(installedVersion: "2.1.0"))
        assertFailure(.incompatibleRelease, try verify(architecture: "x86_64"))
        assertFailure(.incompatibleRelease, try verify(major: 26))
        assertFailure(.expiredRelease, try verify(now: Date(timeIntervalSince1970: 2_000_000_000)))

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try artifact.write(to: file)
        let source = try FileHandle(forReadingFrom: file)
        defer { try? source.close() }
        let snapshot = try release.verifiedArtifact(copying: source)
        defer { try? snapshot.close() }
        // Change the original inode, then replace the pathname with another inode.
        let changed = Data(repeating: 0, count: artifact.count)
        try changed.write(to: file)
        assertFailure(.artifactDigestMismatch, try release.verifiedArtifact(copying: source))
        try (artifact + Data([0])).write(to: file, options: .atomic)
        XCTAssertEqual(try snapshot.readToEnd(), artifact)

        let substitute = try FileHandle(forReadingFrom: file)
        defer { try? substitute.close() }
        assertFailure(.artifactSizeMismatch, try release.verifiedArtifact(copying: substitute))
        let pipe = Pipe()
        assertFailure(.invalidArtifactSource, try release.verifiedArtifact(copying: pipe.fileHandleForReading))
    }

    func testReleaseNotesAreSignedPlainTextWithinLimits() {
        XCTAssertTrue(OTAReleaseNotes.isValid("- Show the change list (#16)\n- Fix reconnect after rollback (#15)\n"))
        XCTAssertTrue(OTAReleaseNotes.isValid("SwanBar 1.2.3 (build 200)\n"), "older manifests stay valid")
        XCTAssertTrue(OTAReleaseNotes.isValid(String(repeating: "é", count: OTAReleaseNotes.maximumBytes / 2)))
        XCTAssertFalse(OTAReleaseNotes.isValid(String(repeating: "a", count: OTAReleaseNotes.maximumBytes + 1)))
        XCTAssertFalse(OTAReleaseNotes.isValid("- tab\there"))
        XCTAssertFalse(OTAReleaseNotes.isValid("- carriage\r\nreturn"))
        XCTAssertFalse(OTAReleaseNotes.isValid("- \u{202E}gpj.exe"), "bidi override")
        XCTAssertFalse(OTAReleaseNotes.isValid("- escape \u{1B}[31m"))
    }

    func testReleaseNotesDisplayIsSanitizedAndBounded() {
        XCTAssertEqual(OTAReleaseNotes.display(""), "")
        XCTAssertEqual(OTAReleaseNotes.display("SwanBar 1.2.3 (build 200)\n"), "SwanBar 1.2.3 (build 200)")
        XCTAssertEqual(OTAReleaseNotes.display("\n\n- One\r\n\r\n\r\n- Two\t \n\n"), "- One\n\n- Two")
        XCTAssertEqual(OTAReleaseNotes.display("- A\u{202E}B\u{200B}C\u{1B}D\u{2028}- E"), "- ABCD\n- E")
        XCTAssertEqual(OTAReleaseNotes.display("<b>bold</b> [link](https://example.com)"),
                       "<b>bold</b> [link](https://example.com)", "shown verbatim, never interpreted")

        let many = (1...40).map { "- Change \($0)" }.joined(separator: "\n")
        let lines = OTAReleaseNotes.display(many).components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 31)
        XCTAssertEqual(lines[29], "- Change 30")
        XCTAssertEqual(lines.last, "…")

        let long = OTAReleaseNotes.display(String(repeating: "x", count: 5_000))
        XCTAssertEqual(long, String(repeating: "x", count: 2_000) + "…")
        XCTAssertEqual(OTAReleaseNotes.display("abc\ndef", maximumCharacters: 3), "abc\n…")
    }

    private func assertFailure<T>(
        _ expected: OTARelease.VerificationError, _ operation: @autoclosure () throws -> T,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            XCTAssertEqual(error as? OTARelease.VerificationError, expected, file: file, line: line)
        }
    }
}
