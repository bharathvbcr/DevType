import Foundation

/// Builds an immutable `VoiceSessionSnapshot` from the user's current preferences and the
/// target application, at the moment dictation starts.
///
/// Everything the session needs is captured up front: changing a preference mid-dictation
/// cannot retarget a running session, and the manifest written to disk records exactly
/// which providers and policy produced a transcript.
public enum VoiceSessionSnapshotFactory {

    /// Provider descriptor ids, matching `SpeechProviderRegistry` and the correctors.
    public enum ProviderID {
        public static let appleSpeechAnalyzer = "apple.speech.analyzer"
        public static let appleSpeechLegacy = "apple.speech.legacy"
        public static let gemini = "gemini.speech"
        public static let whisperInProcess = "whispercpp.inprocess"
        public static let whisperServer = "whispercpp.server"

        public static let deterministicCorrector = "deterministic.local"
        public static let proofreadCorrector = "apple.transform.proofread"
        public static let appleFoundationModels = "apple.foundation-models"
        public static let ollamaCorrector = "ollama.corrector"
        public static let openAICompatibleCorrector = "openaicompatible.corrector"
    }

    /// Builds the snapshot for a new dictation.
    ///
    /// - Parameters:
    ///   - bundleIdentifier: target app bundle id, captured before the HUD takes focus.
    ///   - processIdentifier: target app pid, used as the delivery lease.
    ///   - generation: monotonic session generation, so late callbacks from a previous
    ///     dictation are rejected rather than applied to this one.
    ///   - engine: provider choice captured before any asynchronous permission or consent prompt.
    ///     Callers that do not have an asynchronous preflight may use the current effective engine.
    public static func make(
        bundleIdentifier: String?,
        processIdentifier: Int32,
        generation: SessionGeneration,
        engine: TranscriptionEngine = VoicePreferences.effectiveEngine,
        locale: Locale? = nil,
        dictationLanguage: DictationLanguage = VoicePreferences.dictationLanguage,
        appRuleStore: AppRuleStore = .shared
    ) -> VoiceSessionSnapshot {
        let route = privacyRoute(for: engine)
        let tone = VoicePreferences.effectiveToneCategory(
            forBundleID: bundleIdentifier,
            appRuleStore: appRuleStore
        )
        let correctionPlan = correctionProviderPlan(for: engine, route: route)
        let customDictionary = VoicePreferences.customDictionary
        let effectiveLocale = locale ?? dictationLanguage.resolvedLocale()

        return VoiceSessionSnapshot(
            generation: generation,
            localeIdentifier: effectiveLocale.identifier,
            dictationLanguage: dictationLanguage,
            speechProvider: speechProvider(for: engine, route: route),
            correctionProvider: correctionPlan.preferred,
            correctionFallbackProviderIDs: correctionPlan.fallbackIDs,
            privacyRoute: route,
            vocabularySnapshot: VocabularySnapshot(
                terms: Array(Set(customDictionary.values)).sorted(),
                replacements: customDictionary
            ),
            correctionPolicy: correctionPolicy(tone: tone),
            toneCategory: tone,
            targetLease: TargetLease(
                bundleIdentifier: bundleIdentifier,
                processIdentifier: processIdentifier
            ),
            timeoutSeconds: max(5.0, VoicePreferences.localLLMTimeout + 20.0)
        )
    }

    // MARK: - Privacy

    /// The route a given engine implies. This is what the registry uses to refuse a
    /// provider that would send audio somewhere the user did not agree to.
    public static func privacyRoute(for engine: TranscriptionEngine) -> PrivacyRoute {
        switch engine {
        case .gemini:
            return .cloudPermitted
        case .localLLM:
            // Correction may reach a loopback endpoint.
            return .localNetworkOnly
        case .appleSpeech, .whisperLocal:
            return .onDeviceOnly
        }
    }

    // MARK: - Providers

