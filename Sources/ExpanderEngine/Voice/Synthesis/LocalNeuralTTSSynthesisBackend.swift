import Foundation

/// `SpeechSynthesizingBackend` adapter that routes utterances through `SynthesisProviderRegistry`
/// and `LocalNeuralTTSProvider`, playing validated in-memory PCM buffers through
/// `SynthesisPlaybackEngine` (`AVAudioSynthesisPlayer`) with generation-tagged delegate events.
///
/// Guarantees:
/// - Fail-closed `PrivacyRoute` enforcement (refuses `.onDeviceOnly` requests before any network I/O).
/// - Zero disk persistence for text or synthesized audio.
/// - Immediate cancellation of in-flight loopback HTTP requests and audio playback on `stopImmediately()`.
/// - Coarse progress reporting compatible with `SpeechSynthesisCoordinator` and `VoiceHUDPanel`.
public final class LocalNeuralTTSSynthesisBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    public static let providerDescriptor = SynthesisProviderDescriptor(
        id: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
        displayName: "Local Neural TTS",
        modelVersion: "local-neural-tts",
        privacyRoute: .localNetworkOnly,
        supportsProgressCallbacks: false,
        supportsVoiceCatalog: true,
        supportsStreaming: false
    )

    private let lock = UnfairLock()
    private let deliveryQueue = DispatchQueue(
        label: "com.devtype.speech.localNeural.events",
        qos: .userInteractive
    )
    private let registry: SynthesisProviderRegistry
    private let player: any SynthesisPlaybackEngine
    private let modelProvider: @Sendable () -> String
    private let voiceProvider: @Sendable () -> String
    private let localeProvider: @Sendable () -> Locale
    private let synthesisTimeout: TimeInterval

    private var eventHandler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?
    private var activeGeneration: SessionGeneration?
    private var activeSequence: UInt64 = 0
    private var activeTask: Task<Void, Never>?
    private var activeSessionID: VoiceSessionID?
    private var activeSynthesizer: (any SpeechSynthesizer)?

    public init(
        registry: SynthesisProviderRegistry = .shared,
        player: any SynthesisPlaybackEngine = AVAudioSynthesisPlayer(),
        modelProvider: @escaping @Sendable () -> String = { VoicePreferences.localTTSModel },
        voiceProvider: @escaping @Sendable () -> String = { VoicePreferences.localTTSVoice },
        localeProvider: @escaping @Sendable () -> Locale = { Locale.current },
        synthesisTimeout: TimeInterval = LocalNeuralTTSProvider.defaultSynthesisTimeout
    ) {
        self.registry = registry
        self.player = player
        self.modelProvider = modelProvider
        self.voiceProvider = voiceProvider
        self.localeProvider = localeProvider
        self.synthesisTimeout = max(1.0, synthesisTimeout)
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
        let (task, sessionID, synthesizer, hadActive): (
            Task<Void, Never>?,
            VoiceSessionID?,
            (any SpeechSynthesizer)?,
            Bool
        ) = lock.withLock {
            let hadWork = activeGeneration != nil || activeTask != nil
            let currentTask = activeTask
            let currentSessionID = activeSessionID
            let currentSynthesizer = activeSynthesizer
            activeGeneration = nil
            activeSequence = 0
            activeTask = nil
            activeSessionID = nil
            activeSynthesizer = nil
            return (currentTask, currentSessionID, currentSynthesizer, hadWork)
        }

        task?.cancel()
        if let sessionID, let synthesizer {
            Task {
                await synthesizer.cancel(sessionID: sessionID)
            }
        }
        player.stopImmediately()
        return hadActive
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

        let resolution = await registry.resolveActiveSynthesizer(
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

        let audio: SynthesizedAudio
        do {
            audio = try await synthesizer.synthesize(request)
        } catch is CancellationError {
            emit(.didCancel, for: generation, clearTracking: true)
            return
        } catch let voiceFailure as VoiceFailure {
            emit(.didFail(Self.mapFailure(voiceFailure)), for: generation, clearTracking: true)
            return
        } catch {
            emit(.didFail(.localTTSUnavailable), for: generation, clearTracking: true)
            return
        }

        guard isCurrentGeneration(generation), !Task.isCancelled else { return }

        emit(.didStart, for: generation, clearTracking: false)
        emit(.willSpeak(utf16Location: 0, utf16Length: 0), for: generation, clearTracking: false)

        do {
            try await player.play(audio, volume: volume, onCompletion: nil)
        } catch is CancellationError {
            emit(.didCancel, for: generation, clearTracking: true)
            return
        } catch let voiceFailure as VoiceFailure {
            emit(.didFail(Self.mapFailure(voiceFailure)), for: generation, clearTracking: true)
            return
        } catch {
            emit(.didFail(.localTTSUnavailable), for: generation, clearTracking: true)
            return
        }

        guard isCurrentGeneration(generation), !Task.isCancelled else { return }
        emit(.willSpeak(utf16Location: textUTF16Length, utf16Length: 0), for: generation, clearTracking: false)
        emit(.didFinish, for: generation, clearTracking: true)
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
