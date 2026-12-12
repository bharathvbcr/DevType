import AppKit
import ExpanderEngine

/// App-layer controller for on-device text-to-speech playback.
///
/// Bridges `SpeechSynthesisCoordinator` (engine actor) to `VoiceHUDPanel` (AppKit HUD),
/// arbitrates exclusive audio leases via `VoiceAudioSessionArbiter`, and surfaces
/// fail-closed secret and secure-input refusals without touching `SecretStore` or `BiometricGate`.
public final class VoiceSpeechController: SpeechOutputClient, @unchecked Sendable {
    public static let shared = VoiceSpeechController()

    private let coordinator: SpeechSynthesisCoordinator
    private let arbiter: VoiceAudioSessionArbiter
    private let hudProvider: @MainActor () -> VoiceHUDPanel?
    private let localization: LocalizationManager
    private let lock = UnfairLock()

    private var activeText: String = ""
    private var activeGeneration: SessionGeneration?
    private var activeLease: VoiceAudioLease?
    private var isPreviewMode = false
    private var isActivePlayback = false
    private var isCoordinatorWired = false
    private var stateObservers: [UUID: @Sendable (Bool) -> Void] = [:]

    private convenience init() {
        self.init(
            coordinator: .shared,
            arbiter: .shared,
            hudProvider: { VoiceHUDPanel.shared },
            localization: .shared
        )
    }

    init(
        coordinator: SpeechSynthesisCoordinator,
        arbiter: VoiceAudioSessionArbiter = .shared,
        hudProvider: @escaping @MainActor () -> VoiceHUDPanel? = { VoiceHUDPanel.shared },
        localization: LocalizationManager = .shared
    ) {
        self.coordinator = coordinator
        self.arbiter = arbiter
        self.hudProvider = hudProvider
        self.localization = localization
    }

    /// True while speech synthesis is preparing, speaking, or paused.
    public var isSpeaking: Bool {
        lock.withLock { isActivePlayback }
    }

