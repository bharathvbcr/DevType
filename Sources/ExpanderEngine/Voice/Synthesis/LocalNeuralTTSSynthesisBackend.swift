import Foundation

/// `SpeechSynthesizingBackend` adapter that routes utterances through `SynthesisProviderRegistry`
/// and `LocalNeuralTTSProvider`, streaming sentence-chunked in-memory PCM buffers through a single
/// queued `SynthesisPlaybackEngine` (`AVAudioSynthesisPlayer`) session with generation-tagged
/// delegate events.
///
/// Guarantees:
/// - Fail-closed `PrivacyRoute` enforcement (refuses `.onDeviceOnly` requests before any chunking or network I/O).
/// - Fail-closed `SynthesisSafetyGate` validation before chunking or building any loopback request.
/// - Zero hot-path `GET /v1/models` probes (resolves registered provider directly and posts to `/v1/audio/speech`).
/// - Zero disk persistence for text or synthesized audio.
/// - Immediate cancellation of all in-flight chunk synthesis tasks and audio playback on `stopImmediately()`.
/// - Chunk-level `.willSpeak(utf16Location:utf16Length:)` progress reporting for `SpeechSynthesisCoordinator`.
public final class LocalNeuralTTSSynthesisBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    public static let providerDescriptor = SynthesisProviderDescriptor(
        id: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
        displayName: "Local Neural TTS",
        modelVersion: "local-neural-tts",
        privacyRoute: .localNetworkOnly,
        supportsProgressCallbacks: true,
        supportsVoiceCatalog: true,
        supportsStreaming: true
    )

    public static let defaultPrefetchDepth = 1

    private let lock = UnfairLock()
    private let deliveryQueue = DispatchQueue(
        label: "com.devtype.speech.localNeural.events",
        qos: .userInteractive
    )
    private let registry: SynthesisProviderRegistry
    private let player: any SynthesisPlaybackEngine
    private let safetyGate: SynthesisSafetyGate
    private let modelProvider: @Sendable () -> String
    private let voiceProvider: @Sendable () -> String
    private let localeProvider: @Sendable () -> Locale
    private let synthesisTimeout: TimeInterval
    private let prefetchDepth: Int

    private var eventHandler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?
    private var activeGeneration: SessionGeneration?
    private var activeSequence: UInt64 = 0
    private var activeTask: Task<Void, Never>?
    private var activeSessionID: VoiceSessionID?
    private var activeChunkSessionIDs: Set<VoiceSessionID> = []
    private var activeSynthesizer: (any SpeechSynthesizer)?

    public init(
        registry: SynthesisProviderRegistry = .shared,
        player: any SynthesisPlaybackEngine = AVAudioSynthesisPlayer(),
        safetyGate: SynthesisSafetyGate = .live,
        modelProvider: @escaping @Sendable () -> String = { VoicePreferences.localTTSModel },
        voiceProvider: @escaping @Sendable () -> String = { VoicePreferences.localTTSVoice },
        localeProvider: @escaping @Sendable () -> Locale = { Locale.current },
        synthesisTimeout: TimeInterval = LocalNeuralTTSProvider.defaultSynthesisTimeout,
        prefetchDepth: Int = LocalNeuralTTSSynthesisBackend.defaultPrefetchDepth
    ) {
        self.registry = registry
        self.player = player
        self.safetyGate = safetyGate
        self.modelProvider = modelProvider
        self.voiceProvider = voiceProvider
        self.localeProvider = localeProvider
        self.synthesisTimeout = max(1.0, synthesisTimeout)
        self.prefetchDepth = max(1, prefetchDepth)
    }

    public var activeProviderDescriptor: SynthesisProviderDescriptor {
        Self.providerDescriptor
    }

    public var requiresAppleVoiceResolution: Bool {
        false
    }

    public func activeVoiceDisplayName(explicitVoiceIdentifier: String?) -> String {
        resolveVoiceID(explicitVoiceIdentifier: explicitVoiceIdentifier)
    }

    public func setEventHandler(_ handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) {
        lock.withLock {
            eventHandler = handler
        }
    }

    public func availableVoices() -> [SynthesisVoiceCandidate] {
        []
    }

    public func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        speak(
            text: text,
            voiceIdentifier: voiceIdentifier,
            rate: rate,
            pitchMultiplier: pitchMultiplier,
            volume: volume,
            privacyRoute: .localNetworkOnly,
            generation: generation
        )
    }

    public func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        privacyRoute: PrivacyRoute,
        generation: SessionGeneration
    ) -> Bool {
        // Fail closed before spawning any task or touching the registry.
        guard privacyRoute.permits(Self.providerDescriptor.privacyRoute) else {
            return false
        }

        _ = stopImmediately()

        let sessionID = VoiceSessionID()
        let resolvedVoiceID = resolveVoiceID(explicitVoiceIdentifier: voiceIdentifier)
        let resolvedModel = modelProvider()
        let resolvedLocale = localeProvider()
        let speed = Double(SpeechRatePreset.multiplier(forRawRate: rate))
        let clampedVolume = Self.clampedVolume(volume)
        let textUTF16Length = text.utf16.count
        let deadline = Date().addingTimeInterval(synthesisTimeout)

        // Recorded before the task exists: it stops at once if this is not the current generation.
        lock.withLock {
            activeGeneration = generation
            activeSequence = 0
            activeSessionID = sessionID
            activeChunkSessionIDs = []
            activeSynthesizer = nil
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runSynthesis(
                generation: generation,
                sessionID: sessionID,
                text: text,
                textUTF16Length: textUTF16Length,
                voiceID: resolvedVoiceID,
                model: resolvedModel,
                locale: resolvedLocale,
                speed: speed,
                volume: clampedVolume,
                privacyRoute: privacyRoute,
                deadline: deadline
            )
        }

        // The task may already be done, or a newer request may have taken over.
        let isCurrent = lock.withLock { () -> Bool in
            guard activeGeneration == generation, activeSessionID == sessionID else { return false }
            activeTask = task
            return true
        }
        if !isCurrent { task.cancel() }

        return true
    }

    public func pause() -> Bool {
        let currentGeneration = lock.withLock { activeGeneration }
        guard let currentGeneration else { return false }
        guard player.pause() else { return false }
        emit(.didPause, for: currentGeneration, clearTracking: false)
        return true
    }

    public func resume() -> Bool {
        let currentGeneration = lock.withLock { activeGeneration }
        guard let currentGeneration else { return false }
        guard player.resume() else { return false }
        emit(.didContinue, for: currentGeneration, clearTracking: false)
        return true
    }

    @discardableResult
    public func stopImmediately() -> Bool {
        let snapshot: (
            task: Task<Void, Never>?,
            sessionIDs: [VoiceSessionID],
            synthesizer: (any SpeechSynthesizer)?,
            hadActive: Bool,
            cancelEvent: (
                generation: SessionGeneration,
                sequence: UInt64,
                handler: @Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void
            )?
        ) = lock.withLock {
            let hadWork = activeGeneration != nil || activeTask != nil
            let currentTask = activeTask
            var sessionIDs = Array(activeChunkSessionIDs)
            if let primarySessionID = activeSessionID {
                sessionIDs.append(primarySessionID)
            }
            let currentSynthesizer = activeSynthesizer
            var cancelEvent: (
                generation: SessionGeneration,
                sequence: UInt64,
                handler: @Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void
            )?
            if let currentGeneration = activeGeneration, let handler = eventHandler {
                activeSequence &+= 1
                cancelEvent = (currentGeneration, activeSequence, handler)
            }
            activeGeneration = nil
            activeSequence = 0
            activeTask = nil
            activeSessionID = nil
            activeChunkSessionIDs.removeAll()
            activeSynthesizer = nil
            return (currentTask, sessionIDs, currentSynthesizer, hadWork, cancelEvent)
        }

        snapshot.task?.cancel()
        if let synthesizer = snapshot.synthesizer, !snapshot.sessionIDs.isEmpty {
            let sessionIDs = snapshot.sessionIDs
            Task {
                for id in sessionIDs {
                    await synthesizer.cancel(sessionID: id)
                }
            }
        }
        player.stopImmediately()
        if let cancelEvent = snapshot.cancelEvent {
            deliveryQueue.async {
                cancelEvent.handler(cancelEvent.generation, cancelEvent.sequence, .didCancel)
            }
        }
        return snapshot.hadActive
    }

    public func resetForRouteChange() {
        _ = stopImmediately()
    }

    // MARK: - Private Execution

    private func runSynthesis(
        generation: SessionGeneration,
        sessionID: VoiceSessionID,
        text: String,
        textUTF16Length: Int,
        voiceID: String,
        model: String,
        locale: Locale,
        speed: Double,
        volume: Float,
        privacyRoute: PrivacyRoute,
        deadline: Date
    ) async {
        guard isCurrentGeneration(generation), !Task.isCancelled else { return }

        // Fail closed on secrets, active Secure Event Input, or empty text BEFORE chunking or network I/O.
        do {
            try safetyGate.validate(text: text, providerID: Self.providerDescriptor.id)
        } catch let voiceFailure as VoiceFailure {
            emit(.didFail(Self.mapFailure(voiceFailure)), for: generation, clearTracking: true)
            return
        } catch {
            emit(.didFail(.localTTSUnavailable), for: generation, clearTracking: true)
            return
        }

        guard isCurrentGeneration(generation), !Task.isCancelled else { return }

        let resolution = await registry.resolveSynthesizerForExecution(
            preferredID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
            privacyRoute: privacyRoute,
            allowOnDeviceFallback: false
        )

        guard isCurrentGeneration(generation), !Task.isCancelled else { return }

        guard let synthesizer = resolution.synthesizer else {
            let failure = Self.mapFailure(resolution.failure)
            emit(.didFail(failure), for: generation, clearTracking: true)
            return
        }

        let stillActive: Bool = lock.withLock {
            guard activeGeneration == generation else { return false }
            activeSynthesizer = synthesizer
            return true
        }
        guard stillActive, !Task.isCancelled else {
            await synthesizer.cancel(sessionID: sessionID)
            return
        }

        let chunks = SpeechTextChunker.chunk(text)
        guard !chunks.isEmpty else {
            emit(.didFail(.localTTSUnavailable), for: generation, clearTracking: true)
            return
        }

        var inFlightTasks: [Int: Task<SynthesizedAudio, Error>] = [:]
        defer {
            for pendingTask in inFlightTasks.values {
                pendingTask.cancel()
            }
        }

        func startChunkTask(at index: Int) -> Task<SynthesizedAudio, Error> {
            let chunkSessionID = VoiceSessionID()
            registerChunkSessionID(chunkSessionID, for: generation)
            let chunkRequest = SynthesisRequest(
                sessionID: chunkSessionID,
                text: chunks[index].text,
                voiceID: voiceID,
                model: model,
                locale: locale,
                speed: speed,
                deadline: deadline,
                privacyRoute: privacyRoute,
                expectedFormat: .wav
            )
            return Task<SynthesizedAudio, Error> { [weak self] in
                defer {
                    self?.unregisterChunkSessionID(chunkSessionID)
                }
                return try await synthesizer.synthesize(chunkRequest)
            }
        }

        // Kick off chunk 0 first so chunk 1 never competes with chunk 0 on single-threaded local servers.
        inFlightTasks[0] = startChunkTask(at: 0)
        var sessionStarted = false

        do {
            for index in chunks.indices {
                guard isCurrentGeneration(generation), !Task.isCancelled else {
                    if sessionStarted {
                        player.stopImmediately()
                    }
                    return
                }

                let currentTask = inFlightTasks.removeValue(forKey: index) ?? startChunkTask(at: index)
                let audio = try await withTaskCancellationHandler {
                    try await currentTask.value
                } onCancel: {
                    currentTask.cancel()
                }

                guard isCurrentGeneration(generation), !Task.isCancelled else {
                    if sessionStarted {
                        player.stopImmediately()
                    }
                    return
                }

                // Prefetch up to `prefetchDepth` chunks ahead while the current chunk plays.
                let prefetchUpper = min(chunks.count, index + 1 + prefetchDepth)
                for upcoming in (index + 1)..<prefetchUpper where inFlightTasks[upcoming] == nil {
                    inFlightTasks[upcoming] = startChunkTask(at: upcoming)
                }

                if !sessionStarted {
                    try player.beginQueuedSession(volume: volume)
                    sessionStarted = true
                }

                let chunk = chunks[index]
                let isFirstChunk = (index == 0)
                try await player.enqueueChunk(audio, volume: volume) { [weak self] in
                    guard let self else { return }
                    if isFirstChunk {
                        self.emit(.didStart, for: generation, clearTracking: false)
                    }
                    self.emit(
                        .willSpeak(utf16Location: chunk.utf16Location, utf16Length: chunk.utf16Length),
                        for: generation,
                        clearTracking: false
                    )
                }
            }

            try await player.finishQueuedSession()
        } catch is CancellationError {
            if sessionStarted {
                player.stopImmediately()
            }
            emit(.didCancel, for: generation, clearTracking: true)
            return
        } catch let voiceFailure as VoiceFailure {
            if sessionStarted {
                player.stopImmediately()
            }
            emit(.didFail(Self.mapFailure(voiceFailure)), for: generation, clearTracking: true)
            return
        } catch {
            if sessionStarted {
                player.stopImmediately()
            }
            emit(.didFail(.localTTSUnavailable), for: generation, clearTracking: true)
            return
        }

        guard isCurrentGeneration(generation), !Task.isCancelled else { return }
        emit(.willSpeak(utf16Location: textUTF16Length, utf16Length: 0), for: generation, clearTracking: false)
        emit(.didFinish, for: generation, clearTracking: true)
    }

    private func registerChunkSessionID(_ id: VoiceSessionID, for generation: SessionGeneration) {
        lock.withLock {
            guard activeGeneration == generation else { return }
            activeChunkSessionIDs.insert(id)
        }
    }

    private func unregisterChunkSessionID(_ id: VoiceSessionID) {
        lock.withLock {
            activeChunkSessionIDs.remove(id)
        }
    }

    private func resolveVoiceID(explicitVoiceIdentifier: String?) -> String {
        let trimmed = explicitVoiceIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty, !trimmed.hasPrefix(OnDeviceVoiceFilter.appleVoicePrefix) {
            return trimmed
        }
        let configured = voiceProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        return configured.isEmpty ? VoicePreferences.defaultLocalTTSVoice : configured
    }

    private func isCurrentGeneration(_ generation: SessionGeneration) -> Bool {
        lock.withLock { activeGeneration == generation }
    }

    private func emit(
        _ event: SpeechSynthesisDelegateEvent,
        for generation: SessionGeneration,
        clearTracking: Bool
    ) {
        lock.withLock {
            guard activeGeneration == generation, let handler = eventHandler else { return }
            activeSequence &+= 1
            let sequence = activeSequence
            if clearTracking {
                activeGeneration = nil
                activeSequence = 0
                activeTask = nil
                activeSessionID = nil
                activeChunkSessionIDs.removeAll()
                activeSynthesizer = nil
            }
            deliveryQueue.async {
                handler(generation, sequence, event)
            }
        }
    }

    private static func mapFailure(_ failure: VoiceFailure?) -> SpeechSynthesisFailure {
        guard let failure else { return .localTTSUnavailable }
        switch failure.code {
        case .secureInputActive:
            return .secureInputActive
        case .noReadyProvider where failure.userAction == .retryWithOtherProvider:
            return .privacyRouteDenied
        default:
            return .localTTSUnavailable
        }
    }

    private static func clampedVolume(_ value: Float) -> Float {
        guard value.isFinite else { return 1.0 }
        return Swift.min(Swift.max(value, 0.0), 1.0)
    }
}
