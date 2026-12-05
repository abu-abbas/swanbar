import CryptoKit
import Foundation

/// The trusted caller supplies the installed build and the durable accepted-build floor.
public nonisolated struct OTARelease: Decodable, Sendable {
    public let schemaVersion: Int
    public let version: String
    public let build: UInt64
    public let bundleIdentifier: String
    public let architecture: String
    public let minimumMacOS: String
    public let artifactURL: String
    public let artifactFilename: String
    public let artifactSize: UInt64
    public let sha256: String
    public let expiresAt: Date
    public let releaseNotes: String

    public enum VerificationError: Error {
        case invalidSignature, invalidMetadata, staleRelease, incompatibleRelease, invalidArtifact
    }

    public static func authenticate(
        _ payload: Data, signature: Data, key: Curve25519.Signing.PublicKey,
        buildFloor: UInt64, architecture: String, osVersion: OperatingSystemVersion, now: Date = Date()
    ) throws -> Self {
        guard payload.count <= 65_536, signature.count == 64,
              key.isValidSignature(signature, for: payload) else {
            throw VerificationError.invalidSignature
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let release = try decoder.decode(Self.self, from: payload)
        let filename = "SwanBar-\(release.version)-ota.zip"
        guard release.schemaVersion == 1, parseVersion(release.version) != nil,
              let minimum = parseVersion(release.minimumMacOS),
              release.artifactFilename == filename,
              release.artifactURL == "https://github.com/abu-abbas/swanbar/releases/download/v\(release.version)/\(filename)",
              (1...536_870_912).contains(release.artifactSize),
              release.sha256.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil else {
            throw VerificationError.invalidMetadata
        }
        guard release.build > buildFloor, release.expiresAt > now else {
            throw VerificationError.staleRelease
        }
        let running = [osVersion.majorVersion, osVersion.minorVersion, osVersion.patchVersion]
        guard release.bundleIdentifier == "io.github.abu-abbas.SwanBar",
              release.architecture == architecture, architecture == "arm64",
              !running.lexicographicallyPrecedes(minimum) else {
            throw VerificationError.incompatibleRelease
        }
        return release
    }

    /// Verify a file in the caller's private staging directory before extraction.
    public func verifyArtifact(at url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        var size: UInt64 = 0
        while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
            size += UInt64(data.count)
            guard size <= artifactSize else { throw VerificationError.invalidArtifact }
            digest.update(data: data)
        }
        let hex = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard size == artifactSize, hex == sha256 else { throw VerificationError.invalidArtifact }
    }

    private static func parseVersion(_ string: String) -> [Int]? {
        guard string.range(of: #"\A(0|[1-9][0-9]{0,8})(\.(0|[1-9][0-9]{0,8})){2}\z"#,
                           options: .regularExpression) != nil else { return nil }
        return string.split(separator: ".").compactMap { Int($0) }
    }
}
