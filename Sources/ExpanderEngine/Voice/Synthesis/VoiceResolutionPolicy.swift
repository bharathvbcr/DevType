import AVFAudio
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

/// Which preference layer supplied the requested voice identifier for resolution.
public enum VoicePreferenceSource: Equatable, Hashable, Sendable {
    /// A caller explicitly passed a voice identifier for a single utterance.
    case callerExplicit
    /// The device-local override on this Mac took precedence over the synced preference.
    case localOverride(VoicePreferences.LocalSpeechVoiceOverride)
    /// The synced preference (or System Default when unset) was used.
    case synced
}

/// Combined voice resolution outcome and the preference layer that supplied it.
public struct ConfiguredVoiceResolution: Equatable, Hashable, Sendable {
    public let outcome: VoiceResolutionOutcome
    public let source: VoicePreferenceSource

    public init(outcome: VoiceResolutionOutcome, source: VoicePreferenceSource) {
        self.outcome = outcome
        self.source = source
    }
}

/// Structured metadata describing an active utterance that fell back from a missing configured voice.
public struct SpeechVoiceFallbackInfo: Equatable, Hashable, Sendable {
    public let removedVoiceIdentifier: String
    public let fallbackVoiceName: String
    public let source: VoicePreferenceSource

    public init(
        removedVoiceIdentifier: String,
        fallbackVoiceName: String,
        source: VoicePreferenceSource
    ) {
        self.removedVoiceIdentifier = removedVoiceIdentifier
        self.fallbackVoiceName = fallbackVoiceName
        self.source = source
    }

    /// Human-readable display name extracted from `removedVoiceIdentifier`
    /// (for example `"Ava"` from `"com.apple.voice.premium.en-US.Ava"`).
    public var missingVoiceDisplayName: String {
        let trimmed = removedVoiceIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return removedVoiceIdentifier }
        if let lastComponent = trimmed.split(separator: ".").last, !lastComponent.isEmpty {
            return String(lastComponent)
        }
        return trimmed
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
    private let defaultVoiceIdentifierProvider: @Sendable (String) -> String?

    public init(
        languageDetector: any SpokenTextLanguageDetecting = NaturalLanguageSpokenTextDetector(),
        defaultVoiceIdentifierProvider: @escaping @Sendable (String) -> String? = {
            AVSpeechSynthesisVoice(language: $0)?.identifier
        }
    ) {
        self.languageDetector = languageDetector
        self.defaultVoiceIdentifierProvider = defaultVoiceIdentifierProvider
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
                       !Self.languagesSharePrimarySubtag(explicitMatch.language, detectedLanguage) {
                        let nonNovelty = admitted.filter { !$0.isNoveltyVoice }
                        let routingPool = nonNovelty.isEmpty ? admitted : nonNovelty
                        if let routedVoice = bestVoice(matchingLanguage: detectedLanguage, in: routingPool) {
                            return .success(VoiceResolutionOutcome(
                                voice: routedVoice,
                                reason: .languageRouted,
                                detectedLanguage: detectedLanguage
                            ))
                        }
                    }
                    return .success(VoiceResolutionOutcome(
                        voice: explicitMatch,
                        reason: .explicit,
                        detectedLanguage: detectedLanguage
                    ))
                }

