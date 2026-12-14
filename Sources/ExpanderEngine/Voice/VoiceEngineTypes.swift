import Foundation

public enum DictationTone: String, Sendable, CaseIterable, Identifiable, Codable {
    /// Balanced natural phrasing with smart punctuation and capitalisation.
    case natural
    /// Professional register, formal sign-offs, and polite grammar.
    case email
    /// Casual lowercase-friendly phrasing with informal contractions.
    case chat
    /// Code syntax formatting: camelCase, snake_case, symbols and punctuation spelled out.
    case code
    /// 100% verbatim transcription without any disfluency or hesitation stripping.
    case verbatim

    public var id: String { rawValue }

    public var localizationKey: String {
        "voice.tone.\(rawValue)"
    }
}

// MARK: - Transcription Engine Selection

/// The transcription backend to use for voice dictation.
/// The engine the user selects for dictation. Each case maps to a provider in
/// `SpeechProviderRegistry` and a corrector in `CorrectionProviderRegistry` through
/// `VoiceSessionSnapshotFactory`.
public enum TranscriptionEngine: String, Sendable, Codable, CaseIterable, Identifiable {
    /// Google Gemini 3.5 Transcribe — cloud-based, high accuracy, handles disfluency
    /// removal, self-correction collapse, punctuation, and formatting natively.
    case gemini = "gemini"
    /// Apple's newest ready on-device recognizer, with legacy Apple Speech as a compatibility
    /// fallback, plus Local LLM (Apple Intelligence or Ollama/LM Studio) post-processing.
    /// 100% private, on-device, zero API key required.
    case localLLM = "local_llm"
    /// Apple's newest ready on-device recognizer, with legacy Apple Speech as a compatibility
    /// fallback, plus deterministic cleanup. On-device and free.
    case appleSpeech = "apple_speech"
    /// On-device `whisper.cpp` embedded runtime. Higher accuracy than Apple Speech, fully
    /// offline, with curated downloadable GGML models and zero external server setup.
    case whisperLocal = "whisper_local"

    public var id: String { rawValue }

    public var localizationKey: String {
        switch self {
        case .gemini: return "prefs.voice.engine.gemini"
        case .localLLM: return "prefs.voice.engine.localAI"
        case .appleSpeech: return "prefs.voice.engine.appleSpeech"
        case .whisperLocal: return "prefs.voice.engine.whisper"
        }
    }

    /// Human-readable name for UI display.
    public var displayName: String {
        switch self {
        case .gemini: return "Gemini 3.5 Transcribe"
        case .localLLM: return "Local AI (On-Device)"
        case .appleSpeech: return "Apple Speech"
        case .whisperLocal: return "Local Whisper (whisper.cpp)"
        }
    }

    /// Whether this engine requires a Gemini API key to function.
    public var requiresAPIKey: Bool {
        switch self {
        case .gemini: return true
        case .localLLM, .appleSpeech, .whisperLocal: return false
        }
    }

    /// Whether the final transcript provider itself is Apple's Speech framework.
    public var usesAppleSpeechForFinalTranscript: Bool {
        switch self {
        case .localLLM, .appleSpeech: return true
        case .gemini, .whisperLocal: return false
        }
    }

    /// Whether the selected final provider sends recorded audio off this Mac.
    public var uploadsRecordedAudio: Bool { self == .gemini }
}

/// Provider-aware decision for the separate Speech Recognition grant.
///
/// Gemini and Local Whisper can finish without Apple Speech. When progressive typing is enabled,
/// they may use Apple Speech for a live preview, but denial degrades that preview instead of
/// disabling an otherwise-ready final provider.
public enum VoicePermissionPolicy {
    public enum Decision: Sendable, Equatable {
        case proceed(enableLiveRecognition: Bool)
        case requestAuthorization
        case blocked
    }

    /// - Parameter liveRecognitionRequested: whether the user's live-delivery mode wants the
    ///   recognizer running during capture. Both `typeAsYouSpeak` and `previewInHUD` do; only
    ///   `insertAtEnd` does not. Named for the capability, not for typing, because a preview
    ///   needs Apple Speech just as much as typing does.
    public static func decision(
        engine: TranscriptionEngine,
        liveRecognitionRequested: Bool,
        speechStatus: SpeechAuthorization.Status
    ) -> Decision {
        switch speechStatus {
        case .authorized:
            return .proceed(enableLiveRecognition: liveRecognitionRequested)
        case .notDetermined:
            return engine.usesAppleSpeechForFinalTranscript || liveRecognitionRequested
                ? .requestAuthorization
                : .proceed(enableLiveRecognition: false)
        case .denied, .restricted:
            return engine.usesAppleSpeechForFinalTranscript
                ? .blocked
                : .proceed(enableLiveRecognition: false)
        }
    }

