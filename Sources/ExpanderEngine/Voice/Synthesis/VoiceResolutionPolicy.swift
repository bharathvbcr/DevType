import Foundation
import NaturalLanguage

/// Quality tier derived from `AVSpeechSynthesisVoiceQuality.rawValue`.
public enum SpeechVoiceQualityTier: Int, Equatable, Hashable, Sendable, Comparable {
    case standard = 1
    case enhanced = 2
    case premium = 3

    public init(rawQuality: Int) {
        if rawQuality >= Self.premium.rawValue {
            self = .premium
        } else if rawQuality >= Self.enhanced.rawValue {
            self = .enhanced
        } else {
            self = .standard
        }
    }

    public static func < (lhs: SpeechVoiceQualityTier, rhs: SpeechVoiceQualityTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Localization key for non-default quality tiers shown in Voice Preferences.
    public var localizationKey: String? {
        switch self {
        case .standard:
            return nil
        case .enhanced:
            return "prefs.voice.speech.quality.enhanced"
        case .premium:
            return "prefs.voice.speech.quality.premium"
        }
    }
}

/// Result of on-device language identification for spoken text.
public struct DetectedLanguageResult: Equatable, Hashable, Sendable {
    public let languageCode: String
    public let confidence: Double

    public init(languageCode: String, confidence: Double) {
        self.languageCode = languageCode
        self.confidence = confidence
    }
}

/// Testable seam for strictly on-device spoken-text language detection.
public protocol SpokenTextLanguageDetecting: Sendable {
    func detectLanguage(for text: String) -> DetectedLanguageResult?
}

/// Strictly on-device language detector backed by `NLLanguageRecognizer`.
///
/// Mirrors the short-text safety guard in `PaletteSemanticIndex`: short ASCII strings are
/// skipped because `NLLanguageRecognizer` guesses unreliably on short snippets or identifiers.
public struct NaturalLanguageSpokenTextDetector: SpokenTextLanguageDetecting, Sendable {
    public static let defaultMinimumASCIILength = 12
    public static let defaultMinimumNonASCIILength = 4
    public static let defaultMinimumConfidence = 0.75

    public let minimumASCIILength: Int
    public let minimumNonASCIILength: Int
    public let minimumConfidence: Double

    public init(
        minimumASCIILength: Int = defaultMinimumASCIILength,
        minimumNonASCIILength: Int = defaultMinimumNonASCIILength,
        minimumConfidence: Double = defaultMinimumConfidence
    ) {
        self.minimumASCIILength = max(1, minimumASCIILength)
        self.minimumNonASCIILength = max(1, minimumNonASCIILength)
        self.minimumConfidence = min(max(0.0, minimumConfidence), 1.0)
    }

    public func detectLanguage(for text: String) -> DetectedLanguageResult? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let isASCII = trimmed.allSatisfy { $0.isASCII }
        let requiredLength = isASCII ? minimumASCIILength : minimumNonASCIILength
        guard trimmed.count >= requiredLength else { return nil }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
        guard let (language, confidence) = hypotheses.first,
              language != .undetermined,
              confidence >= minimumConfidence else {
            return nil
        }
        return DetectedLanguageResult(languageCode: language.rawValue, confidence: confidence)
    }
}

/// Why `VoiceResolutionPolicy` selected a given voice candidate.
public enum VoiceResolutionReason: Equatable, Hashable, Sendable {
    /// The caller or user explicitly pinned this installed Apple voice.
    case explicit
    /// Routed by detected spoken text language or preferred system locale.
    case languageRouted
    /// The persisted `com.apple.` voice was uninstalled and replaced by the best available voice.
    case removedVoiceFallback
}

/// Structured result returned by `VoiceResolutionPolicy.resolveVoice`.
public struct VoiceResolutionOutcome: Equatable, Hashable, Sendable {
    public let voice: SynthesisVoiceCandidate
    public let reason: VoiceResolutionReason
    public let detectedLanguage: String?
    public let removedVoiceIdentifier: String?

    public init(
        voice: SynthesisVoiceCandidate,
        reason: VoiceResolutionReason,
        detectedLanguage: String? = nil,
        removedVoiceIdentifier: String? = nil
    ) {
        self.voice = voice
        self.reason = reason
        self.detectedLanguage = detectedLanguage
        self.removedVoiceIdentifier = removedVoiceIdentifier
    }

    /// True only when a syntactically valid `com.apple.` voice was missing and fell back cleanly.
    public var shouldClearPersistedPreference: Bool {
        reason == .removedVoiceFallback && removedVoiceIdentifier != nil
    }
}

