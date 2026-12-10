import Foundation
import Carbon
@preconcurrency import AVFAudio

/// Coordinates on-device text-to-speech synthesis and `AVAudioEngine` playback with:
/// - Fail-closed refusal of `SecretModel`, secret `SnippetModel` (`isSecret == true`),
///   and active `IsSecureEventInputEnabled()` states before synthesis starts.
/// - `PrivacyRoute.onDeviceOnly` enforcement and `com.apple.` voice allowlisting.
/// - Strict `SessionGeneration` fencing across synthesis, playback, and cancellation.
/// - Exclusive audio ownership coordination with `VoiceSessionCoordinator`.
/// - Zero disk writes: all synthesized PCM audio stays strictly in volatile memory.
public actor SpeechSynthesisCoordinator {
    public static let shared = SpeechSynthesisCoordinator()

    private let synthesizer: any SpeechBufferSynthesizing
    private let playbackGraph: AudioPlaybackGraph
    private let isSecureInputEnabled: @Sendable () -> Bool

    private var currentGeneration = SessionGeneration(rawValue: 0)
    private var phase: SpeechSynthesisPhase = .idle

    public var onPhaseChange: (@Sendable (SpeechSynthesisPhase) -> Void)?
    public var onAudioLevel: (@Sendable (Float) -> Void)?
    public var onError: (@Sendable (SpeechSynthesisError) -> Void)?

    private var callbacksWired = false

    public init(
        synthesizer: any SpeechBufferSynthesizing = BufferSynthesisEngine(),
        playbackGraph: AudioPlaybackGraph = AudioPlaybackGraph(),
        isSecureInputEnabled: @escaping @Sendable () -> Bool = { IsSecureEventInputEnabled() }
    ) {
        self.synthesizer = synthesizer
        self.playbackGraph = playbackGraph
        self.isSecureInputEnabled = isSecureInputEnabled
    }

    public func setOnPhaseChange(_ handler: (@Sendable (SpeechSynthesisPhase) -> Void)?) {
        onPhaseChange = handler
    }

    public func setOnAudioLevel(_ handler: (@Sendable (Float) -> Void)?) {
        onAudioLevel = handler
        wireGraphCallbacksIfNeeded()
    }

    public func setOnError(_ handler: (@Sendable (SpeechSynthesisError) -> Void)?) {
        onError = handler
        wireGraphCallbacksIfNeeded()
    }

    /// Current lifecycle phase of the synthesis coordinator.
    public var currentPhase: SpeechSynthesisPhase {
        phase
    }

    /// True while speech synthesis or audio playback is active.
    public var isSpeaking: Bool {
        if case .speaking = phase { return true }
        return false
    }

    /// Current monotonically increasing generation token.
    public var activeGeneration: SessionGeneration {
        currentGeneration
    }

    // MARK: - Fail-Closed Secret & Secure Input Entry Points

    /// Always refuses fail-closed before any `SecretStore` decryption or `BiometricGate`
    /// authorization can run. Secrets are never spoken aloud.
    @discardableResult
    public func speak(
        secret: SecretModel,
        privacyRoute: PrivacyRoute = .onDeviceOnly
    ) async throws -> SessionGeneration {
        _ = secret
        _ = privacyRoute
        throw SpeechSynthesisError.secretRefused
    }

    /// Speaks a non-secret snippet's replacement text aloud.
    /// Refuses fail-closed if `snippet.isSecret == true` before synthesis starts.
    @discardableResult
    public func speak(
        snippet: SnippetModel,
        voiceIdentifier: String? = VoicePreferences.ttsVoiceIdentifier,
        rate: Float = VoicePreferences.ttsRate,
        pitch: Float = VoicePreferences.ttsPitch,
        volume: Float = VoicePreferences.ttsVolume,
        privacyRoute: PrivacyRoute = .onDeviceOnly
    ) async throws -> SessionGeneration {
        guard !snippet.isSecret else {
            throw SpeechSynthesisError.secretRefused
        }
        let request = SpeechSynthesisRequest(
            text: snippet.replacementText,
            voiceIdentifier: voiceIdentifier,
            rate: rate,
            pitch: pitch,
            volume: volume,
            privacyRoute: privacyRoute
        )
        return try await speak(request: request)
    }

    /// Speaks plain text aloud using current `VoicePreferences` TTS settings.
    @discardableResult
    public func speak(
        text: String,
        voiceIdentifier: String? = VoicePreferences.ttsVoiceIdentifier,
        rate: Float = VoicePreferences.ttsRate,
        pitch: Float = VoicePreferences.ttsPitch,
        volume: Float = VoicePreferences.ttsVolume,
        privacyRoute: PrivacyRoute = .onDeviceOnly
    ) async throws -> SessionGeneration {
        let request = SpeechSynthesisRequest(
            text: text,
            voiceIdentifier: voiceIdentifier,
            rate: rate,
            pitch: pitch,
            volume: volume,
            privacyRoute: privacyRoute
        )
        return try await speak(request: request)
    }

    /// Validates all privacy, secret, and secure-input guardrails, then starts in-memory
    /// buffer synthesis and `AVAudioEngine` playback under a fresh `SessionGeneration`.
    @discardableResult
    public func speak(request: SpeechSynthesisRequest) async throws -> SessionGeneration {
        // 1. Fail-closed while Secure Event Input is active (e.g. password field focused).
        guard !isSecureInputEnabled() else {
            throw SpeechSynthesisError.secureInputActive
        }

        // 2. Reject empty text before allocating or touching audio hardware.
        let trimmed = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SpeechSynthesisError.emptyText
        }

        // 3. Enforce PrivacyRoute and Apple on-device voice allowlist before synthesis starts.
        let resolvedVoice = try synthesizer.validateAndResolveVoice(for: request)

        wireGraphCallbacksIfNeeded()

        // 4. Advance generation and stop any prior utterance with a smooth gain ramp.
        let priorGeneration = currentGeneration
        if case .speaking = phase {
            synthesizer.cancel(generation: priorGeneration)
            playbackGraph.stop(fadeOut: true)
        }

        let generation = currentGeneration.next()
        currentGeneration = generation

        // 5. Prepare and start the AVAudioEngine playback graph.
        do {
            try playbackGraph.prepareSession(generation: generation, volume: request.volume)
        } catch {
            let synthError = (error as? SpeechSynthesisError)
                ?? .playbackEngineFailed(error.localizedDescription)
            setPhase(.idle)
            throw synthError
        }

        setPhase(.speaking(generation: generation, text: trimmed, voiceName: resolvedVoice.displayName))

        // 6. Start in-memory buffer synthesis with strict generation fencing.
        do {
            try synthesizer.synthesize(
                request: request,
                generation: generation,
                onBuffer: { [playbackGraph] buffer, bufferGen in
                    _ = playbackGraph.enqueueSynthesizedBuffer(buffer, generation: bufferGen)
                },
                onComplete: { [weak self, playbackGraph] completedGen, error in
                    if let error {
                        Task { await self?.handleSynthesisError(error, generation: completedGen) }
                    } else {
                        playbackGraph.markSynthesisComplete(generation: completedGen)
                    }
                }
            )
        } catch {
            synthesizer.cancel(generation: generation)
            playbackGraph.stop(fadeOut: false)
            setPhase(.idle)
            let synthError = (error as? SpeechSynthesisError)
                ?? .playbackEngineFailed(error.localizedDescription)
            throw synthError
        }

        return generation
    }

    /// Cancels active speech playback with a short click-free mixer gain ramp and resets
    /// the player node immediately.
    public func stop() {
        let generation = currentGeneration
        guard case .speaking = phase else {
            onAudioLevel?(0)
            return
        }
        setPhase(.stopping(generation: generation))
        // Advance generation so any late callbacks from the cancelled utterance are fenced out.
        currentGeneration = generation.next()
        synthesizer.cancel(generation: generation)
        playbackGraph.stop(fadeOut: true)
        setPhase(.idle)
    }

    /// Called by `VoiceSessionCoordinator` when dictation starts.
    /// Stops any active speech playback and tears down the output graph so dictation has
    /// exclusive audio ownership.
    public func stopForDictation() {
        let generation = currentGeneration
        currentGeneration = generation.next()
        synthesizer.cancel(generation: generation)
        playbackGraph.teardown()
        setPhase(.idle)
    }

    // MARK: - Private Callback Wiring & Fencing

    private func wireGraphCallbacksIfNeeded() {
        guard !callbacksWired else { return }
        callbacksWired = true

        playbackGraph.setOnAudioLevel { [weak self] level in
            Task { await self?.forwardAudioLevel(level) }
        }
        playbackGraph.setOnPlaybackComplete { [weak self] generation in
            Task { await self?.handlePlaybackComplete(generation: generation) }
        }
        playbackGraph.setOnPlaybackError { [weak self] generation, error in
            Task { await self?.handlePlaybackError(error, generation: generation) }
        }
    }

    private func forwardAudioLevel(_ level: Float) {
        if case .speaking = phase {
            onAudioLevel?(level)
        } else if level == 0 {
            onAudioLevel?(0)
        }
    }

    private func handleSynthesisError(_ error: SpeechSynthesisError, generation: SessionGeneration) {
        guard currentGeneration == generation else { return }
        synthesizer.cancel(generation: generation)
        playbackGraph.stop(fadeOut: true)
        setPhase(.idle)
        onError?(error)
    }

    private func handlePlaybackComplete(generation: SessionGeneration) {
        guard currentGeneration == generation else { return }
        setPhase(.idle)
    }

    private func handlePlaybackError(_ error: SpeechSynthesisError, generation: SessionGeneration) {
        guard currentGeneration == generation else { return }
        synthesizer.cancel(generation: generation)
        playbackGraph.stop(fadeOut: false)
        setPhase(.idle)
        onError?(error)
    }

    private func setPhase(_ newPhase: SpeechSynthesisPhase) {
        phase = newPhase
        if case .idle = newPhase {
            onAudioLevel?(0)
        }
        onPhaseChange?(newPhase)
    }
}
