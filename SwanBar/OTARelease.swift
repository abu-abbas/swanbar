import CryptoKit
import Darwin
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

    public enum VerificationError: Error, Equatable {
        case invalidSignature, invalidMetadata, staleRelease, expiredRelease, incompatibleRelease
        case invalidArtifactSource, artifactSizeMismatch, artifactDigestMismatch, stagingFailed
    }

    public static func authenticate(
        _ payload: Data, signature: Data, key: Curve25519.Signing.PublicKey,
        buildFloor: UInt64, installedVersion: String, architecture: String, osVersion: OperatingSystemVersion, now: Date = Date()
    ) throws -> Self {
        guard payload.count <= 65_536, signature.count == 64,
              key.isValidSignature(signature, for: payload) else {
            throw VerificationError.invalidSignature
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let release = try? decoder.decode(Self.self, from: payload) else {
            throw VerificationError.invalidMetadata
        }
        let filename = "SwanBar-\(release.version)-ota.zip"
        guard release.schemaVersion == 1, let version = parseVersion(release.version),
              let installed = parseVersion(OTAApplication.normalizeMinimumOS(installedVersion)),
              let minimum = parseVersion(release.minimumMacOS),
              release.artifactFilename == filename,
              release.artifactURL == "https://github.com/abu-abbas/swanbar/releases/download/v\(release.version)/\(filename)",
              (1...536_870_912).contains(release.artifactSize),
              release.sha256.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil else {
            throw VerificationError.invalidMetadata
        }
        guard release.build > buildFloor, !version.lexicographicallyPrecedes(installed) else {
            throw VerificationError.staleRelease
        }
        guard release.expiresAt > now else { throw VerificationError.expiredRelease }
        let running = [osVersion.majorVersion, osVersion.minorVersion, osVersion.patchVersion]
        guard release.bundleIdentifier == "io.github.abu-abbas.SwanBar",
              release.architecture == architecture, architecture == "arm64",
              !running.lexicographicallyPrecedes(minimum) else {
            throw VerificationError.incompatibleRelease
        }
        return release
    }

    /// Pass an already-open download from the unprivileged side. Extract only from the
    /// returned handle, which owns an anonymous snapshot of the authenticated bytes.
    public func verifiedArtifact(copying source: FileHandle) throws -> FileHandle {
        try verifiedArtifact(copying: source, checkCancellation: {})
    }

    func verifiedArtifact(copying source: FileHandle, checkCancellation: () throws -> Void) throws -> FileHandle {
        try checkCancellation()
        var sourceInfo = stat()
        guard fstat(source.fileDescriptor, &sourceInfo) == 0,
              sourceInfo.st_mode & S_IFMT == S_IFREG else {
            throw VerificationError.invalidArtifactSource
        }
        try source.seek(toOffset: 0)

        // /private/var/tmp is macOS's system-controlled sticky directory.
        let name = "/private/var/tmp/swanbar-ota.\(UUID().uuidString)"
        let descriptor = open(name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw VerificationError.stagingFailed }
        let snapshot = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            guard unlink(name) == 0 else { throw VerificationError.stagingFailed }
            var digest = SHA256()
            var size: UInt64 = 0
            while true {
                try checkCancellation()
                guard let data = try source.read(upToCount: 1 << 20), !data.isEmpty else { break }
                size += UInt64(data.count)
                guard size <= artifactSize else { throw VerificationError.artifactSizeMismatch }
                digest.update(data: data)
                try snapshot.write(contentsOf: data)
            }
            guard size == artifactSize else { throw VerificationError.artifactSizeMismatch }
            let hex = digest.finalize().map { String(format: "%02x", $0) }.joined()
            guard hex == sha256 else { throw VerificationError.artifactDigestMismatch }
            try snapshot.seek(toOffset: 0)
            try checkCancellation()
            return snapshot
        } catch {
            try? snapshot.close()
            throw error
        }
    }

    private static func parseVersion(_ string: String) -> [Int]? {
        guard string.range(of: #"\A(0|[1-9][0-9]{0,8})(\.(0|[1-9][0-9]{0,8})){2}\z"#,
                           options: .regularExpression) != nil else { return nil }
        return string.split(separator: ".").compactMap { Int($0) }
    }
}

/// The change list signed into the OTA manifest's `releaseNotes`. It is plain text,
/// never Markdown or HTML, so nothing in it can load remote content or run code.
public nonisolated enum OTAReleaseNotes {
    /// The release signer refuses larger notes, which keeps old clients readable too.
    /// Keep in step with OTA_NOTES_MAX_BYTES in tools/ota-release-notes.py.
    public static let maximumBytes = 4_000

    /// Release side: the notes the signer accepts. Only newlines and visible text.
    public static func isValid(_ notes: String) -> Bool {
        notes.utf8.count <= maximumBytes && notes.unicodeScalars.allSatisfy { $0 == "\n" || !isHidden($0) }
    }

    /// Client side: what Settings shows for any manifest, including older ones.
    /// Drops control and invisible format characters (such as bidi overrides),
    /// collapses blank lines and caps the length with an ellipsis.
    public static func display(_ notes: String, maximumLines: Int = 30, maximumCharacters: Int = 2_000) -> String {
        var scalars = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        for scalar in notes.unicodeScalars {
            defer { previous = scalar }
            if scalar == "\n", previous == "\r" { continue }
            if ["\r", "\n", "\u{2028}", "\u{2029}"].contains(scalar) {
                scalars.append("\n")
            } else if scalar.properties.isWhitespace {
                scalars.append(" ")
            } else if !isHidden(scalar) {
                scalars.append(scalar)
            }
        }
        var lines: [String] = []
        for raw in String(scalars).split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw.reversed().drop { $0 == " " }.reversed())
            if line.isEmpty, lines.last?.isEmpty ?? true { continue }
            lines.append(line)
        }
        while lines.last?.isEmpty == true { lines.removeLast() }

        var shown: [String] = []
        var characters = 0
        for (index, line) in lines.enumerated() {
            let room = maximumCharacters - characters
            if index == maximumLines || room <= 0 {
                shown.append("…")
                break
            }
            if line.count > room {
                shown.append(String(line.prefix(room)) + "…")
                break
            }
            shown.append(line)
            characters += line.count
        }
        return shown.joined(separator: "\n")
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .privateUse, .surrogate, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }
}
