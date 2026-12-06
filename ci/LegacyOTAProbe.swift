// Compiled into the pinned v1.2.2 app only in lifecycle CI, never shipped.
// Drive the real legacy staging and privileged installer, then exit on
// success exactly as that version's Install and Relaunch task did.
import AppKit
import Foundation

@MainActor
enum LegacyOTAProbe {
    static func start() {
        guard let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--ota-ci-request=") }) else { return }
        let path = String(argument.dropFirst("--ota-ci-request=".count))
        DispatchQueue.main.async {
            Task {
                let directory = URL(fileURLWithPath: path, isDirectory: true)
                try? Data(String(ProcessInfo.processInfo.processIdentifier).utf8)
                    .write(to: directory.appendingPathComponent("legacy-pid"), options: .atomic)
                let result = await Task.detached {
                    Result {
                        let manifest = try Data(contentsOf: directory.appendingPathComponent("manifest"))
                        let signature = try Data(contentsOf: directory.appendingPathComponent("signature"))
                        let release = try OTARelease.authenticate(
                            manifest, signature: signature, key: OTAReleaseTrust.productionKey(),
                            buildFloor: 100, installedVersion: "1.2.2", architecture: "arm64",
                            osVersion: ProcessInfo.processInfo.operatingSystemVersion
                        )
                        let archive = try FileHandle(forReadingFrom: directory.appendingPathComponent("archive"))
                        defer { try? archive.close() }
                        let snapshot = try release.verifiedArtifact(copying: archive)
                        defer { try? snapshot.close() }
                        try EngineSetup.installUpdate(.init(release: release, manifest: manifest, signature: signature),
                                                      snapshot: snapshot)
                    }
                }.value
                switch result {
                case .success:
                    try? Data("committed".utf8).write(to: directory.appendingPathComponent("legacy-result"), options: .atomic)
                    NSApp.terminate(nil)
                case .failure(let error):
                    let message = (error as? EngineSetup.InstallError)?.details ?? String(describing: error)
                    try? Data(message.utf8).write(to: directory.appendingPathComponent("legacy-result"), options: .atomic)
                    NSApp.terminate(nil)
                }
            }
        }
    }
}
