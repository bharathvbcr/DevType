import Foundation

/// User-selected dictation language routed across Whisper, Apple Speech, Gemini, and LLM cleanup.
public enum DictationLanguage: String, CaseIterable, Codable, Equatable, Sendable {
    case auto
    case system
    case en = "en-US"
    case ja = "ja-JP"
    case ko = "ko-KR"
    case zhHans = "zh-CN"
    case es = "es-ES"
    case fr = "fr-FR"
    case de = "de-DE"
    case pt = "pt-BR"
    case it = "it-IT"
    case hi = "hi-IN"

    /// Canonical sentinel stored in `VoiceSessionSnapshot.localeIdentifier` and `SpeechRequest.locale`
    /// when automatic language detection is active.
    public static let autoIdentifier = "auto"

    public var isAutoDetect: Bool {
        self == .auto
    }

    public var isEnglish: Bool {
        self == .en
    }

    public var localizationKey: String {
        switch self {
        case .auto: return "prefs.voice.language.auto"
        case .system: return "prefs.voice.language.system"
        case .en: return "prefs.voice.language.en"
        case .ja: return "prefs.voice.language.ja"
        case .ko: return "prefs.voice.language.ko"
        case .zhHans: return "prefs.voice.language.zhHans"
        case .es: return "prefs.voice.language.es"
        case .fr: return "prefs.voice.language.fr"
        case .de: return "prefs.voice.language.de"
        case .pt: return "prefs.voice.language.pt"
        case .it: return "prefs.voice.language.it"
        case .hi: return "prefs.voice.language.hi"
        }
    }

    /// Locale stored on a `VoiceSessionSnapshot` for this setting.
    ///
    /// `.auto` carries the `"auto"` sentinel so Whisper and Gemini run automatic language detection
    /// and LLM cleanup preserves whatever language was transcribed without translating it.
    /// `.system` resolves to `systemLocale`, preserving existing macOS locale behavior.
    public func sessionLocale(systemLocale: Locale = .current) -> Locale {
        switch self {
        case .auto:
            return Locale(identifier: Self.autoIdentifier)
        case .system:
            return systemLocale
        default:
            return Locale(identifier: rawValue)
        }
    }

    /// Concrete locale for Apple Speech (`SFSpeechRecognizer` and `SpeechTranscriber`), which
    /// requires a concrete locale rather than `"auto"`.
    public func appleSpeechLocale(systemLocale: Locale = .current) -> Locale {
        switch self {
        case .auto, .system:
            return systemLocale
        default:
            return Locale(identifier: rawValue)
        }
    }

    /// Whether a session/request locale represents automatic language detection.
    public static func isAutoDetectLocale(_ locale: Locale) -> Bool {
        let normalized = locale.identifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return normalized.isEmpty || normalized == autoIdentifier
    }

    /// Resolves a concrete locale for Apple Speech from a `SpeechRequest.locale`.
    public static func appleSpeechLocale(
        for requestLocale: Locale,
        fallback: Locale = .current
    ) -> Locale {
        isAutoDetectLocale(requestLocale) ? fallback : requestLocale
    }

    /// Resolves the `language` form field value for `whisper.cpp` `/inference`.
    /// Returns `"auto"` for auto-detect/empty locales, or the lowercase ISO-639-1 code otherwise.
    public static func whisperLanguageParameter(for requestLocale: Locale) -> String {
        guard !isAutoDetectLocale(requestLocale) else { return autoIdentifier }
        return isoLanguageCode(for: requestLocale) ?? autoIdentifier
    }

    /// Extracts a lowercase ISO-639 language code from a `Locale` identifier (e.g. `ja-JP` -> `ja`).
    public static func isoLanguageCode(for locale: Locale) -> String? {
        if let code = locale.language.languageCode?.identifier.lowercased(), !code.isEmpty {
            return code
        }
        let trimmed = locale.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let primary = trimmed
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map { String($0).lowercased() }
        guard let primary, !primary.isEmpty else { return nil }
        return primary
    }
}
