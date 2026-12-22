import AVFoundation
import Foundation

/// Persistence for Voice Dictation and Speech Output preferences (`devtype.voice.*`).
public enum VoicePreferences {
    public static let toneKey = "devtype.voice.tone"
    public static let autoPunctuateKey = "devtype.voice.autoPunctuate"
    public static let removeDisfluenciesKey = "devtype.voice.removeDisfluencies"
    public static let soundFeedbackKey = "devtype.voice.soundFeedback"
    public static let realTimeTypingKey = "devtype.voice.realTimeTyping"
    public static let liveDeliveryModeKey = "devtype.voice.liveDeliveryMode"
    public static let customDictionaryKey = "devtype.voice.customDictionary"
    public static let pushToTalkShortcutKey = "devtype.voice.hotkey"
    public static let activationModeKey = "devtype.voice.activationMode"
    public static let transcriptionEngineKey = "devtype.voice.transcriptionEngine"
    public static let verbatimModeKey = "devtype.voice.verbatimMode"
    public static let perAppToneOverridesKey = "devtype.voice.perAppToneOverrides"
    public static let localLLMEndpointKey = "devtype.voice.localLLMEndpoint"
    public static let localLLMModelKey = "devtype.voice.localLLMModel"
    public static let localLLMTimeoutKey = "devtype.voice.localLLMTimeout"
    public static let whisperEndpointKey = "devtype.voice.whisperEndpoint"
    public static let whisperModelKey = "devtype.voice.whisperModel"
    public static let dictationLanguageKey = "devtype.voice.dictationLanguage"
    public static let localTTSEndpointKey = "devtype.voice.localTTSEndpoint"
    public static let localTTSModelKey = "devtype.voice.localTTSModel"
    public static let localTTSVoiceKey = "devtype.voice.localTTSVoice"
    public static let voiceTracingKey = "devtype.voice.tracing"
    public static let cloudAudioConsentKey = "devtype.voice.cloudAudioConsent"
    public static let ttsEnabledKey = "devtype.voice.tts.enabled"
    public static let ttsProviderKey = "devtype.voice.tts.provider"
    public static let ttsVoiceIdentifierKey = "devtype.voice.tts.voiceIdentifier"
    public static let ttsLocalVoiceOverrideKey = "devtype.voice.tts.localVoiceOverride"
    public static let ttsAutoDetectLanguageKey = "devtype.voice.tts.autoDetectLanguage"
    public static let ttsRateKey = "devtype.voice.tts.rate"
    public static let ttsPitchKey = "devtype.voice.tts.pitch"
    public static let ttsVolumeKey = "devtype.voice.tts.volume"
    public static let audioRetentionSecondsKey = "devtype.voice.history.audioRetentionSeconds"
    public static let transcriptRetentionSecondsKey = "devtype.voice.history.transcriptRetentionSeconds"
    public static let historyMaxDiskBytesKey = "devtype.voice.history.maxDiskBytes"
    public static let historyMaxSessionsKey = "devtype.voice.history.maxSessions"
    /// The Speech Output card's keys are the playback actor's `tts.*` keys: one voice, one rate,
    /// one pitch and one volume, so what Preferences shows is what `SpeechSynthesisCoordinator`
    /// speaks with. The ranges and defaults below match `speechSynthesis*` exactly.
    public static let speechVoiceIdentifierKey = ttsVoiceIdentifierKey
    public static let speechLocalVoiceOverrideKey = ttsLocalVoiceOverrideKey
    public static let speechAutoDetectLanguageKey = ttsAutoDetectLanguageKey
    public static let speechRateKey = ttsRateKey
    public static let speechPitchKey = ttsPitchKey
    public static let speechVolumeKey = ttsVolumeKey

    // MARK: - Activation Mode

    /// How the dictation trigger activates and stops voice capture.
    public enum ActivationMode: String, CaseIterable, Equatable, Sendable {
        /// Hold the bound trigger to capture and release to transcribe and insert.
        case holdToTalk
        /// Press once to start hands-free capture and press again to stop.
        case toggle
        /// Hold to talk, or quick-tap below the hold threshold to lock hands-free.
        case hybrid

        public var localizationKey: String {
            switch self {
            case .holdToTalk: return "prefs.voice.activationMode.holdToTalk"
            case .toggle: return "prefs.voice.activationMode.toggle"
            case .hybrid: return "prefs.voice.activationMode.hybrid"
            }
        }
    }

