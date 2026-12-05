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
                    floor: UInt64 = 19, architecture: String = "arm64", major: Int = 27,
                    now: Date = Date(timeIntervalSince1970: 0)) throws -> OTARelease {
            try OTARelease.authenticate(bytes, signature: signature, key: publicKey, buildFloor: floor,
                                        architecture: architecture,
                                        osVersion: .init(majorVersion: major, minorVersion: 0, patchVersion: 0), now: now)
        }
        let release = try verify()
        XCTAssertThrowsError(try verify(payload + Data(" ".utf8)))
        XCTAssertThrowsError(try verify(key: Curve25519.Signing.PrivateKey().publicKey))
        XCTAssertThrowsError(try verify(floor: 20))
        XCTAssertThrowsError(try verify(floor: 21))
        XCTAssertThrowsError(try verify(architecture: "x86_64"))
        XCTAssertThrowsError(try verify(major: 26))
        XCTAssertThrowsError(try verify(now: Date(timeIntervalSince1970: 2_000_000_000)))

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try artifact.write(to: file)
        XCTAssertNoThrow(try release.verifyArtifact(at: file))
        try Data(repeating: 0, count: artifact.count).write(to: file)
        XCTAssertThrowsError(try release.verifyArtifact(at: file))
        try (artifact + Data([0])).write(to: file)
        XCTAssertThrowsError(try release.verifyArtifact(at: file))
    }
}