    private static func speechProvider(
        for engine: TranscriptionEngine,
        route: PrivacyRoute
    ) -> SpeechProviderDescriptor {
        let supportsSpeechAnalyzer: Bool
        if #available(macOS 26.0, *) {
            supportsSpeechAnalyzer = true
        } else {
            supportsSpeechAnalyzer = false
        }
        return speechProvider(
            for: engine,
            route: route,
            supportsSpeechAnalyzer: supportsSpeechAnalyzer
        )
    }

    /// Injectable platform decision used by the snapshot contract tests. Runtime readiness is
    /// still resolved later by `SpeechProviderRegistry`; this chooses only the preferred provider
    /// that the immutable session manifest records before asynchronous preflight.
    static func speechProvider(
        for engine: TranscriptionEngine,
        route: PrivacyRoute,
        supportsSpeechAnalyzer: Bool
    ) -> SpeechProviderDescriptor {
        switch engine {
        case .gemini:
            return SpeechProviderDescriptor(
                id: ProviderID.gemini,
                displayName: engine.displayName,
                modelVersion: "gemini-3.5-transcribe",
                privacyRoute: .cloudPermitted,
                supportsStreaming: false,
                supportsContextualStrings: true
            )
        case .whisperLocal:
            return SpeechProviderDescriptor(
                id: ProviderID.whisperInProcess,
                displayName: engine.displayName,
                modelVersion: VoicePreferences.whisperModel,
                privacyRoute: .onDeviceOnly,
                supportsStreaming: false,
                supportsContextualStrings: true
            )
        case .localLLM, .appleSpeech:
            let usesAnalyzer = supportsSpeechAnalyzer
            return SpeechProviderDescriptor(
                id: usesAnalyzer ? ProviderID.appleSpeechAnalyzer : ProviderID.appleSpeechLegacy,
                displayName: engine.displayName,
                modelVersion: usesAnalyzer ? "system" : "sfspeech",
                privacyRoute: .onDeviceOnly,
                supportsStreaming: !usesAnalyzer,
                supportsContextualStrings: true
            )
        }
    }

    private struct CorrectionProviderPlan {
        let preferred: CorrectionProviderDescriptor
        let fallbackIDs: [String]
    }

    private static func correctionProviderPlan(
        for engine: TranscriptionEngine,
        route: PrivacyRoute
    ) -> CorrectionProviderPlan {
        // Proofread-before-insert replaces the correction stage for every engine, including
        // Gemini: the user asked for their words to be proofread, and which recognizer
        // produced them does not change that. The engine's ordinary correctors stay behind it,
        // so turning the mode on where no on-device model is ready loses nothing.
        let enginePlan = engineCorrectionProviderPlan(for: engine)
        if VoicePreferences.isProofreadBeforeInsertEnabled {
            return CorrectionProviderPlan(
                preferred: descriptor(
                    id: ProviderID.proofreadCorrector,
                    name: "Apple Intelligence (proofread)",
                    route: .onDeviceOnly
                ),
                // The deterministic corrector is the registry's own final floor.
                fallbackIDs: ([enginePlan.preferred.id] + enginePlan.fallbackIDs)
                    .filter { $0 != ProviderID.deterministicCorrector }
            )
        }
        return enginePlan
    }

    private static func engineCorrectionProviderPlan(
        for engine: TranscriptionEngine
    ) -> CorrectionProviderPlan {
        switch engine {
        case .gemini:
            // Gemini punctuates and formats during transcription; a second correction
            // pass would only add latency and a chance to make it worse.
            return CorrectionProviderPlan(
                preferred: descriptor(id: ProviderID.deterministicCorrector, name: "Built-in", route: .onDeviceOnly),
                fallbackIDs: []
            )

        case .localLLM:
            let preferAppleFoundationModels: Bool
            if #available(macOS 26.0, *) {
                preferAppleFoundationModels = true
            } else {
                preferAppleFoundationModels = false
            }
            let providerIDs = localCorrectionProviderIDs(
                for: VoicePreferences.localLLMEndpoint,
                preferAppleFoundationModels: preferAppleFoundationModels
            )
            let preferredID = providerIDs[0]
            return CorrectionProviderPlan(
                preferred: descriptor(
                    id: preferredID,
                    name: correctionProviderName(for: preferredID),
                    route: preferredID == ProviderID.appleFoundationModels ? .onDeviceOnly : .localNetworkOnly
                ),
                fallbackIDs: Array(providerIDs.dropFirst())
            )

        case .whisperLocal, .appleSpeech:
            return CorrectionProviderPlan(
                preferred: descriptor(id: ProviderID.deterministicCorrector, name: "Built-in", route: .onDeviceOnly),
                fallbackIDs: []
            )
        }
    }

    /// Selects the wire contract from the endpoint's API path. Ollama serves both contracts on
    /// port 11434, so port-based routing can pair an OpenAI path with an incompatible native body.
    static func localCorrectionProviderID(for endpoint: URL) -> String {
        guard let route = try? LocalCorrectionEndpointRoute.resolve(endpoint) else {
            // Preferences accepts custom OpenAI-compatible paths; retain that general-purpose
            // provider as the safe default and let its readiness probe report a bad route.
            return ProviderID.openAICompatibleCorrector
        }
        return route.isOllamaNative ? ProviderID.ollamaCorrector : ProviderID.openAICompatibleCorrector
    }

    /// Ordered model-backed providers for Local AI. The deterministic corrector is the registry's
    /// universal final floor and is intentionally not duplicated in every snapshot.
    public static func localCorrectionProviderIDs(
        for endpoint: URL,
        preferAppleFoundationModels: Bool
    ) -> [String] {
        let loopbackID = localCorrectionProviderID(for: endpoint)
        return preferAppleFoundationModels
            ? [ProviderID.appleFoundationModels, loopbackID]
            : [loopbackID]
    }

    private static func correctionProviderName(for providerID: String) -> String {
        switch providerID {
        case ProviderID.appleFoundationModels: return "Apple Intelligence"
        case ProviderID.ollamaCorrector: return "Ollama"
        default: return "Local endpoint"
        }
    }

    private static func descriptor(
        id: String,
        name: String,
        route: PrivacyRoute
    ) -> CorrectionProviderDescriptor {
        CorrectionProviderDescriptor(
            id: id,
            displayName: name,
            modelVersion: "1",
            privacyRoute: route,
            supportsStructuredOutput: false
        )
    }

    // MARK: - Policy

    /// Translates the user's tone and formatting preferences into the correction policy
    /// the validator enforces. Verbatim mode maps to `.exact`, which disables every
    /// rewriting permission — the transcript is delivered as recognized.
    public static func correctionPolicy(tone: ToneCategory) -> CorrectionPolicy {
        correctionPolicy(
            tone: tone,
            verbatim: VoicePreferences.isVerbatimModeEnabled || VoicePreferences.tone == .verbatim
        )
    }

    static func correctionPolicy(tone: ToneCategory, verbatim: Bool) -> CorrectionPolicy {
        if verbatim {
            return CorrectionPolicy(
                tone: .exact,
                allowDisfluencyRemoval: false,
                allowFalseStartRemoval: false,
                allowSpokenPunctuation: false,
                allowNumberFormatting: false,
                preserveProtectedSpans: true
            )
        }

        return CorrectionPolicy(
            tone: correctionTone(for: tone),
            allowDisfluencyRemoval: VoicePreferences.isRemoveDisfluenciesEnabled,
            allowFalseStartRemoval: VoicePreferences.isRemoveDisfluenciesEnabled,
            allowSpokenPunctuation: VoicePreferences.isAutoPunctuateEnabled,
            allowNumberFormatting: VoicePreferences.isAutoPunctuateEnabled,
            preserveProtectedSpans: true
        )
    }

    struct RetranscriptionPlan: Sendable {
        let speechProviderID: String
        let correctionProviderID: String
        let correctionFallbackProviderIDs: [String]
        let privacyRoute: PrivacyRoute
        let toneCategory: ToneCategory
        let correctionPolicy: CorrectionPolicy
    }

    static func retranscriptionPlan(
        for session: RecoverableVoiceSession,
        engine: TranscriptionEngine?,
        tone: DictationTone?
    ) -> RetranscriptionPlan {
        let route: PrivacyRoute
        let speechProviderID: String
        let correctionProviderID: String
        let correctionFallbackProviderIDs: [String]

        if let engine {
            route = privacyRoute(for: engine)
            speechProviderID = speechProvider(for: engine, route: route).id
            let correctionPlan = correctionProviderPlan(for: engine, route: route)
            correctionProviderID = correctionPlan.preferred.id
            correctionFallbackProviderIDs = correctionPlan.fallbackIDs
        } else {
            route = session.snapshot.privacyRoute
            speechProviderID = session.snapshot.speechProvider.id
            correctionProviderID = session.snapshot.correctionProvider.id
            correctionFallbackProviderIDs = session.snapshot.correctionFallbackProviderIDs
        }

        let toneCategory: ToneCategory
        let policy: CorrectionPolicy
        if let tone {
            switch tone {
            case .natural:
                toneCategory = ToneCategory.category(forBundleID: session.snapshot.targetLease.bundleIdentifier)
                policy = correctionPolicy(tone: toneCategory, verbatim: false)
            case .email:
                toneCategory = .email
                policy = correctionPolicy(tone: .email, verbatim: false)
            case .chat:
                toneCategory = .personalChat
                policy = correctionPolicy(tone: .personalChat, verbatim: false)
            case .code:
                toneCategory = .code
                policy = correctionPolicy(tone: .code, verbatim: false)
            case .verbatim:
                toneCategory = .neutral
                policy = correctionPolicy(tone: .neutral, verbatim: true)
            }
        } else {
            toneCategory = session.snapshot.toneCategory
            policy = session.snapshot.correctionPolicy
        }

        return RetranscriptionPlan(
            speechProviderID: speechProviderID,
            correctionProviderID: correctionProviderID,
            correctionFallbackProviderIDs: correctionFallbackProviderIDs,
            privacyRoute: route,
            toneCategory: toneCategory,
            correctionPolicy: policy
        )
    }

    public static func correctionTone(for tone: ToneCategory) -> CorrectionTone {
        switch tone {
        case .email: return .professional
        case .workChat: return .standard
        case .personalChat: return .casual
        case .code: return .code
        case .neutral: return .standard
        }
    }
}
