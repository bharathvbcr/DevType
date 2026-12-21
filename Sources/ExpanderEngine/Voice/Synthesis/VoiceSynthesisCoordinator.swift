import Foundation

/// Coordinates local neural speech synthesis, safety gating, playback, and half-duplex audio
/// ownership through `SpeechOutputCoordinator`.
///
/// Starting dictation or superseding speech preempts any in-flight loopback HTTP readiness probe,
/// synthesis request, or `AVAudioPlayerNode` playback immediately.
public actor VoiceSynthesisCoordinator: SpeechOutputEngine {
    public static let shared = VoiceSynthesisCoordinator()

    private struct ActiveSynthesisMetrics {
        let traceID: UUID
        var provider: VoiceTerminalDiagnostic.Provider
        let utteranceStartNs: UInt64
        var probeMs: Double
        var synthesisMs: Double?
        var payloadBytes: Int
    }

    private struct SynthesisExecutionResult: Sendable {
        let provider: VoiceTerminalDiagnostic.Provider
        let probeMs: Double
        let synthesisMs: Double
        let playbackHandoffMs: Double
        let timeToFirstAudioMs: Double
        let payloadBytes: Int
    }

    private let registry: SynthesisProviderRegistry
    private let player: any SynthesisPlaybackEngine
    private let safetyGate: SynthesisSafetyGate
    public nonisolated let outputCoordinator: SpeechOutputCoordinator
    private let diagnosticsRecorder: VoiceDiagnosticsRecorder

    private var activeGeneration: SessionGeneration?
    private var activeSessionID: VoiceSessionID?
    private var activeSynthesizer: (any SpeechSynthesizer)?
    private var activeTask: Task<SynthesisExecutionResult, Error>?
    private var activeMetrics: ActiveSynthesisMetrics?
    private var cancelledTraceIDs: Set<UUID> = []

    public init(
        registry: SynthesisProviderRegistry = .shared,
        player: any SynthesisPlaybackEngine = AVAudioSynthesisPlayer(),
        safetyGate: SynthesisSafetyGate = .live,
        outputCoordinator: SpeechOutputCoordinator = .shared,
        diagnosticsRecorder: VoiceDiagnosticsRecorder = .shared
    ) {
        self.registry = registry
        self.player = player
        self.safetyGate = safetyGate
        self.outputCoordinator = outputCoordinator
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

        let traceID = UUID()
        let utteranceStartNs = DispatchTime.now().uptimeNanoseconds
        let initialProvider = VoiceSynthesisLatencyTrace.provider(forID: preferredProviderID)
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
        let task = Task<SynthesisExecutionResult, Error> { [weak self] in
            try Task.checkCancellation()
            guard await coordinator.isCurrentGeneration(activeGen) else {
                throw CancellationError()
            }

            let probeStartNs = utteranceStartNs
            let resolution = await registry.resolveActiveSynthesizer(
                preferredID: preferredProviderID,
                privacyRoute: privacyRoute,
                allowOnDeviceFallback: allowOnDeviceFallback
            )
            let probeMs = Self.elapsedMs(since: probeStartNs)

            try Task.checkCancellation()
            guard await coordinator.isCurrentGeneration(activeGen) else {
                throw CancellationError()
            }

            guard let synthesizer = resolution.synthesizer else {
                await self?.recordProbeStageCompleted(
                    sessionID: sessionID,
                    provider: initialProvider,
                    probeMs: probeMs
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
            await self?.recordActiveSynthesizer(synthesizer, for: activeGen)
            await self?.recordProbeStageCompleted(
                sessionID: sessionID,
                provider: provider,
                probeMs: probeMs
            )

            try Task.checkCancellation()
            guard await coordinator.isCurrentGeneration(activeGen) else {
                throw CancellationError()
            }

            let synthStartNs = DispatchTime.now().uptimeNanoseconds
            let audio = try await synthesizer.synthesize(request)
            let synthesisMs = audio.latencyMs > 0
                ? audio.latencyMs
                : Self.elapsedMs(since: synthStartNs)

            try Task.checkCancellation()
            guard await coordinator.isCurrentGeneration(activeGen) else {
                throw CancellationError()
            }

            await self?.recordSynthesisStageCompleted(
                sessionID: sessionID,
                synthesisMs: synthesisMs,
                payloadBytes: audio.data.count
            )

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
                let playbackStartNs = DispatchTime.now().uptimeNanoseconds
                try await playbackEngine.play(audio)
                let playbackHandoffMs = Self.elapsedMs(since: playbackStartNs)
                let timeToFirstAudioMs = Self.elapsedMs(since: utteranceStartNs)
                await coordinator.releaseOutputLease(lease)
                return SynthesisExecutionResult(
                    provider: provider,
                    probeMs: probeMs,
                    synthesisMs: synthesisMs,
                    playbackHandoffMs: playbackHandoffMs,
                    timeToFirstAudioMs: timeToFirstAudioMs,
                    payloadBytes: audio.data.count
                )
            } catch {
                await coordinator.releaseOutputLease(lease)
                throw error
            }
        }

        activeGeneration = activeGen
        activeSessionID = sessionID
        activeSynthesizer = nil
        activeTask = task
        activeMetrics = ActiveSynthesisMetrics(
            traceID: traceID,
            provider: initialProvider,
            utteranceStartNs: utteranceStartNs,
            probeMs: 0,
            synthesisMs: nil,
            payloadBytes: 0
        )

        defer {
            if activeGeneration == activeGen {
                activeGeneration = nil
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
            await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
            diagnosticsRecorder.recordSynthesisLatency(
                VoiceSynthesisLatencyTrace(
                    id: traceID,
                    provider: result.provider,
                    outcome: .completed,
                    probeMs: result.probeMs,
                    synthesisMs: result.synthesisMs,
                    playbackHandoffMs: result.playbackHandoffMs,
                    timeToFirstAudioMs: result.timeToFirstAudioMs,
                    payloadBytes: result.payloadBytes,
                    cancelMs: nil
                )
            )
        } catch is CancellationError {
            await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
            if cancelledTraceIDs.remove(traceID) == nil {
                let metrics = activeMetrics
                diagnosticsRecorder.recordSynthesisLatency(
                    VoiceSynthesisLatencyTrace(
                        id: traceID,
                        provider: metrics?.provider ?? initialProvider,
                        outcome: .cancelled,
                        probeMs: metrics?.probeMs ?? 0,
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
            await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
            if cancelledTraceIDs.remove(traceID) == nil {
                let metrics = activeMetrics
                diagnosticsRecorder.recordSynthesisLatency(
                    VoiceSynthesisLatencyTrace(
                        id: traceID,
                        provider: metrics?.provider ?? initialProvider,
                        outcome: .failed,
                        probeMs: metrics?.probeMs ?? 0,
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

    private func recordProbeStageCompleted(
        sessionID: VoiceSessionID,
        provider: VoiceTerminalDiagnostic.Provider,
        probeMs: Double
    ) {
        guard activeSessionID == sessionID else { return }
        activeMetrics?.provider = provider
        activeMetrics?.probeMs = probeMs
    }

    private func cancelLocalPlayback(upTo maxGeneration: SessionGeneration?) async {
        if let maxGeneration, let activeGeneration, activeGeneration > maxGeneration {
            return
        }

        let sessionID = activeSessionID
        let synthesizer = activeSynthesizer
        let task = activeTask
        let metrics = activeMetrics

        activeGeneration = nil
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
