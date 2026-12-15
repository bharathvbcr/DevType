import AppKit
import ExpanderEngine

/// Minimal playback interface connecting speech trigger surfaces (global hotkey, Command Palette,
/// Snippet Editor audition) to a speech synthesizer without coupling them to engine internals.
protocol SpeechPlaybackControlling: AnyObject {
    var isSpeechSynthesisEnabled: Bool { get }
    var isSpeaking: Bool { get }
    /// True while playback is active and paused. State observers are notified on pause and resume
    /// as well as start and stop, so they can read this.
    var isPaused: Bool { get }
    func togglePause()
    func speak(_ text: String)
    /// Speaks a resolved selection; the coordinator re-validates it (clipboard privacy markers,
    /// secure input) so this is the one enforcement point however the selection was read.
    func speak(selection: SelectionReader.Result)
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

    private static let accessibilityPlaybackSource = "voiceSpeechController"

    private let coordinator: SpeechSynthesisCoordinator
    private let hudProvider: @MainActor () -> VoiceHUDPanel?
    private let localization: LocalizationManager
    private let isEnabledProvider: @Sendable () -> Bool
    private let setEnabledHandler: @Sendable (Bool) -> Void
    private let notificationCenter: NotificationCenter
    private let broadcastsThroughPreferences: Bool
    private let activityPublisher: @Sendable (ActivitySignal) -> Void
    private let lock = UnfairLock()

    private var activeText: String = ""
    private var activeGeneration: SessionGeneration?
    private var isActivePlayback = false
    private var suppressHUDForActiveUtterance = false
    private var didAbortActiveUtterance = false
    private var isPlaybackPaused = false
    private var wiringTask: Task<Void, Never>?
    private var stateObservers: [UUID: (Bool) -> Void] = [:]

    private convenience init() {
        self.init(
            coordinator: .shared,
            hudProvider: { VoiceHUDPanel.shared },
            localization: .shared,
            activityPublisher: { ActivityHistoryStore.publish($0) }
        )
    }

    init(
        coordinator: SpeechSynthesisCoordinator,
        hudProvider: @escaping @MainActor () -> VoiceHUDPanel? = { VoiceHUDPanel.shared },
        localization: LocalizationManager = .shared,
        isEnabledProvider: (@Sendable () -> Bool)? = nil,
        setEnabledHandler: (@Sendable (Bool) -> Void)? = nil,
        notificationCenter: NotificationCenter = .default,
        activityPublisher: @escaping @Sendable (ActivitySignal) -> Void = { ActivityHistoryStore.publish($0) }
    ) {
        self.coordinator = coordinator
        self.hudProvider = hudProvider
        self.localization = localization
        self.isEnabledProvider = isEnabledProvider ?? { VoicePreferences.isSpeechSynthesisEnabled }
        self.setEnabledHandler = setEnabledHandler ?? { VoicePreferences.isSpeechSynthesisEnabled = $0 }
        self.notificationCenter = notificationCenter
        self.broadcastsThroughPreferences = setEnabledHandler == nil && notificationCenter === NotificationCenter.default
        self.activityPublisher = activityPublisher
    }

    /// The coordinator this controller drives; exposed so tests can check it is the shared one.
    var coordinatorForTesting: SpeechSynthesisCoordinator { coordinator }

    /// True when Read Aloud is enabled in Voice Preferences.
    public var isSpeechSynthesisEnabled: Bool {
        isEnabledProvider()
    }

