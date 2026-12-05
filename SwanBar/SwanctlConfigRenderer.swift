//
//  SwanctlConfigRenderer.swift
//  SwanBar
//

import Foundation

/// A profile value that can't be written safely into swanctl.conf.
public nonisolated enum SwanctlConfigError: Error, CustomStringConvertible, Equatable {
    case invalidField(field: String, reason: String)

    public var description: String {
        switch self {
        case .invalidField(let field, let reason):
            return "\(field): \(reason)"
        }
    }
}

/// Renders a swanctl.conf connection + secrets stanza for an IKEv1 Aggressive Mode,
/// PSK + XAuth profile (the FortiGate-style setup this app targets).
///
/// Every profile value is checked before it is written, because swanctl.conf is a
/// structured format: a stray newline, quote, `{` or `}` in a field could otherwise
/// close the current section and inject new connections or secrets.
/// - Plain tokens (connection name, gateway, proposals, traffic selectors) must match
///   a strict ASCII whitelist.
/// - Identities (XAuth username, local ID) are written as quoted strings with `\` and `"`
///   escaped; control characters are rejected.
/// - The PSK and XAuth password are written Base64-encoded with strongSwan's `0s` prefix,
///   so any value round-trips exactly and nothing in it is ever parsed as config.
public nonisolated enum SwanctlConfigRenderer {
    public static func render(profile: VPNProfile, psk: String, xauthPassword: String) throws -> String {
        let name = try token(profile.connectionName, field: "Connection name", extra: "_-")
        let gateway = try token(profile.gateway, field: "Remote Gateway", extra: ".:-")
        let username = try identity(profile.xauthUsername, field: "XAuth username")
        let trimmedLocalID = profile.localID.trimmingCharacters(in: .whitespaces)
        let localID = try trimmedLocalID.isEmpty ? username : identity(trimmedLocalID, field: "Local ID")
        let ikeProposals = try tokenList(profile.ikeProposals, field: "Phase 1 proposals", extra: "_-")
        let espProposals = try tokenList(profile.espProposals, field: "Phase 2 proposals", extra: "_-")
        if !profile.allowLegacyAlgorithms {
            try rejectLegacy(profile.ikeProposals, field: "Phase 1 proposals")
            try rejectLegacy(profile.espProposals, field: "Phase 2 proposals")
        }
        let remoteTS = try tokenList(profile.remoteTrafficSelectors, field: "Remote subnets", extra: ".:/[]_-")
        let ikeLifetime = try lifetime(profile.ikeLifetimeSeconds, field: "Phase 1 key life")
        let childLifetime = try lifetime(profile.childLifetimeSeconds, field: "Phase 2 key life")
        let encodedPSK = try secret(psk, field: "Pre-shared key")
        let encodedPassword = try secret(xauthPassword, field: "XAuth password")

        var lines: [String] = []
        lines.append("connections {")
        lines.append("    \(name) {")
        lines.append("        version = 1")
        lines.append("        aggressive = yes")
        lines.append("        proposals = \(ikeProposals)")
        lines.append("        rekey_time = \(ikeLifetime)s")
        lines.append("        remote_addrs = \(gateway)")
        lines.append("        vips = 0.0.0.0")
        // `encap` is a connection-level option, not a CHILD_SA one.
        if profile.forceUDPEncapsulation {
            lines.append("        encap = yes")
        }
        lines.append("")
        lines.append("        local-1 {")
        lines.append("            auth = psk")
        lines.append("            id = \(localID)")
        lines.append("        }")
        lines.append("        local-2 {")
        lines.append("            auth = xauth")
        lines.append("            id = \(username)")
        lines.append("        }")
        lines.append("        remote-1 {")
        lines.append("            auth = psk")
        lines.append("        }")
        lines.append("")
        lines.append("        children {")
        lines.append("            net {")
        lines.append("                remote_ts = \(remoteTS)")
        lines.append("                esp_proposals = \(espProposals)")
        lines.append("                rekey_time = \(childLifetime)s")
        lines.append("                dpd_action = \(profile.deadPeerDetectionEnabled ? "restart" : "none")")
        lines.append("                start_action = none")
        lines.append("            }")
        lines.append("        }")
        lines.append("    }")
        lines.append("}")
        lines.append("")
        lines.append("secrets {")
        lines.append("    ike-\(name) {")
        lines.append("        id-1 = \(gateway)")
        lines.append("        secret = \(encodedPSK)")
        lines.append("    }")
        lines.append("    xauth-\(name) {")
        lines.append("        id-1 = \(username)")
        lines.append("        secret = \(encodedPassword)")
        lines.append("    }")
        lines.append("}")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Validation and encoding

    private static let asciiAlphanumerics = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"

    /// A bare value made only of ASCII letters, digits and `extra`. It may not start with `-`,
    /// since the connection name and gateway are also passed to `swanctl` and `ping` as arguments.
    private static func rejectLegacy(_ proposals: [String], field: String) throws {
        guard VPNProfile.containsLegacyAlgorithm(proposals) else { return }
        throw SwanctlConfigError.invalidField(
            field: field,
            reason: "uses legacy algorithms (3DES, MD5, SHA-1 or DH group 1, 2 or 5); turn on Allow legacy algorithms to use them"
        )
    }

    private static func token(_ value: String, field: String, extra: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw SwanctlConfigError.invalidField(field: field, reason: "can't be empty")
        }
        let allowed = Set((asciiAlphanumerics + extra).unicodeScalars)
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }), !trimmed.hasPrefix("-") else {
            let symbols = extra.map { String($0) }.joined(separator: " ")
            throw SwanctlConfigError.invalidField(
                field: field,
                reason: "\"\(trimmed)\" may only contain letters, digits and \(symbols), and can't start with -"
            )
        }
        return trimmed
    }

    private static func tokenList(_ values: [String], field: String, extra: String) throws -> String {
        let tokens = try values.map { try token($0, field: field, extra: extra) }
        guard !tokens.isEmpty else {
            throw SwanctlConfigError.invalidField(field: field, reason: "needs at least one entry")
        }
        return tokens.joined(separator: ", ")
    }

    /// An IKE/XAuth identity as a quoted swanctl.conf string.
    private static func identity(_ value: String, field: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw SwanctlConfigError.invalidField(field: field, reason: "can't be empty")
        }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw SwanctlConfigError.invalidField(field: field, reason: "can't contain line breaks or control characters")
        }
        let escaped = trimmed
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// strongSwan reads a shared secret as Base64 when it starts with `0s`.
    private static func secret(_ value: String, field: String) throws -> String {
        guard !value.isEmpty else {
            throw SwanctlConfigError.invalidField(field: field, reason: "isn't set")
        }
        return "0s" + Data(value.utf8).base64EncodedString()
    }

    private static func lifetime(_ seconds: Int, field: String) throws -> Int {
        guard seconds > 0 else {
            throw SwanctlConfigError.invalidField(field: field, reason: "must be more than 0 seconds")
        }
        return seconds
    }
}
