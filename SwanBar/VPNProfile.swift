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
struct VPNProfile: Codable, Identifiable, Equatable {
    var id: String
    var displayName: String
    /// Name used for the swanctl connection section and CLI --ike/--child filters.
    var connectionName: String
    var gateway: String
    /// XAuth username (local-2 `id`), also used as the Phase 1 local ID when `localID` is blank.
    var xauthUsername: String
    /// Optional Phase 1 local ID (local-1 `id`). Blank matches FortiClient's "Optional" default
    /// and omits the field, letting strongSwan derive an identity instead.
    var localID: String
    var remoteTrafficSelectors: [String]
    /// Phase 1 proposals, e.g. "aes128-sha256-modp2048" — one entry per FortiClient
    /// Encryption/Authentication row, DH group baked in as the modp suffix.
    var ikeProposals: [String]
    /// Phase 2 (ESP) proposals — DH group suffix only present when PFS is enabled.
    var espProposals: [String]
    var ikeLifetimeSeconds: Int
    var childLifetimeSeconds: Int
    var deadPeerDetectionEnabled: Bool
    var forceUDPEncapsulation: Bool
    /// Optional internal-only hostname (e.g. an intranet domain) resolved after connecting,
    /// as a concrete signal of whether internal network access is actually working.
    var internalTestHostname: String
    /// Domains resolved via the VPN's pushed DNS servers (split DNS through `/etc/resolver`),
    /// e.g. "intranet.example.com". Everything else keeps using the local network's DNS.
    var splitDNSDomains: [String]

    static let `default` = VPNProfile(
        id: "default",
        displayName: "My VPN",
        connectionName: "swanbar",
        gateway: "203.0.113.1",
        xauthUsername: "",
        localID: "",
        remoteTrafficSelectors: ["0.0.0.0/0"],
        ikeProposals: ["aes128-sha256-modp2048", "aes256-sha256-modp2048"],
        espProposals: ["aes128-sha1-modp2048", "aes256-sha256-modp2048"],
        ikeLifetimeSeconds: 86400,
        childLifetimeSeconds: 43200,
        deadPeerDetectionEnabled: true,
        forceUDPEncapsulation: true,
        internalTestHostname: "",
        splitDNSDomains: []
    )
}

extension VPNProfile {
    private enum CodingKeys: String, CodingKey {
        case id, displayName, connectionName, gateway, xauthUsername, localID
        case remoteTrafficSelectors, ikeProposals, espProposals
        case ikeLifetimeSeconds, childLifetimeSeconds, deadPeerDetectionEnabled
        case forceUDPEncapsulation, internalTestHostname, splitDNSDomains
    }

    /// Fields added after a profile was first saved decode with defaults, so older
    /// `profiles.json` files keep loading instead of silently resetting to `.default`.
    init(from decoder: Decoder) throws {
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
        espProposals = try container.decodeIfPresent([String].self, forKey: .espProposals) ?? fallback.espProposals
        ikeLifetimeSeconds = try container.decodeIfPresent(Int.self, forKey: .ikeLifetimeSeconds) ?? fallback.ikeLifetimeSeconds
        childLifetimeSeconds = try container.decodeIfPresent(Int.self, forKey: .childLifetimeSeconds) ?? fallback.childLifetimeSeconds
        deadPeerDetectionEnabled = try container.decodeIfPresent(Bool.self, forKey: .deadPeerDetectionEnabled) ?? fallback.deadPeerDetectionEnabled
        forceUDPEncapsulation = try container.decodeIfPresent(Bool.self, forKey: .forceUDPEncapsulation) ?? fallback.forceUDPEncapsulation
        internalTestHostname = try container.decodeIfPresent(String.self, forKey: .internalTestHostname) ?? fallback.internalTestHostname
        splitDNSDomains = try container.decodeIfPresent([String].self, forKey: .splitDNSDomains) ?? fallback.splitDNSDomains
    }
}
