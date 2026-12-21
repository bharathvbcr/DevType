import Carbon.HIToolbox
import Foundation

/// Fail-closed privacy and secret-isolation gate enforced before any speech synthesis request
/// is built or transmitted across a loopback socket.
///
/// Plaintext secrets and password-field contexts must never leave the app process — not even to
/// `127.0.0.1`, where DevType cannot verify which local process owns the configured port.
public struct SynthesisSafetyGate: Sendable {
    public typealias SecureInputCheck = @Sendable () -> Bool

    public static let live = SynthesisSafetyGate()

    private let isSecureEventInputEnabled: SecureInputCheck

    public init(
        isSecureEventInputEnabled: @escaping SecureInputCheck = { IsSecureEventInputEnabled() }
    ) {
        self.isSecureEventInputEnabled = isSecureEventInputEnabled
    }

    /// Unconditionally refuses `SecretModel` synthesis so Touch ID secrets can never be spoken
    /// or sent to any synthesis provider.
    public func refuseSecret(
        _ secret: SecretModel,
        providerID: String? = nil
    ) -> VoiceFailure {
        _ = secret
        return VoiceFailure(
            stage: .synthesis,
            code: .secureInputActive,
            providerID: providerID,
            retryClass: .none,
            artifactState: .absent,
            redactedDetail: "Secret records cannot be synthesized"
        )
    }

    /// Refuses `SnippetModel` when `isSecret == true` or when macOS Secure Event Input is active.
    public func validate(
        snippet: SnippetModel,
        providerID: String? = nil
    ) throws {
        if snippet.isSecret {
            throw VoiceFailure(
                stage: .synthesis,
                code: .secureInputActive,
                providerID: providerID,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Secret snippets cannot be synthesized"
            )
        }
        try validateSecureInput(providerID: providerID)
    }

    /// Refuses synthesis when `isSecret` is true, Secure Event Input is active, or the text is empty.
    public func validate(
        text: String,
        isSecret: Bool = false,
        providerID: String? = nil
    ) throws {
        if isSecret {
            throw VoiceFailure(
                stage: .synthesis,
                code: .secureInputActive,
                providerID: providerID,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Secret content cannot be synthesized"
            )
        }
        try validateSecureInput(providerID: providerID)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .speechNoSpeech,
                providerID: providerID,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Synthesis refused empty text"
            )
        }
    }

    /// Refuses synthesis while macOS Secure Event Input is active (e.g., password fields).
    public func validateSecureInput(providerID: String? = nil) throws {
        if isSecureEventInputEnabled() {
            throw VoiceFailure(
                stage: .synthesis,
                code: .secureInputActive,
                providerID: providerID,
                retryClass: .afterUserAction,
                artifactState: .absent,
                redactedDetail: "Speech synthesis refused while Secure Event Input is active"
            )
        }
    }
}
