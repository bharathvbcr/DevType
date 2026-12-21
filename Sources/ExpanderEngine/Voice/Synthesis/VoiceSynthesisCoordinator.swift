import Foundation

/// Coordinates local neural speech synthesis, safety gating, playback, and half-duplex audio
/// ownership through `SpeechOutputCoordinator`.
///
/// Starting dictation or superseding speech preempts any in-flight loopback HTTP readiness probe,
/// synthesis request, or `AVAudioPlayerNode` playback immediately.
public actor VoiceSynthesisCoordinator: SpeechOutputEngine {
    public static let shared = VoiceSynthesisCoordinator()

    private let registry: SynthesisProviderRegistry
    private let player: any SynthesisPlaybackEngine
    private let safetyGate: SynthesisSafetyGate
    public let outputCoordinator: SpeechOutputCoordinator

    private var activeGeneration: SessionGeneration?
    private var activeSessionID: VoiceSessionID?
    private var activeSynthesizer: (any SpeechSynthesizer)?
    private var activeTask: Task<Void, Error>?

    public init(
        registry: SynthesisProviderRegistry = .shared,
        player: any SynthesisPlaybackEngine = AVAudioSynthesisPlayer(),
        safetyGate: SynthesisSafetyGate = .live,
        outputCoordinator: SpeechOutputCoordinator = .shared
    ) {
        self.registry = registry
        self.player = player
        self.safetyGate = safetyGate
        self.outputCoordinator = outputCoordinator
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

    /// Synthesizes and plays `text` in memory under a shared `SpeechOutputCoordinator` generation
    /// and `VoiceAudioArbitrator.OutputLease`. Supersedes any prior speech output before probing.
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
        // Fail closed before touching SpeechOutputCoordinator, the registry, or any socket.
        try safetyGate.validate(text: text, providerID: preferredProviderID)
        try Task.checkCancellation()

        // Claim a monotonic generation on the unified output coordinator, preempting any other
        // active speech engine (such as AVSpeechSynthesizer) and releasing any prior lease.
        let activeGen = try await outputCoordinator.beginOutputSession(for: self)

        // Abort any earlier in-flight work owned by this coordinator before starting a new probe.
        await cancelLocalPlayback(upTo: nil)

        guard await outputCoordinator.isCurrentGeneration(activeGen), !Task.isCancelled else {
            throw CancellationError()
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

        let registry = self.registry
        let playbackEngine = self.player
        let coordinator = self.outputCoordinator

        // Track `activeTask` before the first suspension point (including the 2.0s readiness probe)
        // so cancellation or dictation preemption aborts immediately and never reaches playback.
        let task = Task<Void, Error> { [weak self] in
            try Task.checkCancellation()
            guard await coordinator.isCurrentGeneration(activeGen) else {
                throw CancellationError()
            }

            let resolution = await registry.resolveActiveSynthesizer(
                preferredID: preferredProviderID,
                privacyRoute: privacyRoute,
                allowOnDeviceFallback: allowOnDeviceFallback
            )

            try Task.checkCancellation()
            guard await coordinator.isCurrentGeneration(activeGen) else {
                throw CancellationError()
            }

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

            await self?.recordActiveSynthesizer(synthesizer, for: activeGen)
            try Task.checkCancellation()
            guard await coordinator.isCurrentGeneration(activeGen) else {
                throw CancellationError()
            }

            let audio = try await synthesizer.synthesize(request)

            try Task.checkCancellation()
            guard await coordinator.isCurrentGeneration(activeGen) else {
                throw CancellationError()
            }

            guard let self else {
                throw CancellationError()
            }
            let lease = try await coordinator.acquireOutputLease(
                for: activeGen,
                engine: self
            )

            do {
                try Task.checkCancellation()
                guard await coordinator.isCurrentGeneration(activeGen) else {
                    throw CancellationError()
                }
                try await playbackEngine.play(audio)
                await coordinator.releaseOutputLease(lease)
            } catch {
                await coordinator.releaseOutputLease(lease)
                throw error
            }
        }

        activeGeneration = activeGen
        activeSessionID = sessionID
        activeSynthesizer = nil
        activeTask = task

        defer {
            if activeGeneration == activeGen {
                activeGeneration = nil
                activeSessionID = nil
                activeSynthesizer = nil
                activeTask = nil
            }
        }

        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
        } catch {
            await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
            throw error
        }
    }

    /// Immediately cancels any in-flight readiness probe, HTTP synthesis request, and audio
    /// playback across the shared output coordinator.
    public func cancelActiveSynthesis() async {
        await outputCoordinator.cancelActiveOutput()
        await cancelLocalPlayback(upTo: nil)
    }

    // MARK: - SpeechOutputEngine

    public func preemptSpeechOutput(
        upTo maxGeneration: SessionGeneration?,
        reason: SpeechOutputPreemptionReason
    ) async {
        _ = reason
        await cancelLocalPlayback(upTo: maxGeneration)
    }

    // MARK: - Private Helpers

    private func recordActiveSynthesizer(
        _ synthesizer: any SpeechSynthesizer,
        for expectedGeneration: SessionGeneration
    ) {
        guard activeGeneration == expectedGeneration else { return }
        activeSynthesizer = synthesizer
    }

    private func cancelLocalPlayback(upTo maxGeneration: SessionGeneration?) async {
        if let maxGeneration, let activeGeneration, activeGeneration > maxGeneration {
            return
        }

        let sessionID = activeSessionID
        let synthesizer = activeSynthesizer
        let task = activeTask

        activeGeneration = nil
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
