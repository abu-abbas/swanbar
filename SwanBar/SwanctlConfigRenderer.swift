//
//  SwanctlConfigRenderer.swift
//  SwanBar
//

import Foundation

/// Renders a swanctl.conf connection + secrets stanza for an IKEv1 Aggressive Mode,
/// PSK + XAuth profile (the FortiGate-style setup this app targets).
nonisolated enum SwanctlConfigRenderer {
    static func render(profile: VPNProfile, psk: String, xauthPassword: String) -> String {
        let localID = profile.localID.isEmpty ? profile.xauthUsername : profile.localID
        let name = profile.connectionName

        var lines: [String] = []
        lines.append("connections {")
        lines.append("    \(name) {")
        lines.append("        version = 1")
        lines.append("        aggressive = yes")
        lines.append("        proposals = \(profile.ikeProposals.joined(separator: ", "))")
        lines.append("        rekey_time = \(profile.ikeLifetimeSeconds)s")
        lines.append("        remote_addrs = \(profile.gateway)")
        lines.append("        vips = 0.0.0.0")
        // `encap` is a connection-level option, not a CHILD_SA one.
        if profile.forceUDPEncapsulation {
            lines.append("        encap = yes")
        }
        lines.append("")
        lines.append("        local-1 {")
        lines.append("            auth = psk")
        if !localID.isEmpty {
            lines.append("            id = \(localID)")
        }
        lines.append("        }")
        lines.append("        local-2 {")
        lines.append("            auth = xauth")
        lines.append("            id = \(profile.xauthUsername)")
        lines.append("        }")
        lines.append("        remote-1 {")
        lines.append("            auth = psk")
        lines.append("        }")
        lines.append("")
        lines.append("        children {")
        lines.append("            net {")
        lines.append("                remote_ts = \(profile.remoteTrafficSelectors.joined(separator: ", "))")
        lines.append("                esp_proposals = \(profile.espProposals.joined(separator: ", "))")
        lines.append("                rekey_time = \(profile.childLifetimeSeconds)s")
        lines.append("                dpd_action = \(profile.deadPeerDetectionEnabled ? "restart" : "none")")
        lines.append("                start_action = none")
        lines.append("            }")
        lines.append("        }")
        lines.append("    }")
        lines.append("}")
        lines.append("")
        lines.append("secrets {")
        lines.append("    ike-\(name) {")
        lines.append("        id-1 = \(profile.gateway)")
        lines.append("        secret = \"\(psk)\"")
        lines.append("    }")
        lines.append("    xauth-\(name) {")
        lines.append("        id-1 = \(profile.xauthUsername)")
        lines.append("        secret = \"\(xauthPassword)\"")
        lines.append("    }")
        lines.append("}")
        return lines.joined(separator: "\n") + "\n"
    }
}
