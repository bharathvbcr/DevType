import AppKit
import ExpanderEngine

/// App-layer controller for on-device text-to-speech playback.
///
/// Bridges `SpeechSynthesisCoordinator` (engine actor) to `VoiceHUDPanel` (AppKit HUD),
/// coordinates single-audio-owner handoff with `VoiceDictationController`, and surfaces
/// fail-closed secret and secure-input refusals without touching `SecretStore` or `BiometricGate`.
public final class VoiceSpeechController: @unchecked Sendable {
    public static let shared = VoiceSpeechController()

    private let coordinator: SpeechSynthesisCoordinator
    private let hudProvider: @MainActor () -> VoiceHUDPanel?
    private let localization: LocalizationManager
    private let ownerID = UUID()
    private let lock = UnfairLock()

    private var activeText: String = ""
    private var activeGeneration: SessionGeneration?
    private var isActivePlayback = false
    private var isCoordinatorWired = false
    private var coordinatorObserverToken: UUID?
    private var stateObservers: [UUID: @Sendable (Bool) -> Void] = [:]

    private convenience init() {
        self.init(
            coordinator: .shared,
            hudProvider: { VoiceHUDPanel.shared },
            localization: .shared
        )
    }

    init(
        coordinator: SpeechSynthesisCoordinator,
        hudProvider: @escaping @MainActor () -> VoiceHUDPanel? = { VoiceHUDPanel.shared },
        localization: LocalizationManager = .shared
    ) {
        self.coordinator = coordinator
        self.hudProvider = hudProvider
        self.localization = localization
    }

    deinit {
        let token = lock.withLock { () -> UUID? in
            let current = coordinatorObserverToken
            coordinatorObserverToken = nil
            stateObservers.removeAll()
            return current
        }
        if let token {
            let coordinator = self.coordinator
            Task {
                await coordinator.removeStateObserver(token)
            }
        }
    }

    /// True while speech synthesis is preparing, speaking, or paused.
    public var isSpeaking: Bool {
        lock.withLock { isActivePlayback }
    }

    @discardableResult
    public func addStateObserver(_ observer: @escaping @Sendable (Bool) -> Void) -> UUID {
        let token = UUID()
        lock.withLock {
            stateObservers[token] = observer
        }
        return token
    }

    public func removeStateObserver(_ token: UUID) {
        lock.withLock {
            stateObservers.removeValue(forKey: token)
        }
    }

    // MARK: - Playback Entry Points

