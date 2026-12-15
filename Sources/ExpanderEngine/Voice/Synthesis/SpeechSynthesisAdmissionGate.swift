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
    public static let defaultMaximumUTF8Bytes = 32 * 1_024

    public let maximumUTF8Bytes: Int
    public let speechRenderer: SnippetSpeechRenderer
    let snippetLookup: (@Sendable (String) -> String?)?
    private let isSecureContext: @Sendable () -> Bool

    public init(
        maximumUTF8Bytes: Int = SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes,
        speechRenderer: SnippetSpeechRenderer = SnippetSpeechRenderer(),
        snippetLookup: (@Sendable (String) -> String?)? = nil,
        isSecureContext: @escaping @Sendable () -> Bool
    ) {
        self.maximumUTF8Bytes = max(1, maximumUTF8Bytes)
        self.speechRenderer = speechRenderer
        self.snippetLookup = snippetLookup
        self.isSecureContext = isSecureContext
    }

    /// Pure production policy for speech secure-context blocking.
    ///
    /// Checks OS Secure Event Input first so `focusedElementKnownSecure` is only consulted when
    /// Secure Event Input is inactive. Untrusted Accessibility or missing focus reports `false`
    /// from `focusedElementKnownSecure` and is allowed unless Secure Event Input is active.
    public static func isLiveSecureContext(
        secureEventInputEnabled: () -> Bool,
        focusedElementKnownSecure: () -> Bool
    ) -> Bool {
        if secureEventInputEnabled() {
            return true
        }
        return focusedElementKnownSecure()
    }

    /// Production speech admission gate matching `SECURITY.md` secure input rules.
    public static func live(
        maximumUTF8Bytes: Int = SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes,
        speechRenderer: SnippetSpeechRenderer = SnippetSpeechRenderer(),
        snippetLookup: (@Sendable (String) -> String?)? = nil
    ) -> SpeechSynthesisAdmissionGate {
        SpeechSynthesisAdmissionGate(
            maximumUTF8Bytes: maximumUTF8Bytes,
            speechRenderer: speechRenderer,
            snippetLookup: snippetLookup,
            isSecureContext: {
                Self.isLiveSecureContext(
                    secureEventInputEnabled: { AXContextChecker.isSecureEventInputEnabledLive() },
                    focusedElementKnownSecure: { AXContextChecker.shared.isFocusedElementKnownSecure() }
                )
            }
        )
    }

    /// Always refuses `SecretModel` records before any secret storage or biometric prompt is touched.
    public func validate(secret: SecretModel) -> Result<Void, SpeechSynthesisFailure> {
        _ = secret
        return .failure(.secretRefused)
    }

    /// Refuses any snippet with `isSecret == true` or `isImageSnippet == true` before rendering,
    /// then renders macros/Markdown into spoken text and validates emptiness and byte limits.
    public func validate(
        snippet: SnippetModel,
        speechRenderer: SnippetSpeechRenderer? = nil,
        snippetLookup: ((String) -> String?)? = nil
    ) -> Result<String, SpeechSynthesisFailure> {
        guard !snippet.isSecret else {
            return .failure(.secretRefused)
        }
        guard !snippet.isImageSnippet else {
            return .failure(.emptyText)
        }
        if isSecureContext() {
            return .failure(.secureInputActive)
        }
        let renderer = speechRenderer ?? self.speechRenderer
        let lookup = snippetLookup ?? self.snippetLookup
        let rendered = renderer.render(snippet: snippet, snippetLookup: lookup)
        return validate(text: rendered)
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
