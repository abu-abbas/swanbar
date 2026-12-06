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

enum VPNKeychainError: Error, CustomStringConvertible {
    case unexpectedStatus(OSStatus)
    case inaccessible
    case invalidData

    /// Only credential-read errors belong in the dedicated connection message.
    /// A missing item returns nil and is handled separately by the controller.
    static func connectionMessage(for error: Error) -> String? {
        (error as? VPNKeychainError)?.description
    }

    var description: String {
        switch self {
        case .unexpectedStatus(let code): return "Keychain operation failed (status \(code))."
        case .inaccessible: return "SwanBar could not access the saved VPN credentials. Unlock the login Keychain and allow access for SwanBar if macOS asks."
        case .invalidData: return "A saved VPN credential could not be read."
        }
    }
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

    static func get(_ profileID: String, kind: VPNSecretKind) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(profileID, kind),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return try decodeRead(status: status, data: result as? Data)
    }

    static func decodeRead(status: OSStatus, data: Data?) throws -> String? {
        switch status {
        case errSecItemNotFound: return nil
        case errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled: throw VPNKeychainError.inaccessible
        case errSecSuccess:
            guard let data, let value = String(data: data, encoding: .utf8) else { throw VPNKeychainError.invalidData }
            return value
        default: throw VPNKeychainError.unexpectedStatus(status)
        }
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

}
