import ApplicationServices
import Foundation

/// Fail-closed admission gate for speech synthesis in `ExpanderEngine`.
///
/// Enforces two distinct security boundaries:
/// 1. **Local utterances** (voice previews, snippet playback, editor auditions):
///    blocks every `SecretModel` record, any `SnippetModel` with `isSecret == true` or
///    `isImageSnippet == true`, active macOS Secure Event Input (`IsSecureEventInputEnabled()`),
///    empty/whitespace-only utterances, and inputs exceeding the UTF-8 byte ceiling (default 32 KiB)
///    without querying Accessibility focus.
/// 2. **External selection captures** (Speak Selection):
///    always blocks concealed pasteboard payloads (`clipboardPrivacyMarkers.isConcealed`) and
///    active macOS Secure Event Input; checks Accessibility trust and focused secure text fields
///    (`AXSecureTextField` / `AXSecureTextArea`) only for `.live` AX captures, skipping AX focus
///    queries for brokered `.clipboard` fallback and `.cached` captures.
public struct SpeechSynthesisAdmissionGate: Sendable {
    /// Explicit security boundary and provenance for an admission decision.
    public enum AdmissionContext: Equatable, Sendable {
        case local(LocalSource)
        case externalSelection(SelectionReader.Source)

        /// Provenance of a trusted in-app local speech request.
        public enum LocalSource: String, Equatable, Sendable {
            case voicePreview = "local.voicePreview"
            case snippetPlayback = "local.snippet"
            case snippetAudition = "local.snippetAudition"
            case secret = "local.secret"
            case utterance = "local.utterance"
        }

        /// Content-free diagnostic label identifying the boundary and source.
        public var diagnosticLabel: String {
            switch self {
            case .local(let source):
                return source.rawValue
            case .externalSelection(let source):
                switch source {
                case .live:
                    return "external.live"
                case .cached:
                    return "external.cached"
                case .clipboard:
                    return "external.clipboard"
                }
            }
        }
    }

    /// Fixed UTF-8 byte ceiling (32 KiB) so oversized pasteboard or snippet bodies cannot stall TTS.
    public static let defaultMaximumUTF8Bytes = 32 * 1_024

    public let maximumUTF8Bytes: Int
    public let speechRenderer: SnippetSpeechRenderer
    let snippetLookup: (@Sendable (String) -> String?)?
    private let isSecureEventInputEnabled: @Sendable () -> Bool
    private let externalAXFocusStatus: @Sendable (AXUIElement?) -> AXContextChecker.SpeechFocusSecurityStatus

    /// Primary initializer separating OS Secure Event Input (enforced on both local and external
    /// paths) from Accessibility focus security checks (enforced only on external `.live` captures).
    public init(
        maximumUTF8Bytes: Int = SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes,
        speechRenderer: SnippetSpeechRenderer = SnippetSpeechRenderer(),
        snippetLookup: (@Sendable (String) -> String?)? = nil,
        isSecureEventInputEnabled: @escaping @Sendable () -> Bool,
        externalAXFocusStatus: @escaping @Sendable (AXUIElement?) -> AXContextChecker.SpeechFocusSecurityStatus
    ) {
        self.maximumUTF8Bytes = max(1, maximumUTF8Bytes)
        self.speechRenderer = speechRenderer
        self.snippetLookup = snippetLookup
        self.isSecureEventInputEnabled = isSecureEventInputEnabled
        self.externalAXFocusStatus = externalAXFocusStatus
    }

