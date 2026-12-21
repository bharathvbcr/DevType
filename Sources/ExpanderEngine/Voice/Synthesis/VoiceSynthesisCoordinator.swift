import Foundation

/// Coordinates speech synthesis, safety gating, playback, and exclusive audio lifecycle with
/// dictation (`VoiceSessionCoordinator`).
///
/// Starting dictation calls `cancelActiveSynthesis()` so any in-flight loopback HTTP synthesis
/// request is aborted and `AVAudioPlayerNode` playback stops immediately.
public actor VoiceSynthesisCoordinator {
    public static let shared = VoiceSynthesisCoordinator()

    private struct ActiveSynthesisMetrics {
        let traceID: UUID
        let provider: VoiceTerminalDiagnostic.Provider
        let utteranceStartNs: UInt64
        let probeMs: Double
        var synthesisMs: Double?
        var payloadBytes: Int
    }

    private struct SynthesisExecutionResult: Sendable {
        let synthesisMs: Double
        let playbackHandoffMs: Double
        let timeToFirstAudioMs: Double
        let payloadBytes: Int
    }

    private let registry: SynthesisProviderRegistry
    private let player: any SynthesisPlaybackEngine
    private let safetyGate: SynthesisSafetyGate
    private let diagnosticsRecorder: VoiceDiagnosticsRecorder

    private var activeSessionID: VoiceSessionID?
    private var activeSynthesizer: (any SpeechSynthesizer)?
    private var activeTask: Task<SynthesisExecutionResult, Error>?
    private var activeMetrics: ActiveSynthesisMetrics?
    private var cancelledTraceIDs: Set<UUID> = []

    public init(
        registry: SynthesisProviderRegistry = .shared,
        player: any SynthesisPlaybackEngine = AVAudioSynthesisPlayer(),
        safetyGate: SynthesisSafetyGate = .live,
        diagnosticsRecorder: VoiceDiagnosticsRecorder = .shared
    ) {
        self.registry = registry
        self.player = player
        self.safetyGate = safetyGate
        self.diagnosticsRecorder = diagnosticsRecorder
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

        let traceID = UUID()
        let utteranceStartNs = DispatchTime.now().uptimeNanoseconds
        let probeStartNs = utteranceStartNs
        let resolution = await registry.resolveActiveSynthesizer(
            preferredID: preferredProviderID,
            privacyRoute: privacyRoute,
            allowOnDeviceFallback: allowOnDeviceFallback
        )
        let probeMs = Self.elapsedMs(since: probeStartNs)
        guard let synthesizer = resolution.synthesizer else {
            diagnosticsRecorder.recordSynthesisLatency(
                VoiceSynthesisLatencyTrace(
                    id: traceID,
                    provider: VoiceSynthesisLatencyTrace.provider(forID: preferredProviderID),
                    outcome: .failed,
                    probeMs: probeMs,
                    payloadBytes: 0
                )
            )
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

        let provider = VoiceSynthesisLatencyTrace.provider(forID: synthesizer.descriptor.id)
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
        let task = Task<SynthesisExecutionResult, Error> {
            try Task.checkCancellation()
            let synthStartNs = DispatchTime.now().uptimeNanoseconds
            let audio = try await synthesizer.synthesize(request)
            let synthesisMs = audio.latencyMs > 0
                ? audio.latencyMs
                : Self.elapsedMs(since: synthStartNs)
            try Task.checkCancellation()
            await self.recordSynthesisStageCompleted(
                sessionID: sessionID,
                synthesisMs: synthesisMs,
                payloadBytes: audio.data.count
            )
            let playbackStartNs = DispatchTime.now().uptimeNanoseconds
            try await playbackEngine.play(audio)
            let playbackHandoffMs = Self.elapsedMs(since: playbackStartNs)
            let timeToFirstAudioMs = Self.elapsedMs(since: utteranceStartNs)
            return SynthesisExecutionResult(
                synthesisMs: synthesisMs,
                playbackHandoffMs: playbackHandoffMs,
                timeToFirstAudioMs: timeToFirstAudioMs,
                payloadBytes: audio.data.count
            )
        }

        activeSessionID = sessionID
        activeSynthesizer = synthesizer
        activeTask = task
        activeMetrics = ActiveSynthesisMetrics(
            traceID: traceID,
            provider: provider,
            utteranceStartNs: utteranceStartNs,
            probeMs: probeMs,
            synthesisMs: nil,
            payloadBytes: 0
        )

        defer {
            if activeSessionID == sessionID {
                activeSessionID = nil
                activeSynthesizer = nil
                activeTask = nil
                activeMetrics = nil
            }
            cancelledTraceIDs.remove(traceID)
        }

        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            diagnosticsRecorder.recordSynthesisLatency(
                VoiceSynthesisLatencyTrace(
                    id: traceID,
                    provider: provider,
                    outcome: .completed,
                    probeMs: probeMs,
                    synthesisMs: result.synthesisMs,
                    playbackHandoffMs: result.playbackHandoffMs,
                    timeToFirstAudioMs: result.timeToFirstAudioMs,
                    payloadBytes: result.payloadBytes,
                    cancelMs: nil
                )
            )
        } catch is CancellationError {
            if cancelledTraceIDs.remove(traceID) == nil {
                let metrics = activeMetrics
                diagnosticsRecorder.recordSynthesisLatency(
                    VoiceSynthesisLatencyTrace(
                        id: traceID,
                        provider: provider,
                        outcome: .cancelled,
                        probeMs: probeMs,
                        synthesisMs: metrics?.synthesisMs,
                        playbackHandoffMs: nil,
                        timeToFirstAudioMs: nil,
                        payloadBytes: metrics?.payloadBytes ?? 0,
                        cancelMs: 0
                    )
                )
            }
            throw CancellationError()
        } catch {
            if cancelledTraceIDs.remove(traceID) == nil {
                let metrics = activeMetrics
                diagnosticsRecorder.recordSynthesisLatency(
                    VoiceSynthesisLatencyTrace(
                        id: traceID,
                        provider: provider,
                        outcome: .failed,
                        probeMs: probeMs,
                        synthesisMs: metrics?.synthesisMs,
                        playbackHandoffMs: nil,
                        timeToFirstAudioMs: nil,
                        payloadBytes: metrics?.payloadBytes ?? 0,
                        cancelMs: nil
                    )
                )
            }
            throw error
        }
    }

    /// Immediately cancels any in-flight HTTP synthesis request and stops audio playback.
    public func cancelActiveSynthesis() async {
        let sessionID = activeSessionID
        let synthesizer = activeSynthesizer
        let task = activeTask
        let metrics = activeMetrics

        activeSessionID = nil
        activeSynthesizer = nil
        activeTask = nil
        activeMetrics = nil

        if let metrics {
            cancelledTraceIDs.insert(metrics.traceID)
        }

        let cancelStartNs = DispatchTime.now().uptimeNanoseconds
        task?.cancel()
        if let sessionID, let synthesizer {
            await synthesizer.cancel(sessionID: sessionID)
        }
        await player.stop()

        if let metrics {
            let cancelMs = Self.elapsedMs(since: cancelStartNs)
            diagnosticsRecorder.recordSynthesisLatency(
                VoiceSynthesisLatencyTrace(
                    id: metrics.traceID,
                    provider: metrics.provider,
                    outcome: .cancelled,
                    probeMs: metrics.probeMs,
                    synthesisMs: metrics.synthesisMs,
                    playbackHandoffMs: nil,
                    timeToFirstAudioMs: nil,
                    payloadBytes: metrics.payloadBytes,
                    cancelMs: cancelMs
                )
            )
        }
    }

    private func recordSynthesisStageCompleted(
        sessionID: VoiceSessionID,
        synthesisMs: Double,
        payloadBytes: Int
    ) {
        guard activeSessionID == sessionID else { return }
        activeMetrics?.synthesisMs = synthesisMs
        activeMetrics?.payloadBytes = payloadBytes
    }

    private static func elapsedMs(since startNs: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
    }
}
