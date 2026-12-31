import Foundation
import NaturalLanguage

/// On-device text-to-speech playback actor wrapping `AVSpeechSynthesizer`.
///
/// Guarantees:
/// - Strict `PrivacyRoute.onDeviceOnly` enforcement via `PrivacyRoute.permits(_:)` and `OnDeviceVoiceFilter`.
/// - Fail-closed secret refusal (`SecretModel`, `SnippetModel.isSecret == true`) and secure input suppression.
/// - Half-duplex `VoiceAudioArbitrator.OutputLease` ownership preventing overlap with microphone capture.
/// - Debounced mid-utterance Core Audio output route recovery from the last spoken word boundary.
/// - Generation-tagged (`SessionGeneration`) state machine discarding late delegate callbacks.
/// - Volatile-only utterances (zero disk persistence, zero network calls) and content-free diagnostics.
public actor SpeechSynthesisCoordinator: SpeechOutputEngine {
    /// The one coordinator every speech surface shares (VoiceSpeechController, Preferences preview,
    /// AVSpeechOutputService). It resolves nested snippet macros against the live snippet library.
    public static let shared = SpeechSynthesisCoordinator(
        snippetLookup: SnippetSpeechRenderer.sharedStoreLookup()
    )

    /// Default debounce window for coalescing rapid output route changes (for example Bluetooth settling).
    public static let defaultRouteRecoveryDebounceNanoseconds: UInt64 = 150_000_000
    /// Default cap on route-change restarts for a single logical utterance.
    public static let defaultMaximumRouteRecoveryAttempts: Int = 3
    /// Default watchdog timeout for `.pausing` and `.resuming` transitions when
    /// `AVSpeechSynthesizer` omits a `didPause` or `didContinue` delegate callback.
    public static let defaultTransitionTimeoutNanoseconds: UInt64 = 250_000_000

    private enum PendingControlIntent {
        case pause
        case resume
    }

    private struct SequencedDelegateEvent: Sendable {
        let generation: SessionGeneration
        let sequence: UInt64
        let event: SpeechSynthesisDelegateEvent
    }

    private struct ActiveUtterance {
        let fullText: String
        let voiceIdentifier: String
        let rate: Float
        let pitchMultiplier: Float
        let volume: Float
        let privacyRoute: PrivacyRoute
        let providerID: String
        var segmentUTF16Offset: Int
        var latestUTF16Location: Int
        var routeRecoveryAttempts: Int
        var deferredRouteRecovery: AudioDeviceRoute?
    }

    public let providerDescriptor: SynthesisProviderDescriptor
    private let providerDescriptorOverride: SynthesisProviderDescriptor?

    private let backend: any SpeechSynthesizingBackend
    private let admissionGate: SpeechSynthesisAdmissionGate
    public let outputCoordinator: SpeechOutputCoordinator
    private let speechRenderer: SnippetSpeechRenderer?
    private let snippetLookup: (@Sendable (String) -> String?)?
    private let diagnosticsRecorder: VoiceDiagnosticsRecorder
    private let voiceResolutionPolicy: VoiceResolutionPolicy
    private let isEnabledProvider: @Sendable () -> Bool
    private let preferredLanguageProvider: @Sendable () -> String
    private let routeRecoveryDebounceNanoseconds: UInt64
    private let maximumRouteRecoveryAttempts: Int
    private let autoDetectLanguageProvider: @Sendable () -> Bool
    private let transitionTimeoutNanoseconds: UInt64

    private var generation: SessionGeneration = SessionGeneration(rawValue: 0)
    private var lastProcessedSequence: UInt64 = 0
    private var state: SpeechSynthesisState = .idle
    private var activeTotalUTF16Length: Int = 0
    private var activeVoiceName: String = ""
    private var activeVoiceFallback: SpeechVoiceFallbackInfo?
    private var activeUtteranceID: UUID?
    private var activeUtterance: ActiveUtterance?
    private var routeRecoveryTask: Task<Void, Never>?
    private var routeRecoveryToken: UInt64 = 0
    private var pendingRouteChange: AudioDeviceRoute?
    private var idleRouteResetTask: Task<Void, Never>?
    /// Generation of the output session this engine last claimed. `generation` also advances
    /// on route recovery without a new claim, so it cannot name the session to release.
    private var claimedSessionGeneration: SessionGeneration?
    private var idleRouteResetToken: UInt64 = 0
    private var pendingIdleRouteChange: AudioDeviceRoute?
    private var needsBackendResetBeforeNextSpeak = false
    private var outputRouteObserverID: UUID?
    private var transitionWatchdogTask: Task<Void, Never>?
    private var pendingControlIntent: PendingControlIntent?
    private var delegateEventContinuation: AsyncStream<SequencedDelegateEvent>.Continuation?
    private var delegateEventConsumerTask: Task<Void, Never>?
    private var isBackendWired = false

    private var onStateChange: (@Sendable (SpeechSynthesisState, String) -> Void)?
    private var stateChangeObservers: [UUID: @Sendable (SpeechSynthesisState, String) -> Void] = [:]
    private var utteranceStateObservers: [UUID: @Sendable (SpeechSynthesisState, String, UUID?, SpeechVoiceFallbackInfo?) -> Void] = [:]
    private var perUtteranceObservers: [UUID: @Sendable (SpeechUtteranceLifecycleState) -> Void] = [:]
    private var perUtteranceProgressObservers: [UUID: @Sendable (SpeechSynthesisProgress) -> Void] = [:]
    private var utteranceProgressObservers: [UUID: @Sendable (UUID, SpeechSynthesisProgress) -> Void] = [:]
    private var onTerminalDiagnostic: (@Sendable (VoiceTerminalDiagnostic) -> Void)?
    private var onPlaybackFailure: (@Sendable (SpeechSynthesisFailure) -> Void)?

    public init(
        backend: any SpeechSynthesizingBackend = ProviderRoutingSpeechSynthesisBackend(),
        admissionGate: SpeechSynthesisAdmissionGate = .live(),
        audioArbitrator: VoiceAudioArbitrator = .shared,
        outputCoordinator: SpeechOutputCoordinator? = nil,
        speechRenderer: SnippetSpeechRenderer? = nil,
        snippetLookup: (@Sendable (String) -> String?)? = nil,
        diagnosticsRecorder: VoiceDiagnosticsRecorder = .shared,
        providerDescriptor: SynthesisProviderDescriptor? = nil,
        voiceResolutionPolicy: VoiceResolutionPolicy = .shared,
        isEnabledProvider: @escaping @Sendable () -> Bool = { VoicePreferences.isSpeechSynthesisEnabled },
        preferredLanguageProvider: @escaping @Sendable () -> String = { Locale.current.identifier },
        routeRecoveryDebounceNanoseconds: UInt64 = SpeechSynthesisCoordinator.defaultRouteRecoveryDebounceNanoseconds,
        maximumRouteRecoveryAttempts: Int = SpeechSynthesisCoordinator.defaultMaximumRouteRecoveryAttempts,
        autoDetectLanguageProvider: @escaping @Sendable () -> Bool = { VoicePreferences.isAutoDetectSpeechLanguageEnabled },
        transitionTimeoutNanoseconds: UInt64 = SpeechSynthesisCoordinator.defaultTransitionTimeoutNanoseconds
    ) {
        self.backend = backend
        self.admissionGate = admissionGate
        if let outputCoordinator {
            self.outputCoordinator = outputCoordinator
        } else if audioArbitrator === VoiceAudioArbitrator.shared {
            self.outputCoordinator = .shared
        } else {
            self.outputCoordinator = SpeechOutputCoordinator(audioArbitrator: audioArbitrator)
        }
        self.speechRenderer = speechRenderer
        self.snippetLookup = snippetLookup
        self.diagnosticsRecorder = diagnosticsRecorder
        self.providerDescriptorOverride = providerDescriptor
        self.providerDescriptor = providerDescriptor ?? backend.activeProviderDescriptor
        self.voiceResolutionPolicy = voiceResolutionPolicy
        self.isEnabledProvider = isEnabledProvider
        self.preferredLanguageProvider = preferredLanguageProvider
        self.routeRecoveryDebounceNanoseconds = routeRecoveryDebounceNanoseconds
        self.maximumRouteRecoveryAttempts = max(0, maximumRouteRecoveryAttempts)
        self.autoDetectLanguageProvider = autoDetectLanguageProvider
        self.transitionTimeoutNanoseconds = transitionTimeoutNanoseconds
    }

    deinit {
        idleRouteResetTask?.cancel()
        transitionWatchdogTask?.cancel()
        routeRecoveryTask?.cancel()
        delegateEventContinuation?.finish()
        delegateEventConsumerTask?.cancel()
        if let observerID = outputRouteObserverID {
            let coordinator = outputCoordinator
            Task {
                await coordinator.removeOutputRouteObserver(observerID)
            }
        }
    }

    public var currentState: SpeechSynthesisState { state }
    public var currentGeneration: SessionGeneration { generation }
    public var currentVoiceName: String { activeVoiceName }
    public var currentVoiceFallback: SpeechVoiceFallbackInfo? { activeVoiceFallback }
    var hasRetainedUtteranceForTesting: Bool { activeUtterance != nil }
    var registeredUtteranceObserverCountForTesting: Int { perUtteranceObservers.count }
    var registeredUtteranceProgressObserverCountForTesting: Int { perUtteranceProgressObservers.count }

    func handleArbitratorPreemptionForTesting(for leasedGeneration: SessionGeneration) async {
        await outputCoordinator.handleArbitratorPreemption(for: leasedGeneration)
    }

    public func setOnStateChange(_ handler: (@Sendable (SpeechSynthesisState, String) -> Void)?) {
        onStateChange = handler
    }

    @discardableResult
    public func addStateChangeObserver(
        _ handler: @escaping @Sendable (SpeechSynthesisState, String) -> Void
    ) -> UUID {
        let id = UUID()
        stateChangeObservers[id] = handler
        return id
    }

    public func removeStateChangeObserver(_ id: UUID) {
        stateChangeObservers.removeValue(forKey: id)
    }

    @discardableResult
    public func addUtteranceStateObserver(
        _ handler: @escaping @Sendable (SpeechSynthesisState, String, UUID?) -> Void
    ) -> UUID {
        addUtteranceStateObserver { state, voiceName, utteranceID, _ in
            handler(state, voiceName, utteranceID)
        }
    }

    @discardableResult
    public func addUtteranceStateObserver(
        _ handler: @escaping @Sendable (SpeechSynthesisState, String, UUID?, SpeechVoiceFallbackInfo?) -> Void
    ) -> UUID {
        let id = UUID()
        utteranceStateObservers[id] = handler
        return id
    }

    public func removeUtteranceStateObserver(_ id: UUID) {
        utteranceStateObservers.removeValue(forKey: id)
    }

    public func registerUtteranceObserver(
        for utteranceID: UUID,
        handler: @escaping @Sendable (SpeechUtteranceLifecycleState) -> Void
    ) {
        perUtteranceObservers[utteranceID] = handler
    }

    public func removeUtteranceObserver(for utteranceID: UUID) {
        perUtteranceObservers.removeValue(forKey: utteranceID)
    }

    public func registerUtteranceProgressObserver(
        for utteranceID: UUID,
        handler: @escaping @Sendable (SpeechSynthesisProgress) -> Void
    ) {
        perUtteranceProgressObservers[utteranceID] = handler
    }

    public func removeUtteranceProgressObserver(for utteranceID: UUID) {
        perUtteranceProgressObservers.removeValue(forKey: utteranceID)
    }

    @discardableResult
    public func addUtteranceProgressObserver(
        _ handler: @escaping @Sendable (UUID, SpeechSynthesisProgress) -> Void
    ) -> UUID {
        let id = UUID()
        utteranceProgressObservers[id] = handler
        return id
    }

    public func removeUtteranceProgressObserver(_ id: UUID) {
        utteranceProgressObservers.removeValue(forKey: id)
    }

    public func setOnTerminalDiagnostic(_ handler: (@Sendable (VoiceTerminalDiagnostic) -> Void)?) {
        onTerminalDiagnostic = handler
    }

    public func setOnPlaybackFailure(_ handler: (@Sendable (SpeechSynthesisFailure) -> Void)?) {
        onPlaybackFailure = handler
    }

    /// Returns all permitted built-in Apple voices from the backend ranked by quality descending.
    public func availableVoices(privacyRoute: PrivacyRoute = .onDeviceOnly) -> [SynthesisVoiceCandidate] {
        let activeDescriptor = providerDescriptorOverride ?? backend.activeProviderDescriptor
        return voiceResolutionPolicy.admittedVoices(
            from: backend.availableVoices(),
            privacyRoute: privacyRoute,
            descriptor: activeDescriptor
        )
    }

    // MARK: - Playback Entry Points

    /// Always refuses speaking a `SecretModel` without touching `SecretStore` or `BiometricGate`.
    @discardableResult
    public func speak(
        secret: SecretModel,
        utteranceID: UUID = UUID()
    ) async throws -> SessionGeneration {
        try throwIfCancelled(utteranceID: utteranceID)
        let validation = admissionGate.validateLocal(secret: secret)
        recordAdmissionOutcome(context: .local(.secret), outcome: validation)
        if case .failure(let failure) = validation {
            recordFailure(failure)
            failUtterance(utteranceID, failure: failure)
            throw failure
        }
        recordFailure(.secretRefused)
        failUtterance(utteranceID, failure: .secretRefused)
        throw SpeechSynthesisFailure.secretRefused
    }

    /// Renders a non-secret, non-image snippet into the spoken string that `speak(snippet:)` speaks.
    public nonisolated func renderedSpeechText(for snippet: SnippetModel) -> String {
        guard !snippet.isSecret, !snippet.isImageSnippet else {
            return ""
        }
        let renderer = speechRenderer ?? admissionGate.speechRenderer
        let lookup = snippetLookup ?? admissionGate.snippetLookup
        return renderer.render(snippet: snippet, snippetLookup: lookup)
    }

    /// Speaks a non-secret snippet body through the local admission boundary. Refuses any snippet
    /// where `isSecret == true` before synthesis without querying Accessibility focus.
    @discardableResult
    public func speak(
        snippet: SnippetModel,
        voiceIdentifier: String? = nil,
        rate: Float? = nil,
        pitchMultiplier: Float? = nil,
        volume: Float? = nil,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        utteranceID: UUID = UUID(),
        source: SpeechSynthesisAdmissionGate.AdmissionContext.LocalSource = .snippetPlayback
    ) async throws -> SessionGeneration {
        try throwIfCancelled(utteranceID: utteranceID)
        let validation = admissionGate.validateLocal(
            snippet: snippet,
            source: source,
            speechRenderer: speechRenderer,
            snippetLookup: snippetLookup
        )
        recordAdmissionOutcome(context: .local(source), outcome: validation)
        switch validation {
        case .failure(let failure):
            recordFailure(failure)
            failUtterance(utteranceID, failure: failure)
            throw failure
        case .success(let text):
            return try await speakValidated(
                text: text,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitchMultiplier: pitchMultiplier,
                volume: volume,
                privacyRoute: privacyRoute,
                utteranceID: utteranceID
            )
        }
    }

    /// Speaks a resolved external selection after enforcing clipboard privacy markers, OS Secure
    /// Event Input, live AX focus checks (when `selection.source == .live`), preferences, privacy
    /// route, and voice filtering.
    @discardableResult
    public func speak(
        selection: SelectionReader.Result,
        voiceIdentifier: String? = nil,
        rate: Float? = nil,
        pitchMultiplier: Float? = nil,
        volume: Float? = nil,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        utteranceID: UUID = UUID()
    ) async throws -> SessionGeneration {
        try throwIfCancelled(utteranceID: utteranceID)
        let validation = admissionGate.validateExternal(selection: selection)
        recordAdmissionOutcome(context: .externalSelection(selection.source), outcome: validation)
        switch validation {
        case .failure(let failure):
            recordFailure(failure)
            failUtterance(utteranceID, failure: failure)
            throw failure
        case .success(let validatedText):
            return try await speakValidated(
                text: validatedText,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitchMultiplier: pitchMultiplier,
                volume: volume,
                privacyRoute: privacyRoute,
                utteranceID: utteranceID
            )
        }
    }

    /// Speaks local plain text after enforcing OS Secure Event Input, preferences, privacy route,
    /// and voice filtering without querying Accessibility focus.
    @discardableResult
    public func speak(
        _ text: String,
        voiceIdentifier: String? = nil,
        rate: Float? = nil,
        pitchMultiplier: Float? = nil,
        volume: Float? = nil,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        utteranceID: UUID = UUID(),
        source: SpeechSynthesisAdmissionGate.AdmissionContext.LocalSource = .utterance
    ) async throws -> SessionGeneration {
        try throwIfCancelled(utteranceID: utteranceID)
        let validation = admissionGate.validateLocal(text: text, source: source)
        recordAdmissionOutcome(context: .local(source), outcome: validation)
        switch validation {
        case .failure(let failure):
            recordFailure(failure)
            failUtterance(utteranceID, failure: failure)
            throw failure
        case .success(let validatedText):
            return try await speakValidated(
                text: validatedText,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitchMultiplier: pitchMultiplier,
                volume: volume,
                privacyRoute: privacyRoute,
                utteranceID: utteranceID
            )
        }
    }

    private func speakValidated(
        text: String,
        voiceIdentifier: String?,
        rate: Float?,
        pitchMultiplier: Float?,
        volume: Float?,
        privacyRoute: PrivacyRoute,
        utteranceID: UUID
    ) async throws -> SessionGeneration {
        await ensureBackendWired()

        // A caller cancelled before it reached the actor has already been superseded or stopped
        // (`AVSpeechOutputService` cancels the start Task of every utterance it replaces). Taking
        // over below would preempt the utterance that replaced it and then unwind to idle, leaving
        // nothing playing. There is no suspension point between this check and the takeover, so a
        // caller that passes it owns the coordinator until a later call supersedes it.
        try throwIfCancelled(utteranceID: utteranceID)

        guard isEnabledProvider() else {
            recordFailure(.disabled)
            failUtterance(utteranceID, failure: .disabled)
            throw SpeechSynthesisFailure.disabled
        }

        let backendDescriptor = backend.activeProviderDescriptor
        let pinnedProviderID = backendDescriptor.id
        let activeDescriptor = providerDescriptorOverride ?? backendDescriptor
        guard privacyRoute.permits(activeDescriptor.privacyRoute) else {
            recordFailure(.privacyRouteDenied)
            failUtterance(utteranceID, failure: .privacyRouteDenied)
            throw SpeechSynthesisFailure.privacyRouteDenied
        }

        let resolvedVoiceIdentifier: String
        let resolvedVoiceName: String
        let resolvedVoiceFallback: SpeechVoiceFallbackInfo?
        if backend.requiresAppleVoiceResolution {
            let resolution: ConfiguredVoiceResolution
            switch voiceResolutionPolicy.resolveConfiguredVoice(
                explicitVoiceIdentifier: voiceIdentifier,
                localOverride: VoicePreferences.localSpeechVoiceOverride,
                syncedVoiceIdentifier: VoicePreferences.speechSynthesisVoiceIdentifier,
                text: text,
                candidates: backend.availableVoices(),
                preferredLanguage: preferredLanguageProvider(),
                // A voice the caller names (a Preferences preview, an audition) is the voice the user
                // asked to hear; only the persisted default may be swapped for the text's language.
                autoDetectLanguage: voiceIdentifier == nil && autoDetectLanguageProvider(),
                privacyRoute: privacyRoute,
                descriptor: activeDescriptor
            ) {
            case .success(let resolved):
                resolution = resolved
            case .failure(let failure):
                recordFailure(failure)
                failUtterance(utteranceID, failure: failure)
                throw failure
            }
            let outcome = resolution.outcome
            resolvedVoiceIdentifier = outcome.voice.identifier
            resolvedVoiceName = outcome.voice.name
            if outcome.reason == .removedVoiceFallback,
               let removedVoiceIdentifier = outcome.removedVoiceIdentifier,
               resolution.source != .callerExplicit {
                let fallbackInfo = SpeechVoiceFallbackInfo(
                    removedVoiceIdentifier: removedVoiceIdentifier,
                    fallbackVoiceName: outcome.voice.name,
                    source: resolution.source
                )
                resolvedVoiceFallback = fallbackInfo
                let sourceLabel: String
                switch resolution.source {
                case .synced:
                    sourceLabel = "synced"
                case .localOverride:
                    sourceLabel = "localOverride"
                case .callerExplicit:
                    sourceLabel = "callerExplicit"
                }
                diagnosticsRecorder.record(
                    "synthesis.voiceFallback",
                    note: "source=\(sourceLabel) removed=\(removedVoiceIdentifier) fallback=\(outcome.voice.identifier)"
                )
            } else {
                resolvedVoiceFallback = nil
            }
        } else {
            resolvedVoiceIdentifier = voiceIdentifier ?? ""
            resolvedVoiceName = backend.activeVoiceDisplayName(explicitVoiceIdentifier: voiceIdentifier)
            resolvedVoiceFallback = nil
        }

        routeRecoveryToken &+= 1
        routeRecoveryTask?.cancel()
        routeRecoveryTask = nil
        pendingRouteChange = nil
        idleRouteResetToken &+= 1
        idleRouteResetTask?.cancel()
        idleRouteResetTask = nil
        pendingIdleRouteChange = nil
        cancelTransitionWatchdog()
        pendingControlIntent = nil

        // A persisted voice this Mac does not have (outcome.reason == .removedVoiceFallback) is not
        // cleared: the identifier is a synced preference, and clearing it here would write the
        // empty value to every Mac at the next snapshot. The fallback applies to this utterance.

        // Claim a monotonic generation on SpeechOutputCoordinator (preempting any other active
        // speech engine such as local neural TTS) BEFORE stopping the backend or releasing the
        // previous lease so any async `didCancel` from the superseded utterance fails the
        // generation check and never emits a spurious `.idle`.
        let claim = await outputCoordinator.claimGeneration(for: self)
        let activeGen = claim.generation
        guard await outputCoordinator.isCurrentGeneration(activeGen) else {
            if let previousLease = claim.previousLease {
                await outputCoordinator.releaseOutputLease(previousLease)
            }
            throw CancellationError()
        }
        if Task.isCancelled {
            if let previousLease = claim.previousLease {
                await outputCoordinator.releaseOutputLease(previousLease)
            }
            await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
            throw CancellationError()
        }
        if let previousID = activeUtteranceID, previousID != utteranceID {
            completeUtterance(previousID, with: .preempted)
        }
        activeUtteranceID = utteranceID
        claimedSessionGeneration = activeGen
        generation = activeGen
        lastProcessedSequence = 0
        let totalUTF16Length = text.utf16.count
        activeTotalUTF16Length = totalUTF16Length
        activeVoiceName = resolvedVoiceName
        activeVoiceFallback = resolvedVoiceFallback
        activeUtterance = nil

        if state.isActive {
            _ = backend.stopImmediately()
        }
        transition(to: .preparing(generation: activeGen))

        if let previousLease = claim.previousLease {
            await outputCoordinator.releaseOutputLease(previousLease)
        }

        guard generation == activeGen, await outputCoordinator.isCurrentGeneration(activeGen) else {
            throw CancellationError()
        }
        if Task.isCancelled {
            finishActiveUtterance(with: .finished)
            clearVolatileState()
            transition(to: .idle)
            await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
            throw CancellationError()
        }

        let effectiveRate = rate ?? VoicePreferences.speechSynthesisRate
        let effectivePitch = pitchMultiplier ?? VoicePreferences.speechSynthesisPitch
        let effectiveVolume = volume ?? VoicePreferences.speechSynthesisVolume

        let lease: VoiceAudioArbitrator.OutputLease
        do {
            lease = try await outputCoordinator.acquireOutputLease(
                for: activeGen,
                engine: self
            )
        } catch {
            if generation == activeGen {
                if error is CancellationError {
                    finishActiveUtterance(with: .finished)
                } else if let failure = error as? SpeechSynthesisFailure {
                    finishActiveUtterance(with: .failed(failure))
                } else {
                    finishActiveUtterance(with: .failed(.synthesizerUnavailable))
                }
                clearVolatileState()
                transition(to: .idle)
                await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
            }
            throw error
        }

        guard generation == activeGen,
              await outputCoordinator.isCurrentGeneration(activeGen),
              !Task.isCancelled else {
            if generation == activeGen {
                finishActiveUtterance(with: .finished)
                clearVolatileState()
                transition(to: .idle)
            }
            await outputCoordinator.releaseOutputLease(lease)
            await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
            throw CancellationError()
        }

        guard isEnabledProvider() else {
            finishActiveUtterance(with: .failed(.disabled))
            clearVolatileState()
            transition(to: .idle)
            await outputCoordinator.releaseOutputLease(lease)
            await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
            recordFailure(.disabled)
            throw SpeechSynthesisFailure.disabled
        }

        let currentRoute = await outputCoordinator.currentOutputRoute()
        guard generation == activeGen,
              await outputCoordinator.isCurrentGeneration(activeGen),
              !Task.isCancelled else {
            if generation == activeGen {
                finishActiveUtterance(with: .finished)
                clearVolatileState()
                transition(to: .idle)
            }
            await outputCoordinator.releaseOutputLease(lease)
            await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
            throw CancellationError()
        }

        guard currentRoute.deviceID != nil else {
            diagnosticsRecorder.record(
                "synthesis.outputDeviceMissing",
                note: "transport=\(currentRoute.transportLabel)"
            )
            finishActiveUtterance(with: .failed(.outputDeviceUnavailable))
            clearVolatileState()
            transition(to: .idle)
            await outputCoordinator.releaseOutputLease(lease)
            await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
            recordFailure(.outputDeviceUnavailable)
            throw SpeechSynthesisFailure.outputDeviceUnavailable
        }

        if needsBackendResetBeforeNextSpeak {
            needsBackendResetBeforeNextSpeak = false
            backend.resetForRouteChange()
        }

        activeUtterance = ActiveUtterance(
            fullText: text,
            voiceIdentifier: resolvedVoiceIdentifier,
            rate: effectiveRate,
            pitchMultiplier: effectivePitch,
            volume: effectiveVolume,
            privacyRoute: privacyRoute,
            providerID: pinnedProviderID,
            segmentUTF16Offset: 0,
            latestUTF16Location: 0,
            routeRecoveryAttempts: 0,
            deferredRouteRecovery: nil
        )

        let started = backend.speak(
            text: text,
            voiceIdentifier: resolvedVoiceIdentifier,
            rate: effectiveRate,
            pitchMultiplier: effectivePitch,
            volume: effectiveVolume,
            privacyRoute: privacyRoute,
            providerID: pinnedProviderID,
            generation: activeGen
        )
        guard started else {
            finishActiveUtterance(with: .failed(.synthesizerUnavailable))
            clearVolatileState()
            transition(to: .idle)
            await outputCoordinator.releaseOutputLease(lease)
            await outputCoordinator.finishOutputSession(for: self, expectedGeneration: activeGen)
            recordFailure(.synthesizerUnavailable)
            throw SpeechSynthesisFailure.synthesizerUnavailable
        }

        let initialProgress = SpeechSynthesisProgress(
            utf16Location: 0,
            utf16Length: 0,
            totalUTF16Length: activeTotalUTF16Length
        )
        notifyActiveUtterance(.speaking)
        notifyActiveUtteranceProgress(initialProgress)
        transition(to: .speaking(generation: activeGen, progress: initialProgress))
        return activeGen
    }

    // MARK: - Playback Controls

    @discardableResult
    public func pause() -> Bool {
        switch state {
        case .speaking(let activeGen, let progress) where activeGen == generation:
            pendingControlIntent = nil
            guard backend.pause() else {
                return false
            }
            transition(to: .pausing(generation: activeGen, progress: progress))
            startTransitionWatchdog(expectedGeneration: activeGen, expectingPausing: true)
            return true

        case .resuming(let activeGen, _) where activeGen == generation:
            pendingControlIntent = .pause
            return true

        case .pausing(let activeGen, _) where activeGen == generation:
            if pendingControlIntent == .resume {
                pendingControlIntent = nil
                return true
            }
            return false

        default:
            return false
        }
    }

    @discardableResult
    public func resume() async -> Bool {
        switch state {
        case .pausing(let activeGen, _) where activeGen == generation:
            guard isEnabledProvider() else {
                await stop()
                return false
            }
            pendingControlIntent = .resume
            return true

        case .resuming(let activeGen, _) where activeGen == generation:
            guard isEnabledProvider() else {
                await stop()
                return false
            }
            if pendingControlIntent == .pause {
                pendingControlIntent = nil
                return true
            }
            return false

        case .paused(let activeGen, let progress) where activeGen == generation:
            guard isEnabledProvider() else {
                await stop()
                return false
            }

            if var utterance = activeUtterance,
               let deferredRoute = utterance.deferredRouteRecovery {
                guard await outputCoordinator.hasActiveLease(for: self) else {
                    return false
                }
                guard case .paused(let currentGen, _) = state, currentGen == activeGen else {
                    return false
                }

                guard utterance.routeRecoveryAttempts < maximumRouteRecoveryAttempts else {
                    diagnosticsRecorder.record(
                        "synthesis.routeRecoveryExhausted",
                        note: "attempts=\(utterance.routeRecoveryAttempts) transport=\(deferredRoute.transportLabel)"
                    )
                    await abortForRouteFailure(.routeRecoveryExhausted)
                    return false
                }

                guard let slice = Self.resumptionSlice(
                    in: utterance.fullText,
                    fromUTF16Location: utterance.latestUTF16Location
                ) else {
                    let finishedSession = claimedSessionGeneration
                    _ = backend.stopImmediately()
                    let stoppedGen = advanceLocalGeneration()
                    finishActiveUtterance(with: .finished)
                    clearVolatileState()
                    transition(to: .idle)
                    await finishClaimedOutputSession(
                        finishedSession,
                        minimumGeneration: stoppedGen
                    )
                    return false
                }

                cancelTransitionWatchdog()
                pendingControlIntent = nil
                utterance.deferredRouteRecovery = nil
                utterance.routeRecoveryAttempts += 1
                utterance.segmentUTF16Offset = slice.utf16Offset
                utterance.latestUTF16Location = slice.utf16Offset
                activeUtterance = utterance
                lastProcessedSequence = 0

                let started = backend.speak(
                    text: slice.remainingText,
                    voiceIdentifier: utterance.voiceIdentifier,
                    rate: utterance.rate,
                    pitchMultiplier: utterance.pitchMultiplier,
                    volume: utterance.volume,
                    privacyRoute: utterance.privacyRoute,
                    providerID: utterance.providerID,
                    generation: activeGen
                )
                guard started else {
                    await abortForRouteFailure(.synthesizerUnavailable)
                    return false
                }

                diagnosticsRecorder.record(
                    "synthesis.routeRecovered",
                    note: "attempt=\(utterance.routeRecoveryAttempts) transport=\(deferredRoute.transportLabel) offsetUTF16=\(slice.utf16Offset)"
                )

                let resumedProgress = SpeechSynthesisProgress(
                    utf16Location: slice.utf16Offset,
                    utf16Length: 0,
                    totalUTF16Length: activeTotalUTF16Length
                )
                notifyActiveUtterance(.speaking)
                notifyActiveUtteranceProgress(resumedProgress)
                transition(to: .speaking(generation: activeGen, progress: resumedProgress))
                return true
            }

            pendingControlIntent = nil
            guard backend.resume() else {
                return false
            }
            transition(to: .resuming(generation: activeGen, progress: progress))
            startTransitionWatchdog(expectedGeneration: activeGen, expectingPausing: false)
            return true

        default:
            return false
        }
    }

    /// Stops playback only while `utteranceID` is still the active logical utterance, so a
    /// preempted handle or surface teardown can never cut off speech another surface started.
    @discardableResult
    public func stop(utteranceID: UUID) async -> Bool {
        guard activeUtteranceID == utteranceID else { return false }
        await stop(sparingNewerSessions: true)
        return true
    }

    /// Stops any active playback immediately, releases the output lease, clears volatile
    /// utterance memory, and advances the generation so late delegate callbacks are discarded.
    /// Stops playback only while `expected` is still the current generation, so a client that
    /// started an earlier utterance cannot cut off speech another surface started since.
    /// Returns `true` when the stop ran.
    @discardableResult
    public func stop(ifCurrentGeneration expected: SessionGeneration) async -> Bool {
        guard generation == expected else { return false }
        await stop(sparingNewerSessions: true)
        return true
    }

    public func stop() async {
        await stop(sparingNewerSessions: false)
    }

    /// - Parameter sparingNewerSessions: `true` for a stop aimed at one utterance. A newer
    ///   `speak` can claim its output session while this stop is suspended, and releasing the
    ///   engine's session unconditionally would cancel that newer utterance.
    private func stop(sparingNewerSessions: Bool) async {
        let stoppedSession = claimedSessionGeneration
        cancelTransitionWatchdog()
        pendingControlIntent = nil

        var minimumGeneration: SessionGeneration?
        if state.isActive {
            let stoppingGeneration = generation
            transition(to: .stopping(generation: stoppingGeneration))
            _ = backend.stopImmediately()
            // Advance generation so any asynchronous `didCancel` / `willSpeak` from the
            // superseded utterance cannot mutate state after returning to `.idle`.
            minimumGeneration = advanceLocalGeneration()
            finishActiveUtterance(with: .finished)
            clearVolatileState()
            transition(to: .idle)
        } else {
            finishActiveUtterance(with: .finished)
            clearVolatileState()
        }

        if sparingNewerSessions {
            await finishClaimedOutputSession(
                stoppedSession,
                minimumGeneration: minimumGeneration
            )
        } else {
            await outputCoordinator.finishOutputSession(
                for: self,
                expectedGeneration: nil,
                minimumGeneration: minimumGeneration
            )
        }
    }

    // MARK: - Delegate Event Handling

    /// Processes a backend delegate callback. Events from superseded generations or with
    /// non-monotonic sequence numbers are discarded.
    public func handleDelegateEvent(
        _ event: SpeechSynthesisDelegateEvent,
        generation eventGeneration: SessionGeneration,
        sequence: UInt64? = nil
    ) async {
        guard eventGeneration == generation else {
            return
        }

        let eventSequence = sequence ?? (lastProcessedSequence &+ 1)
        guard eventSequence > lastProcessedSequence else {
            return
        }
        lastProcessedSequence = eventSequence

        switch event {
        case .didStart:
            switch state {
            case .preparing(let gen) where gen == eventGeneration:
                let offset = activeUtterance?.segmentUTF16Offset ?? 0
                let initialProgress = SpeechSynthesisProgress(
                    utf16Location: offset,
                    utf16Length: 0,
                    totalUTF16Length: activeTotalUTF16Length
                )
                transition(to: .speaking(generation: gen, progress: initialProgress))
            default:
                break
            }

        case .willSpeak(let location, let length):
            switch state {
            case .preparing(let gen) where gen == eventGeneration,
                 .speaking(let gen, _) where gen == eventGeneration:
                let baseOffset = activeUtterance?.segmentUTF16Offset ?? 0
                let absoluteLocation = baseOffset + location
                if let latestLocation = activeUtterance?.latestUTF16Location,
                   absoluteLocation < latestLocation {
                    return
                }
                activeUtterance?.latestUTF16Location = absoluteLocation
                let progress = SpeechSynthesisProgress(
                    utf16Location: absoluteLocation,
                    utf16Length: length,
                    totalUTF16Length: activeTotalUTF16Length
                )
                notifyActiveUtteranceProgress(progress)
                transition(to: .speaking(generation: gen, progress: progress))
            case .resuming(let gen, _) where gen == eventGeneration:
                let baseOffset = activeUtterance?.segmentUTF16Offset ?? 0
                let absoluteLocation = baseOffset + location
                if let latestLocation = activeUtterance?.latestUTF16Location,
                   absoluteLocation < latestLocation {
                    return
                }
                activeUtterance?.latestUTF16Location = absoluteLocation
                let progress = SpeechSynthesisProgress(
                    utf16Location: absoluteLocation,
                    utf16Length: length,
                    totalUTF16Length: activeTotalUTF16Length
                )
                notifyActiveUtteranceProgress(progress)
                transition(to: .resuming(generation: gen, progress: progress))
            default:
                break
            }

        case .didPause:
            if case .pausing(let gen, let progress) = state, gen == eventGeneration {
                cancelTransitionWatchdog()
                notifyActiveUtterance(.paused)
                transition(to: .paused(generation: gen, progress: progress))
                await reconcilePendingControlIntent()
            }

        case .didContinue:
            if case .resuming(let gen, let progress) = state, gen == eventGeneration {
                cancelTransitionWatchdog()
                notifyActiveUtterance(.speaking)
                transition(to: .speaking(generation: gen, progress: progress))
                await reconcilePendingControlIntent()
            }

        case .didFinish, .didCancel:
            guard state.generation == eventGeneration else { return }
            let finishedSession = claimedSessionGeneration
            cancelTransitionWatchdog()
            pendingControlIntent = nil
            finishActiveUtterance(with: .finished)
            clearVolatileState()
            transition(to: .idle)
            await finishClaimedOutputSession(finishedSession)

        case .didFail(let failure):
            guard state.generation == eventGeneration else { return }
            let finishedSession = claimedSessionGeneration
            cancelTransitionWatchdog()
            pendingControlIntent = nil
            finishActiveUtterance(with: .failed(failure))
            clearVolatileState()
            onPlaybackFailure?(failure)
            recordFailure(failure)
            transition(to: .idle)
            await finishClaimedOutputSession(finishedSession)
        }
    }

    // MARK: - SpeechOutputEngine & Arbitration

    public func preemptSpeechOutput(
        upTo maxGeneration: SessionGeneration?,
        reason: SpeechOutputPreemptionReason
    ) async {
        if let maxGeneration, generation > maxGeneration {
            return
        }
        cancelTransitionWatchdog()
        pendingControlIntent = nil

        if state.isActive {
            let stoppingGeneration = generation
            transition(to: .stopping(generation: stoppingGeneration))
            _ = backend.stopImmediately()
            advanceLocalGeneration()
        }
        finishActiveUtterance(with: reason == .cancelled ? .finished : .preempted)
        clearVolatileState()
        transition(to: .idle)
    }

    // MARK: - Output Route Recovery

    private func handleOutputRouteChange(_ route: AudioDeviceRoute) async {
        if state == .idle {
            diagnosticsRecorder.record(
                "synthesis.idleRouteChangeReceived",
                note: "transport=\(route.transportLabel) hasDevice=\(route.deviceID != nil)"
            )
            let effectiveRoute: AudioDeviceRoute
            if route.deviceID == nil {
                let expectedGeneration = generation
                let expectedIdleToken = idleRouteResetToken
                let liveRoute = await outputCoordinator.currentOutputRoute()
                guard state == .idle,
                      generation == expectedGeneration,
                      idleRouteResetToken == expectedIdleToken else {
                    return
                }
                guard liveRoute.deviceID != nil else {
                    idleRouteResetToken &+= 1
                    idleRouteResetTask?.cancel()
                    idleRouteResetTask = nil
                    pendingIdleRouteChange = nil
                    needsBackendResetBeforeNextSpeak = false
                    return
                }
                effectiveRoute = liveRoute
            } else {
                effectiveRoute = route
            }

            idleRouteResetToken &+= 1
            let resetToken = idleRouteResetToken
            idleRouteResetTask?.cancel()
            pendingIdleRouteChange = effectiveRoute
            needsBackendResetBeforeNextSpeak = true
            let debounceNanos = routeRecoveryDebounceNanoseconds
            idleRouteResetTask = Task { [weak self] in
                if debounceNanos > 0 {
                    try? await Task.sleep(nanoseconds: debounceNanos)
                }
                guard !Task.isCancelled else { return }
                await self?.performIdleRouteReset(token: resetToken)
            }
            return
        }

        if case .preparing = state {
            needsBackendResetBeforeNextSpeak = route.deviceID != nil
            return
        }

        guard state.isActive,
              activeUtterance != nil,
              await outputCoordinator.hasActiveLease(for: self),
              state.isActive,
              activeUtterance != nil else { return }
        pendingRouteChange = route
        routeRecoveryToken &+= 1
        let recoveryToken = routeRecoveryToken
        routeRecoveryTask?.cancel()

        diagnosticsRecorder.record(
            "synthesis.routeChangeReceived",
            note: "transport=\(route.transportLabel) hasDevice=\(route.deviceID != nil)"
        )

        let debounceNanos = routeRecoveryDebounceNanoseconds
        routeRecoveryTask = Task { [weak self] in
            if debounceNanos > 0 {
                try? await Task.sleep(nanoseconds: debounceNanos)
            }
            guard !Task.isCancelled else { return }
            await self?.performRouteRecovery(token: recoveryToken)
        }
    }

    private func performIdleRouteReset(token: UInt64) async {
        guard idleRouteResetToken == token else { return }
        idleRouteResetTask = nil
        guard let route = pendingIdleRouteChange else { return }
        pendingIdleRouteChange = nil
        guard state == .idle,
              !state.isActive,
              activeUtterance == nil,
              !(await outputCoordinator.hasActiveLease(for: self)) else {
            return
        }
        guard idleRouteResetToken == token,
              state == .idle,
              !state.isActive,
              activeUtterance == nil else {
            return
        }
        guard route.deviceID != nil else {
            needsBackendResetBeforeNextSpeak = false
            return
        }

        needsBackendResetBeforeNextSpeak = false
        backend.resetForRouteChange()
        diagnosticsRecorder.record(
            "synthesis.idleRouteReset",
            note: "transport=\(route.transportLabel)"
        )
    }

    private func performRouteRecovery(token: UInt64) async {
        guard routeRecoveryToken == token else { return }
        routeRecoveryTask = nil
        guard isEnabledProvider() else {
            pendingRouteChange = nil
            await stop()
            return
        }
        guard pendingRouteChange != nil,
              activeUtterance != nil,
              state.isActive,
              await outputCoordinator.hasActiveLease(for: self) else {
            pendingRouteChange = nil
            return
        }
        pendingRouteChange = nil
        let expectedGeneration = generation

        let liveRoute = await outputCoordinator.currentOutputRoute()

        guard routeRecoveryToken == token,
              routeRecoveryTask == nil,
              generation == expectedGeneration else {
            return
        }
        guard isEnabledProvider() else {
            await stop()
            return
        }
        guard var utterance = activeUtterance,
              state.isActive,
              await outputCoordinator.hasActiveLease(for: self) else {
            return
        }
        guard routeRecoveryToken == token,
              routeRecoveryTask == nil,
              generation == expectedGeneration,
              state.isActive else {
            return
        }

        guard liveRoute.deviceID != nil else {
            diagnosticsRecorder.record(
                "synthesis.outputDeviceMissing",
                note: "transport=\(liveRoute.transportLabel)"
            )
            await abortForRouteFailure(.outputDeviceUnavailable)
            return
        }

        let route = liveRoute

        cancelTransitionWatchdog()
        let deferredIntent = pendingControlIntent
        pendingControlIntent = nil

        if case .paused(_, let progress) = state {
            guard let deferredGen = await outputCoordinator.advanceGeneration(for: self) else {
                return
            }
            guard routeRecoveryToken == token,
                  routeRecoveryTask == nil,
                  generation == expectedGeneration,
                  var currentUtterance = activeUtterance,
                  case .paused = state else {
                return
            }
            currentUtterance.deferredRouteRecovery = route
            activeUtterance = currentUtterance

            // Advance generation before resetting the backend so late `didCancel` callbacks
            // from the paused utterance cannot transition the session to `.idle`.
            generation = deferredGen
            lastProcessedSequence = 0
            backend.resetForRouteChange()
            transition(to: .paused(generation: deferredGen, progress: progress))
            return
        }

        if case .pausing(_, let progress) = state, deferredIntent != .resume {
            guard let deferredGen = await outputCoordinator.advanceGeneration(for: self) else {
                return
            }
            guard routeRecoveryToken == token,
                  routeRecoveryTask == nil,
                  generation == expectedGeneration,
                  var currentUtterance = activeUtterance,
                  case .pausing = state else {
                return
            }
            currentUtterance.deferredRouteRecovery = route
            activeUtterance = currentUtterance

            generation = deferredGen
            lastProcessedSequence = 0
            backend.resetForRouteChange()
            notifyActiveUtterance(.paused)
            transition(to: .paused(generation: deferredGen, progress: progress))
            return
        }

        if case .resuming = state, deferredIntent == .pause {
            // Per-utterance observers already received `.paused` before `resume()` entered
            // `.resuming`, so deferring back to `.paused` must not emit a duplicate `.paused`.
            guard let deferredGen = await outputCoordinator.advanceGeneration(for: self) else {
                return
            }
            guard routeRecoveryToken == token,
                  routeRecoveryTask == nil,
                  generation == expectedGeneration,
                  var currentUtterance = activeUtterance,
                  case .resuming(_, let progress) = state else {
                return
            }
            currentUtterance.deferredRouteRecovery = route
            activeUtterance = currentUtterance

            generation = deferredGen
            lastProcessedSequence = 0
            backend.resetForRouteChange()
            transition(to: .paused(generation: deferredGen, progress: progress))
            return
        }

        let recoveringFromResuming: Bool
        if case .resuming = state {
            recoveringFromResuming = true
        } else {
            recoveringFromResuming = false
        }

        guard utterance.routeRecoveryAttempts < maximumRouteRecoveryAttempts else {
            diagnosticsRecorder.record(
                "synthesis.routeRecoveryExhausted",
                note: "attempts=\(utterance.routeRecoveryAttempts) transport=\(route.transportLabel)"
            )
            await abortForRouteFailure(.routeRecoveryExhausted)
            return
        }

        guard let slice = Self.resumptionSlice(
            in: utterance.fullText,
            fromUTF16Location: utterance.latestUTF16Location
        ) else {
            let finishedSession = claimedSessionGeneration
            _ = backend.stopImmediately()
            let stoppedGen = advanceLocalGeneration()
            finishActiveUtterance(with: .finished)
            clearVolatileState()
            transition(to: .idle)
            await finishClaimedOutputSession(
                finishedSession,
                minimumGeneration: stoppedGen
            )
            return
        }

        guard let recoveryGen = await outputCoordinator.advanceGeneration(for: self) else {
            return
        }
        guard routeRecoveryToken == token,
              routeRecoveryTask == nil,
              generation == expectedGeneration,
              state.isActive else {
            return
        }

        utterance.routeRecoveryAttempts += 1
        utterance.segmentUTF16Offset = slice.utf16Offset
        utterance.latestUTF16Location = slice.utf16Offset
        activeUtterance = utterance

        // Advance generation before resetting the backend so late `didCancel` callbacks
        // from the stalled utterance cannot transition the resumed session to `.idle`.
        generation = recoveryGen
        lastProcessedSequence = 0
        backend.resetForRouteChange()

        let started = backend.speak(
            text: slice.remainingText,
            voiceIdentifier: utterance.voiceIdentifier,
            rate: utterance.rate,
            pitchMultiplier: utterance.pitchMultiplier,
            volume: utterance.volume,
            privacyRoute: utterance.privacyRoute,
            providerID: utterance.providerID,
            generation: recoveryGen
        )
        guard started else {
            await abortForRouteFailure(.synthesizerUnavailable)
            return
        }

        diagnosticsRecorder.record(
            "synthesis.routeRecovered",
            note: "attempt=\(utterance.routeRecoveryAttempts) transport=\(route.transportLabel) offsetUTF16=\(slice.utf16Offset)"
        )

        let resumedProgress = SpeechSynthesisProgress(
            utf16Location: slice.utf16Offset,
            utf16Length: 0,
            totalUTF16Length: activeTotalUTF16Length
        )
        if recoveringFromResuming {
            notifyActiveUtterance(.speaking)
        }
        notifyActiveUtteranceProgress(resumedProgress)
        transition(to: .speaking(generation: recoveryGen, progress: resumedProgress))
    }

    private func abortForRouteFailure(_ failure: SpeechSynthesisFailure) async {
        let finishedSession = claimedSessionGeneration
        cancelTransitionWatchdog()
        pendingControlIntent = nil
        _ = backend.stopImmediately()
        let stoppedGen = advanceLocalGeneration()
        finishActiveUtterance(with: .failed(failure))
        clearVolatileState()
        onPlaybackFailure?(failure)
        recordFailure(failure)
        transition(to: .idle)
        await finishClaimedOutputSession(
            finishedSession,
            minimumGeneration: stoppedGen
        )
    }

    /// Computes the remaining text slice starting at or before `utf16Location`, aligned to
    /// the start of a word boundary so route-change resumption never cuts a word in half.
    static func resumptionSlice(
        in text: String,
        fromUTF16Location utf16Location: Int
    ) -> (remainingText: String, utf16Offset: Int)? {
        let utf16 = text.utf16
        let total = utf16.count
        let clamped = min(max(0, utf16Location), total)
        guard clamped < total else { return nil }

        let rawIndex = utf16.index(utf16.startIndex, offsetBy: clamped)
        var startIndex: String.Index
        if let exact = rawIndex.samePosition(in: text) {
            startIndex = exact
        } else {
            var fallbackOffset = clamped
            var resolved: String.Index?
            while fallbackOffset > 0 {
                fallbackOffset -= 1
                let candidate = utf16.index(utf16.startIndex, offsetBy: fallbackOffset)
                if let aligned = candidate.samePosition(in: text) {
                    resolved = aligned
                    break
                }
            }
            startIndex = resolved ?? text.startIndex
        }

        if startIndex < text.endIndex && !text[startIndex].isWhitespace && !text[startIndex].isNewline {
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.string = text
            let tokenRange = tokenizer.tokenRange(at: startIndex)
            if !tokenRange.isEmpty,
               tokenRange.lowerBound <= startIndex,
               startIndex < tokenRange.upperBound {
                startIndex = tokenRange.lowerBound
            }
        }

        while startIndex < text.endIndex && (text[startIndex].isWhitespace || text[startIndex].isNewline) {
            startIndex = text.index(after: startIndex)
        }

        guard startIndex < text.endIndex else { return nil }
        let utf16Index = startIndex.samePosition(in: utf16) ?? utf16.startIndex
        let resolvedOffset = utf16.distance(from: utf16.startIndex, to: utf16Index)
        return (String(text[startIndex...]), resolvedOffset)
    }

    // MARK: - Private Helpers

    @discardableResult
    private func advanceLocalGeneration() -> SessionGeneration {
        generation = generation.next()
        lastProcessedSequence = 0
        return generation
    }

    private func startTransitionWatchdog(
        expectedGeneration: SessionGeneration,
        expectingPausing: Bool
    ) {
        transitionWatchdogTask?.cancel()
        let timeoutNanos = transitionTimeoutNanoseconds
        transitionWatchdogTask = Task { [weak self] in
            if timeoutNanos > 0 {
                try? await Task.sleep(nanoseconds: timeoutNanos)
            }
            guard !Task.isCancelled else { return }
            await self?.handleTransitionTimeout(
                expectedGeneration: expectedGeneration,
                expectingPausing: expectingPausing
            )
        }
    }

    private func cancelTransitionWatchdog() {
        transitionWatchdogTask?.cancel()
        transitionWatchdogTask = nil
    }

    private func handleTransitionTimeout(
        expectedGeneration: SessionGeneration,
        expectingPausing: Bool
    ) async {
        transitionWatchdogTask = nil
        guard generation == expectedGeneration else { return }

        if expectingPausing {
            guard case .pausing(let gen, let progress) = state, gen == expectedGeneration else {
                return
            }
            diagnosticsRecorder.record(
                "synthesis.pauseTransitionTimeout",
                note: "gen=\(gen.rawValue)"
            )
            notifyActiveUtterance(.paused)
            transition(to: .paused(generation: gen, progress: progress))
            await reconcilePendingControlIntent()
        } else {
            guard case .resuming(let gen, let progress) = state, gen == expectedGeneration else {
                return
            }
            diagnosticsRecorder.record(
                "synthesis.resumeTransitionTimeout",
                note: "gen=\(gen.rawValue)"
            )
            notifyActiveUtterance(.speaking)
            transition(to: .speaking(generation: gen, progress: progress))
            await reconcilePendingControlIntent()
        }
    }

    private func reconcilePendingControlIntent() async {
        guard let intent = pendingControlIntent else { return }
        pendingControlIntent = nil
        switch intent {
        case .pause:
            _ = pause()
        case .resume:
            _ = await resume()
        }
    }

    private func finishClaimedOutputSession(
        _ sessionGeneration: SessionGeneration?,
        minimumGeneration: SessionGeneration? = nil
    ) async {
        guard let sessionGeneration else { return }
        await outputCoordinator.finishOutputSession(
            for: self,
            expectedGeneration: sessionGeneration,
            minimumGeneration: minimumGeneration
        )
    }

    private func clearVolatileState() {
        routeRecoveryToken &+= 1
        routeRecoveryTask?.cancel()
        routeRecoveryTask = nil
        pendingRouteChange = nil
        cancelTransitionWatchdog()
        pendingControlIntent = nil
        activeUtterance = nil
        activeUtteranceID = nil
        claimedSessionGeneration = nil
        activeTotalUTF16Length = 0
        activeVoiceName = ""
        activeVoiceFallback = nil
    }

    private func notifyActiveUtterance(_ playbackState: SpeechUtteranceLifecycleState) {
        guard let activeUtteranceID else { return }
        perUtteranceObservers[activeUtteranceID]?(playbackState)
    }

    private func notifyActiveUtteranceProgress(_ progress: SpeechSynthesisProgress) {
        guard let activeUtteranceID else { return }
        perUtteranceProgressObservers[activeUtteranceID]?(progress)
        for observer in utteranceProgressObservers.values {
            observer(activeUtteranceID, progress)
        }
    }

    private func finishActiveUtterance(with terminalState: SpeechUtteranceLifecycleState) {
        guard let id = activeUtteranceID else { return }
        activeUtteranceID = nil
        completeUtterance(id, with: terminalState)
    }

    private func completeUtterance(_ id: UUID, with terminalState: SpeechUtteranceLifecycleState) {
        perUtteranceProgressObservers.removeValue(forKey: id)
        let observer = perUtteranceObservers.removeValue(forKey: id)
        observer?(terminalState)
    }

    private func failUtterance(_ id: UUID, failure: SpeechSynthesisFailure) {
        perUtteranceProgressObservers.removeValue(forKey: id)
        let observer = perUtteranceObservers.removeValue(forKey: id)
        observer?(.failed(failure))
    }

    private func throwIfCancelled(utteranceID: UUID) throws {
        guard Task.isCancelled else { return }
        if activeUtteranceID != utteranceID {
            perUtteranceProgressObservers.removeValue(forKey: utteranceID)
            perUtteranceObservers.removeValue(forKey: utteranceID)
        }
        throw CancellationError()
    }

    private func ensureBackendWired() async {
        guard !isBackendWired else { return }
        isBackendWired = true
        let (stream, continuation) = AsyncStream.makeStream(
            of: SequencedDelegateEvent.self,
            bufferingPolicy: .unbounded
        )
        delegateEventContinuation = continuation
        delegateEventConsumerTask = Task { [weak self] in
            for await item in stream {
                guard let self else { break }
                await self.handleDelegateEvent(
                    item.event,
                    generation: item.generation,
                    sequence: item.sequence
                )
            }
        }
        backend.setEventHandler { eventGeneration, sequence, event in
            continuation.yield(
                SequencedDelegateEvent(
                    generation: eventGeneration,
                    sequence: sequence,
                    event: event
                )
            )
        }
        outputRouteObserverID = await outputCoordinator.addOutputRouteObserver { [weak self] route in
            await self?.handleOutputRouteChange(route)
        }
    }

    private func transition(to newState: SpeechSynthesisState) {
        guard state != newState else { return }
        state = newState
        onStateChange?(newState, activeVoiceName)
        for observer in stateChangeObservers.values {
            observer(newState, activeVoiceName)
        }
        for observer in utteranceStateObservers.values {
            observer(newState, activeVoiceName, activeUtteranceID, activeVoiceFallback)
        }
    }

    private func recordAdmissionOutcome(
        context: SpeechSynthesisAdmissionGate.AdmissionContext,
        outcome: Result<String, SpeechSynthesisFailure>
    ) {
        let note = SpeechSynthesisAdmissionGate.diagnosticNote(context: context, outcome: outcome)
        diagnosticsRecorder.record("synthesis.admission", note: note)
        DevTypeLog.voice.info("[Speech] admission \(note, privacy: .public)")
    }

    private func recordAdmissionOutcome(
        context: SpeechSynthesisAdmissionGate.AdmissionContext,
        outcome: Result<Void, SpeechSynthesisFailure>
    ) {
        let note = SpeechSynthesisAdmissionGate.diagnosticNote(context: context, outcome: outcome)
        diagnosticsRecorder.record("synthesis.admission", note: note)
        DevTypeLog.voice.info("[Speech] admission \(note, privacy: .public)")
    }

    private func recordFailure(_ failure: SpeechSynthesisFailure) {
        let diagnostic = failure.terminalDiagnostic()
        _ = diagnosticsRecorder.recordTerminal(diagnostic)
        onTerminalDiagnostic?(diagnostic)
    }
}
