import AppKit
import ExpanderEngine

/// Unified playback state for on-device text-to-speech across controllers, observers, and UI surfaces.
public enum SpeechPlaybackState: Equatable, Sendable {
    case idle
    case speaking
    case paused

    /// True while speech playback is active (either speaking or paused).
    public var isActive: Bool {
        self != .idle
    }
}

/// Minimal playback interface connecting speech trigger surfaces (global hotkey, Command Palette,
/// Snippet Editor audition) to a speech synthesizer without coupling them to engine internals.
protocol SpeechPlaybackControlling: AnyObject {
    var isSpeechSynthesisEnabled: Bool { get }
    var playbackState: SpeechPlaybackState { get }
    var isSpeaking: Bool { get }
    /// True while playback is active and paused. State observers are notified on pause and resume
    /// as well as start and stop, so they can read this.
    var isPaused: Bool { get }
    func togglePause()
    func speak(_ text: String)
    /// Starts speech playback and returns an ownership-scoped handle whose lifecycle tracks this
    /// logical request exclusively.
    @discardableResult
    func speakHandle(_ text: String) -> SpeechPlaybackHandle
    @discardableResult
    func speakHandle(snippet: SnippetModel, suppressHUD: Bool) -> SpeechPlaybackHandle
    /// Speaks a resolved selection; the coordinator re-validates it (clipboard privacy markers,
    /// secure input) so this is the one enforcement point however the selection was read.
    func speak(selection: SelectionReader.Result)
    func stop()
    @discardableResult
    func addStateObserver(_ observer: @escaping (SpeechPlaybackState) -> Void) -> UUID
    func removeStateObserver(_ token: UUID)
}

extension SpeechPlaybackControlling {
    var isSpeaking: Bool { playbackState.isActive }
    var isPaused: Bool { playbackState == .paused }

    @discardableResult
    func speakHandle(snippet: SnippetModel, suppressHUD: Bool = false) -> SpeechPlaybackHandle {
        guard !snippet.isSecret else {
            let handle = SpeechPlaybackHandle(displayText: "", suppressHUD: suppressHUD)
            handle.transition(to: .failed(.secretRefused))
            return handle
        }
        // Image and AI-transform snippets have no speakable body (the same refusal the palette
        // Read Aloud action applies in AppDelegate.handlePaletteSnippetAction).
        guard !snippet.isImageSnippet, !snippet.isAITransformSnippet else {
            let handle = SpeechPlaybackHandle(displayText: "", suppressHUD: suppressHUD)
            handle.transition(to: .failed(.emptyText))
            return handle
        }
        let rendered = SpeechSynthesisCoordinator.shared.renderedSpeechText(for: snippet)
        return observedSpeakHandle(rendered, suppressHUD: suppressHUD)
    }

    @discardableResult
    func speakHandle(_ text: String) -> SpeechPlaybackHandle {
        observedSpeakHandle(text, suppressHUD: false)
    }

