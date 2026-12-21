import Foundation
import Security

/// Keychain-backed storage for the Gemini Voice dictation API key.
/// Thin wrapper around `ProviderAPIKeyStore` preserving Voice compatibility.
public enum GeminiAPIKeyStore {
    public static let defaultServiceName = "com.devtype.gemini-api-key"
    public static let accountName = "GeminiAPIKey"

    public typealias ReadFailure = ProviderAPIKeyStore.ReadFailure
    public typealias ReadState = ProviderAPIKeyStore.ReadState

    typealias CopyMatching = ProviderAPIKeyStore.CopyMatching

    /// Saves the API key to the keychain
    public static func save(_ key: String, serviceName: String = defaultServiceName) throws {
        try ProviderAPIKeyStore.save(key, serviceName: serviceName, accountName: accountName)
    }

    /// Reads the API key without collapsing an absent item and an inaccessible Keychain into
    /// the same `nil`. Callers deciding provider readiness must use this typed state so a locked
    /// Keychain cannot silently switch the user's selected speech provider.
    public static func readState(serviceName: String = defaultServiceName) -> ReadState {
        ProviderAPIKeyStore.readState(serviceName: serviceName, accountName: accountName)
    }

    static func readState(
        serviceName: String = defaultServiceName,
        copyMatching: CopyMatching
    ) -> ReadState {
        ProviderAPIKeyStore.readState(
            serviceName: serviceName,
            accountName: accountName,
            copyMatching: copyMatching
        )
    }

    /// Compatibility accessor for the network adapter. UI/readiness code uses `readState()`.
    public static func load(serviceName: String = defaultServiceName) -> String? {
        ProviderAPIKeyStore.load(serviceName: serviceName, accountName: accountName)
    }

    /// Deletes the API key from the keychain
    public static func delete(serviceName: String = defaultServiceName) throws {
        try ProviderAPIKeyStore.delete(serviceName: serviceName, accountName: accountName)
    }

    /// Returns true if an API key is stored
    public static var hasKey: Bool {
        readState().hasKey
    }
}