/// Shared on-device voice admission, quality ranking, language routing, and fallback policy.
///
/// Used by both `SpeechSynthesisCoordinator` (live snippet playback) and `AVSpeechOutputService` /
/// `VoicePreferences+SpeechOutput` (Preferences voice list and preview playback) so voice selection
/// never drifts across surfaces.
public struct VoiceResolutionPolicy: Sendable {
    public static let shared = VoiceResolutionPolicy()

    private let languageDetector: any SpokenTextLanguageDetecting

    public init(
        languageDetector: any SpokenTextLanguageDetecting = NaturalLanguageSpokenTextDetector()
    ) {
        self.languageDetector = languageDetector
    }

    /// Filters `candidates` to admitted built-in Apple voices and stably ranks them by `quality`
    /// descending (Premium > Enhanced > Standard).
    public func admittedVoices(
        from candidates: [SynthesisVoiceCandidate],
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        descriptor: SynthesisProviderDescriptor = OnDeviceVoiceFilter.providerDescriptor
    ) -> [SynthesisVoiceCandidate] {
        let admitted = OnDeviceVoiceFilter.admittedVoices(
            from: candidates,
            privacyRoute: privacyRoute,
            descriptor: descriptor
        )
        return Self.rankByQualityDescending(admitted)
    }

    /// The Preferences voice list: admitted built-in Apple voices ranked by quality descending, with
    /// name, language and identifier ordering inside a tier. Each descriptor keeps its candidate's
    /// quality so the popup can show the Enhanced/Premium tier.
    public func rankedDescriptors(
        from candidates: [SynthesisVoiceCandidate],
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        descriptor: SynthesisProviderDescriptor = OnDeviceVoiceFilter.providerDescriptor
    ) -> [SpeechVoiceDescriptor] {
        let nameOrdered = candidates.sorted { lhs, rhs in
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            if lhs.language != rhs.language {
                return lhs.language < rhs.language
            }
            return lhs.identifier < rhs.identifier
        }
        return admittedVoices(
            from: nameOrdered,
            privacyRoute: privacyRoute,
            descriptor: descriptor
        ).map(SpeechVoiceDescriptor.init(candidate:))
    }

    /// Filters and quality-ranks `SpeechVoiceDescriptor` entries using the same Apple-only policy.
    public func admittedDescriptors(
        from descriptors: [SpeechVoiceDescriptor],
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        descriptor: SynthesisProviderDescriptor = OnDeviceVoiceFilter.providerDescriptor
    ) -> [SpeechVoiceDescriptor] {
        let candidates = descriptors.map(\.asSynthesisCandidate)
        return admittedVoices(
            from: candidates,
            privacyRoute: privacyRoute,
            descriptor: descriptor
        ).map(SpeechVoiceDescriptor.init(candidate:))
    }

