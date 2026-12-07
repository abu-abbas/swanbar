import CryptoKit
import Foundation
import XCTest
@testable import SwanBarCore

/// Owner test path for unpublished releases: local files pass the same
/// signature, floor, size and digest checks as a published update.
final class OTALocalCandidateTests: XCTestCase {
    private let key = Curve25519.Signing.PrivateKey()
    private let archive = Data("SwanBar local candidate fixture".utf8)

    private func folder(archive bytes: Data? = nil, build: Int = 20) throws -> TempDirectory {
        let directory = try TempDirectory()
        let hash = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        let manifest = Data("""
        {"schemaVersion":1,"version":"2.0.0","build":\(build),"bundleIdentifier":"io.github.abu-abbas.SwanBar",
         "architecture":"arm64","minimumMacOS":"14.0.0","artifactFilename":"SwanBar-2.0.0-ota.zip",
         "artifactURL":"https://github.com/abu-abbas/swanbar/releases/download/v2.0.0/SwanBar-2.0.0-ota.zip",
         "artifactSize":\(archive.count),"sha256":"\(hash)","expiresAt":"2099-01-01T00:00:00Z","releaseNotes":""}
        """.utf8)
        try manifest.write(to: directory.url.appendingPathComponent("manifest.json"))
        try key.signature(for: manifest).write(to: directory.url.appendingPathComponent("manifest.sig"))
        try (bytes ?? archive).write(to: directory.url.appendingPathComponent("SwanBar-2.0.0-ota.zip"))
        return directory
    }

    private func load(_ directory: TempDirectory, floor: UInt64 = 19,
                      key publicKey: Curve25519.Signing.PublicKey? = nil) throws -> (OTADownload.Candidate, FileHandle) {
        try OTADownload.local(directory.url, installedBuild: floor, installedVersion: "1.0",
                              key: publicKey ?? key.publicKey)
    }

    func testAcceptsSignedFilesAndReturnsAnAuthenticatedSnapshot() throws {
        #if arch(arm64)
        let directory = try folder()
        defer { directory.remove() }
        let (candidate, snapshot) = try load(directory)
        defer { try? snapshot.close() }
        XCTAssertEqual(candidate.release.build, 20)
        XCTAssertEqual(try snapshot.readToEnd(), archive)
        #else
        throw XCTSkip("OTA candidates are arm64 only")
        #endif
    }

    func testRejectsAnotherKeyTamperingRollbackAndSymlinks() throws {
        #if arch(arm64)
        let directory = try folder()
        defer { directory.remove() }
        XCTAssertThrowsError(try load(directory, key: Curve25519.Signing.PrivateKey().publicKey)) {
            XCTAssertEqual($0 as? OTARelease.VerificationError, .invalidSignature)
        }
        XCTAssertThrowsError(try load(directory, floor: 20)) {
            XCTAssertEqual($0 as? OTARelease.VerificationError, .staleRelease)
        }

        let tampered = try folder(archive: Data("SwanBar local candidate fixturX".utf8))
        defer { tampered.remove() }
        XCTAssertThrowsError(try load(tampered)) {
            XCTAssertEqual($0 as? OTARelease.VerificationError, .artifactDigestMismatch)
        }

        let linked = try folder()
        defer { linked.remove() }
        let archivePath = linked.url.appendingPathComponent("SwanBar-2.0.0-ota.zip")
        try FileManager.default.moveItem(at: archivePath, to: linked.url.appendingPathComponent("real.zip"))
        try FileManager.default.createSymbolicLink(at: archivePath, withDestinationURL: linked.url.appendingPathComponent("real.zip"))
        XCTAssertThrowsError(try load(linked)) {
            XCTAssertEqual($0 as? OTADownload.DownloadError, .missingLocalAsset)
        }

        let empty = try TempDirectory()
        defer { empty.remove() }
        XCTAssertThrowsError(try load(empty)) {
            XCTAssertEqual($0 as? OTADownload.DownloadError, .missingLocalAsset)
        }
        #else
        throw XCTSkip("OTA candidates are arm64 only")
        #endif
    }
}
