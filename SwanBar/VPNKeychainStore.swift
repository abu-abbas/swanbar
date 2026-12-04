//
//  VPNKeychainStore.swift
//  SwanBar
//

import Foundation
import Security

enum VPNSecretKind: String {
    case psk
    case xauthPassword = "xauth-password"
}

enum VPNKeychainError: Error {
    case unexpectedStatus(OSStatus)
}

/// Stores PSK / XAuth secrets in the user's login Keychain. Never written to disk in plaintext.
/// `nonisolated`: Security framework calls are thread-safe and this is called from the
/// non-main `StrongSwanController` actor, so it shouldn't inherit the module's default
/// main-actor isolation.
nonisolated enum VPNKeychainStore {
    private static let service = "com.swanbar.vpn"

    private static func account(_ profileID: String, _ kind: VPNSecretKind) -> String {
        "\(profileID).\(kind.rawValue)"
    }

    static func set(_ secret: String, for profileID: String, kind: VPNSecretKind) throws {
        let account = account(profileID, kind)
        let data = Data(secret.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributesToUpdate: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw VPNKeychainError.unexpectedStatus(addStatus) }
        } else if updateStatus != errSecSuccess {
            throw VPNKeychainError.unexpectedStatus(updateStatus)
        }
    }

    static func get(_ profileID: String, kind: VPNSecretKind) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(profileID, kind),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Removes the PSK and XAuth password stored for a profile. Secrets that were never
    /// saved don't count as an error.
    static func deleteSecrets(for profileID: String) throws {
        for kind in [VPNSecretKind.psk, .xauthPassword] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account(profileID, kind)
            ]
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw VPNKeychainError.unexpectedStatus(status)
            }
        }
    }

    static func hasSecrets(for profileID: String) -> Bool {
        get(profileID, kind: .psk) != nil && get(profileID, kind: .xauthPassword) != nil
    }
}
