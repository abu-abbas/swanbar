import Darwin
import Foundation

public nonisolated enum OTAPrivilegedStaging {
    public enum StagingError: Error { case untrustedInstallation, unavailableBuild, quarantine }

    /// Owns staging for the duration of the privileged transaction. Every remote
    /// input is verified independently and the action is scoped to the validated app.
    public static func withVerifiedApplication<T>(
        manifest: Data, signature: Data, archive: FileHandle,
        action: (OTARelease, URL) throws -> T
    ) throws -> T {
        let installedBuild = try readInstalledBuild()
        let installedVersion = try readBaseline("installed-version", limit: 32)
        let state = OTAInstallState.system
        guard try state.pending() == nil else { throw OTAInstallState.JournalError.inProgress }
        let release = try OTARelease.authenticate(
            manifest, signature: signature, key: OTAReleaseTrust.productionKey(),
            buildFloor: state.floor(installedBuild: installedBuild), installedVersion: installedVersion, architecture: "arm64",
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
        // The archive format intentionally carries no xattrs. Mark the downloaded
        // replacement here so installation does not remove Gatekeeper's protection.
        let timestamp = String(Int(Date().timeIntervalSince1970), radix: 16)
        let quarantine = Data("0083;\(timestamp);SwanBar;".utf8)
        let marked = quarantine.withUnsafeBytes {
            setxattr(app.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        guard marked == 0 else { throw StagingError.quarantine }
        return try action(release, app)
    }

    public static func readInstalledBuild() throws -> UInt64 {
        let value = try readBaseline("installed-build", limit: 19)
        guard let build = UInt64(value), build > 0 else { throw StagingError.unavailableBuild }
        return build
    }

    private static func readBaseline(_ name: String, limit: Int) throws -> String {
        guard geteuid() == 0,
              [PrivilegedPaths.root, PrivilegedPaths.config, PrivilegedPaths.updates]
                .allSatisfy({ InstallationVerifier.problems(atFile: $0).isEmpty }) else {
            throw StagingError.untrustedInstallation
        }
        let path = "\(PrivilegedPaths.config)/\(name)"
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw StagingError.unavailableBuild }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var information = stat()
        guard fstat(descriptor, &information) == 0, information.st_mode & S_IFMT == S_IFREG,
              information.st_uid == 0, information.st_mode & 0o7777 == 0o600,
              information.st_nlink == 1,
              let bytes = try file.read(upToCount: limit + 1), bytes.count <= limit,
              let value = String(data: bytes, encoding: .ascii), value.hasSuffix("\n") else {
            throw StagingError.unavailableBuild
        }
        return String(value.dropLast())
    }
}