    /// Convenience initializer for tests that control a single secure-input flag across both
    /// local and external paths.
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
            externalAXFocusStatus: { _ in
                isSecureContext() ? .secureField : .allowed
            }
        )
    }

    /// Boolean focused-element adapter (#479): `true` reports a secure field, which `.live`
    /// selections refuse as `.secureInputActive`; local paths never consult it.
    public init(
        maximumUTF8Bytes: Int = SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes,
        speechRenderer: SnippetSpeechRenderer = SnippetSpeechRenderer(),
        snippetLookup: (@Sendable (String) -> String?)? = nil,
        isSecureEventInputEnabled: @escaping @Sendable () -> Bool,
        isFocusedElementSecure: @escaping @Sendable (AXUIElement?) -> Bool
    ) {
        self.init(
            maximumUTF8Bytes: maximumUTF8Bytes,
            speechRenderer: speechRenderer,
            snippetLookup: snippetLookup,
            isSecureEventInputEnabled: isSecureEventInputEnabled,
            externalAXFocusStatus: { element in
                isFocusedElementSecure(element) ? .secureField : .allowed
            }
        )
    }

    /// Pure combined secure-context helper retained for unit coverage of the fail-closed focus check.
    ///
    /// Checks OS Secure Event Input first so `focusedElementSecure` is only consulted when
    /// Secure Event Input is inactive.
    public static func isLiveSecureContext(
        secureEventInputEnabled: () -> Bool,
        focusedElementSecure: () -> Bool
    ) -> Bool {
        if secureEventInputEnabled() {
            return true
        }
        return focusedElementSecure()
    }

    /// Boolean view of `evaluateExternalSelectionPolicy`'s secure-context checks (#479).
    ///
    /// Always checks OS Secure Event Input first across all selection sources. Only `.live`
    /// Accessibility selections consult `focusedElementSecure`; `.clipboard` and `.cached`
    /// captures already bypassed or preceded live Accessibility focus.
    public static func isSelectionSecureContext(
        source: SelectionReader.Source,
        secureEventInputEnabled: () -> Bool,
        focusedElementSecure: () -> Bool
    ) -> Bool {
        evaluateExternalSelectionPolicy(
            isConcealed: false,
            source: source,
            secureEventInputEnabled: secureEventInputEnabled,
            axFocusStatus: { focusedElementSecure() ? .secureField : .allowed }
        ) != nil
    }

    /// Pure policy for external selection admission security checks without performing I/O.
    ///
    /// Always refuses concealed clipboard payloads and active OS Secure Event Input. Consults
    /// `axFocusStatus` only when `source == .live`, skipping it for `.clipboard` and `.cached`.
    public static func evaluateExternalSelectionPolicy(
        isConcealed: Bool,
        source: SelectionReader.Source,
        secureEventInputEnabled: () -> Bool,
        axFocusStatus: () -> AXContextChecker.SpeechFocusSecurityStatus
    ) -> SpeechSynthesisFailure? {
        if isConcealed {
            return .secretRefused
        }
        if secureEventInputEnabled() {
            return .secureInputActive
        }
        switch source {
        case .live:
            switch axFocusStatus() {
            case .allowed:
                return nil
            case .accessibilityUntrusted:
                return .accessibilityUntrusted
            case .focusedElementUnavailable, .secureField:
                return .secureInputActive
            }
        case .clipboard, .cached:
            return nil
        }
    }

    /// Production speech admission gate matching `SECURITY.md` split local and external rules.
    public static func live(
        maximumUTF8Bytes: Int = SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes,
        speechRenderer: SnippetSpeechRenderer = SnippetSpeechRenderer(),
        snippetLookup: (@Sendable (String) -> String?)? = nil
    ) -> SpeechSynthesisAdmissionGate {
        SpeechSynthesisAdmissionGate(
            maximumUTF8Bytes: maximumUTF8Bytes,
            speechRenderer: speechRenderer,
            snippetLookup: snippetLookup,
            isSecureEventInputEnabled: {
                AXContextChecker.isSecureEventInputEnabledLive()
            },
            externalAXFocusStatus: { element in
                AXContextChecker.shared.evaluateFocusedElementForSpeech(element: element)
            }
        )
    }

    /// Content-free diagnostic note describing an admission decision for logs and traces.
    /// Never contains spoken text, snippet bodies, or user-controlled strings.
    public static func diagnosticNote(
        context: AdmissionContext,
        outcome: Result<String, SpeechSynthesisFailure>
    ) -> String {
        switch outcome {
        case .success:
            return "context=\(context.diagnosticLabel) outcome=admitted"
        case .failure(let failure):
            return "context=\(context.diagnosticLabel) outcome=refused reason=\(failure.diagnosticLabel)"
        }
    }

    /// Content-free diagnostic note for void-returning admission decisions (such as `SecretModel`).
    public static func diagnosticNote(
        context: AdmissionContext,
        outcome: Result<Void, SpeechSynthesisFailure>
    ) -> String {
        switch outcome {
        case .success:
            return "context=\(context.diagnosticLabel) outcome=admitted"
        case .failure(let failure):
            return "context=\(context.diagnosticLabel) outcome=refused reason=\(failure.diagnosticLabel)"
        }
    }

    // MARK: - Local Admission Path

    /// Always refuses `SecretModel` records before any secret storage or biometric prompt is touched.
    public func validateLocal(secret: SecretModel) -> Result<Void, SpeechSynthesisFailure> {
        _ = secret
        return .failure(.secretRefused)
    }

    /// Validates a local snippet for playback or audition without querying Accessibility focus.
    ///
    /// Refuses `isSecret == true` and `isImageSnippet == true` before rendering, enforces OS Secure
    /// Event Input, renders macros/Markdown into spoken text, and checks emptiness and byte limits.
    public func validateLocal(
        snippet: SnippetModel,
        source: AdmissionContext.LocalSource = .snippetPlayback,
        speechRenderer: SnippetSpeechRenderer? = nil,
        snippetLookup: ((String) -> String?)? = nil
    ) -> Result<String, SpeechSynthesisFailure> {
        _ = source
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
        return validateLengthAndEmptiness(rendered)
    }

    /// Validates local plain text (such as Voice Preferences previews or editor auditions) against
    /// OS Secure Event Input, emptiness, and the UTF-8 byte ceiling without querying Accessibility.
    public func validateLocal(
        text: String,
        source: AdmissionContext.LocalSource = .utterance
    ) -> Result<String, SpeechSynthesisFailure> {
        _ = source
        if isSecureEventInputEnabled() {
            return .failure(.secureInputActive)
        }
        return validateLengthAndEmptiness(text)
    }

    // MARK: - External Selection Admission Path

    /// Validates an external Speak Selection capture.
    ///
    /// Always enforces concealed clipboard markers and OS Secure Event Input. Runs Accessibility
    /// focus/trust checks only for `.live` captures, skipping them for `.clipboard` and `.cached`.
    public func validateExternal(selection: SelectionReader.Result) -> Result<String, SpeechSynthesisFailure> {
        if let failure = Self.evaluateExternalSelectionPolicy(
            isConcealed: selection.clipboardPrivacyMarkers.isConcealed,
            source: selection.source,
            secureEventInputEnabled: isSecureEventInputEnabled,
            axFocusStatus: { externalAXFocusStatus(selection.element) }
        ) {
            return .failure(failure)
        }
        return validateLengthAndEmptiness(selection.text)
    }

    // MARK: - Compatibility Forwarding

    /// Always refuses `SecretModel` records before any secret storage or biometric prompt is touched.
    public func validate(secret: SecretModel) -> Result<Void, SpeechSynthesisFailure> {
        validateLocal(secret: secret)
    }

    /// Refuses any snippet with `isSecret == true` or `isImageSnippet == true` before rendering,
    /// then renders macros/Markdown into spoken text and validates emptiness and byte limits.
    public func validate(
        snippet: SnippetModel,
        speechRenderer: SnippetSpeechRenderer? = nil,
        snippetLookup: ((String) -> String?)? = nil
    ) -> Result<String, SpeechSynthesisFailure> {
        validateLocal(
            snippet: snippet,
            source: .snippetPlayback,
            speechRenderer: speechRenderer,
            snippetLookup: snippetLookup
        )
    }

    /// Refuses any selection carrying concealed clipboard markers, then validates the selection text.
    public func validate(selection: SelectionReader.Result) -> Result<String, SpeechSynthesisFailure> {
        validateExternal(selection: selection)
    }

    /// Validates raw local text against OS Secure Event Input, emptiness, and the UTF-8 byte ceiling.
    public func validate(text: String) -> Result<String, SpeechSynthesisFailure> {
        validateLocal(text: text, source: .utterance)
    }

    private func validateLengthAndEmptiness(_ text: String) -> Result<String, SpeechSynthesisFailure> {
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