    public static var activationMode: ActivationMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: activationModeKey),
                  let mode = ActivationMode(rawValue: raw) else {
                return .hybrid
            }
            return mode
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: activationModeKey)
        }
    }

    // MARK: - Tone

    public static var tone: DictationTone {
        get {
            guard let raw = UserDefaults.standard.string(forKey: toneKey),
                  let tone = DictationTone(rawValue: raw) else {
                return .natural
            }
            return tone
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: toneKey)
        }
    }

    // MARK: - Formatting Options

    public static var isAutoPunctuateEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: autoPunctuateKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: autoPunctuateKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: autoPunctuateKey)
        }
    }

    public static var isRemoveDisfluenciesEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: removeDisfluenciesKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: removeDisfluenciesKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: removeDisfluenciesKey)
        }
    }

    public static var isSoundFeedbackEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: soundFeedbackKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: soundFeedbackKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: soundFeedbackKey)
        }
    }

    /// What dictation does with recognized speech *while the user is still speaking*.
    ///
    /// Recognizing and typing are separate decisions, and conflating them cost the middle
    /// option. Live recognition is what fills the HUD; live typing is what mutates the
    /// user's document. Wanting the first without the second is the common case — you can
    /// see that it heard you, and your document changes exactly once, at the end, with the
    /// proofread text.
    public enum LiveDeliveryMode: String, CaseIterable, Sendable {
        /// Words are typed into the document as they are recognized, then reconciled against
        /// the corrected transcript at the end. Immediate, but the document is rewritten
        /// under the caret mid-sentence.
        case typeAsYouSpeak

        /// Words appear only in the dictation HUD. The document receives the finished,
        /// proofread transcript in a single insertion when the session ends.
        case previewInHUD

        /// No live recognition at all. The HUD shows only that it is listening, and the
        /// document receives the finished transcript in one insertion.
        case insertAtEnd

        /// Whether this mode needs the live recognizer running during capture.
        ///
        /// `insertAtEnd` is the only one that does not, and that has a real cost: no preview,
        /// and the separate Speech Recognition grant is not needed for the preview's sake.
        public var usesLiveRecognition: Bool { self != .insertAtEnd }

        /// Whether this mode writes into the user's document during capture.
        public var typesWhileSpeaking: Bool { self == .typeAsYouSpeak }

        public var localizationKey: String {
            switch self {
            case .typeAsYouSpeak: return "prefs.voice.liveDelivery.typeAsYouSpeak"
            case .previewInHUD: return "prefs.voice.liveDelivery.previewInHUD"
            case .insertAtEnd: return "prefs.voice.liveDelivery.insertAtEnd"
            }
        }
    }

    public static var liveDeliveryMode: LiveDeliveryMode {
        get {
            if let raw = UserDefaults.standard.string(forKey: liveDeliveryModeKey),
               let mode = LiveDeliveryMode(rawValue: raw) {
                return mode
            }
            // Migration from the original boolean. An existing "off" meant no live
            // recognition at all, so it maps to `insertAtEnd` — the setting keeps doing
            // exactly what it did before rather than silently gaining a preview.
            if UserDefaults.standard.object(forKey: realTimeTypingKey) != nil {
                return UserDefaults.standard.bool(forKey: realTimeTypingKey)
                    ? .typeAsYouSpeak
                    : .insertAtEnd
            }
            return .typeAsYouSpeak
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: liveDeliveryModeKey)
            // Kept in step so a downgrade, or any reader still on the boolean, sees a value
            // that agrees with the mode rather than a stale one.
            UserDefaults.standard.set(newValue.typesWhileSpeaking, forKey: realTimeTypingKey)
        }
    }

    /// Whether dictation types into the document while the user speaks.
    ///
    /// Thin accessor over `liveDeliveryMode`, which is the canonical setting.
    public static var isRealTimeTypingEnabled: Bool {
        get { liveDeliveryMode.typesWhileSpeaking }
        set { liveDeliveryMode = newValue ? .typeAsYouSpeak : .insertAtEnd }
    }

    // MARK: - Custom Dictionary

    public static var customDictionary: [String: String] {
        get {
            if case .value(let dict) = PersistedFileLoader.readDefaultsValue(
                [String: String].self, store: "Voice custom dictionary", key: customDictionaryKey
            ) { return dict }
            return defaultDictionary
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: customDictionaryKey)
            }
            WritingStyleMemoryStore.shared.syncVoiceDictionary(newValue)
        }
    }

    public static let defaultDictionary: [String: String] = [
        "dev type": "DevType",
        "fun asr": "Fun-ASR",
        "k8s": "Kubernetes",
        "swift pm": "SwiftPM",
        "gemini": "Gemini"
    ]

    public static func addDictionaryEntry(spoken: String, replacement: String) {
        let cleanSpoken = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSpoken.isEmpty, !cleanReplacement.isEmpty else { return }

        var dict = customDictionary
        dict[cleanSpoken] = cleanReplacement
        customDictionary = dict
    }

    public static func removeDictionaryEntry(spoken: String) {
        var dict = customDictionary
        dict.removeValue(forKey: spoken)
        customDictionary = dict
    }

    // MARK: - Transcription Engine

    /// The explicitly selected transcription engine. Fresh installs default to the local Apple
    /// recognizer; choosing Gemini never silently changes providers when credentials are missing.
    public static var transcriptionEngine: TranscriptionEngine {
        get {
            guard let raw = UserDefaults.standard.string(forKey: transcriptionEngineKey),
                  let engine = TranscriptionEngine(rawValue: raw) else {
                return .appleSpeech
            }
            return engine
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: transcriptionEngineKey)
        }
    }

    // MARK: - Whisper Model Selection

    /// Selected GGML model identifier for the embedded Whisper runtime.
    public static var whisperModel: String {
        get {
            guard let raw = UserDefaults.standard.string(forKey: whisperModelKey),
                  WhisperModelCatalog.descriptor(for: raw) != nil else {
                return WhisperServerSetup.defaultModel
            }
            return raw
        }
        set {
            guard WhisperModelCatalog.descriptor(for: newValue) != nil else {
                UserDefaults.standard.set(WhisperServerSetup.defaultModel, forKey: whisperModelKey)
                return
            }
            UserDefaults.standard.set(newValue, forKey: whisperModelKey)
        }
    }

    // MARK: - Dictation Language

    /// User-selected dictation language (`auto`, `system`, or an explicit locale identifier).
    public static var dictationLanguage: DictationLanguage {
        get {
            // Only curated options reach the recognizers; anything else stored here (a hand-edited
            // default, a removed option) falls back to the system language.
            guard let raw = UserDefaults.standard.string(forKey: dictationLanguageKey),
                  let language = DictationLanguage.curated(rawValue: raw) else {
                return .system
            }
            return language
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: dictationLanguageKey)
        }
    }

    /// The effective engine preserves the user's explicit provider choice. Provider-specific
    /// prerequisites are enforced by the typed preflight and again at the provider boundary.
    /// Credential state never changes the answer (see the seam below), so this does not pay
    /// for a Keychain read on main at every dictation start.
    public static var effectiveEngine: TranscriptionEngine {
        transcriptionEngine
    }

    /// Compatibility seam for callers that already obtained credential state. Credential state
    /// affects readiness, not provider identity; a missing key is not consent to invoke Apple.
    public static func effectiveEngine(
        preferred: TranscriptionEngine,
        keyState: GeminiAPIKeyStore.ReadState
    ) -> TranscriptionEngine {
        _ = keyState
        return preferred
    }

    /// Explicit acknowledgement required before a cloud recognizer uploads recorded audio.
    /// Selecting an engine or saving an API key is not consent by itself.
    public static var hasCloudAudioConsent: Bool {
        get { UserDefaults.standard.bool(forKey: cloudAudioConsentKey) }
        set { UserDefaults.standard.set(newValue, forKey: cloudAudioConsentKey) }
    }

    // MARK: - Verbatim Mode

    /// When enabled, bypasses all model cleanup — raw transcript only.
    public static var isVerbatimModeEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: verbatimModeKey) }
        set { UserDefaults.standard.set(newValue, forKey: verbatimModeKey) }
    }

    // MARK: - Per-App Tone Overrides

    /// User-customizable bundle-id → ToneCategory overrides.
    /// Augments `ToneCategory.category(forBundleID:)` with user preferences.
    public static var perAppToneOverrides: [String: String] {
        get {
            if case .value(let dict) = PersistedFileLoader.readDefaultsValue(
                [String: String].self, store: "Voice per-app tone overrides", key: perAppToneOverridesKey
            ) { return dict }
            return [:]
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: perAppToneOverridesKey)
            }
        }
    }

    public static func setPerAppToneOverride(_ tone: ToneCategory, forBundleID bundleID: String) {
        let cleanBundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBundleID.isEmpty else { return }

        var overrides = perAppToneOverrides
        overrides[cleanBundleID] = tone.rawValue
        perAppToneOverrides = overrides
    }

    public static func removePerAppToneOverride(forBundleID bundleID: String) {
        let cleanBundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBundleID.isEmpty else { return }

        var overrides = perAppToneOverrides
        overrides.removeValue(forKey: cleanBundleID)
        perAppToneOverrides = overrides
    }

    /// Resolves the effective tone category for a given app, checking `AppRuleStore` per-app
    /// intent overrides first, then legacy per-app tone overrides, then any non-natural global
    /// Output Tone selection, and finally the app's default category.
    public static func effectiveToneCategory(
        forBundleID bundleID: String?,
        appRuleStore: AppRuleStore = .shared
    ) -> ToneCategory {
        if let bundleID,
           let ruleProfile = appRuleStore.aiIntentProfile(for: bundleID) {
            return ruleProfile.voiceToneCategory
        }
        if let bundleID,
           let overrideRaw = perAppToneOverrides[bundleID],
           let override = ToneCategory(rawValue: overrideRaw) {
            return override
        }
        switch tone {
        case .natural:
            return ToneCategory.category(forBundleID: bundleID)
        case .email:
            return .email
        case .chat:
            return .personalChat
        case .code:
            return .code
        case .verbatim:
            return .neutral
        }
    }

    // MARK: - Local LLM Configuration

    /// The local OpenAI-compatible or Ollama endpoint URL (e.g. `http://localhost:11434/v1/chat/completions` or `http://localhost:1234/v1/chat/completions`).
    /// Whether the trace defaults on when the user has never chosen.
    ///
    /// This records what the user dictates, so release builds must keep it off unless the
    /// user explicitly enables it in Voice preferences. `Scripts/release-preflight.sh`
    /// independently enforces this privacy boundary.
    public static let voiceTracingDefaultsOn = false

    /// Records the live dictation path — including the dictated text — to a local file.
    /// See `VoiceDiagnosticsRecorder`.
    public static var isVoiceTracingEnabled: Bool {
        get {
            guard UserDefaults.standard.object(forKey: voiceTracingKey) != nil else {
                return voiceTracingDefaultsOn
            }
            return UserDefaults.standard.bool(forKey: voiceTracingKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: voiceTracingKey) }
    }

    public static let defaultWhisperEndpoint = URL(string: "http://127.0.0.1:8080/inference")!
    public static let defaultLocalLLMEndpoint = URL(string: "http://localhost:11434/v1/chat/completions")!
    public static let defaultLocalTTSEndpoint = URL(string: "http://127.0.0.1:8880/v1/audio/speech")!
    public static let defaultLocalTTSModel = "kokoro"
    public static let defaultLocalTTSVoice = "af_heart"

    /// Endpoint of a local `whisper.cpp` server. Both persisted values and writes are constrained
    /// here, then checked again by the transport. A stale or externally-written remote default is
    /// removed and heals to the loopback default before any provider can observe it.
    public static var whisperEndpoint: URL {
        get {
            validatedStoredEndpoint(forKey: whisperEndpointKey, fallback: defaultWhisperEndpoint)
        }
        set {
            _ = setWhisperEndpoint(newValue)
        }
    }

    @discardableResult
    public static func setWhisperEndpoint(_ endpoint: URL) -> Bool {
        setLocalEndpoint(endpoint, forKey: whisperEndpointKey)
    }

    public static var localLLMEndpoint: URL {
        get {
            validatedStoredEndpoint(forKey: localLLMEndpointKey, fallback: defaultLocalLLMEndpoint)
        }
        set {
            _ = setLocalLLMEndpoint(newValue)
        }
    }

    @discardableResult
    public static func setLocalLLMEndpoint(_ endpoint: URL) -> Bool {
        setLocalEndpoint(endpoint, forKey: localLLMEndpointKey)
    }

    /// Loopback endpoint of a local neural TTS server (such as Piper or Kokoro).
    /// Validated with `LocalEndpointSecurity` on both write and read; a stale or non-loopback
    /// persisted value is cleared and heals to the loopback default.
    public static var localTTSEndpoint: URL {
        get {
            validatedStoredEndpoint(forKey: localTTSEndpointKey, fallback: defaultLocalTTSEndpoint)
        }
        set {
            _ = setLocalTTSEndpoint(newValue)
        }
    }

    @discardableResult
    public static func setLocalTTSEndpoint(_ endpoint: URL) -> Bool {
        setLocalEndpoint(endpoint, forKey: localTTSEndpointKey)
    }

    /// Model identifier sent to the local neural TTS server (e.g. `kokoro`, `piper`).
    public static var localTTSModel: String {
        get {
            let stored = UserDefaults.standard.string(forKey: localTTSModelKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return stored.isEmpty ? defaultLocalTTSModel : stored
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                UserDefaults.standard.removeObject(forKey: localTTSModelKey)
            } else {
                UserDefaults.standard.set(trimmed, forKey: localTTSModelKey)
            }
        }
    }

    /// Voice identifier sent to the local neural TTS server (e.g. `af_heart`, `en_US-lessac-medium`).
    public static var localTTSVoice: String {
        get {
            let stored = UserDefaults.standard.string(forKey: localTTSVoiceKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return stored.isEmpty ? defaultLocalTTSVoice : stored
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                UserDefaults.standard.removeObject(forKey: localTTSVoiceKey)
            } else {
                UserDefaults.standard.set(trimmed, forKey: localTTSVoiceKey)
            }
        }
    }

    private static func setLocalEndpoint(_ endpoint: URL, forKey key: String) -> Bool {
        guard LocalEndpointSecurity.isValid(endpoint) else { return false }
        UserDefaults.standard.set(endpoint.absoluteString, forKey: key)
        return true
    }

    private static func validatedStoredEndpoint(forKey key: String, fallback: URL) -> URL {
        guard let string = UserDefaults.standard.string(forKey: key) else { return fallback }
        guard let endpoint = URL(string: string), LocalEndpointSecurity.isValid(endpoint) else {
            UserDefaults.standard.removeObject(forKey: key)
            return fallback
        }
        return endpoint
    }

    /// The model name identifier to pass to the local LLM server (e.g. `llama3.2`, `qwen2.5`, `mistral`).
    public static var localLLMModel: String {
        get {
            UserDefaults.standard.string(forKey: localLLMModelKey) ?? "llama3.2"
        }
        set {
            UserDefaults.standard.set(newValue, forKey: localLLMModelKey)
        }
    }

    /// Watchdog timeout in seconds for local LLM cleanup before falling back to raw transcript.
    /// Keeps user dictation fast and responsive (default: 3.0s).
    public static var localLLMTimeout: TimeInterval {
        get {
            let val = UserDefaults.standard.double(forKey: localLLMTimeoutKey)
            return val > 0 ? val : 3.0
        }
        set {
            UserDefaults.standard.set(newValue, forKey: localLLMTimeoutKey)
        }
    }

    public static let customVoiceTriggersKey = "devtype.voice.customTriggers"
    public static let voiceWakeWordsKey = "devtype.voice.wakeWords"
    public static let proofreadBeforeInsertKey = "devtype.voice.proofreadBeforeInsert"

    /// Runs an Apple Intelligence proofread pass over every dictation before it is inserted.
    ///
    /// Off by default: it adds a round trip before the text lands, and the deterministic
    /// cleanup is already enough for most dictation. Worth turning on when what you dictate
    /// goes somewhere it will be read — email, documentation, a pull request.
    ///
    /// It replaces the correction stage rather than adding a second pass, so it inherits the
    /// protected spans, the validator and the fallback-to-raw that stage already has.
    public static var isProofreadBeforeInsertEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: proofreadBeforeInsertKey) }
        set { UserDefaults.standard.set(newValue, forKey: proofreadBeforeInsertKey) }
    }

    /// Words that mark an utterance as a command rather than dictation: "dev rewrite this".
    ///
    /// A wake word is optional — "rewrite this" still works — but speaking one makes the
    /// intent unambiguous, which matters when the thing being dictated could itself read as
    /// a command.
    public static var voiceCommandWakeWords: [String] {
        get {
            guard let stored = UserDefaults.standard.stringArray(forKey: voiceWakeWordsKey),
                  !stored.isEmpty else {
                return ["dev", "ai"]
            }
            return stored
        }
        set { UserDefaults.standard.set(newValue, forKey: voiceWakeWordsKey) }
    }

    // MARK: - Custom Voice AI Triggers

    public static var customVoiceTriggers: [String: String] {
        get {
            if case .value(let dict) = PersistedFileLoader.readDefaultsValue(
                [String: String].self, store: "Voice custom triggers", key: customVoiceTriggersKey
            ) { return dict }
            return defaultVoiceTriggers
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: customVoiceTriggersKey)
            }
        }
    }

    public static let defaultVoiceTriggers: [String: String] = [
        "rephrase": "paraphrase",
        "rewrite": "rewrite",
        "expand": "expand",
        "condense": "condense",
        "merge": "mergerewrite",
        "merge notes": "mergerewrite",
        "prompt enhance": "promptenhance",
        "enhance prompt": "promptenhance",
        "proofread": "proofread",
        "fix grammar": "proofread",
        "explain code": "explaincode",
        "docstring": "docstring",
        "document code": "docstring",
        "fix bug": "fixcode",
        "fix code": "fixcode",
        "to json": "tojson",
        "unit tests": "unittests",
        "git commit": "gitcommit",
        "explain regex": "explainregex",
        "sql query": "sqlquery"
    ]

    public static func addVoiceTrigger(phrase: String, action: String) {
        let cleanPhrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanAction = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanPhrase.isEmpty, !cleanAction.isEmpty else { return }

        var triggers = customVoiceTriggers
        triggers[cleanPhrase] = cleanAction
        customVoiceTriggers = triggers
    }

    public static func removeVoiceTrigger(phrase: String) {
        let cleanPhrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var triggers = customVoiceTriggers
        triggers.removeValue(forKey: cleanPhrase)
        customVoiceTriggers = triggers
    }

    // MARK: - Speech Synthesis (TTS)

    /// Active speech synthesis provider for Read Aloud and Preferences voice previews.
    /// Defaults to `.appleSpeech` (strictly on-device). `.localNeuralTTS` is an explicit
    /// user choice that routes speech to the configured loopback neural TTS server.
    public enum SpeechSynthesisProvider: String, CaseIterable, Equatable, Hashable, Sendable {
        case appleSpeech
        case localNeuralTTS

        public var localizationKey: String {
            switch self {
            case .appleSpeech: return "prefs.voice.speech.provider.appleSpeech"
            case .localNeuralTTS: return "prefs.voice.speech.provider.localNeuralTTS"
            }
        }

        public var privacyRoute: PrivacyRoute {
            switch self {
            case .appleSpeech: return .onDeviceOnly
            case .localNeuralTTS: return .localNetworkOnly
            }
        }

        public var providerID: String {
            switch self {
            case .appleSpeech: return SynthesisProviderRegistry.ProviderID.appleSpeechSynthesis
            case .localNeuralTTS: return SynthesisProviderRegistry.ProviderID.localNeuralTTS
            }
        }
    }

    /// Selected speech synthesis provider (default: `.appleSpeech`).
    public static var speechSynthesisProvider: SpeechSynthesisProvider {
        get {
            guard let raw = UserDefaults.standard.string(forKey: ttsProviderKey),
                  let provider = SpeechSynthesisProvider(rawValue: raw) else {
                return .appleSpeech
            }
            return provider
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: ttsProviderKey)
        }
    }

    public static let defaultSpeechSynthesisRate: Float = 0.5
    public static let defaultSpeechSynthesisPitch: Float = 1.0
    public static let defaultSpeechSynthesisVolume: Float = 1.0

    public static let speechSynthesisEnabledDidChangeNotification = Notification.Name(
        "devtype.voice.tts.enabledDidChange"
    )
    public static let speechSynthesisEnabledUserInfoKey = "isEnabled"

    public static var isSpeechSynthesisEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: ttsEnabledKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: ttsEnabledKey)
        }
        set {
            let previous = isSpeechSynthesisEnabled
            UserDefaults.standard.set(newValue, forKey: ttsEnabledKey)
            guard previous != newValue else { return }
            postSpeechSynthesisEnabledDidChange(newValue)
        }
    }

    private static func postSpeechSynthesisEnabledDidChange(_ isEnabled: Bool) {
        let post = {
            NotificationCenter.default.post(
                name: speechSynthesisEnabledDidChangeNotification,
                object: nil,
                userInfo: [speechSynthesisEnabledUserInfoKey: isEnabled]
            )
        }
        if Thread.isMainThread {
            post()
        } else {
            DispatchQueue.main.async(execute: post)
        }
    }

    /// Allows high-confidence on-device language detection to temporarily switch away from a
    /// pinned single-language voice when speaking foreign-language snippets. Defaults to `true`.
    public static var isAutoDetectSpeechLanguageEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: ttsAutoDetectLanguageKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: ttsAutoDetectLanguageKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: ttsAutoDetectLanguageKey)
        }
    }

    public static var speechSynthesisVoiceIdentifier: String? {
        get {
            validatedStoredSpeechVoiceIdentifier(forKey: ttsVoiceIdentifierKey)
        }
        set {
            storeValidatedSpeechVoiceIdentifier(newValue, forKey: ttsVoiceIdentifierKey)
        }
    }

    private static func validatedStoredSpeechVoiceIdentifier(forKey key: String) -> String? {
        guard let raw = UserDefaults.standard.string(forKey: key) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              OnDeviceVoiceFilter.isPermittedIdentifier(trimmed, privacyRoute: .onDeviceOnly) else {
            UserDefaults.standard.removeObject(forKey: key)
            return nil
        }
        return trimmed
    }

    private static func storeValidatedSpeechVoiceIdentifier(_ identifier: String?, forKey key: String) {
        guard let trimmed = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              OnDeviceVoiceFilter.isPermittedIdentifier(trimmed, privacyRoute: .onDeviceOnly) else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        UserDefaults.standard.set(trimmed, forKey: key)
    }

    public static var speechSynthesisRate: Float {
        get {
            guard UserDefaults.standard.object(forKey: ttsRateKey) != nil else {
                return defaultSpeechSynthesisRate
            }
            return clamp(UserDefaults.standard.float(forKey: ttsRateKey), min: 0.0, max: 1.0, fallback: defaultSpeechSynthesisRate)
        }
        set {
            UserDefaults.standard.set(clamp(newValue, min: 0.0, max: 1.0, fallback: defaultSpeechSynthesisRate), forKey: ttsRateKey)
        }
    }

    public static var speechSynthesisPitch: Float {
        get {
            guard UserDefaults.standard.object(forKey: ttsPitchKey) != nil else {
                return defaultSpeechSynthesisPitch
            }
            return clamp(UserDefaults.standard.float(forKey: ttsPitchKey), min: 0.5, max: 2.0, fallback: defaultSpeechSynthesisPitch)
        }
        set {
            UserDefaults.standard.set(clamp(newValue, min: 0.5, max: 2.0, fallback: defaultSpeechSynthesisPitch), forKey: ttsPitchKey)
        }
    }

    public static var speechSynthesisVolume: Float {
        get {
            guard UserDefaults.standard.object(forKey: ttsVolumeKey) != nil else {
                return defaultSpeechSynthesisVolume
            }
            return clamp(UserDefaults.standard.float(forKey: ttsVolumeKey), min: 0.0, max: 1.0, fallback: defaultSpeechSynthesisVolume)
        }
        set {
            UserDefaults.standard.set(clamp(newValue, min: 0.0, max: 1.0, fallback: defaultSpeechSynthesisVolume), forKey: ttsVolumeKey)
        }
    }

    private static func clamp(_ value: Float, min lower: Float, max upper: Float, fallback: Float) -> Float {
        guard value.isFinite else { return fallback }
        return Swift.min(Swift.max(value, lower), upper)
    }

    // MARK: - Speech Output

    public static let speechRateRange: ClosedRange<Float> =
        AVSpeechUtteranceMinimumSpeechRate...AVSpeechUtteranceMaximumSpeechRate
    public static let defaultSpeechRate: Float = AVSpeechUtteranceDefaultSpeechRate

    public static let speechPitchRange: ClosedRange<Float> = 0.5...2.0
    public static let defaultSpeechPitch: Float = 1.0

    public static let speechVolumeRange: ClosedRange<Float> = 0.0...1.0
    public static let defaultSpeechVolume: Float = 1.0

    public static func clampSpeechRate(_ value: Float) -> Float {
        clampSpeechValue(value, range: speechRateRange, defaultValue: defaultSpeechRate)
    }

    public static func clampSpeechPitch(_ value: Float) -> Float {
        clampSpeechValue(value, range: speechPitchRange, defaultValue: defaultSpeechPitch)
    }

    public static func clampSpeechVolume(_ value: Float) -> Float {
        clampSpeechValue(value, range: speechVolumeRange, defaultValue: defaultSpeechVolume)
    }

    private static func clampSpeechValue(
        _ value: Float,
        range: ClosedRange<Float>,
        defaultValue: Float
    ) -> Float {
        guard value.isFinite else { return defaultValue }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// Device-local speech voice override that takes precedence over the synced voice on this Mac
    /// without ever entering `SyncedPreferencesSnapshot`.
    public enum LocalSpeechVoiceOverride: Equatable, Hashable, Sendable {
        /// Explicitly use System Default on this Mac while keeping the synced voice for other Macs.
        case systemDefault
        /// Pin an installed Apple voice identifier on this Mac only.
        case voice(String)
    }

    /// Preferred macOS speech synthesis voice identifier (synced across Macs), or `nil` for System Default.
    public static var speechVoiceIdentifier: String? {
        get {
            validatedStoredSpeechVoiceIdentifier(forKey: speechVoiceIdentifierKey)
        }
        set {
            storeValidatedSpeechVoiceIdentifier(newValue, forKey: speechVoiceIdentifierKey)
        }
    }

    /// Device-local speech voice override for this Mac only, or `nil` to follow `speechVoiceIdentifier`.
    /// Excluded from `SyncedPreferencesStore` export and import.
    public static var localSpeechVoiceOverride: LocalSpeechVoiceOverride? {
        get {
            guard let raw = UserDefaults.standard.string(forKey: speechLocalVoiceOverrideKey) else {
                return nil
            }
            if raw.isEmpty {
                return .systemDefault
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  OnDeviceVoiceFilter.isPermittedIdentifier(trimmed, privacyRoute: .onDeviceOnly) else {
                UserDefaults.standard.removeObject(forKey: speechLocalVoiceOverrideKey)
                return nil
            }
            return .voice(trimmed)
        }
        set {
            switch newValue {
            case nil:
                UserDefaults.standard.removeObject(forKey: speechLocalVoiceOverrideKey)
            case .systemDefault:
                UserDefaults.standard.set("", forKey: speechLocalVoiceOverrideKey)
            case .voice(let identifier):
                let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty,
                      OnDeviceVoiceFilter.isPermittedIdentifier(trimmed, privacyRoute: .onDeviceOnly) else {
                    UserDefaults.standard.removeObject(forKey: speechLocalVoiceOverrideKey)
                    return
                }
                UserDefaults.standard.set(trimmed, forKey: speechLocalVoiceOverrideKey)
            }
        }
    }

    /// Effective speech voice identifier on this Mac after applying `localSpeechVoiceOverride`
    /// ahead of the synced `speechVoiceIdentifier`. Returns `nil` when System Default applies.
    public static var effectiveSpeechVoiceIdentifier: String? {
        if let localOverride = localSpeechVoiceOverride {
            switch localOverride {
            case .systemDefault:
                return nil
            case .voice(let identifier):
                return identifier
            }
        }
        return speechVoiceIdentifier
    }

    /// Speaking rate clamped to `AVSpeechUtterance` bounds (`speechRateRange`).
    public static var speechRate: Float {
        get {
            guard UserDefaults.standard.object(forKey: speechRateKey) != nil else {
                return defaultSpeechRate
            }
            return clampSpeechRate(UserDefaults.standard.float(forKey: speechRateKey))
        }
        set {
            UserDefaults.standard.set(clampSpeechRate(newValue), forKey: speechRateKey)
        }
    }

    /// Pitch multiplier clamped to `AVSpeechUtterance` bounds (`0.5...2.0`).
    public static var speechPitch: Float {
        get {
            guard UserDefaults.standard.object(forKey: speechPitchKey) != nil else {
                return defaultSpeechPitch
            }
            return clampSpeechPitch(UserDefaults.standard.float(forKey: speechPitchKey))
        }
        set {
            UserDefaults.standard.set(clampSpeechPitch(newValue), forKey: speechPitchKey)
        }
    }

    /// Output volume clamped to `AVSpeechUtterance` bounds (`0.0...1.0`).
    public static var speechVolume: Float {
        get {
            guard UserDefaults.standard.object(forKey: speechVolumeKey) != nil else {
                return defaultSpeechVolume
            }
            return clampSpeechVolume(UserDefaults.standard.float(forKey: speechVolumeKey))
        }
        set {
            UserDefaults.standard.set(clampSpeechVolume(newValue), forKey: speechVolumeKey)
        }
    }

    /// Restores speech output voice and cadence preferences to their defaults.
    public static func resetSpeechOutputDefaults() {
        UserDefaults.standard.removeObject(forKey: speechVoiceIdentifierKey)
        UserDefaults.standard.removeObject(forKey: speechLocalVoiceOverrideKey)
        UserDefaults.standard.removeObject(forKey: speechAutoDetectLanguageKey)
        UserDefaults.standard.removeObject(forKey: speechRateKey)
        UserDefaults.standard.removeObject(forKey: speechPitchKey)
        UserDefaults.standard.removeObject(forKey: speechVolumeKey)
    }

    // MARK: - Dictation History & Retention

    public static let defaultAudioRetentionSeconds: TimeInterval = 24 * 60 * 60
    public static let defaultTranscriptRetentionSeconds: TimeInterval = 7 * 24 * 60 * 60
    public static let defaultHistoryMaxDiskBytes: Int64 = 250 * 1_024 * 1_024
    public static let defaultHistoryMaxSessions: Int = 50
    public static let minimumHistoryMaxDiskBytes: Int64 = 1 * 1_024 * 1_024

    public enum AudioRetentionPreset: TimeInterval, CaseIterable, Sendable {
        case oneHour = 3_600
        case twentyFourHours = 86_400
        case threeDays = 259_200
        case sevenDays = 604_800
        case thirtyDays = 2_592_000

        public var localizationKey: String {
            switch self {
            case .oneHour: return "prefs.voice.history.retention.1h"
            case .twentyFourHours: return "prefs.voice.history.retention.24h"
            case .threeDays: return "prefs.voice.history.retention.3d"
            case .sevenDays: return "prefs.voice.history.retention.7d"
            case .thirtyDays: return "prefs.voice.history.retention.30d"
            }
        }
    }

    public enum TranscriptRetentionPreset: TimeInterval, CaseIterable, Sendable {
        case twentyFourHours = 86_400
        case sevenDays = 604_800
        case thirtyDays = 2_592_000
        case ninetyDays = 7_776_000

        public var localizationKey: String {
            switch self {
            case .twentyFourHours: return "prefs.voice.history.retention.24h"
            case .sevenDays: return "prefs.voice.history.retention.7d"
            case .thirtyDays: return "prefs.voice.history.retention.30d"
            case .ninetyDays: return "prefs.voice.history.retention.90d"
            }
        }
    }

    public enum HistoryDiskCapPreset: Int64, CaseIterable, Sendable {
        case mb100 = 104_857_600
        case mb250 = 262_144_000
        case mb500 = 524_288_000
        case gb1 = 1_073_741_824

        public var localizationKey: String {
            switch self {
            case .mb100: return "prefs.voice.history.diskCap.100mb"
            case .mb250: return "prefs.voice.history.diskCap.250mb"
            case .mb500: return "prefs.voice.history.diskCap.500mb"
            case .gb1: return "prefs.voice.history.diskCap.1gb"
            }
        }
    }

    /// How long `capture.caf` recordings are retained before audio-only pruning removes them
    /// while leaving lightweight JSON transcripts readable.
    public static var audioRetentionSeconds: TimeInterval {
        get {
            guard UserDefaults.standard.object(forKey: audioRetentionSecondsKey) != nil else {
                return defaultAudioRetentionSeconds
            }
            let value = UserDefaults.standard.double(forKey: audioRetentionSecondsKey)
            guard value.isFinite, value >= 0 else { return defaultAudioRetentionSeconds }
            return value
        }
        set {
            let sanitized = (newValue.isFinite && newValue >= 0) ? newValue : defaultAudioRetentionSeconds
            UserDefaults.standard.set(sanitized, forKey: audioRetentionSecondsKey)
        }
    }

    /// How long delivered dictation transcript directories are retained on disk.
    public static var transcriptRetentionSeconds: TimeInterval {
        get {
            guard UserDefaults.standard.object(forKey: transcriptRetentionSecondsKey) != nil else {
                return defaultTranscriptRetentionSeconds
            }
            let value = UserDefaults.standard.double(forKey: transcriptRetentionSecondsKey)
            guard value.isFinite, value > 0 else { return defaultTranscriptRetentionSeconds }
            return value
        }
        set {
            let sanitized = (newValue.isFinite && newValue > 0) ? newValue : defaultTranscriptRetentionSeconds
            UserDefaults.standard.set(sanitized, forKey: transcriptRetentionSecondsKey)
        }
    }

    /// Maximum combined on-disk bytes for persisted dictation sessions before pruning evicts
    /// oldest audio recordings first, then oldest sessions.
    public static var historyMaxDiskBytes: Int64 {
        get {
            guard UserDefaults.standard.object(forKey: historyMaxDiskBytesKey) != nil else {
                return defaultHistoryMaxDiskBytes
            }
            let value = Int64(UserDefaults.standard.integer(forKey: historyMaxDiskBytesKey))
            return value >= minimumHistoryMaxDiskBytes ? value : defaultHistoryMaxDiskBytes
        }
        set {
            let sanitized = max(minimumHistoryMaxDiskBytes, newValue)
            UserDefaults.standard.set(Int(min(sanitized, Int64(Int.max))), forKey: historyMaxDiskBytesKey)
        }
    }

    /// Maximum number of retained dictation session directories.
    public static var historyMaxSessions: Int {
        get {
            guard UserDefaults.standard.object(forKey: historyMaxSessionsKey) != nil else {
                return defaultHistoryMaxSessions
            }
            let value = UserDefaults.standard.integer(forKey: historyMaxSessionsKey)
            return value > 0 ? min(value, 500) : defaultHistoryMaxSessions
        }
        set {
            let sanitized = min(max(1, newValue), 500)
            UserDefaults.standard.set(sanitized, forKey: historyMaxSessionsKey)
        }
    }

    public static func resetAllForTesting() {
        UserDefaults.standard.removeObject(forKey: toneKey)
        UserDefaults.standard.removeObject(forKey: autoPunctuateKey)
        UserDefaults.standard.removeObject(forKey: removeDisfluenciesKey)
        UserDefaults.standard.removeObject(forKey: soundFeedbackKey)
        UserDefaults.standard.removeObject(forKey: realTimeTypingKey)
        UserDefaults.standard.removeObject(forKey: liveDeliveryModeKey)
        UserDefaults.standard.removeObject(forKey: activationModeKey)
        UserDefaults.standard.removeObject(forKey: customDictionaryKey)
        UserDefaults.standard.removeObject(forKey: customVoiceTriggersKey)
        UserDefaults.standard.removeObject(forKey: voiceWakeWordsKey)
        UserDefaults.standard.removeObject(forKey: proofreadBeforeInsertKey)
        UserDefaults.standard.removeObject(forKey: transcriptionEngineKey)
        UserDefaults.standard.removeObject(forKey: verbatimModeKey)
        UserDefaults.standard.removeObject(forKey: perAppToneOverridesKey)
        UserDefaults.standard.removeObject(forKey: localLLMEndpointKey)
        UserDefaults.standard.removeObject(forKey: localLLMModelKey)
        UserDefaults.standard.removeObject(forKey: localLLMTimeoutKey)
        UserDefaults.standard.removeObject(forKey: whisperEndpointKey)
        UserDefaults.standard.removeObject(forKey: whisperModelKey)
        UserDefaults.standard.removeObject(forKey: dictationLanguageKey)
        UserDefaults.standard.removeObject(forKey: localTTSEndpointKey)
        UserDefaults.standard.removeObject(forKey: localTTSModelKey)
        UserDefaults.standard.removeObject(forKey: localTTSVoiceKey)
        UserDefaults.standard.removeObject(forKey: voiceTracingKey)
        UserDefaults.standard.removeObject(forKey: cloudAudioConsentKey)
        UserDefaults.standard.removeObject(forKey: ttsEnabledKey)
        UserDefaults.standard.removeObject(forKey: ttsProviderKey)
        UserDefaults.standard.removeObject(forKey: ttsVoiceIdentifierKey)
        UserDefaults.standard.removeObject(forKey: ttsLocalVoiceOverrideKey)
        UserDefaults.standard.removeObject(forKey: ttsAutoDetectLanguageKey)
        UserDefaults.standard.removeObject(forKey: ttsRateKey)
        UserDefaults.standard.removeObject(forKey: ttsPitchKey)
        UserDefaults.standard.removeObject(forKey: ttsVolumeKey)
        UserDefaults.standard.removeObject(forKey: audioRetentionSecondsKey)
        UserDefaults.standard.removeObject(forKey: transcriptRetentionSecondsKey)
        UserDefaults.standard.removeObject(forKey: historyMaxDiskBytesKey)
        UserDefaults.standard.removeObject(forKey: historyMaxSessionsKey)
        resetSpeechOutputDefaults()
    }
}
