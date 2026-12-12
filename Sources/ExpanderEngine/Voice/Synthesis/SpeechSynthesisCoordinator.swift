import Foundation

/// On-device text-to-speech playback actor wrapping `AVSpeechSynthesizer`.
///
/// Guarantees:
/// - Strict `PrivacyRoute.onDeviceOnly` enforcement via `PrivacyRoute.permits(_:)` and `OnDeviceVoiceFilter`.
/// - Fail-closed secret refusal (`SecretModel`, `SnippetModel.isSecret == true`) and secure input suppression.
/// - Generation-tagged (`SessionGeneration`) state machine discarding late delegate callbacks.
/// - Volatile-only utterances (zero disk persistence, zero network calls) and content-free diagnostics.
public actor SpeechSynthesisCoordinator {
    public static let shared = SpeechSynthesisCoordinator()

    public let providerDescriptor: SynthesisProviderDescriptor

    private let backend: any SpeechSynthesizingBackend
    private let admissionGate: SpeechSynthesisAdmissionGate
    private let diagnosticsRecorder: VoiceDiagnosticsRecorder
    private let isEnabledProvider: @Sendable () -> Bool
    private let preferredLanguageProvider: @Sendable () -> String

    private var generation: SessionGeneration = SessionGeneration(rawValue: 0)
    private var state: SpeechSynthesisState = .idle
    private var activeTotalUTF16Length: Int = 0
    private var activeVoiceName: String = ""
    private var activeOwnerID: UUID?
    private var isBackendWired = false

    private var onStateChange: (@Sendable (SpeechSynthesisState, String) -> Void)?
    private var ownedStateObservers: [UUID: @Sendable (SpeechSynthesisState, String, UUID?) -> Void] = [:]
    private var onTerminalDiagnostic: (@Sendable (VoiceTerminalDiagnostic) -> Void)?

    public init(
        backend: any SpeechSynthesizingBackend = AVSpeechSynthesizerBackend(),
        admissionGate: SpeechSynthesisAdmissionGate = .live(),
        diagnosticsRecorder: VoiceDiagnosticsRecorder = .shared,
        providerDescriptor: SynthesisProviderDescriptor = OnDeviceVoiceFilter.providerDescriptor,
        isEnabledProvider: @escaping @Sendable () -> Bool = { VoicePreferences.isSpeechSynthesisEnabled },
        preferredLanguageProvider: @escaping @Sendable () -> String = { Locale.current.identifier }
    ) {
        self.backend = backend
        self.admissionGate = admissionGate
        self.diagnosticsRecorder = diagnosticsRecorder
        self.providerDescriptor = providerDescriptor
        self.isEnabledProvider = isEnabledProvider
        self.preferredLanguageProvider = preferredLanguageProvider
    }

    public var currentState: SpeechSynthesisState { state }
    public var currentGeneration: SessionGeneration { generation }
    public var currentVoiceName: String { activeVoiceName }

    public func setOnStateChange(_ handler: (@Sendable (SpeechSynthesisState, String) -> Void)?) {
        onStateChange = handler
    }

    @discardableResult
    public func addStateObserver(
        _ handler: @escaping @Sendable (SpeechSynthesisState, String, UUID?) -> Void
    ) -> UUID {
        let token = UUID()
        ownedStateObservers[token] = handler
        return token
    }

    public func removeStateObserver(_ token: UUID) {
        ownedStateObservers.removeValue(forKey: token)
    }

    public func setOnTerminalDiagnostic(_ handler: (@Sendable (VoiceTerminalDiagnostic) -> Void)?) {
        onTerminalDiagnostic = handler
    }

    /// Returns all permitted built-in Apple voices from the backend under `privacyRoute`.
    public func availableVoices(privacyRoute: PrivacyRoute = .onDeviceOnly) -> [SynthesisVoiceCandidate] {
        OnDeviceVoiceFilter.admittedVoices(
            from: backend.availableVoices(),
            privacyRoute: privacyRoute,
            descriptor: providerDescriptor
        )
    }

    // MARK: - Playback Entry Points

    /// Always refuses speaking a `SecretModel` without touching `SecretStore` or `BiometricGate`.
    @discardableResult
    public func speak(secret: SecretModel) async throws -> SessionGeneration {
        if case .failure(let failure) = admissionGate.validate(secret: secret) {
            recordFailure(failure)
            throw failure
        }
        recordFailure(.secretRefused)
        throw SpeechSynthesisFailure.secretRefused
    }

    /// Speaks a non-secret snippet body. Refuses any snippet where `isSecret == true` before synthesis.
    @discardableResult
    public func speak(
        snippet: SnippetModel,
        voiceIdentifier: String? = nil,
        rate: Float? = nil,
        pitchMultiplier: Float? = nil,
        volume: Float? = nil,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        ownerID: UUID? = nil
    ) async throws -> SessionGeneration {
        switch admissionGate.validate(snippet: snippet) {
        case .failure(let failure):
            recordFailure(failure)
            throw failure
        case .success(let text):
            return try await speakValidated(
                text: text,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitchMultiplier: pitchMultiplier,
                volume: volume,
                privacyRoute: privacyRoute,
                ownerID: ownerID
            )
        }
    }

    /// Speaks plain text after enforcing preferences, privacy route, admission gate, and voice filtering.
    @discardableResult
    public func speak(
        _ text: String,
        voiceIdentifier: String? = nil,
        rate: Float? = nil,
        pitchMultiplier: Float? = nil,
        volume: Float? = nil,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        ownerID: UUID? = nil
    ) async throws -> SessionGeneration {
        switch admissionGate.validate(text: text) {
        case .failure(let failure):
            recordFailure(failure)
            throw failure
        case .success(let validatedText):
            return try await speakValidated(
                text: validatedText,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitchMultiplier: pitchMultiplier,
                volume: volume,
                privacyRoute: privacyRoute,
                ownerID: ownerID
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
        ownerID: UUID?
    ) async throws -> SessionGeneration {
        ensureBackendWired()

        guard isEnabledProvider() else {
            recordFailure(.disabled)
            throw SpeechSynthesisFailure.disabled
        }

        guard privacyRoute.permits(providerDescriptor.privacyRoute) else {
            recordFailure(.privacyRouteDenied)
            throw SpeechSynthesisFailure.privacyRouteDenied
        }

        let requestedVoiceID = voiceIdentifier ?? VoicePreferences.speechSynthesisVoiceIdentifier
        let resolvedVoice: SynthesisVoiceCandidate
        switch OnDeviceVoiceFilter.resolveVoice(
            preferredIdentifier: requestedVoiceID,
            candidates: backend.availableVoices(),
            preferredLanguage: preferredLanguageProvider(),
            privacyRoute: privacyRoute,
            descriptor: providerDescriptor
        ) {
        case .success(let voice):
            resolvedVoice = voice
        case .failure(let failure):
            recordFailure(failure)
            throw failure
        }

        if state.isActive {
            _ = backend.stopImmediately()
        }

        generation = generation.next()
        let activeGen = generation
        activeTotalUTF16Length = text.utf16.count
        activeVoiceName = resolvedVoice.name
        activeOwnerID = ownerID
        transition(to: .preparing(generation: activeGen))

        let effectiveRate = rate ?? VoicePreferences.speechSynthesisRate
        let effectivePitch = pitchMultiplier ?? VoicePreferences.speechSynthesisPitch
        let effectiveVolume = volume ?? VoicePreferences.speechSynthesisVolume

        let started = backend.speak(
            text: text,
            voiceIdentifier: resolvedVoice.identifier,
            rate: effectiveRate,
            pitchMultiplier: effectivePitch,
            volume: effectiveVolume,
            generation: activeGen
        )
        guard started else {
            activeTotalUTF16Length = 0
            activeVoiceName = ""
            activeOwnerID = nil
            transition(to: .idle)
            recordFailure(.synthesizerUnavailable)
            throw SpeechSynthesisFailure.synthesizerUnavailable
        }

        let initialProgress = SpeechSynthesisProgress(
            utf16Location: 0,
            utf16Length: 0,
            totalUTF16Length: activeTotalUTF16Length
        )
        transition(to: .speaking(generation: activeGen, progress: initialProgress))
        return activeGen
    }

    // MARK: - Playback Controls

    @discardableResult
    public func pause() -> Bool {
        guard case .speaking(let activeGen, let progress) = state,
              activeGen == generation else {
            return false
        }
        guard backend.pause() else {
            return false
        }
        transition(to: .paused(generation: activeGen, progress: progress))
        return true
    }

    @discardableResult
    public func resume() -> Bool {
        guard case .paused(let activeGen, let progress) = state,
              activeGen == generation else {
            return false
        }
        guard backend.resume() else {
            return false
        }
        transition(to: .speaking(generation: activeGen, progress: progress))
        return true
    }

    /// Stops any active playback immediately and advances the generation so late
    /// delegate callbacks from the cancelled utterance are discarded.
    public func stop() {
        guard state.isActive else { return }
        let stoppingGeneration = generation
        transition(to: .stopping(generation: stoppingGeneration))
        _ = backend.stopImmediately()
        // Advance generation so any asynchronous `didCancel` / `willSpeak` from the
        // superseded utterance cannot mutate state after returning to `.idle`.
        generation = generation.next()
        activeTotalUTF16Length = 0
        activeVoiceName = ""
        activeOwnerID = nil
        transition(to: .idle)
    }

    /// Stops active playback only when it is owned by `ownerID`.
    public func stop(ifOwnedBy ownerID: UUID) {
        guard activeOwnerID == ownerID else { return }
        stop()
    }

    // MARK: - Delegate Event Handling

    /// Processes a backend delegate callback. Events from superseded generations are discarded.
    public func handleDelegateEvent(
        _ event: SpeechSynthesisDelegateEvent,
        generation eventGeneration: SessionGeneration
    ) {
        guard eventGeneration == generation else {
            return
        }

        switch event {
        case .didStart:
            switch state {
            case .preparing(let gen) where gen == eventGeneration:
                let initialProgress = SpeechSynthesisProgress(
                    utf16Location: 0,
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
                let progress = SpeechSynthesisProgress(
                    utf16Location: location,
                    utf16Length: length,
                    totalUTF16Length: activeTotalUTF16Length
                )
                transition(to: .speaking(generation: gen, progress: progress))
            default:
                break
            }

        case .didPause:
            if case .speaking(let gen, let progress) = state, gen == eventGeneration {
                transition(to: .paused(generation: gen, progress: progress))
            }

        case .didContinue:
            if case .paused(let gen, let progress) = state, gen == eventGeneration {
                transition(to: .speaking(generation: gen, progress: progress))
            }

        case .didFinish, .didCancel:
            guard state.generation == eventGeneration else { return }
            activeTotalUTF16Length = 0
            activeVoiceName = ""
            activeOwnerID = nil
            transition(to: .idle)
        }
    }

    // MARK: - Private Helpers

    private func ensureBackendWired() {
        guard !isBackendWired else { return }
        isBackendWired = true
        backend.setEventHandler { [weak self] eventGeneration, event in
            Task { [weak self] in
                await self?.handleDelegateEvent(event, generation: eventGeneration)
            }
        }
    }

    private func transition(to newState: SpeechSynthesisState) {
        guard state != newState else { return }
        state = newState
        onStateChange?(newState, activeVoiceName)
        let currentOwnerID = activeOwnerID
        for observer in ownedStateObservers.values {
            observer(newState, activeVoiceName, currentOwnerID)
        }
    }

    private func recordFailure(_ failure: SpeechSynthesisFailure) {
        let diagnostic = failure.terminalDiagnostic()
        _ = diagnosticsRecorder.recordTerminal(diagnostic)
        onTerminalDiagnostic?(diagnostic)
    }
}