                // Syntactically valid `com.apple.` voice is no longer installed: fall back cleanly.
                guard let fallbackVoice = selectBestVoice(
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

        guard let selectedVoice = selectBestVoice(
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

    /// Resolves the effective voice across explicit caller overrides, the device-local override
    /// layer, and the synced voice preference.
    ///
    /// Shared by `SpeechSynthesisCoordinator` (live playback) and `VoicePreferences+SpeechOutput`
    /// (Preferences UI and preview playback) so voice precedence and Apple-only admission never
    /// diverge across surfaces.
    public func resolveConfiguredVoice(
        explicitVoiceIdentifier: String? = nil,
        localOverride: VoicePreferences.LocalSpeechVoiceOverride? = VoicePreferences.localSpeechVoiceOverride,
        syncedVoiceIdentifier: String? = VoicePreferences.speechVoiceIdentifier,
        text: String? = nil,
        candidates: [SynthesisVoiceCandidate],
        preferredLanguage: String = Locale.current.identifier,
        autoDetectLanguage: Bool = false,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        descriptor: SynthesisProviderDescriptor = OnDeviceVoiceFilter.providerDescriptor
    ) -> Result<ConfiguredVoiceResolution, SpeechSynthesisFailure> {
        let requestedIdentifier: String?
        let source: VoicePreferenceSource

        if let explicitVoiceIdentifier {
            requestedIdentifier = explicitVoiceIdentifier
            source = .callerExplicit
        } else if let localOverride {
            switch localOverride {
            case .systemDefault:
                requestedIdentifier = nil
            case .voice(let localVoiceID):
                requestedIdentifier = localVoiceID
            }
            source = .localOverride(localOverride)
        } else {
            requestedIdentifier = syncedVoiceIdentifier
            source = .synced
        }

        return resolveVoice(
            preferredIdentifier: requestedIdentifier,
            text: text,
            candidates: candidates,
            preferredLanguage: preferredLanguage,
            autoDetectLanguage: autoDetectLanguage,
            privacyRoute: privacyRoute,
            descriptor: descriptor
        ).map { outcome in
            ConfiguredVoiceResolution(outcome: outcome, source: source)
        }
    }

    // MARK: - Ranking & Language Matching Helpers

    private static func rankByQualityDescending(
        _ voices: [SynthesisVoiceCandidate]
    ) -> [SynthesisVoiceCandidate] {
        voices.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.isNoveltyVoice != rhs.element.isNoveltyVoice {
                    return !lhs.element.isNoveltyVoice
                }
                if lhs.element.quality != rhs.element.quality {
                    return lhs.element.quality > rhs.element.quality
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private func selectBestVoice(
        detectedLanguage: String?,
        preferredLanguage: String,
        from admitted: [SynthesisVoiceCandidate]
    ) -> SynthesisVoiceCandidate? {
        guard !admitted.isEmpty else { return nil }

        let nonNovelty = admitted.filter { !$0.isNoveltyVoice }
        let pool = nonNovelty.isEmpty ? admitted : nonNovelty

        if let detectedLanguage,
           let detectedMatch = bestVoice(matchingLanguage: detectedLanguage, in: pool) {
            return detectedMatch
        }

        if let preferredMatch = bestVoice(matchingLanguage: preferredLanguage, in: pool) {
            return preferredMatch
        }

        if let englishMatch = bestVoice(matchingLanguage: "en", in: pool) {
            return englishMatch
        }

        return pool[0]
    }

    private func bestVoice(
        matchingLanguage language: String,
        in rankedAdmitted: [SynthesisVoiceCandidate]
    ) -> SynthesisVoiceCandidate? {
        let normalizedTarget = Self.normalizeLanguageTag(language)
        guard !normalizedTarget.isEmpty else { return nil }

        let exactMatches = rankedAdmitted.filter {
            Self.normalizeLanguageTag($0.language) == normalizedTarget
        }
        if !exactMatches.isEmpty {
            return preferredVoice(forLanguage: normalizedTarget, among: exactMatches)
        }

        if let mappedTags = Self.scriptMappedLanguageTags(forNormalized: normalizedTarget) {
            for tag in mappedTags {
                let tagMatches = rankedAdmitted.filter {
                    Self.normalizeLanguageTag($0.language) == tag
                }
                if !tagMatches.isEmpty {
                    return preferredVoice(
                        forLanguage: tag,
                        fallbackQueryLanguage: normalizedTarget,
                        among: tagMatches
                    )
                }
            }
        }

        let targetPrimary = Self.primaryLanguageSubtag(fromNormalized: normalizedTarget)
        guard !targetPrimary.isEmpty else { return nil }

        let primaryMatches = rankedAdmitted.filter {
            Self.primaryLanguageSubtag(fromNormalized: Self.normalizeLanguageTag($0.language)) == targetPrimary
        }
        if !primaryMatches.isEmpty {
            return preferredVoice(forLanguage: normalizedTarget, among: primaryMatches)
        }

        return nil
    }

    private func preferredVoice(
        forLanguage queryLanguage: String,
        fallbackQueryLanguage: String? = nil,
        among matches: [SynthesisVoiceCandidate]
    ) -> SynthesisVoiceCandidate {
        let topCandidate = matches[0]
        let queries = [queryLanguage, fallbackQueryLanguage, topCandidate.language].compactMap { $0 }
        var seenQueries = Set<String>()
        for query in queries where seenQueries.insert(query).inserted {
            if let defaultID = defaultVoiceIdentifierProvider(query),
               let defaultMatch = matches.first(where: { $0.identifier == defaultID }),
               !defaultMatch.isNoveltyVoice,
               defaultMatch.quality >= topCandidate.quality {
                return defaultMatch
            }
        }
        return topCandidate
    }

    private static func scriptMappedLanguageTags(forNormalized tag: String) -> [String]? {
        if tag == "zh-hans" || tag.hasPrefix("zh-hans-") {
            return ["zh-cn", "zh-sg"]
        }
        if tag == "zh-hant" || tag.hasPrefix("zh-hant-") {
            return ["zh-tw", "zh-hk", "zh-mo"]
        }
        return nil
    }

    private static func chineseDialectGroup(forNormalized tag: String) -> String? {
        let subtags = tag.split(separator: "-").map(String.init)
        guard subtags.first == "zh" else { return nil }
        let rest = Set(subtags.dropFirst())
        if rest.contains("hk") || rest.contains("mo") || rest.contains("yue") {
            return "cantonese"
        }
        if rest.contains("hans") || rest.contains("cn") || rest.contains("sg") {
            return "simplified"
        }
        if rest.contains("hant") || rest.contains("tw") {
            return "traditional"
        }
        return nil
    }

    private static func languagesSharePrimarySubtag(_ lhs: String, _ rhs: String) -> Bool {
        let normalizedLeft = normalizeLanguageTag(lhs)
        let normalizedRight = normalizeLanguageTag(rhs)
        let left = primaryLanguageSubtag(fromNormalized: normalizedLeft)
        let right = primaryLanguageSubtag(fromNormalized: normalizedRight)
        guard !left.isEmpty, left == right else { return false }
        if left == "zh",
           let leftGroup = chineseDialectGroup(forNormalized: normalizedLeft),
           let rightGroup = chineseDialectGroup(forNormalized: normalizedRight) {
            return leftGroup == rightGroup
        }
        return true
    }

    private static func normalizeLanguageTag(_ tag: String) -> String {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }

        let basePart: String
        let keywordPart: Substring?
        if let atIndex = trimmed.firstIndex(of: "@") {
            basePart = String(trimmed[..<atIndex])
            keywordPart = trimmed[trimmed.index(after: atIndex)...]
        } else {
            basePart = trimmed
            keywordPart = nil
        }

        let normalizedBase = basePart.replacingOccurrences(of: "_", with: "-")
        guard !normalizedBase.isEmpty else { return "" }

        if let keywordPart, !hasRegionSubtag(inNormalized: normalizedBase),
           let region = extractRegionKeyword(from: keywordPart) {
            return "\(normalizedBase)-\(region)"
        }
        return normalizedBase
    }

    private static func hasRegionSubtag(inNormalized tag: String) -> Bool {
        let subtags = tag.split(separator: "-")
        return subtags.dropFirst().contains { subtag in
            (subtag.count == 2 && subtag.allSatisfy { $0.isASCII && $0.isLetter })
                || (subtag.count == 3 && subtag.allSatisfy { $0.isASCII && $0.isNumber })
        }
    }

    private static func extractRegionKeyword(from keywords: Substring) -> String? {
        for entry in keywords.split(separator: ";") {
            let trimmedEntry = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedEntry.hasPrefix("rg=") else { continue }
            let value = trimmedEntry.dropFirst(3)
            guard value.count == 6, value.hasSuffix("zzzz") else { continue }
            let region = value.prefix(2)
            if region.allSatisfy({ $0.isASCII && $0.isLetter }) {
                return String(region)
            }
        }
        return nil
    }

    private static func primaryLanguageSubtag(fromNormalized tag: String) -> String {
        tag.split(separator: "-").first.map(String.init) ?? ""
    }
}
