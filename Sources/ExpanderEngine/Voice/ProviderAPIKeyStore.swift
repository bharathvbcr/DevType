import Foundation
import Security

/// Keychain-backed API key storage keyed by provider service name and account name.
///
/// Preserves typed `ReadState` (`.available`, `.missing`, `.unavailable`) so a locked or
/// temporarily unreadable Keychain is never conflated with an absent API key and never
/// silently switches providers or falls back to local servers.
public enum ProviderAPIKeyStore {
    public static let defaultAccountName = "ProviderAPIKey"

    public enum ReadFailure: Equatable, Sendable {
        case keychainStatus(OSStatus)
        case invalidData
    }

    public enum ReadState: Equatable, Sendable {
        case available(String)
        case missing
        case unavailable(ReadFailure)

        public var hasKey: Bool {
            if case .available(let key) = self {
                return !key.isEmpty
            }
            return false
        }
    }

    /// The Keychain service to use for `serviceName`. Tests get their own, so a test run can never
    /// read, replace or delete the user's real API key (see `SupportDirectory.isTestHost`).
    static func keychainService(
        _ serviceName: String,
        isTestHost: Bool = SupportDirectory.isTestHost
    ) -> String {
        isTestHost ? "\(serviceName).xctest" : serviceName
    }

    typealias CopyMatching = (
        CFDictionary,
        UnsafeMutablePointer<CFTypeRef?>?
    ) -> OSStatus

    /// Saves or updates an API key in the macOS Keychain for the given service and account.
    public static func save(
        _ key: String,
        serviceName: String,
        accountName: String = defaultAccountName
    ) throws {
        guard let keyData = key.data(using: .utf8) else {
            throw NSError(
                domain: "ProviderAPIKeyStore",
                code: Int(errSecParam),
                userInfo: [NSLocalizedDescriptionKey: "Failed to encode API key as UTF-8"]
            )
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService(serviceName),
            kSecAttrAccount as String: accountName
        ]

        var status = SecItemCopyMatching(query as CFDictionary, nil)

        if status == errSecSuccess {
            let attributesToUpdate: [String: Any] = [
                kSecValueData as String: keyData
            ]
            status = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
            if status != errSecSuccess {
                throw NSError(
                    domain: "ProviderAPIKeyStore",
                    code: Int(status),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to update API key"]
                )
            }
        } else if status == errSecItemNotFound {
            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: keychainService(serviceName),
                kSecAttrAccount as String: accountName,
                kSecValueData as String: keyData,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
            ]
            status = SecItemAdd(addQuery as CFDictionary, nil)
            if status != errSecSuccess {
                throw NSError(
                    domain: "ProviderAPIKeyStore",
                    code: Int(status),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to save API key"]
                )
            }
        } else {
            throw NSError(
                domain: "ProviderAPIKeyStore",
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Failed to check existing API key"]
            )
        }
    }

    /// Reads the API key without collapsing an absent item and an inaccessible Keychain into
    /// the same `nil`.
    public static func readState(
        serviceName: String,
        accountName: String = defaultAccountName
    ) -> ReadState {
        readState(
            serviceName: keychainService(serviceName),
            accountName: accountName,
            copyMatching: SecItemCopyMatching
        )
    }

    static func readState(
        serviceName: String,
        accountName: String = defaultAccountName,
        copyMatching: CopyMatching
    ) -> ReadState {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: accountName,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var dataTypeRef: CFTypeRef?
        let status = copyMatching(query as CFDictionary, &dataTypeRef)

        if status == errSecItemNotFound {
            return .missing
        }
        guard status == errSecSuccess else {
            return .unavailable(.keychainStatus(status))
        }
        guard let data = dataTypeRef as? Data,
              let key = String(data: data, encoding: .utf8) else {
            return .unavailable(.invalidData)
        }
        return .available(key)
    }

    /// Convenience accessor returning the stored key only when `.available`.
    public static func load(
        serviceName: String,
        accountName: String = defaultAccountName
    ) -> String? {
        guard case .available(let key) = readState(
            serviceName: serviceName,
            accountName: accountName
        ) else {
            return nil
        }
        return key
    }

    /// Deletes the API key for the given service and account from the macOS Keychain.
    public static func delete(
        serviceName: String,
        accountName: String = defaultAccountName
    ) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService(serviceName),
            kSecAttrAccount as String: accountName
        ]

        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw NSError(
                domain: "ProviderAPIKeyStore",
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Failed to delete API key"]
            )
        }
    }

    /// Returns `true` when a non-empty API key is readable for the given service and account.
    public static func hasKey(
        serviceName: String,
        accountName: String = defaultAccountName
    ) -> Bool {
        readState(serviceName: serviceName, accountName: accountName).hasKey
    }
}