    /// Cloud-capable sessions fail closed in the engine even if an app-layer entry point
    /// accidentally bypasses the disclosure UI.
    public static func mayStartCloudAudio(
        privacyRoute: PrivacyRoute,
        consentGranted: Bool
    ) -> Bool {
        privacyRoute != .cloudPermitted || consentGranted
    }
}

public struct CloudAudioConsentRequiredError: LocalizedError, Sendable {
    public init() {}

    public var errorDescription: String? {
        "Cloud audio consent is required before recording with this voice engine."
    }
}

// MARK: - Per-App Tone Category (Jot PromptV1 Pattern)

/// Automatic tone category inferred from the frontmost app's bundle ID.
/// Sent as part of the Gemini steering prompt so the model formats transcription
/// output appropriately for the context (email vs. chat vs. code).
public enum ToneCategory: String, CaseIterable, Sendable, Codable {
    case email
    case workChat
    case personalChat
    case code
    case neutral

    public var localizationKey: String {
        switch self {
        case .email: return "prefs.voice.toneCategory.email"
        case .workChat: return "prefs.voice.toneCategory.workChat"
        case .personalChat: return "prefs.voice.toneCategory.personalChat"
        case .code: return "prefs.voice.toneCategory.code"
        case .neutral: return "prefs.voice.toneCategory.neutral"
        }
    }

    /// The steering prompt fragment for this tone category.
    public var promptBlock: String {
        switch self {
        case .email:
            return "Tone: professional email. Complete sentences; keep greetings and sign-offs as spoken."
        case .workChat:
            return "Tone: casual-professional chat message. No trailing period on a single-sentence message."
        case .personalChat:
            return "Tone: informal message. Keep contractions and slang as spoken. No trailing period."
        case .code:
            return "Technical dictation. Preserve identifiers, file names, and casing conventions like camelCase or snake_case exactly as spoken."
        case .neutral:
            return ""
        }
    }

    /// Resolves a tone category from a macOS app bundle identifier.
    public static func category(forBundleID bundleID: String?) -> ToneCategory {
        guard let bundleID else { return .neutral }
        switch bundleID {
        case "com.apple.mail",
             "com.google.Gmail",
             "com.readdle.smartemail-Mac",
             "com.superhuman.electron",
             "com.microsoft.Outlook":
            return .email
        case "com.tinyspeck.slackmacgap",
             "com.microsoft.teams2",
             "com.hnc.Discord",
             "ru.keepcoder.Telegram",
             "net.whatsapp.WhatsApp",
             "com.facebook.archon":
            return .workChat
        case "com.apple.MobileSMS":
            return .personalChat
        case "com.apple.Terminal",
             "com.apple.dt.Xcode",
             "com.microsoft.VSCode",
             "com.googlecode.iterm2",
             "dev.warp.Warp-Stable",
             "com.jetbrains.intellij",
             "com.sublimetext.4":
            return .code
        default:
            return .neutral
        }
    }
}

// MARK: - Dictation Language Selection

/// User-selected dictation language shared across Whisper, Apple Speech, Gemini, and post-correction.
public enum DictationLanguage: RawRepresentable, Codable, Equatable, Hashable, Identifiable, Sendable {
    /// Automatically detect the spoken language (passes `"auto"` to Whisper; lets Gemini preserve spoken language).
    case auto
    /// Follow the current macOS system locale.
    case system
    /// Explicit BCP-47 / ISO-639-1 language identifier (e.g. `"en"`, `"ja"`, `"ko"`).
    case locale(String)

    public init?(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        switch trimmed.lowercased() {
        case "auto":
            self = .auto
        case "system":
            self = .system
        default:
            self = .locale(trimmed)
        }
    }

    public var rawValue: String {
        switch self {
        case .auto:
            return "auto"
        case .system:
            return "system"
        case .locale(let identifier):
            return identifier
        }
    }

    public var id: String { rawValue }

