//
//  VPNProfile.swift
//  SwanBar
//

import Foundation

/// Non-secret connection parameters for an IKEv1 Aggressive Mode + PSK/XAuth profile.
/// Field shape mirrors FortiClient's own "Advanced Settings" (IKE/ESP proposal lists,
/// lifetimes, DPD, NAT traversal) so a profile can be built to match any FortiGate's
/// exact negotiated settings instead of guessing. PSK and XAuth password are never
/// stored here — see `VPNKeychainStore`.
public struct VPNProfile: Codable, Identifiable, Equatable {
    public var id: String
    public var displayName: String
    /// Name used for the swanctl connection section and CLI --ike/--child filters.
    public var connectionName: String
    public var gateway: String
    /// XAuth username (local-2 `id`), also used as the Phase 1 local ID when `localID` is blank.
    public var xauthUsername: String
    /// Optional Phase 1 local ID (local-1 `id`). Blank matches FortiClient's "Optional" default
    /// and omits the field, letting strongSwan derive an identity instead.
    public var localID: String
    public var remoteTrafficSelectors: [String]
    /// Phase 1 proposals, e.g. "aes128-sha256-modp2048" — one entry per FortiClient
    /// Encryption/Authentication row, DH group baked in as the modp suffix.
    public var ikeProposals: [String]
    /// Phase 2 (ESP) proposals — DH group suffix only present when PFS is enabled.
    public var espProposals: [String]
    public var ikeLifetimeSeconds: Int
    public var childLifetimeSeconds: Int
    public var deadPeerDetectionEnabled: Bool
    public var forceUDPEncapsulation: Bool
    /// Optional internal-only hostname (e.g. an intranet domain) resolved after connecting,
    /// as a concrete signal of whether internal network access is actually working.
    public var internalTestHostname: String
    /// Domains resolved via the VPN's pushed DNS servers (split DNS through `/etc/resolver`),
    /// e.g. "intranet.example.com". Everything else keeps using the local network's DNS.
    public var splitDNSDomains: [String]
    /// Lets the proposals use algorithms that are only there for old gateways (see
    /// `legacyAlgorithmKeywords`). Off for new profiles; the renderer refuses legacy
    /// algorithms unless this is on.
    public var allowLegacyAlgorithms: Bool

    /// strongSwan proposal keywords for algorithms considered too weak for new setups:
    /// 3DES, MD5, SHA-1 and the 768/1024/1536-bit MODP groups (DH 1, 2 and 5).
    nonisolated static let legacyAlgorithmKeywords: Set<String> = ["3des", "md5", "sha1", "modp768", "modp1024", "modp1536"]

    /// Whether any IKE or ESP proposal uses a legacy algorithm.
    public var usesLegacyAlgorithms: Bool {
        Self.containsLegacyAlgorithm(ikeProposals) || Self.containsLegacyAlgorithm(espProposals)
    }

    nonisolated static func containsLegacyAlgorithm(_ proposals: [String]) -> Bool {
        proposals.contains { proposal in
            proposal.lowercased().split(separator: "-").contains { legacyAlgorithmKeywords.contains(String($0)) }
        }
    }

    static let `default` = VPNProfile(
        id: "default",
        displayName: "My VPN",
        connectionName: "swanbar",
        gateway: "203.0.113.1",
        xauthUsername: "",
        localID: "",
        remoteTrafficSelectors: ["0.0.0.0/0"],
        ikeProposals: ["aes128-sha256-modp2048", "aes256-sha256-modp2048"],
        espProposals: ["aes128-sha256-modp2048", "aes256-sha256-modp2048"],
        ikeLifetimeSeconds: 86400,
        childLifetimeSeconds: 43200,
        deadPeerDetectionEnabled: true,
        forceUDPEncapsulation: true,
        internalTestHostname: "",
        splitDNSDomains: [],
        allowLegacyAlgorithms: false
    )

    /// ESP proposals that profiles saved before `espProposals` existed were connecting with.
    /// Kept so such a profile keeps negotiating exactly what it did before.
    fileprivate static let espProposalsBeforeField = ["aes128-sha1-modp2048", "aes256-sha256-modp2048"]
}

extension VPNProfile {
    private enum CodingKeys: String, CodingKey {
        case id, displayName, connectionName, gateway, xauthUsername, localID
        case remoteTrafficSelectors, ikeProposals, espProposals
        case ikeLifetimeSeconds, childLifetimeSeconds, deadPeerDetectionEnabled
        case forceUDPEncapsulation, internalTestHostname, splitDNSDomains
        case allowLegacyAlgorithms
    }

    /// Fields added after a profile was first saved decode with defaults, so older
    /// `profiles.json` files keep loading instead of silently resetting to `.default`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = VPNProfile.default
        id = try container.decode(String.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        connectionName = try container.decode(String.self, forKey: .connectionName)
        gateway = try container.decode(String.self, forKey: .gateway)
        xauthUsername = try container.decode(String.self, forKey: .xauthUsername)
        localID = try container.decodeIfPresent(String.self, forKey: .localID) ?? fallback.localID
        remoteTrafficSelectors = try container.decodeIfPresent([String].self, forKey: .remoteTrafficSelectors) ?? fallback.remoteTrafficSelectors
        ikeProposals = try container.decodeIfPresent([String].self, forKey: .ikeProposals) ?? fallback.ikeProposals
        espProposals = try container.decodeIfPresent([String].self, forKey: .espProposals) ?? VPNProfile.espProposalsBeforeField
        ikeLifetimeSeconds = try container.decodeIfPresent(Int.self, forKey: .ikeLifetimeSeconds) ?? fallback.ikeLifetimeSeconds
        childLifetimeSeconds = try container.decodeIfPresent(Int.self, forKey: .childLifetimeSeconds) ?? fallback.childLifetimeSeconds
        deadPeerDetectionEnabled = try container.decodeIfPresent(Bool.self, forKey: .deadPeerDetectionEnabled) ?? fallback.deadPeerDetectionEnabled
        forceUDPEncapsulation = try container.decodeIfPresent(Bool.self, forKey: .forceUDPEncapsulation) ?? fallback.forceUDPEncapsulation
        internalTestHostname = try container.decodeIfPresent(String.self, forKey: .internalTestHostname) ?? fallback.internalTestHostname
        splitDNSDomains = try container.decodeIfPresent([String].self, forKey: .splitDNSDomains) ?? fallback.splitDNSDomains
        // Profiles saved before this setting existed keep working: legacy algorithms they
        // already use stay allowed.
        allowLegacyAlgorithms = try container.decodeIfPresent(Bool.self, forKey: .allowLegacyAlgorithms)
            ?? (Self.containsLegacyAlgorithm(ikeProposals) || Self.containsLegacyAlgorithm(espProposals))
    }
}
