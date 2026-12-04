//
//  VPNProfileStore.swift
//  SwanBar
//

import Foundation

/// Persists VPNProfiles (plural, for multi-profile support) as JSON in Application Support.
enum VPNProfileStore {
    struct Loaded {
        var profiles: [VPNProfile]
        var activeProfileID: String
    }

    private struct StoredData: Codable {
        var profiles: [VPNProfile]
        var activeProfileID: String
    }

    private static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwanBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var fileURL: URL { directory.appendingPathComponent("profiles.json") }
    /// Single-profile format from before multi-profile support — read once for migration.
    private static var legacyFileURL: URL { directory.appendingPathComponent("profile.json") }

    static func load() -> Loaded {
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode(StoredData.self, from: data),
           !stored.profiles.isEmpty {
            return Loaded(profiles: stored.profiles, activeProfileID: stored.activeProfileID)
        }
        if let data = try? Data(contentsOf: legacyFileURL),
           let legacyProfile = try? JSONDecoder().decode(VPNProfile.self, from: data) {
            return Loaded(profiles: [legacyProfile], activeProfileID: legacyProfile.id)
        }
        return Loaded(profiles: [.default], activeProfileID: VPNProfile.default.id)
    }

    static func save(profiles: [VPNProfile], activeProfileID: String) throws {
        let stored = StoredData(profiles: profiles, activeProfileID: activeProfileID)
        let data = try JSONEncoder().encode(stored)
        try data.write(to: fileURL, options: .atomic)
    }
}
