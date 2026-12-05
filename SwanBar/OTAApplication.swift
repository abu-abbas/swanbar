import Foundation
import Security

public nonisolated enum OTAApplication {
    public enum ValidationError: Error, Equatable { case metadata, architecture, codeSignature }

    /// Validate the sealed application in the private directory produced by OTAArchive.
    public static func validate(at app: URL, release: OTARelease) throws {
        let contents = app.appendingPathComponent("Contents")
        let data = try Data(contentsOf: contents.appendingPathComponent("Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard app.lastPathComponent == "SwanBar.app",
              plist?["CFBundleIdentifier"] as? String == release.bundleIdentifier,
              plist?["CFBundleShortVersionString"] as? String == release.version,
              plist?["CFBundleVersion"] as? String == String(release.build),
              plist?["CFBundleExecutable"] as? String == "SwanBar",
              let minimum = plist?["LSMinimumSystemVersion"] as? String,
              normalizeMinimumOS(minimum) == release.minimumMacOS else {
            throw ValidationError.metadata
        }
        let executable = try FileHandle(forReadingFrom: contents.appendingPathComponent("MacOS/SwanBar"))
        defer { try? executable.close() }
        // Only a thin arm64 Mach-O is currently emitted by the release build.
        let arm64Header = Data([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0x00, 0x00, 0x01])
        guard release.architecture == "arm64", try executable.read(upToCount: 8) == arm64Header else {
            throw ValidationError.architecture
        }

        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue:
                kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures), nil) == errSecSuccess else {
            throw ValidationError.codeSignature
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let information = info as? [String: Any],
              let flags = information[kSecCodeInfoFlags as String] as? NSNumber,
              flags.uint32Value & 0x10000 != 0 else { // CS_RUNTIME from the CodeDirectory
            throw ValidationError.codeSignature
        }
    }

    public static func normalizeMinimumOS(_ minimum: String) -> String {
        minimum.split(separator: ".").count == 2 ? minimum + ".0" : minimum
    }
}