    /// Lists admitted built-in Apple on-device voices (`com.apple.`) sorted for display.
    public func availableVoices() -> [SpeechVoiceDescriptor] {
        coordinator.availableVoicesSync(privacyRoute: .onDeviceOnly)
            .map(SpeechVoiceDescriptor.init(candidate:))
            .sorted { lhs, rhs in
                let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                if nameOrder != .orderedSame {
                    return nameOrder == .orderedAscending
                }
                if lhs.language != rhs.language {
                    return lhs.language < rhs.language
                }
                return lhs.identifier < rhs.identifier
            }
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
        _ = lock.withLock {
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

            // Fail-closed admission check before acquiring an arbiter lease or preempting audio.
            if case .failure = self.coordinator.validate(text: text) {
                do {
                    _ = try await self.coordinator.speak(
                        text,
                        voiceIdentifier: voiceIdentifier,
                        rate: rate,
                        pitchMultiplier: pitchMultiplier,
                        volume: volume,
                        privacyRoute: .onDeviceOnly
                    )
                } catch let failure as SpeechSynthesisFailure {
                    await self.handleFailure(failure, suppressHUD: false)
                } catch {
                    await self.handleFailure(.synthesizerUnavailable, suppressHUD: false)
                }
                return
            }

            guard let lease = await self.arbiter.acquire(
                .liveSpeech,
                onRevoke: { [weak self] in
                    await self?.revokeFromArbiter()
                }
            ) else {
                self.notifyStateObservers(false)
                return
            }

            self.lock.withLock {
                self.activeLease = lease
                self.isPreviewMode = false
                self.activeText = text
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
                self.lock.withLock {
                    self.activeGeneration = generation
                    self.isActivePlayback = true
                }
                self.notifyStateObservers(true)
            } catch let failure as SpeechSynthesisFailure {
                await self.releaseLeaseIfCurrent(lease)
                await self.handleFailure(failure, suppressHUD: false)
            } catch {
                await self.releaseLeaseIfCurrent(lease)
                await self.handleFailure(.synthesizerUnavailable, suppressHUD: false)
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

            // Fail-closed admission check before acquiring an arbiter lease or preempting audio.
            if case .failure = self.coordinator.validate(snippet: snippet) {
                do {
                    _ = try await self.coordinator.speak(
                        snippet: snippet,
                        voiceIdentifier: voiceIdentifier,
                        rate: rate,
                        pitchMultiplier: pitchMultiplier,
                        volume: volume,
                        privacyRoute: .onDeviceOnly
                    )
                } catch let failure as SpeechSynthesisFailure {
                    await self.handleFailure(failure, suppressHUD: false)
                } catch {
                    await self.handleFailure(.synthesizerUnavailable, suppressHUD: false)
                }
                return
            }

            guard let lease = await self.arbiter.acquire(
                .liveSpeech,
                onRevoke: { [weak self] in
                    await self?.revokeFromArbiter()
                }
            ) else {
                self.notifyStateObservers(false)
                return
            }

            self.lock.withLock {
                self.activeLease = lease
                self.isPreviewMode = false
                if !snippet.isSecret {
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
                    privacyRoute: .onDeviceOnly
                )
                self.lock.withLock {
                    self.activeGeneration = generation
                    self.isActivePlayback = true
                }
                self.notifyStateObservers(true)
            } catch let failure as SpeechSynthesisFailure {
                await self.releaseLeaseIfCurrent(lease)
                await self.handleFailure(failure, suppressHUD: false)
            } catch {
                await self.releaseLeaseIfCurrent(lease)
                await self.handleFailure(.synthesizerUnavailable, suppressHUD: false)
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
                await self.handleFailure(failure, suppressHUD: false)
            } catch {
                await self.handleFailure(.secretRefused, suppressHUD: false)
            }
        }
    }

    /// Speaks a HUD-suppressed preview utterance (e.g. Voice Preferences) under the
    /// `preferencesPreview` lease, preempting any active live speech and hiding the live HUD.
    @discardableResult
    public func preview(
        _ text: String,
        configuration: SpeechOutputConfiguration
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            await self.ensureWired()

            // Fail-closed admission check before acquiring an arbiter lease.
            if case .failure = self.coordinator.validate(text: text) {
                do {
                    _ = try await self.coordinator.speak(
                        text,
                        voiceIdentifier: configuration.voiceIdentifier ?? "",
                        rate: configuration.rate,
                        pitchMultiplier: configuration.pitch,
                        volume: configuration.volume,
                        privacyRoute: .onDeviceOnly
                    )
                } catch let failure as SpeechSynthesisFailure {
                    await self.handleFailure(failure, suppressHUD: true)
                } catch {
                    await self.handleFailure(.synthesizerUnavailable, suppressHUD: true)
                }
                return
            }

            guard let lease = await self.arbiter.acquire(
                .preferencesPreview,
                onRevoke: { [weak self] in
                    await self?.revokeFromArbiter()
                }
            ) else {
                self.notifyStateObservers(false)
                return
            }

            self.lock.withLock {
                self.activeLease = lease
                self.isPreviewMode = true
                self.activeText = text
            }
            do {
                let generation = try await self.coordinator.speak(
                    text,
                    voiceIdentifier: configuration.voiceIdentifier ?? "",
                    rate: configuration.rate,
                    pitchMultiplier: configuration.pitch,
                    volume: configuration.volume,
                    privacyRoute: .onDeviceOnly
                )
                self.lock.withLock {
                    self.activeGeneration = generation
                    self.isActivePlayback = true
                }
                self.notifyStateObservers(true)
            } catch let failure as SpeechSynthesisFailure {
                await self.releaseLeaseIfCurrent(lease)
                await self.handleFailure(failure, suppressHUD: true)
            } catch {
                await self.releaseLeaseIfCurrent(lease)
                await self.handleFailure(.synthesizerUnavailable, suppressHUD: true)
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
            await self?.stopAndClearHUD(releaseLease: true)
        }
    }

    /// Awaits full stop of active speech synthesis before dictation opens the microphone.
    public func stopForDictationHandoff() async {
        await stopAndClearHUD(releaseLease: true)
    }

    private func revokeFromArbiter() async {
        await stopAndClearHUD(releaseLease: false)
    }

    private func stopAndClearHUD(releaseLease: Bool) async {
        let snapshot = lock.withLock { () -> (wasActive: Bool, wasPreview: Bool, lease: VoiceAudioLease?) in
            let active = isActivePlayback
            let preview = isPreviewMode
            let lease = activeLease
            isActivePlayback = false
            isPreviewMode = false
            activeGeneration = nil
            activeLease = nil
            activeText = ""
            return (active, preview, lease)
        }
        await coordinator.stop()
        if releaseLease, let lease = snapshot.lease {
            await arbiter.release(lease)
        }
        if snapshot.wasActive {
            if !snapshot.wasPreview {
                await MainActor.run {
                    hudProvider()?.hide()
                }
            }
            notifyStateObservers(false)
        }
    }

    private func releaseLeaseIfCurrent(_ lease: VoiceAudioLease) async {
        let shouldRelease = lock.withLock { () -> Bool in
            guard activeLease == lease else { return false }
            activeLease = nil
            isPreviewMode = false
            return true
        }
        if shouldRelease {
            await arbiter.release(lease)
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
            lock.withLock {
                activeGeneration = generation
                isActivePlayback = true
            }

        case .speaking(let generation, let progress):
            let snapshot = lock.withLock { () -> (text: String, isPreview: Bool) in
                activeGeneration = generation
                isActivePlayback = true
                return (activeText, isPreviewMode)
            }
            guard !snapshot.isPreview else { return }
            Task { @MainActor [weak self] in
                guard let self, let hud = self.hudProvider() else { return }
                hud.onStopSpeaking = { [weak self] in self?.stop() }
                hud.updateState(.speaking(
                    text: snapshot.text,
                    progress: progress,
                    isPaused: false,
                    voiceName: voiceName
                ))
            }

        case .paused(let generation, let progress):
            let snapshot = lock.withLock { () -> (text: String, isPreview: Bool) in
                activeGeneration = generation
                isActivePlayback = true
                return (activeText, isPreviewMode)
            }
            guard !snapshot.isPreview else { return }
            Task { @MainActor [weak self] in
                guard let self, let hud = self.hudProvider() else { return }
                hud.onStopSpeaking = { [weak self] in self?.stop() }
                hud.updateState(.speaking(
                    text: snapshot.text,
                    progress: progress,
                    isPaused: true,
                    voiceName: voiceName
                ))
            }

        case .stopping:
            break

        case .idle:
            let snapshot = lock.withLock { () -> (wasActive: Bool, wasPreview: Bool, lease: VoiceAudioLease?) in
                let active = isActivePlayback
                let preview = isPreviewMode
                let lease = activeLease
                isActivePlayback = false
                isPreviewMode = false
                activeGeneration = nil
                activeLease = nil
                activeText = ""
                return (active, preview, lease)
            }
            if let lease = snapshot.lease {
                let arbiter = arbiter
                Task {
                    await arbiter.release(lease)
                }
            }
            if snapshot.wasActive {
                if !snapshot.wasPreview {
                    Task { @MainActor [weak self] in
                        self?.hudProvider()?.hide()
                    }
                }
                notifyStateObservers(false)
            }
        }
    }

    private func handleFailure(_ failure: SpeechSynthesisFailure, suppressHUD: Bool) async {
        lock.withLock {
            isActivePlayback = false
            isPreviewMode = false
            activeGeneration = nil
            activeText = ""
        }
        notifyStateObservers(false)
        guard !suppressHUD else { return }
        let message = localization.s(failure.localizationKey)
        await MainActor.run {
            hudProvider()?.updateState(.error(message: message))
        }
    }

    private func notifyStateObservers(_ speaking: Bool) {
        let observers = lock.withLock { Array(stateObservers.values) }
        guard !observers.isEmpty else { return }
        if Thread.isMainThread {
            for observer in observers {
                observer(speaking)
            }
        } else {
            DispatchQueue.main.async {
                for observer in observers {
                    observer(speaking)
                }
            }
        }
    }
}
