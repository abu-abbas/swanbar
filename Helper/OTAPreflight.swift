import Darwin
import Foundation
import SwanBarCore

/// One-shot root preflight. Inherited descriptors carry the manifest, signature,
/// and archive, respectively. No caller-supplied filesystem paths are opened.
enum OTAPreflight {
    static func run() throws {
        guard geteuid() == 0 else { throw HelperFailure("OTA preflight requires root authorization.") }
        // Serialize with engine startup and the installer for the whole preflight.
        let lease = try EngineManager.acquireInstallationLock()
        defer { EngineManager.releaseInstallationLock(lease) }
        guard !EngineManager.isCharonRunning() else {
            throw HelperFailure("Disconnect the VPN before installing an update.")
        }
        let manifest = try readMetadata(3, limit: 65_536)
        let signature = try readMetadata(4, limit: 64)
        guard fcntl(5, F_GETFD) >= 0 else { throw HelperFailure("Missing OTA archive descriptor.") }
        let archive = FileHandle(fileDescriptor: 5, closeOnDealloc: false)
        try OTAPrivilegedStaging.withVerifiedApplication(
            manifest: manifest, signature: signature, archive: archive
        ) { release, _ in
            print("Verified SwanBar \(release.version) (build \(release.build))")
        }
    }

    private static func readMetadata(_ descriptor: Int32, limit: Int) throws -> Data {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...Int64(limit)).contains(Int64(info.st_size)) else {
            throw HelperFailure("Invalid OTA metadata descriptor or size.")
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try file.seek(toOffset: 0)
        guard let data = try file.read(upToCount: limit + 1), (1...limit).contains(data.count) else {
            throw HelperFailure("Invalid OTA metadata size.")
        }
        return data
    }
}
