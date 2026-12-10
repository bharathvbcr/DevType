import Foundation

/// Coordinates speech synthesis, safety gating, playback, and exclusive audio lifecycle with
/// dictation (`VoiceSessionCoordinator`).
///
/// Starting dictation calls `cancelActiveSynthesis()` so any in-flight loopback HTTP synthesis
/// request is aborted and `AVAudioPlayerNode` playback stops immediately.
public actor VoiceSynthesisCoordinator {
    public static let shared = VoiceSynthesisCoordinator()

    private let registry: SynthesisProviderRegistry
    private let player: any SynthesisPlaybackEngine
    private let safetyGate: SynthesisSafetyGate

    private var activeSessionID: VoiceSessionID?
    private var activeSynthesizer: (any SpeechSynthesizer)?
    private var activeTask: Task<Void, Error>?

    public init(
        registry: SynthesisProviderRegistry = .shared,
        player: any SynthesisPlaybackEngine = AVAudioSynthesisPlayer(),
        safetyGate: SynthesisSafetyGate = .live
    ) {
        self.registry = registry
        self.player = player
        self.safetyGate = safetyGate
    }

    public var isSynthesizing: Bool {
        activeTask != nil
    }

    /// Always refuses Touch ID secrets before any provider lookup or HTTP request can occur.
    public func speak(
        secret: SecretModel,
        preferredProviderID: String? = SynthesisProviderRegistry.ProviderID.localNeuralTTS
    ) async throws {
        throw safetyGate.refuseSecret(secret, providerID: preferredProviderID)
    }

    /// Refuses secret snippets (`isSecret == true`) and active Secure Event Input before any
    /// synthesis provider is invoked.
    public func speak(
        snippet: SnippetModel,
        voiceID: String = VoicePreferences.localTTSVoice,
        model: String = VoicePreferences.localTTSModel,
        privacyRoute: PrivacyRoute = .localNetworkOnly,
        preferredProviderID: String? = SynthesisProviderRegistry.ProviderID.localNeuralTTS,
        allowOnDeviceFallback: Bool = false
    ) async throws {
        try safetyGate.validate(snippet: snippet, providerID: preferredProviderID)
        try await speak(
            text: snippet.replacementText,
            voiceID: voiceID,
            model: model,
            privacyRoute: privacyRoute,
            preferredProviderID: preferredProviderID,
            allowOnDeviceFallback: allowOnDeviceFallback
        )
    }

    /// Synthesizes and plays `text` in memory. Cancels any prior synthesis before starting.
    public func speak(
        text: String,
        voiceID: String = VoicePreferences.localTTSVoice,
        model: String = VoicePreferences.localTTSModel,
        locale: Locale = Locale.current,
        speed: Double = 1.0,
        privacyRoute: PrivacyRoute = .localNetworkOnly,
        preferredProviderID: String? = SynthesisProviderRegistry.ProviderID.localNeuralTTS,
        allowOnDeviceFallback: Bool = false,
        deadline: Date = Date().addingTimeInterval(LocalNeuralTTSProvider.defaultSynthesisTimeout)
    ) async throws {
        // Fail closed before touching the registry or opening any socket.
        try safetyGate.validate(text: text, providerID: preferredProviderID)

        await cancelActiveSynthesis()

        let resolution = await registry.resolveActiveSynthesizer(
            preferredID: preferredProviderID,
            privacyRoute: privacyRoute,
            allowOnDeviceFallback: allowOnDeviceFallback
        )
        guard let synthesizer = resolution.synthesizer else {
            throw resolution.failure ?? VoiceFailure(
                stage: .synthesis,
                code: .noReadyProvider,
                providerID: preferredProviderID,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .configureEndpoint,
                redactedDetail: "No permitted synthesis provider reported ready"
            )
        }

        let sessionID = VoiceSessionID()
        let request = SynthesisRequest(
            sessionID: sessionID,
            text: text,
            voiceID: voiceID,
            model: model,
            locale: locale,
            speed: speed,
            deadline: deadline,
            privacyRoute: privacyRoute,
            expectedFormat: .wav
        )

        let playbackEngine = player
        let task = Task<Void, Error> {
            try Task.checkCancellation()
            let audio = try await synthesizer.synthesize(request)
            try Task.checkCancellation()
            try await playbackEngine.play(audio)
        }

        activeSessionID = sessionID
        activeSynthesizer = synthesizer
        activeTask = task

        defer {
            if activeSessionID == sessionID {
                activeSessionID = nil
                activeSynthesizer = nil
                activeTask = nil
            }
        }

        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Immediately cancels any in-flight HTTP synthesis request and stops audio playback.
    public func cancelActiveSynthesis() async {
        let sessionID = activeSessionID
        let synthesizer = activeSynthesizer
        let task = activeTask

        activeSessionID = nil
        activeSynthesizer = nil
        activeTask = nil

        task?.cancel()
        if let sessionID, let synthesizer {
            await synthesizer.cancel(sessionID: sessionID)
        }
        await player.stop()
    }
}
