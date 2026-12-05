//
//  ClientVerifier.swift
//  SwanBarHelper
//

import Foundation
import SwanBarCore

/// Decides which processes may talk to the helper. SwanBar is ad-hoc signed (no Developer
/// ID), so there's no team to pin. Instead the installer records the cdhash of the
/// SwanBar.app build it installed, and only a process running exactly that code (with its
/// bundle identifier) is accepted. The app is built with the hardened runtime, which is part
/// of what the cdhash covers, so code can't be injected into it with DYLD_* variables.
enum ClientVerifier {
    /// The code signing requirement for connections, or nil when there's no trustworthy
    /// record of the app (then every connection is refused).
    static func requirement() -> String? {
        guard InstallationVerifier.problems(atFile: PrivilegedPaths.trustedClient).isEmpty,
              InstallationVerifier.problems(atFile: PrivilegedPaths.config).isEmpty,
              let contents = try? String(contentsOfFile: PrivilegedPaths.trustedClient, encoding: .utf8) else {
            return nil
        }
        let cdhash = contents.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cdhash.range(of: #"^[0-9a-f]{40}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return "identifier \"\(PrivilegedPaths.appBundleIdentifier)\" and cdhash H\"\(cdhash)\""
    }
}

final class HelperListenerDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let requirement = ClientVerifier.requirement() else {
            NSLog("SwanBar helper: refusing connection, no trusted client recorded")
            return false
        }
        // Checked by the system against the caller's audit token for every message, so a
        // process can't pass the check and then exec something else.
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = SwanBarHelperInterface.make()
        connection.exportedObject = HelperService.shared
        HelperService.shared.clientConnected()
        connection.invalidationHandler = { HelperService.shared.clientDisconnected() }
        connection.resume()
        return true
    }
}