    /// Updates the Read Aloud enabled setting centrally. Disabling stops all active playback
    /// (both preview and live), dismisses the Voice HUD when live playback was showing it,
    /// and notifies open UI surfaces on the main thread.
    public func setSpeechSynthesisEnabled(_ isEnabled: Bool) {
        let previous = isEnabledProvider()
        setEnabledHandler(isEnabled)
        if !isEnabled {
            let (wasActive, shouldHideHUD) = lock.withLock { () -> (Bool, Bool) in
                let active = isActivePlayback
                let hideHUD = active && !suppressHUDForActiveUtterance
                isActivePlayback = false
                isPlaybackPaused = false
                activeGeneration = nil
                activeText = ""
                suppressHUDForActiveUtterance = false
                return (active, hideHUD)
            }
            if wasActive {
                notifyStateObservers(false)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
                    if shouldHideHUD {
                        hudProvider()?.hide()
                    }
                }
            } else {
                Task { @MainActor [weak self] in
                    DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
                    if shouldHideHUD {
                        self?.hudProvider()?.hide()
                    }
                }
            }
            Task { [weak self] in
                await self?.coordinator.stop()
            }
        }
        if previous != isEnabled, !broadcastsThroughPreferences {
            let center = notificationCenter
            let post = {
                center.post(
                    name: VoicePreferences.speechSynthesisEnabledDidChangeNotification,
                    object: nil,
                    userInfo: [VoicePreferences.speechSynthesisEnabledUserInfoKey: isEnabled]
                )
            }
            if Thread.isMainThread {
                post()
            } else {
                DispatchQueue.main.async(execute: post)
            }
        }
    }

    /// True while speech synthesis is preparing, speaking, or paused.
    public var isSpeaking: Bool {
        lock.withLock { isActivePlayback }
    }

    /// True while active speech synthesis is paused.
    public var isPaused: Bool {
        lock.withLock { isActivePlayback && isPlaybackPaused }
    }

    // MARK: - State Observers

    @discardableResult
    public func addStateObserver(_ observer: @escaping (Bool) -> Void) -> UUID {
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

    /// Creates a `SpeechSynthesizing` adapter for Preferences voice previews that routes through
    /// this controller with HUD suppression enabled so `VoiceHUDPanel` never covers Preferences.
    func makePreviewSynthesizer(
        availableVoicesProvider: @escaping @Sendable () -> [SynthesisVoiceCandidate] = {
            OnDeviceVoiceFilter.systemVoices()
        }
    ) -> SpeechSynthesizing {
        VoiceSpeechPreviewSynthesizer(
            controller: self,
            availableVoicesProvider: availableVoicesProvider
        )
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
        suppressHUD: Bool = false
    ) -> Task<Void, Never> {
        startPlayback(displayText: text, suppressHUD: suppressHUD) { coordinator in
            try await coordinator.speak(
                text,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitchMultiplier: pitchMultiplier,
                volume: volume,
                privacyRoute: .onDeviceOnly
            )
        }
    }

    /// Speaks a resolved Speak Selection result. `SpeechSynthesisCoordinator.speak(selection:)`
    /// enforces clipboard privacy markers and secure input, so a concealed selection is refused
    /// here even if a caller skipped its own admission check.
    @discardableResult
    public func speak(selection: SelectionReader.Result) -> Task<Void, Never> {
        startPlayback(displayText: selection.text, suppressHUD: false) { coordinator in
            try await coordinator.speak(selection: selection, privacyRoute: .onDeviceOnly)
        }
    }

    private func startPlayback(
        displayText: String,
        suppressHUD: Bool,
        start: @escaping @Sendable (SpeechSynthesisCoordinator) async throws -> SessionGeneration
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            await self.ensureWired()
            let shouldHidePreviousHUD = self.lock.withLock { () -> Bool in
                let hide = suppressHUD && self.isActivePlayback && !self.suppressHUDForActiveUtterance
                self.activeText = displayText
                self.suppressHUDForActiveUtterance = suppressHUD
                self.didAbortActiveUtterance = false
                return hide
            }
            if shouldHidePreviousHUD {
                await MainActor.run {
                    self.hudProvider()?.hide()
                }
            }
            do {
                let generation = try await start(self.coordinator)
                let didBecomeActive = self.lock.withLock { () -> Bool in
                    let wasActive = self.isActivePlayback
                    self.activeGeneration = generation
                    self.isActivePlayback = true
                    return !wasActive
                }
                if didBecomeActive {
                    self.notifyStateObservers(true)
                }
            } catch is CancellationError {
                self.handleCancellation()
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
            let spokenText: String?
            if !snippet.isSecret && !snippet.isImageSnippet {
                spokenText = await self.coordinator.renderedSpeechText(for: snippet)
            } else {
                spokenText = nil
            }
            self.lock.withLock {
                if let spokenText {
                    self.activeText = spokenText
                }
                self.suppressHUDForActiveUtterance = false
                self.didAbortActiveUtterance = false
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
                let didBecomeActive = self.lock.withLock { () -> Bool in
                    let wasActive = self.isActivePlayback
                    self.activeGeneration = generation
                    self.isActivePlayback = true
                    return !wasActive
                }
                if didBecomeActive {
                    self.notifyStateObservers(true)
                }
            } catch is CancellationError {
                self.handleCancellation()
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
            self.lock.withLock {
                self.suppressHUDForActiveUtterance = false
                self.didAbortActiveUtterance = false
            }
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

    /// Cancels active speech synthesis if playback is currently running.
    ///
    /// Safe to call synchronously from the event-tap thread: returns `false` immediately when idle
    /// so Escape passes through untouched, clears active playback state atomically so a rapid
    /// second Escape press is not swallowed, and dispatches coordinator/HUD cleanup asynchronously.
    @discardableResult
    public func cancelActiveSpeechIfNeeded() -> Bool {
        let wasActive = lock.withLock { () -> Bool in
            guard isActivePlayback else { return false }
            isActivePlayback = false
            isPlaybackPaused = false
            activeGeneration = nil
            activeText = ""
            didAbortActiveUtterance = false
            return true
        }
        guard wasActive else { return false }

        // Playback state was cleared above, so the coordinator's later .idle transition sees
        // nothing active and would not notify; tell observers (menu bar, preview) here.
        notifyStateObservers(false)
        Task { [weak self] in
            guard let self else { return }
            await self.coordinator.stop()
            await MainActor.run {
                DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
                self.hudProvider()?.hide()
            }
        }
        return true
    }

    /// Awaits full stop of active speech synthesis before dictation opens the microphone.
    public func stopForDictationHandoff() async {
        await stopAndClearHUD()
    }

    /// Synchronously tears down active speech synthesis during `applicationWillTerminate(_:)`.
    /// Main-actor HUD cleanup runs before waiting on a bounded semaphore for coordinator stop
    /// so the main thread cannot deadlock on a `MainActor.run` hop.
    @MainActor
    @discardableResult
    public func stopForTermination(
        timeout: TimeInterval = DurableVoiceCapture.drainJoinTimeout
    ) -> Bool {
        let coordinator = self.coordinator
        return stopForTermination(timeout: timeout) {
            await coordinator.stop()
        }
    }

    @MainActor
    @discardableResult
    func stopForTermination(
        timeout: TimeInterval,
        stopCoordinator: @escaping @Sendable () async -> Void
    ) -> Bool {
        let wasActive = lock.withLock { () -> Bool in
            let active = isActivePlayback
            isActivePlayback = false
            isPlaybackPaused = false
            activeGeneration = nil
            activeText = ""
            suppressHUDForActiveUtterance = false
            didAbortActiveUtterance = false
            return active
        }
        DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
        if wasActive {
            hudProvider()?.hide()
            notifyStateObservers(false)
        }

        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await stopCoordinator()
            semaphore.signal()
        }
        let boundedTimeout = max(0, timeout)
        let waitResult = semaphore.wait(timeout: .now() + boundedTimeout)
        if waitResult == .timedOut {
            DevTypeLog.app.error(
                "[Voice] termination speech stop timed out after \(boundedTimeout, privacy: .public)s"
            )
        }
        return waitResult == .success
    }

    private func stopAndClearHUD() async {
        let (wasActive, shouldHideHUD) = lock.withLock { () -> (Bool, Bool) in
            let active = isActivePlayback
            let hideHUD = active && !suppressHUDForActiveUtterance
            isActivePlayback = false
            isPlaybackPaused = false
            activeGeneration = nil
            activeText = ""
            suppressHUDForActiveUtterance = false
            didAbortActiveUtterance = false
            return (active, hideHUD)
        }
        await coordinator.stop()
        if wasActive {
            notifyStateObservers(false)
        }
        await MainActor.run {
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            if shouldHideHUD {
                hudProvider()?.hide()
            }
        }
    }

    // MARK: - Coordinator Wiring

    private func ensureWired() async {
        let task = lock.withLock { () -> Task<Void, Never> in
            if let wiringTask { return wiringTask }
            let task = Task { [weak self] in
                guard let self else { return }
                await self.installCoordinatorCallbacks()
            }
            wiringTask = task
            return task
        }
        await task.value
    }

    private func installCoordinatorCallbacks() async {
        _ = await coordinator.addStateChangeObserver { [weak self] state, voiceName in
            self?.handleCoordinatorState(state, voiceName: voiceName)
        }
        await coordinator.setOnPlaybackFailure { [weak self] failure in
            self?.handleMidUtteranceFailure(failure)
        }
        let publishActivity = activityPublisher
        await coordinator.setOnTerminalDiagnostic { diagnostic in
            publishActivity(.voiceTerminal(diagnostic))
        }
    }

    private func handleCoordinatorState(_ state: SpeechSynthesisState, voiceName: String) {
        switch state {
        case .preparing(let generation):
            let didBecomeActive = lock.withLock { () -> Bool in
                let wasActive = isActivePlayback
                activeGeneration = generation
                isActivePlayback = true
                isPlaybackPaused = false
                return !wasActive
            }
            if didBecomeActive {
                notifyStateObservers(true)
            }

        case .speaking(let generation, let progress):
            let (text, shouldUpdateHUD, didBecomeActive) = lock.withLock { () -> (String, Bool, Bool) in
                let wasActive = isActivePlayback
                activeGeneration = generation
                isActivePlayback = true
                isPlaybackPaused = false
                return (activeText, !suppressHUDForActiveUtterance, !wasActive)
            }
            if didBecomeActive {
                notifyStateObservers(true)
            }
            // VoiceOver suppression follows playback, not the HUD: a HUD-suppressed Preferences
            // preview is still audio that announcements would talk over.
            Task { @MainActor in
                DevTypeAccessibility.setSpeechPlaybackActive(true, source: Self.accessibilityPlaybackSource)
            }
            if shouldUpdateHUD {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard let hud = self.hudProvider() else { return }
                    hud.onStopSpeaking = { [weak self] in self?.stop() }
                    hud.onTogglePause = { [weak self] in self?.togglePause() }
                    hud.updateState(.speaking(
                        text: text,
                        progress: progress,
                        isPaused: false,
                        voiceName: voiceName
                    ))
                }
            }

        case .paused(let generation, let progress):
            let (text, shouldUpdateHUD, didBecomeActive) = lock.withLock { () -> (String, Bool, Bool) in
                let wasActive = isActivePlayback
                activeGeneration = generation
                isActivePlayback = true
                isPlaybackPaused = true
                return (activeText, !suppressHUDForActiveUtterance, !wasActive)
            }
            if didBecomeActive {
                notifyStateObservers(true)
            }
            Task { @MainActor in
                DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            }
            if shouldUpdateHUD {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard let hud = self.hudProvider() else { return }
                    hud.onStopSpeaking = { [weak self] in self?.stop() }
                    hud.onTogglePause = { [weak self] in self?.togglePause() }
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
                let aborted = didAbortActiveUtterance
                let hideHUD = active && !suppressHUDForActiveUtterance && !aborted
                isActivePlayback = false
                isPlaybackPaused = false
                activeGeneration = nil
                activeText = ""
                suppressHUDForActiveUtterance = false
                didAbortActiveUtterance = false
                return (active, hideHUD)
            }
            if wasActive {
                notifyStateObservers(false)
            }
            Task { @MainActor [weak self] in
                DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
                if shouldHideHUD {
                    self?.hudProvider()?.hide()
                }
            }
        }
    }

    private func handleMidUtteranceFailure(_ failure: SpeechSynthesisFailure) {
        let (wasActive, shouldShowHUD) = lock.withLock { () -> (Bool, Bool) in
            let active = isActivePlayback
            let showHUD = !suppressHUDForActiveUtterance
            isActivePlayback = false
            isPlaybackPaused = false
            activeGeneration = nil
            activeText = ""
            suppressHUDForActiveUtterance = false
            didAbortActiveUtterance = true
            return (active, showHUD)
        }
        if wasActive {
            notifyStateObservers(false)
        }
        let message = localization.s(failure.localizationKey)
        Task { @MainActor [weak self] in
            guard let self else { return }
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            if shouldShowHUD {
                self.hudProvider()?.updateState(.error(message: message))
            }
        }
    }

    private func handleCancellation() {
        lock.withLock {
            isActivePlayback = false
            isPlaybackPaused = false
            activeGeneration = nil
            activeText = ""
            suppressHUDForActiveUtterance = false
            didAbortActiveUtterance = false
        }
        notifyStateObservers(false)
        Task { @MainActor in
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
        }
    }

    private func handleFailure(_ failure: SpeechSynthesisFailure) async {
        let shouldShowHUD = lock.withLock { () -> Bool in
            let showHUD = !suppressHUDForActiveUtterance
            isActivePlayback = false
            isPlaybackPaused = false
            activeGeneration = nil
            activeText = ""
            suppressHUDForActiveUtterance = false
            didAbortActiveUtterance = false
            return showHUD
        }
        notifyStateObservers(false)
        let message = localization.s(failure.localizationKey)
        await MainActor.run {
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            if shouldShowHUD {
                hudProvider()?.updateState(.error(message: message))
            }
        }
    }

    private func notifyStateObservers(_ isSpeaking: Bool) {
        let observers = lock.withLock { Array(stateObservers.values) }
        guard !observers.isEmpty else { return }
        if Thread.isMainThread {
            for observer in observers {
                observer(isSpeaking)
            }
        } else {
            DispatchQueue.main.async {
                for observer in observers {
                    observer(isSpeaking)
                }
            }
        }
    }
}

extension VoiceSpeechController: SpeechPlaybackControlling {
    @_disfavoredOverload
    func speak(selection: SelectionReader.Result) {
        _ = speak(selection: selection) as Task<Void, Never>
    }

    @_disfavoredOverload
    func speak(_ text: String) {
        _ = speak(
            text,
            voiceIdentifier: nil,
            rate: nil,
            pitchMultiplier: nil,
            volume: nil,
            suppressHUD: false
        )
    }
}

/// Internal bridge allowing Voice Preferences to route Read Aloud toggle updates through the
/// `VoiceSpeechController` backing a coordinator-owned preview synthesizer.
protocol SpeechPreviewControllerOwning: AnyObject {
    var owningSpeechController: VoiceSpeechController { get }
}

/// HUD-suppressed `SpeechSynthesizing` adapter used by Voice Preferences so preview playback
/// shares `VoiceSpeechController` and `SpeechSynthesisCoordinator` without displaying `VoiceHUDPanel`.
private final class VoiceSpeechPreviewSynthesizer: SpeechSynthesizing, SpeechPreviewControllerOwning, @unchecked Sendable {
    private let controller: VoiceSpeechController
    private let availableVoicesProvider: @Sendable () -> [SynthesisVoiceCandidate]
    private let lock = UnfairLock()
    private var previewSpeaking = false
    private var stateHandler: ((Bool) -> Void)?
    private var observerToken: UUID?

    var owningSpeechController: VoiceSpeechController { controller }

    init(
        controller: VoiceSpeechController,
        availableVoicesProvider: @escaping @Sendable () -> [SynthesisVoiceCandidate]
    ) {
        self.controller = controller
        self.availableVoicesProvider = availableVoicesProvider
        self.observerToken = controller.addStateObserver { [weak self] isSpeaking in
            guard let self, !isSpeaking else { return }
            let (wasPreviewSpeaking, handler) = self.lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
                guard self.previewSpeaking else { return (false, nil) }
                self.previewSpeaking = false
                return (true, self.stateHandler)
            }
            if wasPreviewSpeaking {
                self.notifyStateChanged(false, handler: handler)
            }
        }
    }

    deinit {
        let (wasPreviewSpeaking, token) = lock.withLock { () -> (Bool, UUID?) in
            let active = previewSpeaking
            let existingToken = observerToken
            previewSpeaking = false
            stateHandler = nil
            observerToken = nil
            return (active, existingToken)
        }
        if let token {
            controller.removeStateObserver(token)
        }
        if wasPreviewSpeaking {
            controller.stop()
        }
    }

    var isSpeaking: Bool {
        lock.withLock { previewSpeaking }
    }

    var onSpeakingStateChanged: ((Bool) -> Void)? {
        get { lock.withLock { stateHandler } }
        set { lock.withLock { stateHandler = newValue } }
    }

    func availableVoices() -> [SpeechVoiceDescriptor] {
        VoiceResolutionPolicy.shared.rankedDescriptors(from: availableVoicesProvider())
    }

    @discardableResult
    func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let handler = lock.withLock { () -> ((Bool) -> Void)? in
            previewSpeaking = true
            return stateHandler
        }
        notifyStateChanged(true, handler: handler)

        _ = controller.speak(
            trimmed,
            voiceIdentifier: configuration.voiceIdentifier,
            rate: VoicePreferences.clampSpeechRate(configuration.rate),
            pitchMultiplier: VoicePreferences.clampSpeechPitch(configuration.pitch),
            volume: VoicePreferences.clampSpeechVolume(configuration.volume),
            suppressHUD: true
        )
        return true
    }

    func stop() {
        let (wasPreviewSpeaking, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
            let active = previewSpeaking
            previewSpeaking = false
            return (active, stateHandler)
        }
        if wasPreviewSpeaking {
            controller.stop()
            notifyStateChanged(false, handler: handler)
        }
    }

    private func notifyStateChanged(_ isSpeaking: Bool, handler: ((Bool) -> Void)?) {
        guard let handler else { return }
        if Thread.isMainThread {
            handler(isSpeaking)
        } else {
            DispatchQueue.main.async {
                handler(isSpeaking)
            }
        }
    }
}
