import AppKit
import ExpanderEngine

/// Minimal playback interface connecting speech trigger surfaces (global hotkey, Command Palette,
/// Snippet Editor audition) to a speech synthesizer without coupling them to engine internals.
protocol SpeechPlaybackControlling: AnyObject {
    var isSpeaking: Bool { get }
    func speak(_ text: String)
    func stop()
    @discardableResult
    func addStateObserver(_ observer: @escaping (Bool) -> Void) -> UUID
    func removeStateObserver(_ token: UUID)
}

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
    private let lock = UnfairLock()

    private var activeText: String = ""
    private var activeGeneration: SessionGeneration?
    private var isActivePlayback = false
    private var isCoordinatorWired = false
    private var presentsHUDForActivePlayback = true
    private var isHUDPresentedForPlayback = false
    private var stateObservers: [UUID: (Bool) -> Void] = [:]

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

    /// True while speech synthesis is preparing, speaking, or paused.
    public var isSpeaking: Bool {
        lock.withLock { isActivePlayback }
    }

    /// Registers a main-thread observer notified whenever active speech playback starts or stops.
    @discardableResult
    public func addStateObserver(_ observer: @escaping (Bool) -> Void) -> UUID {
        let token = UUID()
        lock.withLock {
            stateObservers[token] = observer
        }
        return token
    }

    /// Unregisters a previously registered state observer.
    public func removeStateObserver(_ token: UUID) {
        lock.withLock {
            _ = stateObservers.removeValue(forKey: token)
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
        volume: Float? = nil,
        presentHUD: Bool = true
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            await self.ensureWired()
            let shouldHideExistingHUD = self.lock.withLock { () -> Bool in
                self.activeText = text
                self.presentsHUDForActivePlayback = presentHUD
                let hide = !presentHUD && self.isHUDPresentedForPlayback
                if hide {
                    self.isHUDPresentedForPlayback = false
                }
                return hide
            }
            if shouldHideExistingHUD {
                await MainActor.run {
                    self.hudProvider()?.hide()
                }
            }
            do {
                let generation = try await self.coordinator.speak(
                    text,
                    voiceIdentifier: voiceIdentifier,
                    rate: rate,
                    pitchMultiplier: pitchMultiplier,
                    volume: volume,
                    privacyRoute: .onDeviceOnly
                )
                let didStart = self.lock.withLock { () -> Bool in
                    let wasActive = self.isActivePlayback
                    self.activeGeneration = generation
                    self.isActivePlayback = true
                    return !wasActive
                }
                if didStart {
                    self.notifyStateObservers(true)
                }
            } catch let failure as SpeechSynthesisFailure {
                await self.handleFailure(failure, presentHUD: presentHUD)
            } catch {
                await self.handleFailure(.synthesizerUnavailable, presentHUD: presentHUD)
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
        volume: Float? = nil,
        presentHUD: Bool = true
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            await self.ensureWired()
            let shouldHideExistingHUD = self.lock.withLock { () -> Bool in
                if !snippet.isSecret {
                    self.activeText = snippet.replacementText
                }
                self.presentsHUDForActivePlayback = presentHUD
                let hide = !presentHUD && self.isHUDPresentedForPlayback
                if hide {
                    self.isHUDPresentedForPlayback = false
                }
                return hide
            }
            if shouldHideExistingHUD {
                await MainActor.run {
                    self.hudProvider()?.hide()
                }
            }
            do {
                let generation = try await self.coordinator.speak(
                    snippet: snippet,
                    voiceIdentifier: voiceIdentifier,
                    rate: rate,
                    pitchMultiplier: pitchMultiplier,
                    volume: volume,
                    privacyRoute: .onDeviceOnly
                )
                let didStart = self.lock.withLock { () -> Bool in
                    let wasActive = self.isActivePlayback
                    self.activeGeneration = generation
                    self.isActivePlayback = true
                    return !wasActive
                }
                if didStart {
                    self.notifyStateObservers(true)
                }
            } catch let failure as SpeechSynthesisFailure {
                await self.handleFailure(failure, presentHUD: presentHUD)
            } catch {
                await self.handleFailure(.synthesizerUnavailable, presentHUD: presentHUD)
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
        let (wasActive, shouldHideHUD) = lock.withLock { () -> (Bool, Bool) in
            let active = isActivePlayback
            let hudWasPresented = isHUDPresentedForPlayback
            isActivePlayback = false
            isHUDPresentedForPlayback = false
            presentsHUDForActivePlayback = true
            activeGeneration = nil
            activeText = ""
            return (active, hudWasPresented)
        }
        await coordinator.stop()
        if wasActive || shouldHideHUD {
            await MainActor.run {
                if shouldHideHUD {
                    hudProvider()?.hide()
                }
                if wasActive {
                    deliverStateObserversOnMain(false)
                }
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

        await coordinator.setOnStateChange { [weak self] state, voiceName in
            self?.handleCoordinatorState(state, voiceName: voiceName)
        }
    }

    private func handleCoordinatorState(_ state: SpeechSynthesisState, voiceName: String) {
        switch state {
        case .preparing(let generation):
            let didStart = lock.withLock { () -> Bool in
                let wasActive = isActivePlayback
                activeGeneration = generation
                isActivePlayback = true
                return !wasActive
            }
            if didStart {
                notifyStateObservers(true)
            }

        case .speaking(let generation, let progress):
            let (text, shouldPresentHUD, didStart) = lock.withLock { () -> (String, Bool, Bool) in
                let wasActive = isActivePlayback
                activeGeneration = generation
                isActivePlayback = true
                if presentsHUDForActivePlayback {
                    isHUDPresentedForPlayback = true
                }
                return (activeText, presentsHUDForActivePlayback, !wasActive)
            }
            if didStart {
                notifyStateObservers(true)
            }
            if shouldPresentHUD {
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
            }

        case .paused(let generation, let progress):
            let (text, shouldPresentHUD, didStart) = lock.withLock { () -> (String, Bool, Bool) in
                let wasActive = isActivePlayback
                activeGeneration = generation
                isActivePlayback = true
                if presentsHUDForActivePlayback {
                    isHUDPresentedForPlayback = true
                }
                return (activeText, presentsHUDForActivePlayback, !wasActive)
            }
            if didStart {
                notifyStateObservers(true)
            }
            if shouldPresentHUD {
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
            }

        case .stopping:
            break

        case .idle:
            let (wasActive, shouldHideHUD) = lock.withLock { () -> (Bool, Bool) in
                let active = isActivePlayback
                let hudWasPresented = isHUDPresentedForPlayback
                isActivePlayback = false
                isHUDPresentedForPlayback = false
                presentsHUDForActivePlayback = true
                activeGeneration = nil
                activeText = ""
                return (active, hudWasPresented)
            }
            if wasActive {
                notifyStateObservers(false)
            }
            if shouldHideHUD {
                Task { @MainActor [weak self] in
                    self?.hudProvider()?.hide()
                }
            }
        }
    }

    private func handleFailure(_ failure: SpeechSynthesisFailure, presentHUD: Bool = true) async {
        let shouldHideHUD = lock.withLock { () -> Bool in
            let hudWasPresented = isHUDPresentedForPlayback
            isActivePlayback = false
            isHUDPresentedForPlayback = false
            presentsHUDForActivePlayback = true
            activeGeneration = nil
            activeText = ""
            return hudWasPresented
        }
        let message = localization.s(failure.localizationKey)
        await MainActor.run {
            if presentHUD {
                hudProvider()?.updateState(.error(message: message))
            } else if shouldHideHUD {
                hudProvider()?.hide()
            }
            deliverStateObserversOnMain(false)
        }
    }

    private func notifyStateObservers(_ speaking: Bool) {
        Task { @MainActor [weak self] in
            self?.deliverStateObserversOnMain(speaking)
        }
    }

    @MainActor
    private func deliverStateObserversOnMain(_ speaking: Bool) {
        let observers = lock.withLock { Array(stateObservers.values) }
        for observer in observers {
            observer(speaking)
        }
    }
}

extension VoiceSpeechController: SpeechPlaybackControlling {
    @_disfavoredOverload
    func speak(_ text: String) {
        _ = speak(
            text,
            voiceIdentifier: nil,
            rate: nil,
            pitchMultiplier: nil,
            volume: nil,
            presentHUD: true
        )
    }
}
