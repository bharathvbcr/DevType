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
    public static let defaultRouteChangeDebounceNanoseconds: UInt64 = 150_000_000

    private struct ActiveUtterance {
        let text: String
        let voiceIdentifier: String
        let rate: Float
        let pitchMultiplier: Float
        let volume: Float
        var resumeBaseUTF16Offset: Int
        var lastReportedUTF16Location: Int
        var lastReportedUTF16Length: Int
    }

    public let providerDescriptor: SynthesisProviderDescriptor

    private let backend: any SpeechSynthesizingBackend
    private let admissionGate: SpeechSynthesisAdmissionGate
    private let diagnosticsRecorder: VoiceDiagnosticsRecorder
    private let audioArbitrator: VoiceAudioArbitrator
    private let routeChangeDebounceNanoseconds: UInt64
    private let isEnabledProvider: @Sendable () -> Bool
    private let preferredLanguageProvider: @Sendable () -> String

    private var generation: SessionGeneration = SessionGeneration(rawValue: 0)
    private var state: SpeechSynthesisState = .idle
    private var activeTotalUTF16Length: Int = 0
    private var activeVoiceName: String = ""
    private var activeUtterance: ActiveUtterance?
    private var activeOutputLease: VoiceAudioArbitrator.OutputLease?
    private var routeChangeDebounceTask: Task<Void, Never>?
    private var isBackendWired = false

    private var onStateChange: (@Sendable (SpeechSynthesisState, String) -> Void)?
    private var onTerminalDiagnostic: (@Sendable (VoiceTerminalDiagnostic) -> Void)?

    public init(
        backend: any SpeechSynthesizingBackend = AVSpeechSynthesizerBackend(),
        admissionGate: SpeechSynthesisAdmissionGate = .live(),
        diagnosticsRecorder: VoiceDiagnosticsRecorder = .shared,
        providerDescriptor: SynthesisProviderDescriptor = OnDeviceVoiceFilter.providerDescriptor,
        audioArbitrator: VoiceAudioArbitrator = .shared,
        routeChangeDebounceNanoseconds: UInt64 = SpeechSynthesisCoordinator.defaultRouteChangeDebounceNanoseconds,
        isEnabledProvider: @escaping @Sendable () -> Bool = { VoicePreferences.isSpeechSynthesisEnabled },
        preferredLanguageProvider: @escaping @Sendable () -> String = { Locale.current.identifier }
    ) {
        self.backend = backend
        self.admissionGate = admissionGate
        self.diagnosticsRecorder = diagnosticsRecorder
        self.providerDescriptor = providerDescriptor
        self.audioArbitrator = audioArbitrator
        self.routeChangeDebounceNanoseconds = routeChangeDebounceNanoseconds
        self.isEnabledProvider = isEnabledProvider
        self.preferredLanguageProvider = preferredLanguageProvider
    }

    deinit {
        routeChangeDebounceTask?.cancel()
        if let lease = activeOutputLease {
            let arbitrator = audioArbitrator
            Task {
                await arbitrator.releaseOutputLease(lease)
            }
        }
    }

    public var currentState: SpeechSynthesisState { state }
    public var currentGeneration: SessionGeneration { generation }
    public var currentVoiceName: String { activeVoiceName }

    public func setOnStateChange(_ handler: (@Sendable (SpeechSynthesisState, String) -> Void)?) {
        onStateChange = handler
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
        privacyRoute: PrivacyRoute = .onDeviceOnly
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
                privacyRoute: privacyRoute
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
        privacyRoute: PrivacyRoute = .onDeviceOnly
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
                privacyRoute: privacyRoute
            )
        }
    }

    private func speakValidated(
        text: String,
        voiceIdentifier: String?,
        rate: Float?,
        pitchMultiplier: Float?,
        volume: Float?,
        privacyRoute: PrivacyRoute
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

        routeChangeDebounceTask?.cancel()
        routeChangeDebounceTask = nil

        if state.isActive {
            _ = backend.stopImmediately()
        }

        generation = generation.next()
        let activeGen = generation
        activeTotalUTF16Length = text.utf16.count
        activeVoiceName = resolvedVoice.name
        transition(to: .preparing(generation: activeGen))

        if activeOutputLease == nil {
            let lease: VoiceAudioArbitrator.OutputLease
            do {
                lease = try await audioArbitrator.acquireOutputLease(
                    label: "speechSynthesisCoordinator",
                    onPreempt: { [weak self] in
                        await self?.handleAudioPreemption()
                    },
                    onOutputRouteChange: { [weak self] route in
                        await self?.handleOutputRouteChange(route)
                    }
                )
            } catch {
                if generation == activeGen {
                    clearActiveState()
                    transition(to: .idle)
                }
                throw error
            }
            guard generation == activeGen else {
                await audioArbitrator.releaseOutputLease(lease)
                return activeGen
            }
            activeOutputLease = lease
        }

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
            clearActiveState()
            transition(to: .idle)
            await releaseActiveOutputLease()
            recordFailure(.synthesizerUnavailable)
            throw SpeechSynthesisFailure.synthesizerUnavailable
        }

        activeUtterance = ActiveUtterance(
            text: text,
            voiceIdentifier: resolvedVoice.identifier,
            rate: effectiveRate,
            pitchMultiplier: effectivePitch,
            volume: effectiveVolume,
            resumeBaseUTF16Offset: 0,
            lastReportedUTF16Location: 0,
            lastReportedUTF16Length: 0
        )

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
    public func stop() async {
        routeChangeDebounceTask?.cancel()
        routeChangeDebounceTask = nil
        if state.isActive {
            let stoppingGeneration = generation
            transition(to: .stopping(generation: stoppingGeneration))
            _ = backend.stopImmediately()
            // Advance generation so any asynchronous `didCancel` / `willSpeak` from the
            // superseded utterance cannot mutate state after returning to `.idle`.
            generation = generation.next()
            clearActiveState()
            transition(to: .idle)
        }
        await releaseActiveOutputLease()
    }

    // MARK: - Delegate Event Handling

    /// Processes a backend delegate callback. Events from superseded generations are discarded.
    public func handleDelegateEvent(
        _ event: SpeechSynthesisDelegateEvent,
        generation eventGeneration: SessionGeneration
    ) async {
        guard eventGeneration == generation else {
            return
        }

        switch event {
        case .didStart:
            switch state {
            case .preparing(let gen) where gen == eventGeneration:
                let baseOffset = activeUtterance?.resumeBaseUTF16Offset ?? 0
                let initialProgress = SpeechSynthesisProgress(
                    utf16Location: baseOffset,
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
                let absoluteLocation = (activeUtterance?.resumeBaseUTF16Offset ?? 0) + location
                activeUtterance?.lastReportedUTF16Location = absoluteLocation
                activeUtterance?.lastReportedUTF16Length = length
                let progress = SpeechSynthesisProgress(
                    utf16Location: absoluteLocation,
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
            routeChangeDebounceTask?.cancel()
            routeChangeDebounceTask = nil
            clearActiveState()
            transition(to: .idle)
            await releaseActiveOutputLease()
        }
    }

    // MARK: - Audio Arbitration & Route Recovery

    private func handleAudioPreemption() async {
        await stop()
    }

    private func handleOutputRouteChange(_ route: AudioDeviceRoute) async {
        guard state.isActive else { return }
        routeChangeDebounceTask?.cancel()
        routeChangeDebounceTask = nil

        if route.deviceID == nil {
            await stop()
            return
        }

        let targetGeneration = generation
        let debounceNanos = routeChangeDebounceNanoseconds
        routeChangeDebounceTask = Task { [weak self] in
            if debounceNanos > 0 {
                try? await Task.sleep(nanoseconds: debounceNanos)
            }
            guard !Task.isCancelled else { return }
            await self?.performRouteChangeRecovery(for: targetGeneration, route: route)
        }
    }

    private func performRouteChangeRecovery(
        for targetGeneration: SessionGeneration,
        route: AudioDeviceRoute
    ) async {
        routeChangeDebounceTask = nil
        guard targetGeneration == generation, var utterance = activeUtterance else {
            return
        }
        guard route.deviceID != nil else {
            await stop()
            return
        }

        switch state {
        case .speaking, .preparing:
            break
        case .paused, .idle, .stopping:
            return
        }

        let resumeOffset = utterance.lastReportedUTF16Location
        let remainingText = Self.substring(of: utterance.text, fromUTF16Offset: resumeOffset)
        guard !remainingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await stop()
            return
        }

        _ = backend.stopImmediately()
        generation = generation.next()
        let resumedGeneration = generation
        utterance.resumeBaseUTF16Offset = resumeOffset
        activeUtterance = utterance

        let started = backend.speak(
            text: remainingText,
            voiceIdentifier: utterance.voiceIdentifier,
            rate: utterance.rate,
            pitchMultiplier: utterance.pitchMultiplier,
            volume: utterance.volume,
            generation: resumedGeneration
        )
        guard started else {
            clearActiveState()
            transition(to: .idle)
            await releaseActiveOutputLease()
            recordFailure(.synthesizerUnavailable)
            return
        }

        let resumedProgress = SpeechSynthesisProgress(
            utf16Location: resumeOffset,
            utf16Length: utterance.lastReportedUTF16Length,
            totalUTF16Length: activeTotalUTF16Length
        )
        transition(to: .speaking(generation: resumedGeneration, progress: resumedProgress))
    }

    static func substring(of text: String, fromUTF16Offset utf16Offset: Int) -> String {
        let utf16 = text.utf16
        let clamped = min(max(0, utf16Offset), utf16.count)
        guard clamped < utf16.count else { return "" }
        let utf16Index = utf16.index(utf16.startIndex, offsetBy: clamped)
        if let scalarIndex = utf16Index.samePosition(in: text) {
            return String(text[scalarIndex...])
        }
        if clamped > 0 {
            let prevIndex = utf16.index(before: utf16Index)
            if let scalarIndex = prevIndex.samePosition(in: text) {
                return String(text[scalarIndex...])
            }
        }
        return String(text[text.startIndex...])
    }

    private func clearActiveState() {
        activeTotalUTF16Length = 0
        activeVoiceName = ""
        activeUtterance = nil
    }

    private func releaseActiveOutputLease() async {
        guard let lease = activeOutputLease else { return }
        activeOutputLease = nil
        await audioArbitrator.releaseOutputLease(lease)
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
    }

    private func recordFailure(_ failure: SpeechSynthesisFailure) {
        let diagnostic = failure.terminalDiagnostic()
        _ = diagnosticsRecorder.recordTerminal(diagnostic)
        onTerminalDiagnostic?(diagnostic)
    }
}