    /// Speaks plain text on-device using `SpeechSynthesisCoordinator`.
    @discardableResult
    public func speak(
        _ text: String,
        voiceIdentifier: String? = nil,
        rate: Float? = nil,
        pitchMultiplier: Float? = nil,
        volume: Float? = nil
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            await self.ensureWired()
            self.lock.withLock {
                self.activeText = text
            }
            do {
                let generation = try await self.coordinator.speak(
                    text,
                    voiceIdentifier: voiceIdentifier,
                    rate: rate,
                    pitchMultiplier: pitchMultiplier,
                    volume: volume,
                    privacyRoute: .onDeviceOnly,
                    ownerID: self.ownerID
                )
                self.lock.withLock {
                    self.activeGeneration = generation
                    self.isActivePlayback = true
                }
            } catch let failure as SpeechSynthesisFailure {
                await self.handleFailure(failure)
            } catch {
                await self.handleFailure(.synthesizerUnavailable)
            }
        }
    }

    /// Speaks a non-secret snippet body. Secret snippets (`isSecret == true`) are refused
    /// fail-closed before touching `SecretStore`, `BiometricGate`, or `AVSpeechSynthesizer`.
    @discardableResult
    public func speak(
        snippet: SnippetModel,
        voiceIdentifier: String? = nil,
        rate: Float? = nil,
        pitchMultiplier: Float? = nil,
        volume: Float? = nil
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            await self.ensureWired()
            if !snippet.isSecret {
                self.lock.withLock {
                    self.activeText = snippet.replacementText
                }
            }
            do {
                let generation = try await self.coordinator.speak(
                    snippet: snippet,
                    voiceIdentifier: voiceIdentifier,
                    rate: rate,
                    pitchMultiplier: pitchMultiplier,
                    volume: volume,
                    privacyRoute: .onDeviceOnly,
                    ownerID: self.ownerID
                )
                self.lock.withLock {
                    self.activeGeneration = generation
                    self.isActivePlayback = true
                }
            } catch let failure as SpeechSynthesisFailure {
                await self.handleFailure(failure)
            } catch {
                await self.handleFailure(.synthesizerUnavailable)
            }
        }
    }

    /// Always refuses speaking a `SecretModel` and shows a clear refusal notice in the HUD.
    @discardableResult
    public func speak(secret: SecretModel) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            await self.ensureWired()
            do {
                _ = try await self.coordinator.speak(secret: secret)
            } catch let failure as SpeechSynthesisFailure {
                await self.handleFailure(failure)
            } catch {
                await self.handleFailure(.secretRefused)
            }
        }
    }

    // MARK: - Playback Controls

    public func pause() {
        Task { [weak self] in
            guard let self else { return }
            _ = await self.coordinator.pause()
        }
    }

    public func resume() {
        Task { [weak self] in
            guard let self else { return }
            _ = await self.coordinator.resume()
        }
    }

    public func togglePause() {
        Task { [weak self] in
            guard let self else { return }
            let state = await self.coordinator.currentState
            switch state {
            case .speaking:
                _ = await self.coordinator.pause()
            case .paused:
                _ = await self.coordinator.resume()
            default:
                break
            }
        }
    }

    /// Stops speech synthesis immediately and dismisses the HUD if it was showing playback.
    public func stop() {
        Task { [weak self] in
            await self?.stopAndClearHUD()
        }
    }

    /// Awaits full stop of active speech synthesis before dictation opens the microphone.
    public func stopForDictationHandoff() async {
        await stopAndClearHUD()
    }

    private func stopAndClearHUD() async {
        let (wasActive, observers) = lock.withLock { () -> (Bool, [@Sendable (Bool) -> Void]) in
            let active = isActivePlayback
            isActivePlayback = false
            activeGeneration = nil
            activeText = ""
            return (active, active ? Array(stateObservers.values) : [])
        }
        await coordinator.stop()
        if wasActive {
            notifyObservers(observers, isSpeaking: false)
            await MainActor.run {
                hudProvider()?.hide()
            }
        }
    }

    // MARK: - Coordinator Wiring

    private func ensureWired() async {
        let needsWire = lock.withLock { () -> Bool in
            guard !isCoordinatorWired else { return false }
            isCoordinatorWired = true
            return true
        }
        guard needsWire else { return }

        let token = await coordinator.addStateObserver { [weak self] state, voiceName, eventOwnerID in
            self?.handleCoordinatorState(state, voiceName: voiceName, ownerID: eventOwnerID)
        }
        lock.withLock {
            coordinatorObserverToken = token
        }
    }

    private func handleCoordinatorState(
        _ state: SpeechSynthesisState,
        voiceName: String,
        ownerID eventOwnerID: UUID?
    ) {
        guard eventOwnerID == ownerID else {
            let (wasActive, observers) = lock.withLock { () -> (Bool, [@Sendable (Bool) -> Void]) in
                let active = isActivePlayback
                guard active else { return (false, []) }
                isActivePlayback = false
                activeGeneration = nil
                activeText = ""
                return (true, Array(stateObservers.values))
            }
            if wasActive {
                notifyObservers(observers, isSpeaking: false)
                Task { @MainActor [weak self] in
                    self?.hudProvider()?.hide()
                }
            }
            return
        }

        switch state {
        case .preparing(let generation):
            let observers = lock.withLock { () -> [@Sendable (Bool) -> Void] in
                let wasActive = isActivePlayback
                activeGeneration = generation
                isActivePlayback = true
                return wasActive ? [] : Array(stateObservers.values)
            }
            notifyObservers(observers, isSpeaking: true)

        case .speaking(let generation, let progress):
            let (text, observers) = lock.withLock { () -> (String, [@Sendable (Bool) -> Void]) in
                let wasActive = isActivePlayback
                activeGeneration = generation
                isActivePlayback = true
                return (activeText, wasActive ? [] : Array(stateObservers.values))
            }
            notifyObservers(observers, isSpeaking: true)
            Task { @MainActor [weak self] in
                guard let self, let hud = self.hudProvider() else { return }
                hud.onStopSpeaking = { [weak self] in self?.stop() }
                hud.updateState(.speaking(
                    text: text,
                    progress: progress,
                    isPaused: false,
                    voiceName: voiceName
                ))
            }

        case .paused(let generation, let progress):
            let (text, observers) = lock.withLock { () -> (String, [@Sendable (Bool) -> Void]) in
                let wasActive = isActivePlayback
                activeGeneration = generation
                isActivePlayback = true
                return (activeText, wasActive ? [] : Array(stateObservers.values))
            }
            notifyObservers(observers, isSpeaking: true)
            Task { @MainActor [weak self] in
                guard let self, let hud = self.hudProvider() else { return }
                hud.onStopSpeaking = { [weak self] in self?.stop() }
                hud.updateState(.speaking(
                    text: text,
                    progress: progress,
                    isPaused: true,
                    voiceName: voiceName
                ))
            }

        case .stopping:
            break

        case .idle:
            let (wasActive, observers) = lock.withLock { () -> (Bool, [@Sendable (Bool) -> Void]) in
                let active = isActivePlayback
                isActivePlayback = false
                activeGeneration = nil
                activeText = ""
                return (active, active ? Array(stateObservers.values) : [])
            }
            if wasActive {
                notifyObservers(observers, isSpeaking: false)
                Task { @MainActor [weak self] in
                    self?.hudProvider()?.hide()
                }
            }
        }
    }

    private func handleFailure(_ failure: SpeechSynthesisFailure) async {
        let observers = lock.withLock { () -> [@Sendable (Bool) -> Void] in
            isActivePlayback = false
            activeGeneration = nil
            activeText = ""
            return Array(stateObservers.values)
        }
        notifyObservers(observers, isSpeaking: false)
        let message = localization.s(failure.localizationKey)
        await MainActor.run {
            hudProvider()?.updateState(.error(message: message))
        }
    }

    private func notifyObservers(_ observers: [@Sendable (Bool) -> Void], isSpeaking: Bool) {
        for observer in observers {
            observer(isSpeaking)
        }
    }
}
