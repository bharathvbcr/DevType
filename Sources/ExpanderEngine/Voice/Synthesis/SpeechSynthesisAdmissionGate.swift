import ApplicationServices
import Foundation

/// Source-aware fail-closed admission gate for speech synthesis in `ExpanderEngine`.
///
/// Independently blocks:
/// 1. Every `SecretModel` record and any `SnippetModel` with `isSecret == true`, without
///    touching `SecretStore` or `BiometricGate`, plus clipboard captures carrying concealed markers.
/// 2. Active macOS Secure Event Input (`IsSecureEventInputEnabled()`) across all speech entry points,
///    and focused secure text fields (or untrusted/missing Accessibility focus) for `.live`
///    Accessibility selections.
/// 3. Empty/whitespace-only utterances and inputs exceeding the UTF-8 byte ceiling (default 32 KiB).
public struct SpeechSynthesisAdmissionGate: Sendable {
    /// Fixed UTF-8 byte ceiling (32 KiB) so oversized pasteboard or snippet bodies cannot stall TTS.
    public static let defaultMaximumUTF8Bytes = 32 * 1_024

    public let maximumUTF8Bytes: Int
    public let speechRenderer: SnippetSpeechRenderer
    let snippetLookup: (@Sendable (String) -> String?)?
    private let isSecureEventInputEnabled: @Sendable () -> Bool
    private let isFocusedElementSecure: @Sendable (AXUIElement?) -> Bool

    public init(
        maximumUTF8Bytes: Int = SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes,
        speechRenderer: SnippetSpeechRenderer = SnippetSpeechRenderer(),
        snippetLookup: (@Sendable (String) -> String?)? = nil,
        isSecureContext: @escaping @Sendable () -> Bool
    ) {
        self.init(
            maximumUTF8Bytes: maximumUTF8Bytes,
            speechRenderer: speechRenderer,
            snippetLookup: snippetLookup,
            isSecureEventInputEnabled: isSecureContext,
            isFocusedElementSecure: { _ in false }
        )
    }

    public init(
        maximumUTF8Bytes: Int = SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes,
        speechRenderer: SnippetSpeechRenderer = SnippetSpeechRenderer(),
        snippetLookup: (@Sendable (String) -> String?)? = nil,
        isSecureEventInputEnabled: @escaping @Sendable () -> Bool,
        isFocusedElementSecure: @escaping @Sendable (AXUIElement?) -> Bool
    ) {
        self.maximumUTF8Bytes = max(1, maximumUTF8Bytes)
        self.speechRenderer = speechRenderer
        self.snippetLookup = snippetLookup
        self.isSecureEventInputEnabled = isSecureEventInputEnabled
        self.isFocusedElementSecure = isFocusedElementSecure
    }

    /// Pure production policy for live AX secure-context blocking.
    ///
    /// Checks OS Secure Event Input first so `focusedElementSecure` is only consulted when
    /// Secure Event Input is inactive. `focusedElementSecure` is fail-closed: untrusted
    /// Accessibility or missing focus reports `true` and refuses speech, as on the expansion path.
    public static func isLiveSecureContext(
        secureEventInputEnabled: () -> Bool,
        focusedElementSecure: () -> Bool
    ) -> Bool {
        if secureEventInputEnabled() {
            return true
        }
        return focusedElementSecure()
    }

    /// Pure source-aware policy for selection secure-context blocking.
    ///
    /// Always checks OS Secure Event Input first across all selection sources. Only `.live`
    /// Accessibility selections consult `focusedElementSecure`; `.clipboard` and `.cached`
    /// captures already bypassed or preceded live Accessibility focus.
    public static func isSelectionSecureContext(
        source: SelectionReader.Source,
        secureEventInputEnabled: () -> Bool,
        focusedElementSecure: () -> Bool
    ) -> Bool {
        if secureEventInputEnabled() {
            return true
        }
        switch source {
        case .live:
            return focusedElementSecure()
        case .clipboard, .cached:
            return false
        }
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
            isSecureEventInputEnabled: { AXContextChecker.isSecureEventInputEnabledLive() },
            isFocusedElementSecure: { element in
                AXContextChecker.shared.isFocusedElementSecureForSpeech(element: element)
            }
        )
    }

    /// Always refuses `SecretModel` records before any secret storage or biometric prompt is touched.
    public func validate(secret: SecretModel) -> Result<Void, SpeechSynthesisFailure> {
        _ = secret
        return .failure(.secretRefused)
    }

    /// Refuses any snippet with `isSecret == true` or `isImageSnippet == true` before rendering,
    /// enforces OS Secure Event Input, then renders macros/Markdown into spoken text and validates
    /// emptiness and byte limits. Does not require Accessibility focus.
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
        if isSecureEventInputEnabled() {
            return .failure(.secureInputActive)
        }
        let renderer = speechRenderer ?? self.speechRenderer
        let lookup = snippetLookup ?? self.snippetLookup
        // Content past the macro template size or work limit renders nothing. Report it as too
        // large (its own localized message and diagnostic) rather than as empty text.
        guard let rendered = renderer.renderWithinLimits(
            content: snippet.replacementText,
            isMarkdownFormatted: snippet.isMarkdownFormatted,
            snippetLookup: lookup
        ) else {
            return .failure(.exceedsByteLimit(
                byteCount: snippet.replacementText.utf8.count,
                limit: maximumUTF8Bytes
            ))
        }
        return validateTextBody(rendered)
    }

    /// Refuses any selection carrying concealed clipboard markers, enforces OS Secure Event Input
    /// for all sources and Accessibility focused-element security for `.live` selections, then
    /// validates emptiness and byte limits.
    public func validate(selection: SelectionReader.Result) -> Result<String, SpeechSynthesisFailure> {
        guard !selection.clipboardPrivacyMarkers.isConcealed else {
            return .failure(.secretRefused)
        }
        if Self.isSelectionSecureContext(
            source: selection.source,
            secureEventInputEnabled: isSecureEventInputEnabled,
            focusedElementSecure: { isFocusedElementSecure(selection.element) }
        ) {
            return .failure(.secureInputActive)
        }
        return validateTextBody(selection.text)
    }

    /// Validates raw text against OS Secure Event Input, emptiness, and the UTF-8 byte ceiling.
    /// Does not require Accessibility focus.
    public func validate(text: String) -> Result<String, SpeechSynthesisFailure> {
        if isSecureEventInputEnabled() {
            return .failure(.secureInputActive)
        }
        return validateTextBody(text)
    }

    private func validateTextBody(_ text: String) -> Result<String, SpeechSynthesisFailure> {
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
