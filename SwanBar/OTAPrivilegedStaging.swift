import Darwin
import Foundation
import Security

public nonisolated enum OTAPrivilegedStaging {
    public enum StagingError: Error { case untrustedInstallation, unavailableBuild, quarantine }

    /// Owns staging for the duration of the privileged transaction. Every remote
    /// input is verified independently and the action is scoped to the validated app.
    public static func withVerifiedApplication<T>(
        manifest: Data, signature: Data, archive: FileHandle,
        action: (OTARelease, URL) throws -> T
    ) throws -> T {
        let installed = try readInstalledRelease()
        let state = OTAInstallState.system
        guard try state.pending() == nil else { throw OTAInstallState.JournalError.inProgress }
        let release = try OTARelease.authenticate(
            manifest, signature: signature, key: OTAReleaseTrust.productionKey(),
            buildFloor: state.floor(installedBuild: installed.build), installedVersion: installed.version, architecture: "arm64",
            osVersion: ProcessInfo.processInfo.operatingSystemVersion
        )
        let snapshot = try release.verifiedArtifact(copying: archive)
        defer { try? snapshot.close() }

        let staging = URL(fileURLWithPath: PrivilegedPaths.updates, isDirectory: true)
            .appendingPathComponent("verify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        try OTAArchive.extract(snapshot, into: staging)
        let app = staging.appendingPathComponent("SwanBar.app", isDirectory: true)
        try OTAApplication.validate(at: app, release: release)
        // The archive format carries no xattrs, so the authenticated candidate is
        // never quarantined. Trust in it comes from the pinned Ed25519 manifest,
        // the exact SHA-256 artifact and the strict nested signature check above,
        // the same chain that already authorizes the helper and engine as root.
        // Quarantining it made Gatekeeper block every ad-hoc OTA build until the
        // bounded startup window rolled the update back. The installer refuses
        // any OTA payload that carries quarantine, so nothing is ever stripped.
        guard getxattr(app.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) < 0, errno == ENOATTR else {
            throw StagingError.quarantine
        }
        return try action(release, app)
    }

    public struct Baseline {
        public let build: UInt64
        public let version: String
        public let cdhash: String

        init(record: String) throws {
            let fields = record.split(separator: "\n", omittingEmptySubsequences: false)
            guard fields.count == 4, fields[3].isEmpty,
                  fields[0].range(of: #"\A[1-9][0-9]{0,17}\z"#, options: .regularExpression) != nil,
                  let build = UInt64(fields[0]),
                  fields[1].range(of: #"\A[0-9]{1,9}(\.[0-9]{1,9}){1,2}\z"#, options: .regularExpression) != nil,
                  fields[2].range(of: #"\A[0-9a-f]{40}\z"#, options: .regularExpression) != nil else {
                throw StagingError.unavailableBuild
            }
            self.build = build
            version = String(fields[1])
            cdhash = String(fields[2])
        }
    }

    public static func readInstalledRelease() throws -> Baseline {
        guard geteuid() == 0,
              [PrivilegedPaths.root, PrivilegedPaths.config, PrivilegedPaths.updates,
               PrivilegedPaths.installedApp, PrivilegedPaths.trustedClient]
                .allSatisfy({ InstallationVerifier.problems(atFile: $0).isEmpty }) else {
            throw StagingError.untrustedInstallation
        }
        let path = "\(PrivilegedPaths.config)/installed-release"
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw StagingError.unavailableBuild }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var information = stat()
        guard fstat(descriptor, &information) == 0, information.st_mode & S_IFMT == S_IFREG,
              information.st_uid == 0, information.st_mode & 0o7777 == 0o600,
              information.st_nlink == 1,
              let bytes = try file.read(upToCount: 97), bytes.count <= 96,
              let value = String(data: bytes, encoding: .ascii) else {
            throw StagingError.unavailableBuild
        }
        let baseline = try Baseline(record: value)
        let trusted = try String(contentsOfFile: PrivilegedPaths.trustedClient, encoding: .utf8)
        let app = URL(fileURLWithPath: PrivilegedPaths.installedApp, isDirectory: true)
        var code: SecStaticCode?
        var signed: CFDictionary?
        guard trusted == baseline.cdhash + "\n",
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &signed) == errSecSuccess,
              let information = signed as? [String: Any],
              let hash = information[kSecCodeInfoUnique as String] as? Data,
              hash.map({ String(format: "%02x", $0) }).joined() == baseline.cdhash,
              let plistBytes = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: plistBytes, format: nil) as? [String: Any],
              plist["CFBundleVersion"] as? String == String(baseline.build),
              plist["CFBundleShortVersionString"] as? String == baseline.version else {
            throw StagingError.untrustedInstallation
        }
        return baseline
    }
}