    /// Resolves a voice from `candidates` enforcing `privacyRoute`, built-in Apple voice admission,
    /// quality-descending ranking, optional on-device language auto-switching, and safe fallback for
    /// uninstalled `com.apple.` voices.
    ///
    /// Third-party bundle IDs, malformed identifiers, and third-party audio unit extensions always
    /// fail closed with `.voiceNotPermitted`.
    public func resolveVoice(
        preferredIdentifier: String?,
        text: String? = nil,
        candidates: [SynthesisVoiceCandidate],
        preferredLanguage: String = Locale.current.identifier,
        autoDetectLanguage: Bool = false,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        descriptor: SynthesisProviderDescriptor = OnDeviceVoiceFilter.providerDescriptor
    ) -> Result<VoiceResolutionOutcome, SpeechSynthesisFailure> {
        guard privacyRoute.permits(descriptor.privacyRoute) else {
            return .failure(.privacyRouteDenied)
        }

        let admitted = admittedVoices(
            from: candidates,
            privacyRoute: privacyRoute,
            descriptor: descriptor
        )

        let detectedLanguage: String?
        if autoDetectLanguage, let text {
            detectedLanguage = languageDetector.detectLanguage(for: text)?.languageCode
        } else {
            detectedLanguage = nil
        }

        if let preferredIdentifier {
            let trimmed = preferredIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                // Fail closed if the identifier is malformed or belongs to a non-Apple namespace.
                guard OnDeviceVoiceFilter.isValidAppleVoiceIdentifier(trimmed) else {
                    return .failure(.voiceNotPermitted)
                }

                // Fail closed if the identifier matches a rejected candidate (such as a spoofed
                // third-party AVSpeechSynthesisProviderAudioUnit extension).
                let matchesRejectedCandidate = candidates.contains { candidate in
                    candidate.identifier == trimmed
                        && !OnDeviceVoiceFilter.isPermitted(
                            candidate,
                            privacyRoute: privacyRoute,
                            descriptor: descriptor
                        )
                }
                if matchesRejectedCandidate {
                    return .failure(.voiceNotPermitted)
                }

                if let explicitMatch = admitted.first(where: { $0.identifier == trimmed }) {
                    if let detectedLanguage,
                       !Self.languagesSharePrimarySubtag(explicitMatch.language, detectedLanguage),
                       let routedVoice = Self.bestVoice(matchingLanguage: detectedLanguage, in: admitted) {
                        return .success(VoiceResolutionOutcome(
                            voice: routedVoice,
                            reason: .languageRouted,
                            detectedLanguage: detectedLanguage
                        ))
                    }
                    return .success(VoiceResolutionOutcome(
                        voice: explicitMatch,
                        reason: .explicit,
                        detectedLanguage: detectedLanguage
                    ))
                }

                // Syntactically valid `com.apple.` voice is no longer installed: fall back cleanly.
                guard let fallbackVoice = Self.selectBestVoice(
                    detectedLanguage: detectedLanguage,
                    preferredLanguage: preferredLanguage,
                    from: admitted
                ) else {
                    return .failure(.noPermittedVoice)
                }

                return .success(VoiceResolutionOutcome(
                    voice: fallbackVoice,
                    reason: .removedVoiceFallback,
                    detectedLanguage: detectedLanguage,
                    removedVoiceIdentifier: trimmed
                ))
            }
        }

        guard let selectedVoice = Self.selectBestVoice(
            detectedLanguage: detectedLanguage,
            preferredLanguage: preferredLanguage,
            from: admitted
        ) else {
            return .failure(.noPermittedVoice)
        }

        return .success(VoiceResolutionOutcome(
            voice: selectedVoice,
            reason: .languageRouted,
            detectedLanguage: detectedLanguage
        ))
    }

    // MARK: - Ranking & Language Matching Helpers

    private static func rankByQualityDescending(
        _ voices: [SynthesisVoiceCandidate]
    ) -> [SynthesisVoiceCandidate] {
        voices.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.quality != rhs.element.quality {
                    return lhs.element.quality > rhs.element.quality
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private static func selectBestVoice(
        detectedLanguage: String?,
        preferredLanguage: String,
        from admitted: [SynthesisVoiceCandidate]
    ) -> SynthesisVoiceCandidate? {
        guard !admitted.isEmpty else { return nil }

        if let detectedLanguage,
           let detectedMatch = bestVoice(matchingLanguage: detectedLanguage, in: admitted) {
            return detectedMatch
        }

        if let preferredMatch = bestVoice(matchingLanguage: preferredLanguage, in: admitted) {
            return preferredMatch
        }

        if let englishMatch = bestVoice(matchingLanguage: "en", in: admitted) {
            return englishMatch
        }

        return admitted[0]
    }

    private static func bestVoice(
        matchingLanguage language: String,
        in rankedAdmitted: [SynthesisVoiceCandidate]
    ) -> SynthesisVoiceCandidate? {
        let normalizedTarget = normalizeLanguageTag(language)
        guard !normalizedTarget.isEmpty else { return nil }

        if let exactMatch = rankedAdmitted.first(where: {
            normalizeLanguageTag($0.language) == normalizedTarget
        }) {
            return exactMatch
        }

        let targetPrimary = primaryLanguageSubtag(fromNormalized: normalizedTarget)
        guard !targetPrimary.isEmpty else { return nil }

        return rankedAdmitted.first {
            primaryLanguageSubtag(fromNormalized: normalizeLanguageTag($0.language)) == targetPrimary
        }
    }

    private static func languagesSharePrimarySubtag(_ lhs: String, _ rhs: String) -> Bool {
        let left = primaryLanguageSubtag(fromNormalized: normalizeLanguageTag(lhs))
        let right = primaryLanguageSubtag(fromNormalized: normalizeLanguageTag(rhs))
        return !left.isEmpty && left == right
    }

    private static func normalizeLanguageTag(_ tag: String) -> String {
        tag.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
    }

    private static func primaryLanguageSubtag(fromNormalized tag: String) -> String {
        tag.split(separator: "-").first.map(String.init) ?? ""
    }
}