    // Explicit single-value coding: an enum with an associated value would otherwise get
    // synthesized keyed coding ({"locale":{"_0":"ja-JP"}}) instead of the raw string.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let value = DictationLanguage(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Empty dictation language identifier"
            )
        }
        self = value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Curated options shown in the Voice Preferences dictation language picker.
    /// Explicit options are region-qualified BCP-47 identifiers: `resolvedLocale` feeds them to
    /// SpeechAnalyzer / SFSpeechRecognizer, which recognise `ja-JP` but not a bare `ja`.
    /// `whisperLanguageCode` still derives the ISO-639-1 code Whisper expects.
    public static let curatedOptions: [DictationLanguage] = [
        .auto,
        .system,
        .locale("en-US"),
        .locale("ja-JP"),
        .locale("ko-KR"),
        .locale("es-ES"),
        .locale("fr-FR"),
        .locale("de-DE"),
        .locale("zh-CN"),
        .locale("pt-BR"),
        .locale("it-IT"),
        .locale("ru-RU")
    ]

    /// Maps a stored raw value onto a curated option, or `nil` when it is not one. A bare
    /// language code stored by an earlier build ("ja") maps to its region-qualified option.
    public static func curated(rawValue: String) -> DictationLanguage? {
        guard let parsed = DictationLanguage(rawValue: rawValue) else { return nil }
        if let exact = curatedOptions.first(where: { $0.rawValue.caseInsensitiveCompare(parsed.rawValue) == .orderedSame }) {
            return exact
        }
        guard case .locale(let identifier) = parsed,
              !identifier.contains("-"), !identifier.contains("_") else {
            return nil
        }
        return curatedOptions.first { option in
            guard case .locale(let curatedID) = option else { return false }
            return curatedID.lowercased().hasPrefix(identifier.lowercased() + "-")
        }
    }

    /// Localization key for non-locale modes (`auto` and `system`), or `nil` for explicit locales.
    public var localizationKey: String? {
        switch self {
        case .auto:
            return "prefs.voice.language.auto"
        case .system:
            return "prefs.voice.language.system"
        case .locale:
            return nil
        }
    }

    /// Resolves to a concrete `Locale` for APIs that require one (such as Apple Speech).
    public func resolvedLocale(systemLocale: Locale = .current) -> Locale {
        switch self {
        case .auto, .system:
            return systemLocale
        case .locale(let identifier):
            return Locale(identifier: identifier)
        }
    }

    /// Resolves to the Whisper `language` parameter (`"auto"` or ISO-639-1 code such as `"en"`, `"ja"`).
    public func whisperLanguageCode(systemLocale: Locale = .current) -> String {
        switch self {
        case .auto:
            return "auto"
        case .system:
            return Self.iso639LanguageCode(from: systemLocale) ?? "auto"
        case .locale(let identifier):
            return Self.iso639LanguageCode(from: Locale(identifier: identifier)) ?? "auto"
        }
    }

    /// Human-readable English language name for LLM steering/correction prompts, or `nil` when `.auto`.
    public func promptLanguageInstructionName(systemLocale: Locale = .current) -> String? {
        switch self {
        case .auto:
            return nil
        case .system:
            guard let code = Self.iso639LanguageCode(from: systemLocale) else { return nil }
            let englishLocale = Locale(identifier: "en")
            return englishLocale.localizedString(forLanguageCode: code) ?? code
        case .locale(let identifier):
            let englishLocale = Locale(identifier: "en")
            let locale = Locale(identifier: identifier)
            if let code = Self.iso639LanguageCode(from: locale),
               let name = englishLocale.localizedString(forLanguageCode: code) {
                return name
            }
            return englishLocale.localizedString(forIdentifier: identifier) ?? identifier
        }
    }

    /// Localized display label for an explicit locale option.
    public func localizedLocaleDisplayName(in displayLocale: Locale = .current) -> String {
        switch self {
        case .auto:
            return "Auto-detect"
        case .system:
            return "System Default"
        case .locale(let identifier):
            if let name = displayLocale.localizedString(forIdentifier: identifier), !name.isEmpty {
                return name
            }
            return identifier
        }
    }

    private static func iso639LanguageCode(from locale: Locale) -> String? {
        if let code = locale.language.languageCode?.identifier.lowercased(), !code.isEmpty {
            return code
        }
        let firstComponent = locale.identifier
            .split(whereSeparator: { $0 == "_" || $0 == "-" })
            .first
            .map { String($0).lowercased() }
        guard let firstComponent, !firstComponent.isEmpty else { return nil }
        return firstComponent
    }
}
