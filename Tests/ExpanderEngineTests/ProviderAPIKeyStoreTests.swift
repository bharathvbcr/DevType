import Foundation
import Security
import XCTest
@testable import ExpanderEngine

final class ProviderAPIKeyStoreTests: XCTestCase {
    func testProviderAPIKeyStorePreservesTypedReadStates() {
        let missing = ProviderAPIKeyStore.readState(
            serviceName: CloudAIProvider.openai.keychainServiceName,
            accountName: CloudAIProvider.openai.keychainAccountName,
            copyMatching: { _, _ in errSecItemNotFound }
        )
        let locked = ProviderAPIKeyStore.readState(
            serviceName: CloudAIProvider.anthropic.keychainServiceName,
            accountName: CloudAIProvider.anthropic.keychainAccountName,
            copyMatching: { _, _ in errSecInteractionNotAllowed }
        )
        let valid = ProviderAPIKeyStore.readState(
            serviceName: CloudAIProvider.openrouter.keychainServiceName,
            accountName: CloudAIProvider.openrouter.keychainAccountName,
            copyMatching: { _, output in
                output?.pointee = Data("sk-or-test-key".utf8) as CFData
                return errSecSuccess
            }
        )
        let invalidUTF8 = ProviderAPIKeyStore.readState(
            serviceName: CloudAIProvider.gemini.keychainServiceName,
            accountName: CloudAIProvider.gemini.keychainAccountName,
            copyMatching: { _, output in
                output?.pointee = Data([0xFF, 0xFE]) as CFData
                return errSecSuccess
            }
        )

        XCTAssertEqual(missing, .missing)
        XCTAssertFalse(missing.hasKey)
        XCTAssertEqual(locked, .unavailable(.keychainStatus(errSecInteractionNotAllowed)))
        XCTAssertFalse(locked.hasKey)
        XCTAssertEqual(valid, .available("sk-or-test-key"))
        XCTAssertTrue(valid.hasKey)
        XCTAssertEqual(invalidUTF8, .unavailable(.invalidData))
        XCTAssertFalse(invalidUTF8.hasKey)
        XCTAssertFalse(ProviderAPIKeyStore.ReadState.available("").hasKey)
    }

    func testGeminiAPIKeyStoreRemainsBackwardCompatibleForVoice() {
        var capturedService: String?
        var capturedAccount: String?
        let state = GeminiAPIKeyStore.readState { query, output in
            let dict = query as NSDictionary
            capturedService = dict[kSecAttrService as String] as? String
            capturedAccount = dict[kSecAttrAccount as String] as? String
            output?.pointee = Data("AIza-voice-key".utf8) as CFData
            return errSecSuccess
        }

        XCTAssertEqual(capturedService, GeminiAPIKeyStore.defaultServiceName)
        XCTAssertEqual(capturedAccount, GeminiAPIKeyStore.accountName)
        XCTAssertEqual(state, .available("AIza-voice-key"))
    }

    func testCloudProvidersUseDistinctKeychainServiceNames() {
        let services = CloudAIProvider.allCases.map(\.keychainServiceName)
        XCTAssertEqual(Set(services).count, CloudAIProvider.allCases.count)
        XCTAssertFalse(services.contains(GeminiAPIKeyStore.defaultServiceName))
    }
}
