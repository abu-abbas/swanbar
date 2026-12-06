// CI-only executable. The release payload is verified with the isolated test
// pin. Only the transport origin is substituted with the exact loopback URL.
import Foundation

@main
struct OTAFixtureDownload {
    static func main() async throws {
        guard CommandLine.arguments.count == 3,
              let url = URL(string: CommandLine.arguments[1]), url.host == "127.0.0.1",
              url.scheme == "http" else { throw CocoaError(.fileReadUnsupportedScheme) }
        let request = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let manifest = try Data(contentsOf: request.appendingPathComponent("manifest"))
        let signature = try Data(contentsOf: request.appendingPathComponent("signature"))
        let release = try OTARelease.authenticate(
            manifest, signature: signature, key: OTAReleaseTrust.productionKey(), buildFloor: 100,
            installedVersion: "1.0.0", architecture: "arm64", osVersion: ProcessInfo.processInfo.operatingSystemVersion
        )
        let snapshot = try await OTADownload.artifact(release, from: url, allows: { $0 == url })
        defer { try? snapshot.close() }
        let archive = request.appendingPathComponent("archive")
        guard FileManager.default.createFile(atPath: archive.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: archive)
        defer { try? output.close() }
        while let block = try snapshot.read(upToCount: 65_536), !block.isEmpty {
            try output.write(contentsOf: block)
        }
        print("Downloaded, authenticated and staged OTA fixture through the application downloader")
    }
}
