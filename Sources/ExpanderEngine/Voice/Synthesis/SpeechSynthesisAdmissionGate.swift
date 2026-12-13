import Foundation

/// Fail-closed admission gate for speech synthesis in `ExpanderEngine`.
///
/// Independently blocks:
/// 1. Every `SecretModel` record and any `SnippetModel` with `isSecret == true`, without
///    touching `SecretStore` or `BiometricGate`.
/// 2. Active macOS Secure Event Input (`IsSecureEventInputEnabled()`) or focused secure text fields.
/// 3. Empty/whitespace-only utterances and inputs exceeding the UTF-8 byte ceiling (default 32 KiB).
public struct SpeechSynthesisAdmissionGate: Sendable {
    /// Fixed UTF-8 byte ceiling (32 KiB) so oversized pasteboard or snippet bodies cannot stall TTS.
    public static let defaultMaximumUTF8Bytes = 32 * 1024

    public let maximumUTF8Bytes: Int
    private let isSecureContext: @Sendable () -> Bool

    public init(
        maximumUTF8Bytes: Int = SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes,
        isSecureContext: @escaping @Sendable () -> Bool
    ) {
        self.maximumUTF8Bytes = max(1, maximumUTF8Bytes)
        self.isSecureContext = isSecureContext
    }

    /// Production fail-closed gate matching `SECURITY.md` secure input rules.
    public static func live(
        maximumUTF8Bytes: Int = SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes
    ) -> SpeechSynthesisAdmissionGate {
        SpeechSynthesisAdmissionGate(
            maximumUTF8Bytes: maximumUTF8Bytes,
            isSecureContext: {
                AXContextChecker.isSecureEventInputEnabledLive()
                    || AXContextChecker.shared.isFocusedElementSecure()
            }
        )
    }

    /// Always refuses `SecretModel` records before any secret storage or biometric prompt is touched.
    public func validate(secret: SecretModel) -> Result<Void, SpeechSynthesisFailure> {
        _ = secret
        return .failure(.secretRefused)
    }

    /// Refuses any snippet with `isSecret == true`, then validates the snippet body text.
    public func validate(snippet: SnippetModel) -> Result<String, SpeechSynthesisFailure> {
        guard !snippet.isSecret else {
            return .failure(.secretRefused)
        }
        return validate(text: snippet.replacementText)
    }

    /// Refuses any selection carrying concealed clipboard markers, then validates the selection text.
    public func validate(selection: SelectionReader.Result) -> Result<String, SpeechSynthesisFailure> {
        guard !selection.clipboardPrivacyMarkers.isConcealed else {
            return .failure(.secretRefused)
        }
        return validate(text: selection.text)
    }

    /// Validates raw text against secure input state, emptiness, and the UTF-8 byte ceiling.
    public func validate(text: String) -> Result<String, SpeechSynthesisFailure> {
        if isSecureContext() {
            return .failure(.secureInputActive)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.emptyText)
        }
        let byteCount = text.utf8.count
        guard byteCount <= maximumUTF8Bytes else {
            return .failure(.exceedsByteLimit(byteCount: byteCount, limit: maximumUTF8Bytes))
        }
        return .success(text)
    }
}
