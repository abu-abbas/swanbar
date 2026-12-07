import CryptoKit
import Foundation

@main
struct SignOTA {
    static func main() {
        do {
            if Array(CommandLine.arguments.dropFirst()) == ["--check-key"] {
                _ = try productionSigner()
                print("OTA signing key matches the pinned production public key.")
            } else {
                try sign()
            }
        } catch {
            FileHandle.standardError.write(Data("SwanBar OTA signing failed: \(type(of: error))\n".utf8))
            exit(1)
        }
    }

    private static func sign() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 6, let build = UInt64(arguments[2]), build > 0 else {
            throw Failure.invalidArguments
        }
        let version = arguments[1]
        let archive = URL(fileURLWithPath: arguments[3])
        let output = URL(fileURLWithPath: arguments[4], isDirectory: true)
        let notes = URL(fileURLWithPath: arguments[5])
        let filename = "SwanBar-\(version)-ota.zip"
        guard archive.lastPathComponent == filename else { throw Failure.invalidArguments }
        // Plain text only, within the size every client renders. Checked before any artifact work.
        let releaseNotes = try String(contentsOf: notes, encoding: .utf8)
        guard OTAReleaseNotes.isValid(releaseNotes) else { throw Failure.invalidReleaseNotes }

        let (key, pin) = try productionSigner()

        let file = try FileHandle(forReadingFrom: archive)
        defer { try? file.close() }
        var sha = SHA256()
        var size: UInt64 = 0
        while let chunk = try file.read(upToCount: 1 << 20), !chunk.isEmpty {
            size += UInt64(chunk.count)
            guard size <= 536_870_912 else { throw Failure.invalidArguments }
            sha.update(data: chunk)
        }

        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        // The signed payload is derived from and checked against the archived application.
        try OTAArchive.extract(file, into: staging)
        let app = staging.appendingPathComponent("SwanBar.app", isDirectory: true)
        let plistData = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        guard let minimum = plist?["LSMinimumSystemVersion"] as? String else { throw Failure.invalidArguments }

        let now = Date()
        let expiry = ISO8601DateFormatter().string(from: now.addingTimeInterval(90 * 86_400))
        let object: [String: Any] = [
            "schemaVersion": 1, "version": version, "build": build,
            "bundleIdentifier": "io.github.abu-abbas.SwanBar", "architecture": "arm64",
            "minimumMacOS": OTAApplication.normalizeMinimumOS(minimum), "artifactFilename": filename,
            "artifactURL": "https://github.com/abu-abbas/swanbar/releases/download/v\(version)/\(filename)",
            "artifactSize": size, "sha256": sha.finalize().map { String(format: "%02x", $0) }.joined(),
            "expiresAt": expiry, "releaseNotes": releaseNotes
        ]
        let manifest = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        // Self-check the candidate against the pinned public key and exact artifact.
        let signature = try key.signature(for: manifest)
        let release = try OTARelease.authenticate(
            manifest, signature: signature, key: pin, buildFloor: build - 1, installedVersion: version, architecture: "arm64",
            osVersion: ProcessInfo.processInfo.operatingSystemVersion, now: now
        )
        let snapshot = try release.verifiedArtifact(copying: file)
        defer { try? snapshot.close() }
        try FileManager.default.removeItem(at: app)
        try OTAArchive.extract(snapshot, into: staging)
        try OTAApplication.validate(at: app, release: release)
        try manifest.write(to: output.appendingPathComponent("manifest.json"), options: .withoutOverwriting)
        try signature.write(to: output.appendingPathComponent("manifest.sig"), options: .withoutOverwriting)
    }

    private static func productionSigner() throws -> (Curve25519.Signing.PrivateKey, Curve25519.Signing.PublicKey) {
        let pin = try OTAReleaseTrust.productionKey()
        guard let secret = ProcessInfo.processInfo.environment["SWANBAR_OTA_SIGNING_KEY"],
              let raw = Data(base64Encoded: secret.trimmingCharacters(in: .whitespacesAndNewlines)),
              raw.count == 32 else {
            throw Failure.signingConfiguration
        }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        guard key.publicKey.rawRepresentation == pin.rawRepresentation else { throw Failure.signingConfiguration }
        return (key, pin)
    }

    private enum Failure: Error { case invalidArguments, invalidReleaseNotes, signingConfiguration }
}
