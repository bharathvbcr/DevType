import AppKit
import ExpanderEngine

/// The outside world the cloud API key section talks to, gathered so tests can drive every
/// verdict without a Keychain, a network, or a browser.
struct CloudAPIKeyAccess {
    var readState: (CloudAIProvider) -> ProviderAPIKeyStore.ReadState
    var save: (String, CloudAIProvider) throws -> Void
    var delete: (CloudAIProvider) throws -> Void
    var validate: (String, CloudAIProvider) async -> APIKeyValidationResult
    /// The Gemini key saved for Voice, which is a separate Keychain item.
    var readVoiceGeminiState: () -> ProviderAPIKeyStore.ReadState
    var openURL: (URL) -> Void

    static let live = CloudAPIKeyAccess(
        readState: { provider in
            ProviderAPIKeyStore.readState(
                serviceName: provider.keychainServiceName,
                accountName: provider.keychainAccountName
            )
        },
        save: { key, provider in
            try ProviderAPIKeyStore.save(
                key,
                serviceName: provider.keychainServiceName,
                accountName: provider.keychainAccountName
            )
        },
        delete: { provider in
            try ProviderAPIKeyStore.delete(
                serviceName: provider.keychainServiceName,
                accountName: provider.keychainAccountName
            )
        },
        validate: { key, provider in
            await CloudHTTPTransformBackend.shared.validateAPIKeyDetailed(key, for: provider)
        },
        readVoiceGeminiState: { GeminiAPIKeyStore.readState() },
        openURL: { _ = NSWorkspace.shared.open($0) }
    )
}

/// What the key buttons do for a given draft and stored credential.
struct CloudAPIKeyControls: Equatable {
    enum PrimaryAction: Equatable {
        /// Check the typed key, then save it.
        case saveDraft
        /// Check the stored key. Never writes.
        case testStored
        case unavailable
    }

    let primaryAction: PrimaryAction
    let canDelete: Bool

    static func resolve(hasDraft: Bool, credential: GeminiCredentialDisplayState) -> Self {
        let action: PrimaryAction
        if hasDraft {
            action = .saveDraft
        } else {
            action = credential == .configured ? .testStored : .unavailable
        }
        return CloudAPIKeyControls(primaryAction: action, canDelete: credential != .missing)
    }

    var primaryTitleKey: String {
        primaryAction == .testStored
            ? "prefs.ai.cloud.key.testSaved"
            : "prefs.voice.gemini.saveValidate"
    }
}

/// Localized verdict for a cloud key check. Every key takes the provider's display name, and none
/// carries the provider's own response text.
///
/// Separate from Voice's `GeminiValidationDisplayState`, whose wording names Gemini and assumes a
/// valid result was saved, which is not true of a test-only check.
struct CloudAPIKeyVerdict: Equatable {
    enum Purpose: Equatable { case saveDraft, testStored }

    let localizationKey: String
    let isSuccess: Bool

    static func resolve(_ result: APIKeyValidationResult, purpose: Purpose) -> Self {
        let suffix: String
        switch result {
        case .valid: suffix = "valid"
        case .invalidKey: suffix = "invalid"
        case .rateLimited: suffix = "rateLimited"
        case .quotaExhausted: suffix = "quotaExhausted"
        case .networkError: suffix = "networkError"
        }
        let family = purpose == .saveDraft ? "saveResult" : "testResult"
        return CloudAPIKeyVerdict(
            localizationKey: "prefs.ai.cloud.key.\(family).\(suffix)",
            isSuccess: result.isValid
        )
    }

    var tint: NSColor { isSuccess ? DevTypeTheme.statusGreen : DevTypeTheme.statusOrange }
}