    /// Default handle for conformers without their own handle plumbing: speaks through
    /// `speak(_:)` and finishes the handle when playback returns to idle.
    private func observedSpeakHandle(_ text: String, suppressHUD: Bool) -> SpeechPlaybackHandle {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let handle = SpeechPlaybackHandle(displayText: text, suppressHUD: suppressHUD)
            handle.transition(to: .failed(.emptyText))
            return handle
        }
        let handle = SpeechPlaybackHandle(
            displayText: trimmed,
            suppressHUD: suppressHUD,
            stopHandler: { [weak self] target in
                guard target.isActive else { return }
                target.transition(to: .finished)
                self?.stop()
            }
        )
        var observerToken: UUID?
        observerToken = addStateObserver { [weak self, weak handle] state in
            guard state == .idle else { return }
            handle?.transition(to: .finished)
            if let token = observerToken {
                self?.removeStateObserver(token)
                observerToken = nil
            }
        }
        speak(trimmed)
        if isSpeaking {
            handle.transition(to: .speaking)
        }
        return handle
    }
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
    private let privacyRouteProvider: @Sendable () -> PrivacyRoute
    let notificationCenter: NotificationCenter
    private let hasCustomSetEnabledHandler: Bool
    private let broadcastsThroughPreferences: Bool
    private let activityPublisher: @Sendable (ActivitySignal) -> Void
    private let lock = UnfairLock()

    private var activeHandle: SpeechPlaybackHandle?
    private var pendingHandles: [UUID: SpeechPlaybackHandle] = [:]
    private var activeGeneration: SessionGeneration?
    private var activeVoiceName: String = ""
    private var activeVoiceFallback: SpeechVoiceFallbackInfo?
    private var activeProgress: SpeechSynthesisProgress?
    private var isPlaybackPaused = false
    private var shouldSuppressVoiceOver = false
    /// What the Voice HUD last presented for the active handle, so steady-state `.speaking`
    /// progress patches the highlight in place instead of re-laying out the HUD.
    private var hudPresentedHandleID: UUID?
    private var hudPresentedGeneration: SessionGeneration?
    private var hudPresentedPaused = false
    private var hudPresentedVoiceName: String = ""
    private var hudPresentedVoiceFallback: SpeechVoiceFallbackInfo?
    private var wiringTask: Task<Void, Never>?
    private var stateObservers: [UUID: (SpeechPlaybackState) -> Void] = [:]
    private var progressObservers: [UUID: (UUID, SpeechSynthesisProgress) -> Void] = [:]
    private var inlinePresenterTokensByUtteranceID: [UUID: Set<UUID>] = [:]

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
        privacyRouteProvider: @escaping @Sendable () -> PrivacyRoute = {
            VoicePreferences.speechSynthesisProvider.privacyRoute
        },
        notificationCenter: NotificationCenter = .default,
        activityPublisher: @escaping @Sendable (ActivitySignal) -> Void = { ActivityHistoryStore.publish($0) }
    ) {
        self.coordinator = coordinator
        self.hudProvider = hudProvider
        self.localization = localization
        self.isEnabledProvider = isEnabledProvider ?? { VoicePreferences.isSpeechSynthesisEnabled }
        self.setEnabledHandler = setEnabledHandler ?? { VoicePreferences.isSpeechSynthesisEnabled = $0 }
        self.privacyRouteProvider = privacyRouteProvider
        self.notificationCenter = notificationCenter
        self.hasCustomSetEnabledHandler = setEnabledHandler != nil
        self.broadcastsThroughPreferences = setEnabledHandler == nil && notificationCenter === NotificationCenter.default
        self.activityPublisher = activityPublisher
    }

    /// The coordinator this controller drives; exposed so tests can check it is the shared one.
    var coordinatorForTesting: SpeechSynthesisCoordinator { coordinator }

    /// True when Read Aloud is enabled in Voice Preferences.
    public var isSpeechSynthesisEnabled: Bool {
        isEnabledProvider()
    }

    /// Updates the Read Aloud enabled setting centrally. Disabling finishes every pending and
    /// active playback handle (both preview and live), dismisses the Voice HUD when live playback
    /// was showing it, and notifies open UI surfaces on the main thread.
    public func setSpeechSynthesisEnabled(_ isEnabled: Bool) {
        let previous = isEnabledProvider()
        setEnabledHandler(isEnabled)
        if !isEnabled {
            tearDownPlaybackForDisabledReadAloud()
        }
        if previous != isEnabled, !broadcastsThroughPreferences {
            postSpeechSynthesisEnabledDidChange(isEnabled)
        }
    }

    /// Applies an externally synced Read Aloud enabled state (where `SyncedPreferencesStore` has
    /// already persisted the portable value to `UserDefaults`). Runs central playback teardown when
    /// disabling and posts `VoicePreferences.speechSynthesisEnabledDidChangeNotification` so open
    /// UI surfaces (`SnippetEditorSheet`, status menu) update without triggering a feedback write.
    public func applySyncedSpeechSynthesisEnabled(_ isEnabled: Bool) {
        if hasCustomSetEnabledHandler {
            setEnabledHandler(isEnabled)
        }
        if !isEnabled {
            tearDownPlaybackForDisabledReadAloud()
        }
        postSpeechSynthesisEnabledDidChange(isEnabled)
    }

    private func tearDownPlaybackForDisabledReadAloud() {
        let released = releaseAllHandles()
        let shouldHideHUD = released.shouldHideHUD
        if released.hadActiveHandle {
            notifyStateObservers(.idle)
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

    private func postSpeechSynthesisEnabledDidChange(_ isEnabled: Bool) {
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

    /// Current speech playback state across idle, speaking (including preparing), and paused,
    /// derived from the active handle and its pause flag.
    public var playbackState: SpeechPlaybackState {
        lock.withLock { currentPlaybackStateLocked }
    }

    /// Caller holds `lock`.
    private var currentPlaybackStateLocked: SpeechPlaybackState {
        guard activeHandle != nil else { return .idle }
        return isPlaybackPaused ? .paused : .speaking
    }

    /// True while speech synthesis is preparing, speaking, or paused.
    public var isSpeaking: Bool {
        lock.withLock { activeHandle != nil }
    }

    /// True while active speech synthesis is paused.
    public var isPaused: Bool {
        lock.withLock { activeHandle != nil && isPlaybackPaused }
    }

    // MARK: - State Observers

    @discardableResult
    public func addStateObserver(_ observer: @escaping (SpeechPlaybackState) -> Void) -> UUID {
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

    /// Registers an observer for per-utterance spoken UTF-16 word range updates.
    /// Observers are delivered on the main thread.
    @discardableResult
    public func addProgressObserver(
        _ observer: @escaping (UUID, SpeechSynthesisProgress) -> Void
    ) -> UUID {
        let token = UUID()
        lock.withLock {
            progressObservers[token] = observer
        }
        return token
    }

    public func removeProgressObserver(_ token: UUID) {
        lock.withLock {
            progressObservers.removeValue(forKey: token)
        }
    }

    /// Registers an actively visible inline speech presenter for `utteranceID` so `VoiceHUDPanel`
    /// stays hidden for that utterance while the owning inline bar remains on screen and global
    /// Escape cancellation remains active.
    @discardableResult
    func registerInlinePresenter(for utteranceID: UUID) -> UUID {
        let token = UUID()
        let shouldHideHUD = lock.withLock { () -> Bool in
            inlinePresenterTokensByUtteranceID[utteranceID, default: []].insert(token)
            if activeHandle?.id == utteranceID, hudPresentedHandleID == utteranceID {
                clearHUDPresentationLocked()
                return true
            }
            return false
        }
        if shouldHideHUD {
            let expectedID = utteranceID
            Task { @MainActor [weak self] in
                guard let self else { return }
                let stillSuppressed = self.lock.withLock {
                    self.activeHandle?.id == expectedID && self.hasInlinePresenterLocked(for: expectedID)
                }
                if stillSuppressed {
                    self.hudProvider()?.hide()
                }
            }
        }
        return token
    }

    /// Unregisters an inline speech presenter token for `utteranceID`. If the utterance is still
    /// actively `.speaking` or `.paused` with `suppressHUD == false` and no other visible inline
    /// presenter owns it, promotes the utterance to `VoiceHUDPanel` on the main actor.
    func unregisterInlinePresenter(_ token: UUID, for utteranceID: UUID) {
        let promotionTarget = lock.withLock { () -> SpeechPlaybackHandle? in
            if var tokens = inlinePresenterTokensByUtteranceID[utteranceID] {
                tokens.remove(token)
                if tokens.isEmpty {
                    inlinePresenterTokensByUtteranceID.removeValue(forKey: utteranceID)
                } else {
                    inlinePresenterTokensByUtteranceID[utteranceID] = tokens
                }
            }
            guard let current = activeHandle,
                  current.id == utteranceID,
                  !current.isStopRequested,
                  !shouldSuppressHUDLocked(for: current),
                  current.state == .speaking || current.state == .paused else {
                return nil
            }
            return current
        }

        guard let handle = promotionTarget else { return }
        Task { @MainActor [weak self, weak handle] in
            guard let self, let handle else { return }
            let snapshot = self.lock.withLock {
                () -> (progress: SpeechSynthesisProgress, isPaused: Bool, voiceName: String, voiceFallback: SpeechVoiceFallbackInfo?)? in
                guard self.activeHandle === handle,
                      !handle.isStopRequested,
                      !self.shouldSuppressHUDLocked(for: handle),
                      handle.state == .speaking || handle.state == .paused else {
                    return nil
                }
                let progress = self.activeProgress
                    ?? handle.progress
                    ?? SpeechSynthesisProgress(
                        utf16Location: 0,
                        utf16Length: 0,
                        totalUTF16Length: (handle.displayText as NSString).length
                    )
                let paused = self.isPlaybackPaused
                let voiceName = self.activeVoiceName
                let voiceFallback = self.activeVoiceFallback
                self.hudPresentedHandleID = handle.id
                self.hudPresentedGeneration = self.activeGeneration
                self.hudPresentedPaused = paused
                self.hudPresentedVoiceName = voiceName
                self.hudPresentedVoiceFallback = voiceFallback
                return (progress, paused, voiceName, voiceFallback)
            }
            guard let snapshot, let hud = self.hudProvider() else { return }
            hud.onStopSpeaking = { [weak self] in self?.stop() }
            hud.onTogglePause = { [weak self] in self?.togglePause() }
            hud.updateState(.speaking(
                text: handle.displayText,
                progress: snapshot.progress,
                isPaused: snapshot.isPaused,
                voiceName: snapshot.voiceName,
                voiceFallback: snapshot.voiceFallback
            ))
        }
    }

    func hasInlinePresenter(for utteranceID: UUID) -> Bool {
        lock.withLock { hasInlinePresenterLocked(for: utteranceID) }
    }

    var hasAnyInlinePresenter: Bool {
        lock.withLock { !inlinePresenterTokensByUtteranceID.isEmpty }
    }

    private func hasInlinePresenterLocked(for utteranceID: UUID) -> Bool {
        !(inlinePresenterTokensByUtteranceID[utteranceID]?.isEmpty ?? true)
    }

    private func shouldSuppressHUDLocked(for handle: SpeechPlaybackHandle) -> Bool {
        handle.suppressHUD || hasInlinePresenterLocked(for: handle.id)
    }

    private func shouldSuppressHUD(for handle: SpeechPlaybackHandle) -> Bool {
        lock.withLock { shouldSuppressHUDLocked(for: handle) }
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

    /// Synchronously issues a `SpeechPlaybackHandle` for local plain text playback on-device.
    @discardableResult
    public func startPlayback(
        _ text: String,
        voiceIdentifier: String? = nil,
        rate: Float? = nil,
        pitchMultiplier: Float? = nil,
        volume: Float? = nil,
        suppressHUD: Bool = false,
        source: SpeechSynthesisAdmissionGate.AdmissionContext.LocalSource = .utterance
    ) -> SpeechPlaybackHandle {
        let supersedesPending = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let route = privacyRouteProvider()
        return beginPlayback(
            displayText: text,
            suppressHUD: suppressHUD,
            supersedesPending: supersedesPending
        ) { coordinator, utteranceID in
            try await coordinator.speak(
                text,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitchMultiplier: pitchMultiplier,
                volume: volume,
                privacyRoute: route,
                utteranceID: utteranceID,
                source: source
            )
        }
    }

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
        startPlayback(
            text,
            voiceIdentifier: voiceIdentifier,
            rate: rate,
            pitchMultiplier: pitchMultiplier,
            volume: volume,
            suppressHUD: suppressHUD
        ).startupTask
    }

    /// Synchronously issues a `SpeechPlaybackHandle` for a resolved Speak Selection result.
    @discardableResult
    public func startPlayback(selection: SelectionReader.Result) -> SpeechPlaybackHandle {
        let route = privacyRouteProvider()
        return beginPlayback(displayText: selection.text, suppressHUD: false) { coordinator, utteranceID in
            try await coordinator.speak(
                selection: selection,
                privacyRoute: route,
                utteranceID: utteranceID
            )
        }
    }

    /// Speaks a resolved Speak Selection result. `SpeechSynthesisCoordinator.speak(selection:)`
    /// enforces clipboard privacy markers and secure input, so a concealed selection is refused
    /// here even if a caller skipped its own admission check.
    @discardableResult
    public func speak(selection: SelectionReader.Result) -> Task<Void, Never> {
        startPlayback(selection: selection).startupTask
    }

    /// Synchronously issues a `SpeechPlaybackHandle` for a local non-secret snippet body.
    @discardableResult
    public func startPlayback(
        snippet: SnippetModel,
        voiceIdentifier: String? = nil,
        rate: Float? = nil,
        pitchMultiplier: Float? = nil,
        volume: Float? = nil,
        suppressHUD: Bool = false,
        source: SpeechSynthesisAdmissionGate.AdmissionContext.LocalSource = .snippetPlayback
    ) -> SpeechPlaybackHandle {
        let spokenText: String
        if !snippet.isSecret && !snippet.isImageSnippet {
            spokenText = coordinator.renderedSpeechText(for: snippet)
        } else {
            spokenText = ""
        }
        let supersedesPending = !snippet.isSecret
            && !snippet.isImageSnippet
            && !spokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let route = privacyRouteProvider()
        return beginPlayback(
            displayText: spokenText,
            suppressHUD: suppressHUD,
            supersedesPending: supersedesPending
        ) { coordinator, utteranceID in
            try await coordinator.speak(
                snippet: snippet,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitchMultiplier: pitchMultiplier,
                volume: volume,
                privacyRoute: route,
                utteranceID: utteranceID,
                source: source
            )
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
        suppressHUD: Bool = false
    ) -> Task<Void, Never> {
        startPlayback(
            snippet: snippet,
            voiceIdentifier: voiceIdentifier,
            rate: rate,
            pitchMultiplier: pitchMultiplier,
            volume: volume,
            suppressHUD: suppressHUD
        ).startupTask
    }

    /// Synchronously issues a `SpeechPlaybackHandle` that refuses speaking a `SecretModel`.
    @discardableResult
    public func startPlayback(secret: SecretModel) -> SpeechPlaybackHandle {
        beginPlayback(displayText: "", suppressHUD: false, supersedesPending: false) { coordinator, utteranceID in
            try await coordinator.speak(secret: secret, utteranceID: utteranceID)
        }
    }

    /// Always refuses speaking a `SecretModel` and shows a clear refusal notice in the HUD
    /// when no other utterance is actively playing.
    @discardableResult
    public func speak(secret: SecretModel) -> Task<Void, Never> {
        startPlayback(secret: secret).startupTask
    }

    private func beginPlayback(
        displayText: String,
        suppressHUD: Bool,
        supersedesPending: Bool = true,
        start: @escaping @Sendable (SpeechSynthesisCoordinator, UUID) async throws -> SessionGeneration
    ) -> SpeechPlaybackHandle {
        let handle = SpeechPlaybackHandle(
            displayText: displayText,
            suppressHUD: suppressHUD,
            stopHandler: { [weak self] target in
                self?.stopHandle(target)
            }
        )
        let supersededPending = lock.withLock { () -> [SpeechPlaybackHandle] in
            let previousPending: [SpeechPlaybackHandle]
            if supersedesPending {
                previousPending = Array(pendingHandles.values)
                pendingHandles.removeAll()
            } else {
                previousPending = []
            }
            pendingHandles[handle.id] = handle
            return previousPending
        }
        for previous in supersededPending {
            previous.transition(to: .preempted)
            previous.startupTask.cancel()
        }

        let task = Task { [weak self] in
            guard let self else {
                handle.transition(to: .finished)
                return
            }
            if Task.isCancelled || handle.isStopRequested || handle.state.isTerminal {
                self.discardPendingHandle(handle)
                handle.transition(to: handle.isStopRequested ? .finished : .preempted)
                return
            }
            await self.ensureWired()
            if Task.isCancelled || handle.isStopRequested || handle.state.isTerminal {
                self.discardPendingHandle(handle)
                handle.transition(to: handle.isStopRequested ? .finished : .preempted)
                return
            }

            do {
                let generation = try await start(self.coordinator, handle.id)
                if Task.isCancelled || handle.isStopRequested || handle.state.isTerminal {
                    self.discardPendingHandle(handle)
                    _ = await self.coordinator.stop(utteranceID: handle.id)
                    return
                }
                let (preemptedHandle, stateChange) = self.lock.withLock {
                    () -> (SpeechPlaybackHandle?, SpeechPlaybackState?) in
                    self.pendingHandles.removeValue(forKey: handle.id)
                    guard !handle.state.isTerminal else { return (nil, nil) }
                    if self.activeHandle === handle {
                        self.activeGeneration = generation
                        return (nil, nil)
                    }
                    let before = self.currentPlaybackStateLocked
                    let previous = self.activeHandle
                    self.activeHandle = handle
                    self.clearHUDPresentationLocked()
                    self.activeGeneration = generation
                    self.activeVoiceName = ""
                    self.activeVoiceFallback = nil
                    self.activeProgress = nil
                    self.isPlaybackPaused = false
                    self.shouldSuppressVoiceOver = true
                    let after = self.currentPlaybackStateLocked
                    return (previous, after != before ? after : nil)
                }
                if let preemptedHandle {
                    preemptedHandle.transition(to: .preempted)
                }
                handle.transition(to: .speaking)
                if let stateChange {
                    self.notifyStateObservers(stateChange)
                }
            } catch is CancellationError {
                self.handleCancellation(for: handle)
            } catch let failure as SpeechSynthesisFailure {
                await self.handleFailure(failure, for: handle)
            } catch {
                await self.handleFailure(.synthesizerUnavailable, for: handle)
            }
        }
        handle.setStartupTask(task)
        return handle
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
            case .speaking, .resuming:
                _ = await self.coordinator.pause()
            case .paused, .pausing:
                _ = await self.coordinator.resume()
            case .idle, .preparing, .stopping:
                break
            }
        }
    }

    /// Stops whichever speech handle is currently active and dismisses the HUD if shown.
    public func stop() {
        let released = releaseAllHandles()
        if released.hadActiveHandle {
            notifyStateObservers(.idle)
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            }
        }
        Task { [weak self] in
            guard let self else { return }
            if released.releasedHandleIDs.isEmpty {
                let hasNewHandle = self.lock.withLock {
                    self.activeHandle != nil || !self.pendingHandles.isEmpty
                }
                if !hasNewHandle {
                    await self.coordinator.stop()
                }
            } else {
                for utteranceID in released.releasedHandleIDs {
                    _ = await self.coordinator.stop(utteranceID: utteranceID)
                }
            }
            await MainActor.run {
                guard !self.isSpeaking else { return }
                DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
                if released.shouldHideHUD {
                    self.hudProvider()?.hide()
                }
            }
        }
    }

    /// Cancels active or pending speech synthesis if playback is currently running or starting.
    ///
    /// Safe to call synchronously from the event-tap thread: returns `false` immediately when idle
    /// so Escape passes through untouched, clears active and pending playback state atomically so
    /// a rapid second Escape press is not swallowed, and dispatches utterance-scoped coordinator
    /// and HUD cleanup asynchronously.
    @discardableResult
    public func cancelActiveSpeechIfNeeded() -> Bool {
        let released = releaseAllHandles()
        guard !released.releasedHandleIDs.isEmpty else { return false }

        // Playback state was cleared above, so the coordinator's later .idle transition sees
        // nothing active and would not notify; tell observers (menu bar, preview) here when an
        // active handle was detached.
        if released.hadActiveHandle {
            notifyStateObservers(.idle)
        }
        Task { [weak self] in
            guard let self else { return }
            for utteranceID in released.releasedHandleIDs {
                _ = await self.coordinator.stop(utteranceID: utteranceID)
            }
            await MainActor.run {
                guard !self.isSpeaking else { return }
                DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
                if released.shouldHideHUD {
                    self.hudProvider()?.hide()
                }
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
        let (stoppedHandle, cancelledPending) = lock.withLock {
            () -> (SpeechPlaybackHandle?, [SpeechPlaybackHandle]) in
            let current = activeHandle
            let pending = Array(pendingHandles.values)
            activeHandle = nil
            clearHUDPresentationLocked()
            pendingHandles.removeAll()
            activeGeneration = nil
            activeVoiceName = ""
            activeVoiceFallback = nil
            activeProgress = nil
            isPlaybackPaused = false
            shouldSuppressVoiceOver = false
            return (current, pending)
        }
        for pending in cancelledPending {
            pending.transition(to: .finished)
            pending.startupTask.cancel()
        }
        stoppedHandle?.transition(to: .finished)
        DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
        if stoppedHandle != nil {
            hudProvider()?.hide()
            notifyStateObservers(.idle)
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

    private func stopHandle(_ handle: SpeechPlaybackHandle) {
        let (wasActiveOwner, shouldHideHUD, wasPending) = lock.withLock { () -> (Bool, Bool, Bool) in
            let removedPending = pendingHandles.removeValue(forKey: handle.id) != nil
            guard activeHandle === handle else {
                return (false, false, removedPending)
            }
            let hideHUD = hudPresentedHandleID == handle.id || !shouldSuppressHUDLocked(for: handle)
            activeHandle = nil
            clearHUDPresentationLocked()
            activeGeneration = nil
            activeVoiceName = ""
            activeVoiceFallback = nil
            activeProgress = nil
            isPlaybackPaused = false
            shouldSuppressVoiceOver = false
            return (true, hideHUD, removedPending)
        }

        guard wasActiveOwner || wasPending else {
            // Handle is already preempted, finished, or not the active owner: no-op.
            return
        }

        handle.transition(to: .finished)

        guard wasActiveOwner else {
            handle.startupTask.cancel()
            let utteranceID = handle.id
            Task { [weak self] in
                _ = await self?.coordinator.stop(utteranceID: utteranceID)
            }
            return
        }

        notifyStateObservers(.idle)
        let utteranceID = handle.id
        Task { [weak self] in
            guard let self else { return }
            _ = await self.coordinator.stop(utteranceID: utteranceID)
            await MainActor.run {
                guard !self.isSpeaking else { return }
                DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
                if shouldHideHUD {
                    self.hudProvider()?.hide()
                }
            }
        }
    }

    /// Detaches the active and every pending handle, moving each to `.finished`. Returns whether
    /// an active handle was released, whether its HUD was showing, and the released handle IDs.
    /// Callers notify observers, stop the coordinator and clean up the HUD.
    private func releaseAllHandles() -> (hadActiveHandle: Bool, shouldHideHUD: Bool, releasedHandleIDs: [UUID]) {
        let (stoppedHandle, cancelledPending, shouldHideHUD) = lock.withLock {
            () -> (SpeechPlaybackHandle?, [SpeechPlaybackHandle], Bool) in
            let current = activeHandle
            let pending = Array(pendingHandles.values)
            let hideHUD = current.map { hudPresentedHandleID == $0.id || !shouldSuppressHUDLocked(for: $0) } ?? false
            activeHandle = nil
            clearHUDPresentationLocked()
            pendingHandles.removeAll()
            activeGeneration = nil
            activeVoiceName = ""
            activeVoiceFallback = nil
            activeProgress = nil
            isPlaybackPaused = false
            shouldSuppressVoiceOver = false
            return (current, pending, hideHUD)
        }
        for pending in cancelledPending {
            pending.transition(to: .finished)
            pending.startupTask.cancel()
        }
        stoppedHandle?.transition(to: .finished)
        var releasedHandleIDs: [UUID] = []
        if let stoppedHandle {
            releasedHandleIDs.append(stoppedHandle.id)
        }
        for pending in cancelledPending where pending.id != stoppedHandle?.id {
            releasedHandleIDs.append(pending.id)
        }
        return (stoppedHandle != nil, shouldHideHUD, releasedHandleIDs)
    }

    private func stopAndClearHUD() async {
        let released = releaseAllHandles()
        await coordinator.stop()
        if released.hadActiveHandle {
            notifyStateObservers(.idle)
        }
        await MainActor.run {
            guard !self.isSpeaking else { return }
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            if released.shouldHideHUD {
                hudProvider()?.hide()
            }
        }
    }

    private func discardPendingHandle(_ handle: SpeechPlaybackHandle) {
        lock.withLock {
            pendingHandles.removeValue(forKey: handle.id)
        }
    }

    /// Caller holds `lock`. Forgets the HUD presentation whenever the active handle changes.
    private func clearHUDPresentationLocked() {
        hudPresentedHandleID = nil
        hudPresentedGeneration = nil
        hudPresentedPaused = false
        hudPresentedVoiceName = ""
        hudPresentedVoiceFallback = nil
    }

    private func isCurrentActiveHandle(_ handle: SpeechPlaybackHandle) -> Bool {
        lock.withLock { activeHandle === handle }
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
        _ = await coordinator.addUtteranceStateObserver { [weak self] state, voiceName, utteranceID, voiceFallback in
            self?.handleCoordinatorState(
                state,
                voiceName: voiceName,
                utteranceID: utteranceID,
                voiceFallback: voiceFallback
            )
        }
        _ = await coordinator.addUtteranceProgressObserver { [weak self] utteranceID, progress in
            self?.handleCoordinatorProgress(progress, utteranceID: utteranceID)
        }
        await coordinator.setOnPlaybackFailure { [weak self] failure in
            self?.handleMidUtteranceFailure(failure)
        }
        let publishActivity = activityPublisher
        await coordinator.setOnTerminalDiagnostic { diagnostic in
            publishActivity(.voiceTerminal(diagnostic))
        }
    }

    private func handleCoordinatorProgress(
        _ progress: SpeechSynthesisProgress,
        utteranceID: UUID
    ) {
        let handle = lock.withLock { () -> SpeechPlaybackHandle? in
            if let current = activeHandle, current.id == utteranceID {
                activeProgress = progress
                return current
            }
            return pendingHandles[utteranceID]
        }
        handle?.updateProgress(progress)
        notifyProgressObservers(utteranceID: utteranceID, progress: progress)
    }

    private func handleCoordinatorState(
        _ state: SpeechSynthesisState,
        voiceName: String,
        utteranceID: UUID?,
        voiceFallback: SpeechVoiceFallbackInfo?
    ) {
        switch state {
        case .preparing(let generation):
            let (preemptedHandle, stateChange, shouldHidePreviousHUD) = lock.withLock {
                () -> (SpeechPlaybackHandle?, SpeechPlaybackState?, Bool) in
                let before = currentPlaybackStateLocked
                let change = { () -> SpeechPlaybackState? in
                    let after = self.currentPlaybackStateLocked
                    return after != before ? after : nil
                }
                let incoming = utteranceID.flatMap { pendingHandles.removeValue(forKey: $0) }
                let previous = activeHandle

                if let incoming {
                    let preempted = (previous !== incoming) ? previous : nil
                    let previousWasShown = preempted.map {
                        hudPresentedHandleID == $0.id || !shouldSuppressHUDLocked(for: $0)
                    } ?? false
                    let hideHUD = shouldSuppressHUDLocked(for: incoming) && previousWasShown
                    activeHandle = incoming
                    clearHUDPresentationLocked()
                    activeGeneration = generation
                    activeVoiceName = voiceName
                    activeVoiceFallback = voiceFallback
                    activeProgress = nil
                    isPlaybackPaused = false
                    return (preempted, change(), hideHUD)
                }

                // Another surface started directly on the shared coordinator.
                if let previous, utteranceID == nil || previous.id != utteranceID {
                    let hideHUD = hudPresentedHandleID == previous.id || !shouldSuppressHUDLocked(for: previous)
                    activeHandle = nil
                    clearHUDPresentationLocked()
                    activeGeneration = generation
                    activeVoiceName = ""
                    activeVoiceFallback = nil
                    activeProgress = nil
                    isPlaybackPaused = false
                    return (previous, change(), hideHUD)
                }

                activeGeneration = generation
                activeVoiceName = voiceName
                activeVoiceFallback = voiceFallback
                isPlaybackPaused = false
                return (nil, change(), false)
            }

            if let preemptedHandle {
                preemptedHandle.transition(to: .preempted)
            }
            if shouldHidePreviousHUD {
                Task { @MainActor [weak self] in
                    self?.hudProvider()?.hide()
                }
            }
            if let stateChange {
                notifyStateObservers(stateChange)
            }

        case .speaking(let generation, let progress):
            let (handle, stateChange, isSteadyStateProgress, suppressHUD) = lock.withLock {
                () -> (SpeechPlaybackHandle?, SpeechPlaybackState?, Bool, Bool) in
                let before = currentPlaybackStateLocked
                let current: SpeechPlaybackHandle
                let change: SpeechPlaybackState?
                if activeHandle == nil, let incoming = utteranceID.flatMap({ pendingHandles.removeValue(forKey: $0) }) {
                    activeHandle = incoming
                    clearHUDPresentationLocked()
                    current = incoming
                    change = .speaking
                } else {
                    guard let existing = activeHandle else { return (nil, nil, false, true) }
                    if let utteranceID, existing.id != utteranceID {
                        return (nil, nil, false, true)
                    }
                    current = existing
                    change = before != .speaking ? .speaking : nil
                }
                let suppress = shouldSuppressHUDLocked(for: current)
                let steadyState = !suppress
                    && hudPresentedHandleID == current.id
                    && hudPresentedGeneration == generation
                    && !hudPresentedPaused
                    && hudPresentedVoiceName == voiceName
                    && hudPresentedVoiceFallback == voiceFallback
                activeGeneration = generation
                activeVoiceName = voiceName
                activeVoiceFallback = voiceFallback
                activeProgress = progress
                isPlaybackPaused = false
                shouldSuppressVoiceOver = true
                if !suppress {
                    hudPresentedHandleID = current.id
                    hudPresentedGeneration = generation
                    hudPresentedPaused = false
                    hudPresentedVoiceName = voiceName
                    hudPresentedVoiceFallback = voiceFallback
                }
                return (current, change, steadyState, suppress)
            }
            guard let handle else { return }
            handle.updateVoiceMetadata(voiceName: voiceName, voiceFallback: voiceFallback)
            handle.transition(to: .speaking)
            handle.updateProgress(progress)
            if let stateChange {
                notifyStateObservers(stateChange)
            }
            // VoiceOver suppression follows playback, not the HUD: a HUD-suppressed Preferences
            // preview is still audio that announcements would talk over.
            Task { @MainActor [weak self, weak handle] in
                guard let self, let handle, self.isCurrentActiveHandle(handle) else { return }
                let suppress = self.lock.withLock { self.shouldSuppressVoiceOver }
                DevTypeAccessibility.setSpeechPlaybackActive(suppress, source: Self.accessibilityPlaybackSource)
            }
            if !suppressHUD {
                let text = handle.displayText
                Task { @MainActor [weak self, weak handle] in
                    guard let self, let handle,
                          self.isCurrentActiveHandle(handle),
                          !self.shouldSuppressHUD(for: handle) else { return }
                    guard let hud = self.hudProvider() else { return }
                    if isSteadyStateProgress && hud.isShowingSpeakingUtterance(text) {
                        hud.updateSpeakingProgress(progress)
                    } else {
                        hud.onStopSpeaking = { [weak self] in self?.stop() }
                        hud.onTogglePause = { [weak self] in self?.togglePause() }
                        hud.updateState(.speaking(
                            text: text,
                            progress: progress,
                            isPaused: false,
                            voiceName: voiceName,
                            voiceFallback: voiceFallback
                        ))
                    }
                }
            }

        case .pausing(let generation, let progress):
            let (handle, suppressHUD) = lock.withLock { () -> (SpeechPlaybackHandle?, Bool) in
                guard let current = activeHandle else { return (nil, true) }
                if let utteranceID, current.id != utteranceID {
                    return (nil, true)
                }
                let suppress = shouldSuppressHUDLocked(for: current)
                activeGeneration = generation
                activeVoiceName = voiceName
                activeVoiceFallback = voiceFallback
                activeProgress = progress
                isPlaybackPaused = false
                // Audio may still be draining until `.didPause` confirms; keep VoiceOver suppressed.
                shouldSuppressVoiceOver = true
                return (current, suppress)
            }
            guard let handle else { return }
            handle.updateVoiceMetadata(voiceName: voiceName, voiceFallback: voiceFallback)
            Task { @MainActor [weak self, weak handle] in
                guard let self, let handle, self.isCurrentActiveHandle(handle) else { return }
                let suppress = self.lock.withLock { self.shouldSuppressVoiceOver }
                DevTypeAccessibility.setSpeechPlaybackActive(suppress, source: Self.accessibilityPlaybackSource)
            }
            if !suppressHUD {
                let text = handle.displayText
                Task { @MainActor [weak self, weak handle] in
                    guard let self, let handle,
                          self.isCurrentActiveHandle(handle),
                          !self.shouldSuppressHUD(for: handle) else { return }
                    guard let hud = self.hudProvider() else { return }
                    if hud.isShowingSpeakingUtterance(text) {
                        hud.updateSpeakingProgress(progress)
                    }
                }
            }

        case .paused(let generation, let progress):
            let (handle, didPause, suppressHUD) = lock.withLock { () -> (SpeechPlaybackHandle?, Bool, Bool) in
                guard let current = activeHandle else { return (nil, false, true) }
                if let utteranceID, current.id != utteranceID {
                    return (nil, false, true)
                }
                let wasPaused = isPlaybackPaused
                let suppress = shouldSuppressHUDLocked(for: current)
                activeGeneration = generation
                activeVoiceName = voiceName
                activeVoiceFallback = voiceFallback
                activeProgress = progress
                isPlaybackPaused = true
                shouldSuppressVoiceOver = false
                if !suppress {
                    hudPresentedHandleID = current.id
                    hudPresentedGeneration = generation
                    hudPresentedPaused = true
                    hudPresentedVoiceName = voiceName
                    hudPresentedVoiceFallback = voiceFallback
                }
                return (current, !wasPaused, suppress)
            }
            guard let handle else { return }
            handle.updateVoiceMetadata(voiceName: voiceName, voiceFallback: voiceFallback)
            handle.transition(to: .paused)
            handle.updateProgress(progress)
            if didPause {
                notifyStateObservers(.paused)
            }
            Task { @MainActor [weak self, weak handle] in
                guard let self, let handle, self.isCurrentActiveHandle(handle) else { return }
                let suppress = self.lock.withLock { self.shouldSuppressVoiceOver }
                DevTypeAccessibility.setSpeechPlaybackActive(suppress, source: Self.accessibilityPlaybackSource)
            }
            if !suppressHUD {
                let text = handle.displayText
                Task { @MainActor [weak self, weak handle] in
                    guard let self, let handle,
                          self.isCurrentActiveHandle(handle),
                          !self.shouldSuppressHUD(for: handle) else { return }
                    guard let hud = self.hudProvider() else { return }
                    hud.onStopSpeaking = { [weak self] in self?.stop() }
                    hud.onTogglePause = { [weak self] in self?.togglePause() }
                    hud.updateState(.speaking(
                        text: text,
                        progress: progress,
                        isPaused: true,
                        voiceName: voiceName,
                        voiceFallback: voiceFallback
                    ))
                }
            }

        case .resuming(let generation, let progress):
            let (handle, suppressHUD) = lock.withLock { () -> (SpeechPlaybackHandle?, Bool) in
                guard let current = activeHandle else { return (nil, true) }
                if let utteranceID, current.id != utteranceID {
                    return (nil, true)
                }
                let suppress = shouldSuppressHUDLocked(for: current)
                activeGeneration = generation
                activeVoiceName = voiceName
                activeVoiceFallback = voiceFallback
                activeProgress = progress
                // Re-engage VoiceOver suppression immediately as audio resumes, while waiting
                // for `.didContinue` to commit `.speaking` to playback state and HUD controls.
                shouldSuppressVoiceOver = true
                return (current, suppress)
            }
            guard let handle else { return }
            handle.updateVoiceMetadata(voiceName: voiceName, voiceFallback: voiceFallback)
            Task { @MainActor [weak self, weak handle] in
                guard let self, let handle, self.isCurrentActiveHandle(handle) else { return }
                let suppress = self.lock.withLock { self.shouldSuppressVoiceOver }
                DevTypeAccessibility.setSpeechPlaybackActive(suppress, source: Self.accessibilityPlaybackSource)
            }
            if !suppressHUD {
                let text = handle.displayText
                Task { @MainActor [weak self, weak handle] in
                    guard let self, let handle,
                          self.isCurrentActiveHandle(handle),
                          !self.shouldSuppressHUD(for: handle) else { return }
                    guard let hud = self.hudProvider() else { return }
                    if hud.isShowingSpeakingUtterance(text) {
                        hud.updateSpeakingProgress(progress)
                    }
                }
            }

        case .stopping:
            break

        case .idle:
            let (finishedHandle, shouldHideHUD) = lock.withLock { () -> (SpeechPlaybackHandle?, Bool) in
                let current = activeHandle
                // A handle that never reached `.speaking` is resolved by its own start task. The
                // coordinator goes idle before a failed start throws, and finishing the handle
                // here would report that failure as a normal finish.
                if current?.state == .pending {
                    return (nil, false)
                }
                let hideHUD = current.map { hudPresentedHandleID == $0.id || !shouldSuppressHUDLocked(for: $0) } ?? false
                activeHandle = nil
                clearHUDPresentationLocked()
                activeGeneration = nil
                activeVoiceName = ""
                activeVoiceFallback = nil
                activeProgress = nil
                isPlaybackPaused = false
                shouldSuppressVoiceOver = false
                return (current, hideHUD)
            }
            if let finishedHandle {
                finishedHandle.transition(to: .finished)
                notifyStateObservers(.idle)
            }
            Task { @MainActor [weak self] in
                guard let self, !self.isSpeaking else { return }
                DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
                if shouldHideHUD {
                    self.hudProvider()?.hide()
                }
            }
        }
    }

    /// A failure after playback started (route loss, exhausted recovery, a failed recovery
    /// restart). The coordinator fires this before its `.idle` transition, so the active handle
    /// is failed and released here and the later `.idle` finds no handle and leaves the error
    /// notice on the HUD instead of hiding it.
    private func handleMidUtteranceFailure(_ failure: SpeechSynthesisFailure) {
        let (failedHandle, shouldShowHUD) = lock.withLock { () -> (SpeechPlaybackHandle?, Bool) in
            guard let current = activeHandle else { return (nil, false) }
            let suppress = shouldSuppressHUDLocked(for: current)
            activeHandle = nil
            clearHUDPresentationLocked()
            activeGeneration = nil
            activeVoiceName = ""
            activeVoiceFallback = nil
            activeProgress = nil
            isPlaybackPaused = false
            shouldSuppressVoiceOver = false
            return (current, !suppress)
        }
        guard let failedHandle else { return }
        failedHandle.transition(to: .failed(failure))
        notifyStateObservers(.idle)
        let message = localization.s(failure.localizationKey)
        let action = Self.setupAction(for: failure)
        Task { @MainActor [weak self] in
            guard let self, !self.isSpeaking else { return }
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            if shouldShowHUD {
                self.hudProvider()?.updateState(.error(message: message, action: action))
            }
        }
    }

    private func handleCancellation(for handle: SpeechPlaybackHandle) {
        let wasActiveOwner = lock.withLock { () -> Bool in
            pendingHandles.removeValue(forKey: handle.id)
            guard activeHandle === handle else { return false }
            activeHandle = nil
            clearHUDPresentationLocked()
            activeGeneration = nil
            activeVoiceName = ""
            activeVoiceFallback = nil
            activeProgress = nil
            isPlaybackPaused = false
            shouldSuppressVoiceOver = false
            return true
        }
        handle.transition(to: handle.isStopRequested ? .finished : .preempted)
        if wasActiveOwner {
            notifyStateObservers(.idle)
            Task { @MainActor [weak self] in
                guard let self, !self.isSpeaking else { return }
                DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            }
        }
    }

    private func handleFailure(
        _ failure: SpeechSynthesisFailure,
        for handle: SpeechPlaybackHandle
    ) async {
        let (wasActiveOwner, shouldShowHUD) = lock.withLock { () -> (Bool, Bool) in
            pendingHandles.removeValue(forKey: handle.id)
            let owned = activeHandle === handle
            let hasOtherActiveHandle = activeHandle != nil && !owned
            let suppress = shouldSuppressHUDLocked(for: handle)
            if owned {
                activeHandle = nil
                clearHUDPresentationLocked()
                activeGeneration = nil
                activeVoiceName = ""
                activeVoiceFallback = nil
                activeProgress = nil
                isPlaybackPaused = false
                shouldSuppressVoiceOver = false
            }
            return (owned, !suppress && !hasOtherActiveHandle)
        }
        handle.transition(to: .failed(failure))
        if wasActiveOwner {
            notifyStateObservers(.idle)
        }
        let message = localization.s(failure.localizationKey)
        let action = Self.setupAction(for: failure)
        await MainActor.run {
            if wasActiveOwner && !self.isSpeaking {
                DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            }
            if shouldShowHUD && !self.isSpeaking && !self.shouldSuppressHUD(for: handle) {
                hudProvider()?.updateState(.error(message: message, action: action))
            }
        }
    }

    /// Maps a speech synthesis failure to the setup destination where the user can resolve it,
    /// or `nil` when no setting change can recover the failure.
    static func setupDestination(for failure: SpeechSynthesisFailure) -> VoiceSetupDestination? {
        switch failure {
        case .disabled, .noPermittedVoice, .voiceNotPermitted, .localTTSUnavailable:
            return .voicePreferences
        case .outputDeviceUnavailable:
            return .soundSettings
        case .accessibilityUntrusted:
            return .systemSettings(.accessibility)
        case .emptyText, .exceedsByteLimit, .secretRefused, .secureInputActive,
             .privacyRouteDenied, .synthesizerUnavailable, .routeRecoveryExhausted, .invalidState:
            return nil
        }
    }

    static func setupAction(for failure: SpeechSynthesisFailure) -> VoiceHUDActionKind? {
        setupDestination(for: failure).map { VoiceHUDActionKind.setup($0) }
    }

    private func notifyStateObservers(_ state: SpeechPlaybackState) {
        let observers = lock.withLock { Array(stateObservers.values) }
        guard !observers.isEmpty else { return }
        if Thread.isMainThread {
            for observer in observers {
                observer(state)
            }
        } else {
            DispatchQueue.main.async {
                for observer in observers {
                    observer(state)
                }
            }
        }
    }

    private func notifyProgressObservers(utteranceID: UUID, progress: SpeechSynthesisProgress) {
        let observers = lock.withLock { Array(progressObservers.values) }
        guard !observers.isEmpty else { return }
        if Thread.isMainThread {
            for observer in observers {
                observer(utteranceID, progress)
            }
        } else {
            DispatchQueue.main.async {
                for observer in observers {
                    observer(utteranceID, progress)
                }
            }
        }
    }
}

extension VoiceSpeechController: SpeechPlaybackControlling {
    @_disfavoredOverload
    func speak(selection: SelectionReader.Result) {
        _ = startPlayback(selection: selection)
    }

    @_disfavoredOverload
    func speak(_ text: String) {
        _ = startPlayback(
            text,
            voiceIdentifier: nil,
            rate: nil,
            pitchMultiplier: nil,
            volume: nil,
            suppressHUD: false
        )
    }

    @discardableResult
    func speakHandle(_ text: String) -> SpeechPlaybackHandle {
        startPlayback(
            text,
            voiceIdentifier: nil,
            rate: nil,
            pitchMultiplier: nil,
            volume: nil,
            suppressHUD: false
        )
    }

    @discardableResult
    func speakHandle(snippet: SnippetModel, suppressHUD: Bool = false) -> SpeechPlaybackHandle {
        startPlayback(
            snippet: snippet,
            voiceIdentifier: nil,
            rate: nil,
            pitchMultiplier: nil,
            volume: nil,
            suppressHUD: suppressHUD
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
    private var activeHandle: SpeechPlaybackHandle?
    private var handleObserverToken: UUID?
    private var stateHandler: ((Bool) -> Void)?
    private var lifecycleStateHandler: ((SpeechUtteranceLifecycleState) -> Void)?

    var owningSpeechController: VoiceSpeechController { controller }

    init(
        controller: VoiceSpeechController,
        availableVoicesProvider: @escaping @Sendable () -> [SynthesisVoiceCandidate]
    ) {
        self.controller = controller
        self.availableVoicesProvider = availableVoicesProvider
    }

    deinit {
        let (handle, token) = lock.withLock { () -> (SpeechPlaybackHandle?, UUID?) in
            let existingHandle = activeHandle
            let existingToken = handleObserverToken
            activeHandle = nil
            handleObserverToken = nil
            stateHandler = nil
            lifecycleStateHandler = nil
            return (existingHandle, existingToken)
        }
        if let handle {
            if let token {
                handle.removeStateObserver(token)
            }
            handle.stop()
        }
    }

    var isSpeaking: Bool {
        lock.withLock { activeHandle?.isActive ?? false }
    }

    var onSpeakingStateChanged: ((Bool) -> Void)? {
        get { lock.withLock { stateHandler } }
        set { lock.withLock { stateHandler = newValue } }
    }

    var onLifecycleStateChanged: ((SpeechUtteranceLifecycleState) -> Void)? {
        get { lock.withLock { lifecycleStateHandler } }
        set { lock.withLock { lifecycleStateHandler = newValue } }
    }

    func availableVoices() -> [SpeechVoiceDescriptor] {
        VoiceResolutionPolicy.shared.rankedDescriptors(from: availableVoicesProvider())
    }

    @discardableResult
    func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // Let go of the previous handle before starting: `startPlayback` preempts a pending one
        // synchronously, and its observer would otherwise report the preview as ended.
        let (previousHandle, previousToken) = lock.withLock { () -> (SpeechPlaybackHandle?, UUID?) in
            let previous = (activeHandle, handleObserverToken)
            activeHandle = nil
            handleObserverToken = nil
            return previous
        }
        if let previousHandle, let previousToken {
            previousHandle.removeStateObserver(previousToken)
        }

        let handle = controller.startPlayback(
            trimmed,
            voiceIdentifier: configuration.voiceIdentifier,
            rate: VoicePreferences.clampSpeechRate(configuration.rate),
            pitchMultiplier: VoicePreferences.clampSpeechPitch(configuration.pitch),
            volume: VoicePreferences.clampSpeechVolume(configuration.volume),
            suppressHUD: true,
            source: .voicePreview
        )

        let (handler, lifecycleHandler) = lock.withLock {
            () -> (((Bool) -> Void)?, ((SpeechUtteranceLifecycleState) -> Void)?) in
            activeHandle = handle
            return (stateHandler, lifecycleStateHandler)
        }
        previousHandle?.stop()

        notifyStateChanged(true, handler: handler)
        notifyLifecycleStateChanged(.pending, handler: lifecycleHandler)

        let observerToken = handle.addStateObserver { [weak self, weak handle] state in
            guard let self, let handle else { return }
            let (isCurrentPreview, endHandler, transitionLifecycleHandler) = self.lock.withLock {
                () -> (Bool, ((Bool) -> Void)?, ((SpeechUtteranceLifecycleState) -> Void)?) in
                guard self.activeHandle === handle else { return (false, nil, nil) }
                if state.isTerminal {
                    self.activeHandle = nil
                    self.handleObserverToken = nil
                }
                return (true, self.stateHandler, self.lifecycleStateHandler)
            }
            guard isCurrentPreview else { return }
            if state.isTerminal {
                self.notifyStateChanged(false, handler: endHandler)
            }
            self.notifyLifecycleStateChanged(state, handler: transitionLifecycleHandler)
        }
        let shouldRemoveObserver = lock.withLock { () -> Bool in
            if activeHandle === handle {
                handleObserverToken = observerToken
                return false
            }
            return true
        }
        if shouldRemoveObserver {
            handle.removeStateObserver(observerToken)
        }

        return true
    }

    func stop() {
        let (handle, token, handler, lifecycleHandler) = lock.withLock {
            () -> (
                SpeechPlaybackHandle?,
                UUID?,
                ((Bool) -> Void)?,
                ((SpeechUtteranceLifecycleState) -> Void)?
            ) in
            let existingHandle = activeHandle
            let existingToken = handleObserverToken
            activeHandle = nil
            handleObserverToken = nil
            return (existingHandle, existingToken, stateHandler, lifecycleStateHandler)
        }
        guard let handle else { return }
        if let token {
            handle.removeStateObserver(token)
        }
        handle.stop()
        notifyStateChanged(false, handler: handler)
        notifyLifecycleStateChanged(.finished, handler: lifecycleHandler)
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

    private func notifyLifecycleStateChanged(
        _ state: SpeechUtteranceLifecycleState,
        handler: ((SpeechUtteranceLifecycleState) -> Void)?
    ) {
        guard let handler else { return }
        if Thread.isMainThread {
            handler(state)
        } else {
            DispatchQueue.main.async {
                handler(state)
            }
        }
    }
}
