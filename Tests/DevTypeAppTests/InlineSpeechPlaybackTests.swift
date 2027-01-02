import AppKit
import CoreAudio
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

private final class InlineSpeechTestBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    private let lock = UnfairLock()
    private var handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?
    private var nextSequence: UInt64 = 0
    private var spokenGenerationsStorage: [SessionGeneration] = []
    private var spokenTextsStorage: [String] = []
    private var stopCountStorage = 0
    private var speakShouldSucceedStorage = true
    private var autoEmitsPauseResumeStorage = false
    private let voices: [SynthesisVoiceCandidate]

    init(
        voices: [SynthesisVoiceCandidate] = [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US"
            )
        ]
    ) {
        self.voices = voices
    }

    var spokenGenerations: [SessionGeneration] { lock.withLock { spokenGenerationsStorage } }
    var spokenTexts: [String] { lock.withLock { spokenTextsStorage } }
    var stopCount: Int { lock.withLock { stopCountStorage } }
    var speakShouldSucceed: Bool {
        get { lock.withLock { speakShouldSucceedStorage } }
        set { lock.withLock { speakShouldSucceedStorage = newValue } }
    }

    /// When true, `pause()`/`resume()` emit `.didPause`/`.didContinue` for the latest generation
    /// (the #452 tests rely on this); otherwise tests emit delegate events themselves (#458).
    var autoEmitsPauseResume: Bool {
        get { lock.withLock { autoEmitsPauseResumeStorage } }
        set { lock.withLock { autoEmitsPauseResumeStorage = newValue } }
    }

    func setEventHandler(_ handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    func availableVoices() -> [SynthesisVoiceCandidate] {
        voices
    }

    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        _ = (voiceIdentifier, rate, pitchMultiplier, volume)
        return lock.withLock { () -> Bool in
            guard speakShouldSucceedStorage else { return false }
            spokenTextsStorage.append(text)
            spokenGenerationsStorage.append(generation)
            return true
        }
    }

    func pause() -> Bool {
        if let generation = lock.withLock({ autoEmitsPauseResumeStorage ? spokenGenerationsStorage.last : nil }) {
            emit(.didPause, generation: generation)
        }
        return true
    }

    func resume() -> Bool {
        if let generation = lock.withLock({ autoEmitsPauseResumeStorage ? spokenGenerationsStorage.last : nil }) {
            emit(.didContinue, generation: generation)
        }
        return true
    }

    @discardableResult
    func stopImmediately() -> Bool {
        lock.withLock { stopCountStorage += 1 }
        return true
    }

    func emit(_ event: SpeechSynthesisDelegateEvent, generation: SessionGeneration) {
        let (callback, sequence) = lock.withLock { () -> ((@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?, UInt64) in
            nextSequence += 1
            return (handler, nextSequence)
        }
        callback?(generation, sequence, event)
    }
}

private final class LockedProgressLog: @unchecked Sendable {
    private let lock = UnfairLock()
    private var entries: [SpeechSynthesisProgress] = []

    func append(_ progress: SpeechSynthesisProgress) {
        lock.withLock { entries.append(progress) }
    }

    var values: [SpeechSynthesisProgress] {
        lock.withLock { entries }
    }
}

private final class InlineSpeechMutableOutputInspector: OutputDeviceInspecting, @unchecked Sendable {
    private let lock = UnfairLock()
    private var route: AudioDeviceRoute
    private var onChange: (@Sendable (AudioDeviceRoute) -> Void)?

    init(route: AudioDeviceRoute) {
        self.route = route
    }

    func defaultOutputDevice() -> AudioObjectID? {
        lock.withLock { route.deviceID }
    }

    func transportType(of device: AudioObjectID) -> UInt32? {
        lock.withLock { route.deviceID == device ? route.transportType : nil }
    }

    func currentOutputRoute() -> AudioDeviceRoute {
        lock.withLock { route }
    }

    func startObservingDefaultOutputChanges(_ onChange: @escaping @Sendable (AudioDeviceRoute) -> Void) {
        lock.withLock { self.onChange = onChange }
    }

    func stopObservingDefaultOutputChanges() {
        lock.withLock { self.onChange = nil }
    }

    func emitRouteChange(_ newRoute: AudioDeviceRoute) {
        let callback = lock.withLock { () -> (@Sendable (AudioDeviceRoute) -> Void)? in
            route = newRoute
            return onChange
        }
        callback?(newRoute)
    }
}

private struct InlineSpeechNoOpCuePlayer: VoiceSoundCuePlaying {
    func play(_ cue: VoiceSoundCue) async {
        _ = cue
    }
}

private final class InlineSpeechEnabledFlag: @unchecked Sendable {
    private let lock = UnfairLock()
    private var value: Bool

    init(_ initialValue: Bool = true) {
        self.value = initialValue
    }

    var isEnabled: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

@MainActor
final class InlineSpeechPlaybackTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
        AIPreviewPanel.close()
        ThemeEngine.shared.resetSimulation()
        DevTypeAccessibility.differentiateWithoutColorOverride = nil
        DevTypeAccessibility.increaseContrastOverride = nil
        DevTypeAccessibility.textScaleOverride = nil
        DevTypeAccessibility.announcementObserverForTesting = nil
        VoicePreferences.resetAllForTesting()
    }

    private func makeArbitrator(
        outputInspector: any OutputDeviceInspecting
    ) -> VoiceAudioArbitrator {
        VoiceAudioArbitrator(
            outputInspector: outputInspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: InlineSpeechNoOpCuePlayer(),
            startCueSettlingNanoseconds: 0
        )
    }

    private func flushMainQueue() {
        let expectation = expectation(description: "Flush main queue runloop turn")
        DispatchQueue.main.async {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 10)
    }

    private func descendants(of view: NSView) -> [NSView] {
        var result: [NSView] = []
        for subview in view.subviews {
            result.append(subview)
            result.append(contentsOf: descendants(of: subview))
        }
        return result
    }

    private func makeSpeechController(
        backend: InlineSpeechTestBackend,
        hud: VoiceHUDPanel? = nil,
        isEnabled: Bool = true,
        speechRenderer: SnippetSpeechRenderer? = nil,
        snippetLookup: (@Sendable (String) -> String?)? = nil,
        admissionGate: SpeechSynthesisAdmissionGate = SpeechSynthesisAdmissionGate(isSecureContext: { false }),
        audioArbitrator: VoiceAudioArbitrator = .shared,
        routeRecoveryDebounceNanoseconds: UInt64 = SpeechSynthesisCoordinator.defaultRouteRecoveryDebounceNanoseconds,
        maximumRouteRecoveryAttempts: Int = SpeechSynthesisCoordinator.defaultMaximumRouteRecoveryAttempts
    ) -> VoiceSpeechController {
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: admissionGate,
            audioArbitrator: audioArbitrator,
            speechRenderer: speechRenderer,
            snippetLookup: snippetLookup,
            isEnabledProvider: { isEnabled },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: routeRecoveryDebounceNanoseconds,
            maximumRouteRecoveryAttempts: maximumRouteRecoveryAttempts
        )
        return VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud ?? VoiceHUDPanel() },
            isEnabledProvider: { isEnabled },
            activityPublisher: { _ in }
        )
    }

    private func makeToggleableSpeechController(
        backend: InlineSpeechTestBackend,
        hud: VoiceHUDPanel? = nil,
        initiallyEnabled: Bool = true
    ) -> VoiceSpeechController {
        let flag = InlineSpeechEnabledFlag(initiallyEnabled)
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: .shared,
            isEnabledProvider: { flag.isEnabled },
            preferredLanguageProvider: { "en-US" }
        )
        return VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud ?? VoiceHUDPanel() },
            isEnabledProvider: { flag.isEnabled },
            setEnabledHandler: { flag.isEnabled = $0 },
            notificationCenter: NotificationCenter(),
            activityPublisher: { _ in }
        )
    }

    private func waitForCondition(
        timeout: TimeInterval = 10,
        _ condition: () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    // MARK: - Progress Forwarding & HUD Suppression

    func testHandleForwardsUTF16ProgressAndSuppressesHUDWhileEscapeStillCancels() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(backend: backend, hud: hud)
        let log = LockedProgressLog()

        let handle = controller.startPlayback("Hello DevType world", suppressHUD: true)
        _ = handle.addProgressObserver { progress in
            log.append(progress)
        }

        waitForCondition { backend.spokenGenerations.count == 1 }
        guard let generation = backend.spokenGenerations.first else {
            return XCTFail("Expected backend to start speaking")
        }

        backend.emit(.willSpeak(utf16Location: 6, utf16Length: 7), generation: generation)
        waitForCondition { log.values.contains(where: { $0.utf16Location == 6 && $0.utf16Length == 7 }) }

        XCTAssertTrue(controller.isSpeaking)
        XCTAssertFalse(hud.isVisible, "Inline playback with suppressHUD must not open the floating VoiceHUDPanel")
        XCTAssertEqual(handle.progress?.utf16Location, 6)
        XCTAssertEqual(handle.progress?.utf16Length, 7)

        // Global Escape cancellation must still cancel active inline speech.
        let cancelled = controller.cancelActiveSpeechIfNeeded()
        XCTAssertTrue(cancelled)
        waitForCondition { !controller.isSpeaking }
        XCTAssertNil(handle.progress)
    }

    // MARK: - SpeechPlaybackControlling default snippet handle

    private final class MinimalPlaybackController: SpeechPlaybackControlling {
        var isSpeechSynthesisEnabled: Bool { true }
        private(set) var playbackState: SpeechPlaybackState = .idle
        private(set) var spokenTexts: [String] = []
        private var observers: [UUID: (SpeechPlaybackState) -> Void] = [:]

        func togglePause() {}
        func speak(_ text: String) {
            spokenTexts.append(text)
            playbackState = .speaking
        }

        func speak(selection: SelectionReader.Result) {}
        func stop() { playbackState = .idle }
        @discardableResult
        func addStateObserver(_ observer: @escaping (SpeechPlaybackState) -> Void) -> UUID {
            let token = UUID()
            observers[token] = observer
            return token
        }

        func removeStateObserver(_ token: UUID) {
            observers.removeValue(forKey: token)
        }
    }

    func testDefaultSnippetHandlePassesSuppressHUDThroughAndRefusesAITransformSnippets() {
        let controller = MinimalPlaybackController()

        let aiSnippet = SnippetModel(
            title: "Polish",
            triggerKeyword: ";polish",
            replacementText: "Rewrite this politely",
            aiTransform: "proofread"
        )
        XCTAssertTrue(aiSnippet.isAITransformSnippet)
        let refused = controller.speakHandle(snippet: aiSnippet, suppressHUD: true)
        XCTAssertEqual(refused.state, .failed(.emptyText))
        XCTAssertTrue(refused.suppressHUD)
        XCTAssertTrue(controller.spokenTexts.isEmpty, "An AI-transform snippet must never reach speak(_:)")

        let textSnippet = SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello DevType world")
        let handle = controller.speakHandle(snippet: textSnippet, suppressHUD: true)
        XCTAssertTrue(handle.suppressHUD, "The inline bar's suppressHUD request must reach the handle")
        XCTAssertEqual(controller.spokenTexts.count, 1)
        XCTAssertEqual(handle.state, .speaking)
    }

    // MARK: - Per-handle HUD suppression with a visible inline bar

    func testVisibleIdleInlineBarDoesNotSuppressHUDForHUDBackedPlayback() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let backend = InlineSpeechTestBackend()
        backend.autoEmitsPauseResume = true
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(backend: backend, hud: hud)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }

        let bar = InlineSpeechControlBar(speechController: controller)
        let session = InlineSpeechSessionController(controlBar: bar, speechController: controller)
        window.contentView?.addSubview(bar)
        window.orderFront(nil)
        waitForCondition { window.isVisible }
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(bar.isHidden)

        // HUD-backed playback (suppressHUD: false) must display VoiceHUDPanel while the bar stays idle.
        let hudHandle = controller.startPlayback("Speak Selection text", suppressHUD: false)
        waitForCondition { backend.spokenGenerations.count == 1 && hud.isVisible && controller.playbackState == .speaking }
        guard let firstGeneration = backend.spokenGenerations.first else {
            return XCTFail("Expected backend to start speaking")
        }
        XCTAssertTrue(hud.isVisible, "An idle visible InlineSpeechControlBar must not suppress VoiceHUDPanel")
        XCTAssertEqual(hud.accessibilityLabel(), loc.s("voice.hud.status.speaking"))
        XCTAssertFalse(session.isActive)

        // Pausing updates the HUD in place.
        controller.togglePause()
        waitForCondition { controller.playbackState == .paused && hud.accessibilityLabel() == loc.s("voice.hud.status.paused") }
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.pauseButtonForTesting.toolTip, loc.s("voice.hud.resumeSpeaking"))

        // Completion hides the HUD.
        backend.emit(.didFinish, generation: firstGeneration)
        waitForCondition { !controller.isSpeaking && !hud.isVisible }
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(hudHandle.state, .finished)

        // Preemption by an inline playback handle (a visible bar's presenter token) hides the HUD.
        let secondHandle = controller.startPlayback("Snippet Editor Listen text", suppressHUD: false)
        waitForCondition { backend.spokenGenerations.count == 2 && hud.isVisible }
        XCTAssertTrue(hud.isVisible)

        let inlineHandle = session.play(text: "Inline preview text")
        XCTAssertEqual(inlineHandle.map { controller.hasInlinePresenter(for: $0.id) }, true)
        // The backend has the text just before the handle turns `.speaking` and the session follows.
        waitForCondition { backend.spokenGenerations.count == 3 && !hud.isVisible && session.isActive }
        XCTAssertFalse(hud.isVisible, "Preempting HUD-backed playback with inline playback must hide VoiceHUDPanel")
        XCTAssertEqual(secondHandle.state, .preempted)
        XCTAssertTrue(session.isActive)

        session.stop()
        waitForCondition { !controller.isSpeaking }

        // Failure on a HUD-backed handle shows an error state on VoiceHUDPanel.
        backend.speakShouldSucceed = false
        let failedHandle = controller.startPlayback("Failure utterance", suppressHUD: false)
        waitForCondition { failedHandle.state.isTerminal && hud.isVisible }
        XCTAssertTrue(hud.isVisible, "HUD-backed playback failure must show an error on VoiceHUDPanel")
        XCTAssertEqual(hud.accessibilityLabel(), loc.s("voice.hud.status.failed"))
    }

    func testInlineSessionSuppressesHUDAcrossSpeakingPausedAndFailureStates() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        backend.autoEmitsPauseResume = true
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(backend: backend, hud: hud)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }

        let bar = InlineSpeechControlBar(speechController: controller)
        let session = InlineSpeechSessionController(controlBar: bar, speechController: controller)
        window.contentView?.addSubview(bar)
        window.orderFront(nil)
        waitForCondition { window.isVisible }

        guard let handle = session.play(text: "Inline preview playback") else {
            return XCTFail("Expected InlineSpeechSessionController to start playback")
        }
        XCTAssertTrue(controller.hasInlinePresenter(for: handle.id))
        waitForCondition { backend.spokenGenerations.count == 1 && controller.playbackState == .speaking }
        XCTAssertFalse(hud.isVisible, "Inline playback must keep VoiceHUDPanel hidden while speaking")

        controller.togglePause()
        waitForCondition { controller.playbackState == .paused }
        XCTAssertFalse(hud.isVisible, "Inline playback must keep VoiceHUDPanel hidden while paused")

        XCTAssertTrue(controller.cancelActiveSpeechIfNeeded())
        waitForCondition { !controller.isSpeaking }
        XCTAssertFalse(hud.isVisible)

        backend.speakShouldSucceed = false
        guard let failedHandle = session.play(text: "Inline failure playback") else {
            return XCTFail("Expected InlineSpeechSessionController to issue a handle")
        }
        XCTAssertTrue(controller.hasInlinePresenter(for: failedHandle.id))
        waitForCondition { failedHandle.state.isTerminal }
        runMainLoop(for: 0.05)
        XCTAssertFalse(hud.isVisible, "Inline playback failure must keep VoiceHUDPanel hidden")
        XCTAssertFalse(session.isActive)
    }

    // MARK: - Handle-scoped inline presenter registry

    private func makeVisibleWindow(hosting view: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        window.orderFront(nil)
        waitForCondition { window.isVisible }
        return window
    }

    func testIdleVisibleInlineBarHoldsZeroTokensAndDoesNotSuppressHUDForUnrelatedPlayback() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(backend: backend, hud: hud)
        let bar = InlineSpeechControlBar(speechController: controller)
        let window = makeVisibleWindow(hosting: bar)
        defer { window.orderOut(nil) }

        XCTAssertFalse(
            controller.hasAnyInlinePresenter,
            "An idle visible inline bar must hold zero presenter tokens"
        )

        let unrelated = controller.startPlayback("Speak Selection text", suppressHUD: false)
        waitForCondition { backend.spokenGenerations.count == 1 }
        guard let generation = backend.spokenGenerations.first else {
            return XCTFail("Expected backend to start unrelated playback")
        }

        backend.emit(.willSpeak(utf16Location: 0, utf16Length: 5), generation: generation)
        waitForCondition { hud.isVisible && hud.isShowingSpeakingUtterance("Speak Selection text") }

        XCTAssertFalse(controller.hasInlinePresenter(for: unrelated.id))
        XCTAssertTrue(
            hud.isVisible,
            "An idle visible inline bar must not suppress VoiceHUDPanel for unrelated playback"
        )

        controller.stop()
        waitForCondition { !controller.isSpeaking && !hud.isVisible }

        // Unrelated startup failure must also surface in VoiceHUDPanel while an idle inline bar is visible.
        backend.speakShouldSucceed = false
        let failed = controller.startPlayback("Failing unrelated playback", suppressHUD: false)
        waitForCondition { failed.state == .failed(.synthesizerUnavailable) && hud.isVisible }
        XCTAssertTrue(
            hud.isVisible,
            "An idle visible inline bar must not suppress error notices for unrelated playback"
        )
    }

    func testActiveInlineBarRegistersScopedTokenAndSuppressesHUDAcrossStatesAndFailures() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(backend: backend, hud: hud)
        let bar = InlineSpeechControlBar(speechController: controller)
        let window = makeVisibleWindow(hosting: bar)
        defer { window.orderOut(nil) }

        let session = InlineSpeechSessionController(controlBar: bar, speechController: controller)
        session.setContentEligibility(isVisible: true, isPlayable: true)

        guard let handle = session.play(text: "Inline snippet playback") else {
            return XCTFail("Expected inline session to start playback")
        }
        XCTAssertFalse(handle.suppressHUD, "Inline playback handles keep suppressHUD false for dynamic HUD promotion")
        XCTAssertTrue(controller.hasInlinePresenter(for: handle.id))

        waitForCondition { backend.spokenGenerations.count == 1 }
        guard let generation = backend.spokenGenerations.first else {
            return XCTFail("Expected backend to start inline playback")
        }

        backend.emit(.willSpeak(utf16Location: 0, utf16Length: 6), generation: generation)
        waitForCondition { handle.progress?.utf16Length == 6 }
        runMainLoop(for: 0.05)
        XCTAssertFalse(hud.isVisible, "Active visible inline bar must suppress VoiceHUDPanel while speaking")

        controller.pause()
        runMainLoop(for: 0.03)
        backend.emit(.didPause, generation: generation)
        waitForCondition { controller.isPaused }
        runMainLoop(for: 0.05)
        XCTAssertFalse(hud.isVisible, "Active visible inline bar must suppress VoiceHUDPanel while paused")

        controller.resume()
        runMainLoop(for: 0.03)
        backend.emit(.didContinue, generation: generation)
        waitForCondition { controller.isSpeaking && !controller.isPaused }
        runMainLoop(for: 0.05)
        XCTAssertFalse(hud.isVisible, "Active visible inline bar must keep suppressing VoiceHUDPanel after resume")

        // Normal stop must unregister cleanly without flashing VoiceHUDPanel.
        session.stop()
        waitForCondition { !controller.isSpeaking }
        runMainLoop(for: 0.05)
        XCTAssertFalse(controller.hasInlinePresenter(for: handle.id))
        XCTAssertFalse(controller.hasAnyInlinePresenter)
        XCTAssertFalse(hud.isVisible, "Normal inline stop must not flash VoiceHUDPanel")

        // Startup failure for an active inline handle must also stay suppressed on VoiceHUDPanel.
        backend.speakShouldSucceed = false
        guard let failedHandle = session.play(text: "Failing inline playback") else {
            return XCTFail("Expected inline session to issue handle")
        }
        waitForCondition { failedHandle.state == .failed(.synthesizerUnavailable) && !controller.hasAnyInlinePresenter }
        runMainLoop(for: 0.05)
        XCTAssertEqual(failedHandle.state, .failed(.synthesizerUnavailable), "A failed start is not a finish")
        XCTAssertFalse(hud.isVisible, "Active visible inline bar must suppress VoiceHUDPanel on handle failure")
    }

    func testHidingOrOrderingOutActiveInlineBarPromotesUtteranceToHUDWithoutFlickerOnClose() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(backend: backend, hud: hud)
        let bar = InlineSpeechControlBar(speechController: controller)
        let window = makeVisibleWindow(hosting: bar)
        defer { window.orderOut(nil) }

        let session = InlineSpeechSessionController(controlBar: bar, speechController: controller)
        session.setContentEligibility(isVisible: true, isPlayable: true)

        guard let handle = session.play(text: "Promoted inline playback") else {
            return XCTFail("Expected inline session to start playback")
        }
        waitForCondition { backend.spokenGenerations.count == 1 }
        guard let generation = backend.spokenGenerations.first else {
            return XCTFail("Expected backend to start playback")
        }

        backend.emit(.willSpeak(utf16Location: 0, utf16Length: 8), generation: generation)
        waitForCondition { handle.progress?.utf16Length == 8 }
        XCTAssertTrue(controller.hasInlinePresenter(for: handle.id))
        XCTAssertFalse(hud.isVisible)

        // Hiding the bar mid-playback unregisters its token and promotes VoiceHUDPanel.
        bar.isHidden = true
        XCTAssertFalse(controller.hasInlinePresenter(for: handle.id))
        waitForCondition { hud.isVisible && hud.isShowingSpeakingUtterance("Promoted inline playback") }
        XCTAssertTrue(hud.isVisible, "Hiding the owning inline bar mid-utterance must promote VoiceHUDPanel")

        // Returning the bar to screen re-registers the token and hides VoiceHUDPanel.
        bar.isHidden = false
        XCTAssertTrue(controller.hasInlinePresenter(for: handle.id))
        waitForCondition { !hud.isVisible }
        XCTAssertFalse(hud.isVisible)

        // Ordering out the hosting window mid-playback also promotes VoiceHUDPanel.
        window.orderOut(nil)
        waitForCondition { !controller.hasInlinePresenter(for: handle.id) && hud.isVisible }
        XCTAssertTrue(hud.isVisible, "Ordering out the hosting window mid-utterance must promote VoiceHUDPanel")

        window.orderFront(nil)
        waitForCondition { controller.hasInlinePresenter(for: handle.id) && !hud.isVisible }
        XCTAssertFalse(hud.isVisible)

        // Losing visibility while paused must also promote VoiceHUDPanel.
        controller.pause()
        runMainLoop(for: 0.03)
        backend.emit(.didPause, generation: generation)
        waitForCondition { controller.isPaused }
        bar.isHidden = true
        waitForCondition { !controller.hasInlinePresenter(for: handle.id) && hud.isVisible }
        XCTAssertTrue(hud.isVisible, "Hiding the owning inline bar while paused must promote VoiceHUDPanel")

        controller.stop()
        waitForCondition { !controller.isSpeaking && !hud.isVisible }

        // Stopping before closing the window must not flash VoiceHUDPanel.
        bar.isHidden = false
        guard let secondHandle = session.play(text: "Closing cleanly") else {
            return XCTFail("Expected second inline session handle")
        }
        waitForCondition { backend.spokenGenerations.count == 2 }
        XCTAssertTrue(controller.hasInlinePresenter(for: secondHandle.id))
        session.stop()
        window.close()
        waitForCondition { !controller.isSpeaking && !controller.hasAnyInlinePresenter }
        runMainLoop(for: 0.05)
        XCTAssertFalse(hud.isVisible, "Stopping and closing an inline bar window must not flash VoiceHUDPanel")
    }

    // MARK: - SpokenWordRangeHighlighter

    func testHighlighterAppliesAndClearsTemporaryAttributesWithoutMutatingTextStorage() {
        _ = NSApplication.shared
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        textView.isEditable = false
        textView.string = "Hello DevType world"

        let highlighter = SpokenWordRangeHighlighter(textView: textView)
        let progress = SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: 19)
        let applied = highlighter.apply(progress: progress, spokenText: "Hello DevType world")
        XCTAssertEqual(applied, NSRange(location: 6, length: 7))

        let tempAttrs = textView.layoutManager?.temporaryAttributes(atCharacterIndex: 6, effectiveRange: nil)
        XCTAssertNotNil(tempAttrs?[.backgroundColor])
        XCTAssertNotNil(tempAttrs?[.foregroundColor])
        XCTAssertEqual(textView.string, "Hello DevType world")

        highlighter.clear()
        XCTAssertNil(highlighter.highlightedRange)
        let clearedAttrs = textView.layoutManager?.temporaryAttributes(atCharacterIndex: 6, effectiveRange: nil)
        XCTAssertNil(clearedAttrs?[.backgroundColor])
        XCTAssertNil(clearedAttrs?[.foregroundColor])
    }

    func testHighlighterMapsWordRangeAcrossFormattedPreviewText() {
        let progress = SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: 13)
        let mapped = SpokenWordRangeHighlighter.resolvedHighlightRange(
            for: progress,
            spokenText: "Hello DevType",
            displayedText: "[Today] Hello DevType!"
        )
        XCTAssertEqual(mapped, NSRange(location: 14, length: 7))
    }

    func testHighlighterAdvancesForwardAcrossRepeatedWords() {
        _ = NSApplication.shared
        let displayedText = "[Today] The cat saw the dog and the bird."
        let spokenText = "The cat saw the dog and the bird."
        let total = (spokenText as NSString).length

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        textView.isEditable = false
        textView.string = displayedText

        let highlighter = SpokenWordRangeHighlighter(textView: textView)
        let firstThe = highlighter.apply(
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 3, totalUTF16Length: total),
            spokenText: spokenText
        )
        let secondThe = highlighter.apply(
            progress: SpeechSynthesisProgress(utf16Location: 12, utf16Length: 3, totalUTF16Length: total),
            spokenText: spokenText
        )
        let thirdThe = highlighter.apply(
            progress: SpeechSynthesisProgress(utf16Location: 24, utf16Length: 3, totalUTF16Length: total),
            spokenText: spokenText
        )

        XCTAssertEqual(firstThe, NSRange(location: 8, length: 3))
        XCTAssertEqual(secondThe, NSRange(location: 20, length: 3))
        XCTAssertEqual(thirdThe, NSRange(location: 32, length: 3))
    }

    func testHighlighterRequiresWordBoundariesForShortTokensAndPreservesMarkdownPunctuation() {
        let shortSpoken = "That is a cat"
        let shortDisplayed = "**That** is a cat"
        let shortProgress = SpeechSynthesisProgress(
            utf16Location: 8,
            utf16Length: 1,
            totalUTF16Length: (shortSpoken as NSString).length
        )
        let shortMatch = SpokenWordRangeHighlighter.resolvedHighlightRange(
            for: shortProgress,
            spokenText: shortSpoken,
            displayedText: shortDisplayed
        )
        XCTAssertEqual(shortMatch, NSRange(location: 12, length: 1))

        let markdownSpoken = "Important Today update"
        let markdownDisplayed = "**Important:** [Today] update"
        let markdownTotal = (markdownSpoken as NSString).length
        let importantMatch = SpokenWordRangeHighlighter.resolvedHighlightRange(
            for: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 9, totalUTF16Length: markdownTotal),
            spokenText: markdownSpoken,
            displayedText: markdownDisplayed
        )
        let todayMatch = SpokenWordRangeHighlighter.resolvedHighlightRange(
            for: SpeechSynthesisProgress(utf16Location: 10, utf16Length: 5, totalUTF16Length: markdownTotal),
            spokenText: markdownSpoken,
            displayedText: markdownDisplayed,
            minimumSearchLocation: 11
        )
        XCTAssertEqual(importantMatch, NSRange(location: 2, length: 9))
        XCTAssertEqual(todayMatch, NSRange(location: 16, length: 5))
    }

    func testHighlighterPreservesForwardCursorAcrossSpokenOnlyMacroTokensAndNeverJumpsBack() {
        _ = NSApplication.shared
        let displayedText = "**Intro:** [Today] Summary done"
        let spokenText = "Intro Tuesday December Summary done"
        let total = (spokenText as NSString).length

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        textView.isEditable = false
        textView.string = displayedText

        let highlighter = SpokenWordRangeHighlighter(textView: textView)
        let introRange = highlighter.apply(
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: total),
            spokenText: spokenText
        )
        XCTAssertEqual(introRange, NSRange(location: 2, length: 5))

        let tuesdayRange = highlighter.apply(
            progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: total),
            spokenText: spokenText
        )
        XCTAssertNil(tuesdayRange)
        XCTAssertNil(highlighter.highlightedRange)

        let decemberRange = highlighter.apply(
            progress: SpeechSynthesisProgress(utf16Location: 14, utf16Length: 8, totalUTF16Length: total),
            spokenText: spokenText
        )
        XCTAssertNil(decemberRange)

        let summaryRange = highlighter.apply(
            progress: SpeechSynthesisProgress(utf16Location: 23, utf16Length: 7, totalUTF16Length: total),
            spokenText: spokenText
        )
        XCTAssertEqual(summaryRange, NSRange(location: 19, length: 7))

        // Searching with a cursor past "Intro" must return nil rather than jumping backwards.
        let backwardMiss = SpokenWordRangeHighlighter.resolvedHighlightRange(
            for: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: total),
            spokenText: spokenText,
            displayedText: displayedText,
            minimumSearchLocation: 26
        )
        XCTAssertNil(backwardMiss)
    }

    func testHighlighterSupportsCJKWithoutSpaceBoundaries() {
        _ = NSApplication.shared
        let displayedText = "【今日】こんにちは世界こんにちは"
        let spokenText = "こんにちは世界こんにちは"
        let total = (spokenText as NSString).length

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        textView.isEditable = false
        textView.string = displayedText

        let highlighter = SpokenWordRangeHighlighter(textView: textView)
        let firstGreeting = highlighter.apply(
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: total),
            spokenText: spokenText
        )
        let world = highlighter.apply(
            progress: SpeechSynthesisProgress(utf16Location: 5, utf16Length: 2, totalUTF16Length: total),
            spokenText: spokenText
        )
        let secondGreeting = highlighter.apply(
            progress: SpeechSynthesisProgress(utf16Location: 7, utf16Length: 5, totalUTF16Length: total),
            spokenText: spokenText
        )

        XCTAssertEqual(firstGreeting, NSRange(location: 4, length: 5))
        XCTAssertEqual(world, NSRange(location: 9, length: 2))
        XCTAssertEqual(secondGreeting, NSRange(location: 11, length: 5))
    }

    func testHighlighterResetsForwardCursorOnClearAttachAndRestart() {
        _ = NSApplication.shared
        let displayedText = "[Note] alpha beta alpha"
        let spokenText = "alpha beta alpha"
        let total = (spokenText as NSString).length

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        textView.isEditable = false
        textView.string = displayedText

        let highlighter = SpokenWordRangeHighlighter(textView: textView)
        XCTAssertEqual(
            highlighter.apply(
                progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: total),
                spokenText: spokenText
            ),
            NSRange(location: 7, length: 5)
        )
        XCTAssertEqual(
            highlighter.apply(
                progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 4, totalUTF16Length: total),
                spokenText: spokenText
            ),
            NSRange(location: 13, length: 4)
        )
        XCTAssertEqual(
            highlighter.apply(
                progress: SpeechSynthesisProgress(utf16Location: 11, utf16Length: 5, totalUTF16Length: total),
                spokenText: spokenText
            ),
            NSRange(location: 18, length: 5)
        )

        // clear() resets cursor back to 0.
        highlighter.clear()
        XCTAssertEqual(
            highlighter.apply(
                progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: total),
                spokenText: spokenText
            ),
            NSRange(location: 7, length: 5)
        )

        // Restarting progress.utf16Location resets cursor without an explicit clear().
        XCTAssertEqual(
            highlighter.apply(
                progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 4, totalUTF16Length: total),
                spokenText: spokenText
            ),
            NSRange(location: 13, length: 4)
        )
        XCTAssertEqual(
            highlighter.apply(
                progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: total),
                spokenText: spokenText
            ),
            NSRange(location: 7, length: 5)
        )

        // Changing spokenText resets cursor.
        let alternateSpoken = "alpha gamma"
        XCTAssertEqual(
            highlighter.apply(
                progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 4, totalUTF16Length: total),
                spokenText: spokenText
            ),
            NSRange(location: 13, length: 4)
        )
        XCTAssertEqual(
            highlighter.apply(
                progress: SpeechSynthesisProgress(
                    utf16Location: 0,
                    utf16Length: 5,
                    totalUTF16Length: (alternateSpoken as NSString).length
                ),
                spokenText: alternateSpoken
            ),
            NSRange(location: 7, length: 5)
        )

        // attach(to:) resets cursor when switching text views.
        let secondTextView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        secondTextView.isEditable = false
        secondTextView.string = displayedText
        highlighter.attach(to: secondTextView)
        XCTAssertEqual(
            highlighter.apply(
                progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: total),
                spokenText: spokenText
            ),
            NSRange(location: 7, length: 5)
        )
    }

    // MARK: - Surface 1: PalettePreviewPaneView

    func testPalettePreviewPaneShowsBarForTextHidesForSecretsAndImagesAndStopsOnRowChange() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let controller = makeSpeechController(backend: backend)
        let pane = PalettePreviewPaneView(frame: NSRect(x: 0, y: 0, width: 240, height: 320), speechController: controller)
        let loc = LocalizationManager.shared

        let textSnippet = SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello DevType world")
        let hit = SearchHit(snippet: textSnippet, groupID: UUID(), groupName: "General", score: 100)
        pane.configure(for: .snippet(hit), loc: loc)
        XCTAssertFalse(pane.speechControlBar.isHidden)

        XCTAssertTrue(pane.startSpeechPlaybackIfEligible())
        waitForCondition { backend.spokenGenerations.count == 1 }
        if let gen = backend.spokenGenerations.first {
            backend.emit(.willSpeak(utf16Location: 6, utf16Length: 7), generation: gen)
            waitForCondition { pane.speechSession.highlighter.highlightedRange == NSRange(location: 6, length: 7) }
        }
        XCTAssertEqual(pane.speechSession.highlighter.highlightedRange, NSRange(location: 6, length: 7))

        // Switching to a secret snippet stops playback, clears highlight, and hides the bar.
        let secretSnippet = SnippetModel(title: "API Key", triggerKeyword: ";key", replacementText: "", isSecret: true)
        pane.configure(for: .snippet(SearchHit(snippet: secretSnippet, groupID: UUID(), groupName: "Secrets", score: 90)), loc: loc)
        XCTAssertTrue(pane.speechControlBar.isHidden)
        XCTAssertNil(pane.speechSession.highlighter.highlightedRange)
        XCTAssertFalse(pane.speechSession.isActive)

        // Switching to an image snippet also keeps the bar hidden.
        let imageSnippet = SnippetModel(title: "Logo", triggerKeyword: ";logo", replacementText: "", imagePath: "logo.png")
        pane.configure(for: .snippet(SearchHit(snippet: imageSnippet, groupID: UUID(), groupName: "Images", score: 80)), loc: loc)
        XCTAssertTrue(pane.speechControlBar.isHidden)
    }

    // MARK: - Surface 2: SnippetInspectorPaneController

    func testSnippetInspectorHighlightsReadOnlyPreviewWithoutTouchingEditableBodyAndHidesForSecrets() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let controller = makeSpeechController(backend: backend)
        let inspector = SnippetInspectorPaneController(loc: .shared, speechController: controller)
        _ = inspector.view

        let snippet = SnippetModel(title: "Signoff", triggerKeyword: ";sig", replacementText: "Best regards from DevType")
        inspector.display(.single(.init(snippet: snippet, groupName: "General", groupID: nil)))

        XCTAssertFalse(inspector.speechControlBar.isHidden)
        XCTAssertTrue(inspector.followAlongLabel.isHidden)
        XCTAssertEqual(inspector.macroPreviewText, "Best regards from DevType")
        XCTAssertFalse(inspector.macroPreviewTextView.isEditable)

        XCTAssertTrue(inspector.startSpeechPlaybackIfEligible())
        waitForCondition { backend.spokenGenerations.count == 1 && inspector.speechSession.isActive }
        XCTAssertFalse(inspector.followAlongLabel.isHidden)
        if let gen = backend.spokenGenerations.first {
            backend.emit(.willSpeak(utf16Location: 5, utf16Length: 7), generation: gen)
            waitForCondition { inspector.speechSession.highlighter.highlightedRange == NSRange(location: 5, length: 7) }
        }
        XCTAssertEqual(inspector.speechSession.highlighter.highlightedRange, NSRange(location: 5, length: 7))

        // Editable bodyTextView must never receive temporary highlight attributes.
        let bodyTempAttrs = inspector.bodyTextView.layoutManager?.temporaryAttributes(
            atCharacterIndex: 5,
            effectiveRange: nil
        )
        XCTAssertNil(bodyTempAttrs?[.backgroundColor])

        // Displaying a secret hides the inline bar and stops playback.
        let secret = SnippetModel(title: "Token", triggerKeyword: ";tok", replacementText: "", isSecret: true)
        inspector.display(.single(.init(snippet: secret, groupName: "Secrets", groupID: nil)))
        XCTAssertTrue(inspector.speechControlBar.isHidden)
        XCTAssertTrue(inspector.followAlongLabel.isHidden)
        XCTAssertNil(inspector.speechSession.highlighter.highlightedRange)
    }

    func testSnippetInspectorUnsavedDraftRoutesThroughSnippetSpeechRenderer() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let labels = SpeechMacroRenderer.Labels(
            clipboard: "クリップボード",
            selection: "選択テキスト"
        )
        let renderer = SnippetSpeechRenderer(
            macroRenderer: SpeechMacroRenderer(labels: labels)
        )
        let controller = makeSpeechController(
            backend: backend,
            speechRenderer: renderer,
            snippetLookup: { abbreviation in
                abbreviation == "sig" ? "Best regards from DevType" : nil
            }
        )
        let inspector = SnippetInspectorPaneController(loc: .shared, speechController: controller)
        _ = inspector.view

        let snippet = SnippetModel(title: "Signoff", triggerKeyword: ";intro", replacementText: "Saved body")
        inspector.display(.single(.init(snippet: snippet, groupName: "General", groupID: nil)))

        inspector.bodyTextView.string = "Intro %snippet:sig% with %clipboard and %selection"
        inspector.textDidChange(Notification(name: NSText.didChangeNotification, object: inspector.bodyTextView))

        XCTAssertTrue(inspector.hasUnsavedChanges)
        XCTAssertEqual(inspector.baselineContext?.snippet.replacementText, "Saved body")
        XCTAssertEqual(inspector.macroPreviewText, "Intro [sig] with [clipboard] and [selection]")

        XCTAssertTrue(inspector.startSpeechPlaybackIfEligible())
        waitForCondition { backend.spokenTexts.count == 1 }
        guard let spoken = backend.spokenTexts.first else {
            return XCTFail("Expected backend to receive spoken draft text")
        }

        XCTAssertEqual(
            spoken,
            "Intro Best regards from DevType with クリップボード and 選択テキスト"
        )
        XCTAssertFalse(spoken.contains("[sig]"))
        XCTAssertFalse(spoken.contains("[clipboard]"))
        XCTAssertFalse(spoken.contains("[selection]"))
        XCTAssertEqual(inspector.baselineContext?.snippet.replacementText, "Saved body")
    }

    // MARK: - Surface 3: AIPreviewPanel

    func testAIPreviewPanelShowsInlineBarOnResultAndStopsPlaybackOnClose() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let controller = makeSpeechController(backend: backend)

        AIPreviewPanel.present(
            input: "hello devtype world",
            kind: .removeMarkdown,
            sourceApp: nil,
            modelAvailable: false,
            loc: .shared,
            onReplace: { _, _ in },
            speechController: controller
        )

        waitForCondition { AIPreviewPanel.activeSpeechControlBar?.isHidden == false }
        guard let session = AIPreviewPanel.activeSpeechSession,
              let bar = AIPreviewPanel.activeSpeechControlBar else {
            return XCTFail("Expected active inline speech bar on AIPreviewPanel")
        }

        XCTAssertFalse(bar.isHidden)
        bar.playPauseButton.performClick(nil)
        waitForCondition { backend.spokenGenerations.count == 1 && session.isActive }
        XCTAssertTrue(session.isActive)

        AIPreviewPanel.close()
        XCTAssertFalse(session.isActive)
        XCTAssertNil(session.activeHandle)
    }

    // MARK: - Inline Error State & VoiceOver Announcements

    func testAdmissionFailuresDisplayLocalizedErrorWithoutFlashingSpeakingAndAnnounceHighPriority() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared

        struct AdmissionCase {
            let name: String
            let text: String
            let gate: SpeechSynthesisAdmissionGate
            let voices: [SynthesisVoiceCandidate]
            let preferredVoiceID: String?
            let expectedFailure: SpeechSynthesisFailure
        }

        let defaultVoices = [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US"
            )
        ]
        let oversizedText = String(repeating: "a", count: SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes + 1)

        let cases: [AdmissionCase] = [
            AdmissionCase(
                name: "exceedsByteLimit",
                text: oversizedText,
                gate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
                voices: defaultVoices,
                preferredVoiceID: nil,
                expectedFailure: .exceedsByteLimit(
                    byteCount: oversizedText.utf8.count,
                    limit: SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes
                )
            ),
            AdmissionCase(
                name: "secureInputActive",
                text: "Hello DevType",
                gate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
                voices: defaultVoices,
                preferredVoiceID: nil,
                expectedFailure: .secureInputActive
            ),
            AdmissionCase(
                name: "noPermittedVoice",
                text: "Hello DevType",
                gate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
                voices: [],
                preferredVoiceID: nil,
                expectedFailure: .noPermittedVoice
            ),
            AdmissionCase(
                name: "voiceNotPermitted",
                text: "Hello DevType",
                gate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
                voices: [
                    SynthesisVoiceCandidate(
                        identifier: "com.apple.voice.compact.en-US.Spoofed",
                        name: "Spoofed",
                        language: "en-US",
                        isThirdPartyAudioUnitExtension: true
                    )
                ],
                preferredVoiceID: "com.apple.voice.compact.en-US.Spoofed",
                expectedFailure: .voiceNotPermitted
            )
        ]

        for testCase in cases {
            VoicePreferences.resetAllForTesting()
            VoicePreferences.speechVoiceIdentifier = testCase.preferredVoiceID

            var announcements: [(String, NSAccessibilityPriorityLevel)] = []
            DevTypeAccessibility.announcementObserverForTesting = { message, priority in
                announcements.append((message, priority))
            }

            let backend = InlineSpeechTestBackend(voices: testCase.voices)
            let hud = VoiceHUDPanel()
            defer { hud.hide() }

            let controller = makeSpeechController(
                backend: backend,
                hud: hud,
                admissionGate: testCase.gate
            )
            let bar = InlineSpeechControlBar(compact: false, loc: loc, speechController: controller)
            // #458: an inline bar suppresses VoiceHUDPanel only while it is on screen, so host it in a visible window.
            let window = makeVisibleWindow(hosting: bar)
            defer { window.orderOut(nil) }
            let session = InlineSpeechSessionController(controlBar: bar, speechController: controller)
            session.setContentEligibility(isVisible: true, isPlayable: true)

            var observedStates: [SpeechPlaybackState] = []
            session.onPlaybackStateChanged = { state in
                observedStates.append(state)
            }

            let expectedMessage = loc.s(testCase.expectedFailure.localizationKey)
            let handle = session.play(text: testCase.text)
            XCTAssertNotNil(handle, "Expected handle for \(testCase.name)")
            XCTAssertEqual(bar.playbackState, .idle, "Pending handle must not flash Speaking for \(testCase.name)")

            waitForCondition { bar.errorMessage == expectedMessage }

            XCTAssertEqual(handle?.state, .failed(testCase.expectedFailure), "Expected failure payload for \(testCase.name)")

            XCTAssertEqual(bar.errorMessage, expectedMessage, "Expected localized error for \(testCase.name)")
            XCTAssertEqual(bar.statusLabel.stringValue, expectedMessage, "Expected statusLabel text for \(testCase.name)")
            XCTAssertEqual(bar.statusLabel.toolTip, expectedMessage, "Expected full-text tooltip for \(testCase.name)")
            XCTAssertFalse(bar.statusLabel.isHidden, "Expected visible statusLabel for \(testCase.name)")
            XCTAssertFalse(observedStates.contains(.speaking), "Admission failure \(testCase.name) must never flash Speaking")
            XCTAssertEqual(bar.playbackState, .idle, "Control bar must remain idle after \(testCase.name)")
            XCTAssertTrue(bar.playPauseButton.isEnabled, "Play button must remain enabled for retry after \(testCase.name)")
            XCTAssertFalse(bar.stopButton.isEnabled, "Stop button must stay disabled after \(testCase.name)")
            XCTAssertFalse(hud.isVisible, "VoiceHUDPanel must stay hidden on inline failure \(testCase.name)")
            XCTAssertEqual(announcements.count, 1, "Expected one VoiceOver announcement for \(testCase.name)")
            let expectedDestination = VoiceSpeechController.setupDestination(for: testCase.expectedFailure)
            let expectedAnnouncement: String
            if let expectedDestination {
                let actionTitle = InlineSpeechControlBar.recoveryActionCopy(
                    for: expectedDestination,
                    localization: loc
                ).title
                expectedAnnouncement = "\(expectedMessage). \(loc.s("voice.hud.announced.actionAvailable", actionTitle))"
                XCTAssertFalse(bar.recoveryButton.isHidden, "Recoverable failure \(testCase.name) must show recovery button")
                XCTAssertTrue(bar.keyLoopControls.contains(where: { $0 === bar.recoveryButton }))
            } else {
                expectedAnnouncement = expectedMessage
                XCTAssertTrue(bar.recoveryButton.isHidden, "Non-recoverable failure \(testCase.name) must hide recovery button")
                XCTAssertFalse(bar.keyLoopControls.contains(where: { $0 === bar.recoveryButton }))
            }
            XCTAssertEqual(announcements.first?.0, expectedAnnouncement)
            XCTAssertEqual(announcements.first?.1, .high)
        }
    }

    func testMidUtteranceOutputUnavailableClearsHighlightResetsControlsDisplaysErrorAndAnnounces() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        var announcements: [(String, NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announcements.append((message, priority))
        }

        let inspector = InlineSpeechMutableOutputInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(
            backend: backend,
            hud: hud,
            audioArbitrator: makeArbitrator(outputInspector: inspector),
            routeRecoveryDebounceNanoseconds: 10_000_000,
            maximumRouteRecoveryAttempts: 1
        )
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        textView.isEditable = false
        textView.string = "Hello DevType world"

        let bar = InlineSpeechControlBar(compact: false, loc: loc, speechController: controller)
        // #458: an inline bar suppresses VoiceHUDPanel only while it is on screen, so host it in a visible window.
        let window = makeVisibleWindow(hosting: bar)
        defer { window.orderOut(nil) }
        let session = InlineSpeechSessionController(controlBar: bar, textView: textView, speechController: controller)
        session.setContentEligibility(isVisible: true, isPlayable: true)

        let handle = session.play(text: "Hello DevType world")
        XCTAssertNotNil(handle)
        waitForCondition { backend.spokenGenerations.count == 1 && session.isActive }
        guard let generation = backend.spokenGenerations.first else {
            return XCTFail("Expected backend to begin speaking")
        }

        backend.emit(.willSpeak(utf16Location: 6, utf16Length: 7), generation: generation)
        waitForCondition { session.highlighter.highlightedRange == NSRange(location: 6, length: 7) }
        XCTAssertEqual(session.highlighter.highlightedRange, NSRange(location: 6, length: 7))

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: nil, transportType: nil))
        let expectedMessage = loc.s(SpeechSynthesisFailure.outputDeviceUnavailable.localizationKey)
        waitForCondition { bar.errorMessage == expectedMessage }

        XCTAssertNil(session.highlighter.highlightedRange, "Mid-utterance failure must clear word highlight")
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(bar.playbackState, .idle)
        XCTAssertTrue(bar.playPauseButton.isEnabled)
        XCTAssertFalse(bar.stopButton.isEnabled)
        XCTAssertEqual(bar.statusLabel.stringValue, expectedMessage)
        XCTAssertEqual(bar.statusLabel.toolTip, expectedMessage)
        XCTAssertFalse(bar.statusLabel.isHidden)
        XCTAssertFalse(hud.isVisible, "VoiceHUDPanel must stay hidden on inline mid-utterance failure")
        XCTAssertFalse(bar.recoveryButton.isHidden, "Output device unavailable must show Sound Settings recovery button")
        XCTAssertEqual(bar.activeRecoveryDestination, .soundSettings)
        let expectedActionTitle = InlineSpeechControlBar.recoveryActionCopy(
            for: .soundSettings,
            localization: loc
        ).title
        let expectedAnnouncement = "\(expectedMessage). \(loc.s("voice.hud.announced.actionAvailable", expectedActionTitle))"
        XCTAssertEqual(announcements.last?.0, expectedAnnouncement)
        XCTAssertEqual(announcements.last?.1, .high)
    }

    func testMidUtteranceRouteRecoveryExhaustedDisplaysLocalizedErrorAndAnnounces() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        var announcements: [(String, NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announcements.append((message, priority))
        }

        let inspector = InlineSpeechMutableOutputInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(
            backend: backend,
            hud: hud,
            audioArbitrator: makeArbitrator(outputInspector: inspector),
            routeRecoveryDebounceNanoseconds: 10_000_000,
            maximumRouteRecoveryAttempts: 1
        )
        let bar = InlineSpeechControlBar(compact: false, loc: loc, speechController: controller)
        // #458: an inline bar suppresses VoiceHUDPanel only while it is on screen, so host it in a visible window.
        let window = makeVisibleWindow(hosting: bar)
        defer { window.orderOut(nil) }
        let session = InlineSpeechSessionController(controlBar: bar, speechController: controller)
        session.setContentEligibility(isVisible: true, isPlayable: true)

        _ = session.play(text: "Route recovery exhaustion utterance")
        waitForCondition { backend.spokenGenerations.count == 1 && session.isActive }

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeUSB))
        waitForCondition { backend.spokenGenerations.count == 2 }

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 21, transportType: kAudioDeviceTransportTypeBluetooth))
        let expectedMessage = loc.s(SpeechSynthesisFailure.routeRecoveryExhausted.localizationKey)
        waitForCondition { bar.errorMessage == expectedMessage }

        XCTAssertFalse(session.isActive)
        XCTAssertEqual(bar.playbackState, .idle)
        XCTAssertEqual(bar.statusLabel.stringValue, expectedMessage)
        XCTAssertEqual(bar.statusLabel.toolTip, expectedMessage)
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(announcements.last?.0, expectedMessage)
        XCTAssertEqual(announcements.last?.1, .high)
    }

    func testCompactModeInPalettePreviewPaneRevealsErrorWithTooltipAndClearsOnSelectionChange() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(
            backend: backend,
            hud: hud,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true })
        )
        let pane = PalettePreviewPaneView(frame: NSRect(x: 0, y: 0, width: 240, height: 320), speechController: controller)
        // #458: an inline bar suppresses VoiceHUDPanel only while it is on screen, so host it in a visible window.
        let window = makeVisibleWindow(hosting: pane)
        defer { window.orderOut(nil) }

        let snippetA = SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello DevType world")
        let hitA = SearchHit(snippet: snippetA, groupID: UUID(), groupName: "General", score: 100)
        pane.configure(for: .snippet(hitA), loc: loc)

        XCTAssertFalse(pane.speechControlBar.isHidden)
        XCTAssertTrue(pane.speechControlBar.statusLabel.isHidden, "Compact bar hides statusLabel while Ready")

        XCTAssertTrue(pane.startSpeechPlaybackIfEligible())
        let expectedMessage = loc.s(SpeechSynthesisFailure.secureInputActive.localizationKey)
        waitForCondition { pane.speechControlBar.errorMessage == expectedMessage }

        XCTAssertFalse(pane.speechControlBar.statusLabel.isHidden, "Compact bar must reveal statusLabel during an error")
        XCTAssertEqual(pane.speechControlBar.statusLabel.stringValue, expectedMessage)
        XCTAssertEqual(pane.speechControlBar.statusLabel.toolTip, expectedMessage)
        XCTAssertTrue(pane.speechControlBar.playPauseButton.isEnabled)
        XCTAssertFalse(hud.isVisible)

        // Switching to another snippet clears the inline error and re-hides the compact status label.
        let snippetB = SnippetModel(title: "Signoff", triggerKeyword: ";bye", replacementText: "See you soon")
        let hitB = SearchHit(snippet: snippetB, groupID: UUID(), groupName: "General", score: 90)
        pane.configure(for: .snippet(hitB), loc: loc)

        XCTAssertNil(pane.speechControlBar.errorMessage)
        XCTAssertTrue(pane.speechControlBar.statusLabel.isHidden)
        XCTAssertNil(pane.speechControlBar.statusLabel.toolTip)
        XCTAssertEqual(pane.speechControlBar.statusLabel.stringValue, loc.s("voice.inline.status.ready"))
    }

    func testInlineErrorClearsOnNewPlaybackStopEligibilityChangeAndAutoClearTimer() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        final class SecureFlag: @unchecked Sendable {
            private let lock = UnfairLock()
            private var value = true
            var isSecure: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }

        let flag = SecureFlag()
        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(
            backend: backend,
            hud: hud,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { flag.isSecure })
        )
        let bar = InlineSpeechControlBar(compact: false, loc: loc, speechController: controller)
        // #458: an inline bar suppresses VoiceHUDPanel only while it is on screen, so host it in a visible window.
        let window = makeVisibleWindow(hosting: bar)
        defer { window.orderOut(nil) }
        let session = InlineSpeechSessionController(controlBar: bar, speechController: controller)
        session.setContentEligibility(isVisible: true, isPlayable: true)
        let expectedError = loc.s(SpeechSynthesisFailure.secureInputActive.localizationKey)
        let readyText = loc.s("voice.inline.status.ready")

        // 1. stop() clears displayed error and restores Ready.
        _ = session.play(text: "Blocked text")
        waitForCondition { bar.errorMessage == expectedError }
        session.stop()
        XCTAssertNil(bar.errorMessage)
        XCTAssertEqual(bar.statusLabel.stringValue, readyText)
        XCTAssertNil(bar.statusLabel.toolTip)

        // 2. setContentEligibility clears displayed error and restores Ready.
        _ = session.play(text: "Blocked text")
        waitForCondition { bar.errorMessage == expectedError }
        session.setContentEligibility(isVisible: true, isPlayable: true)
        XCTAssertNil(bar.errorMessage)
        XCTAssertEqual(bar.statusLabel.stringValue, readyText)

        // 3. Auto-clear timer clears displayed error after bounded duration.
        bar.errorAutoClearDuration = 0.05
        _ = session.play(text: "Blocked text")
        waitForCondition { bar.errorMessage == expectedError }
        waitForCondition { bar.errorMessage == nil }
        XCTAssertEqual(bar.statusLabel.stringValue, readyText)
        XCTAssertNil(bar.statusLabel.toolTip)

        // 4. Starting new successful playback clears error and enters Speaking.
        bar.errorAutoClearDuration = nil
        _ = session.play(text: "Blocked text")
        waitForCondition { bar.errorMessage == expectedError }
        flag.isSecure = false
        _ = session.play(text: "Allowed text")
        XCTAssertNil(bar.errorMessage, "Starting new playback must clear the previous error immediately")
        waitForCondition { backend.spokenGenerations.count == 1 && session.isActive }
        XCTAssertEqual(bar.playbackState, .speaking)
        XCTAssertEqual(bar.statusLabel.stringValue, loc.s("voice.inline.status.speaking"))
        XCTAssertFalse(hud.isVisible)

        session.stop()
    }

    // MARK: - WindowFocusManager Migration & KVO Lifecycle

    func testAIPreviewPanelWindowFocusManagerRebuildsForStopButtonRepairsFocusAndDetachesOnClose() throws {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let controller = makeSpeechController(backend: backend)

        AIPreviewPanel.present(
            input: "hello devtype world",
            kind: .removeMarkdown,
            sourceApp: nil,
            modelAvailable: false,
            loc: .shared,
            onReplace: { _, _ in },
            speechController: controller
        )

        waitForCondition { AIPreviewPanel.activeSpeechControlBar?.isHidden == false }
        let bar = try XCTUnwrap(AIPreviewPanel.activeSpeechControlBar)
        let session = try XCTUnwrap(AIPreviewPanel.activeSpeechSession)
        let focusManager = try XCTUnwrap(AIPreviewPanel.activeFocusManagerForTesting)
        let panel = try XCTUnwrap(bar.window as? FormKeyablePanel)

        XCTAssertTrue(focusManager.isAttached)
        XCTAssertGreaterThan(focusManager.totalObserverCount, 0)
        XCTAssertFalse(bar.stopButton.isEnabled)
        XCTAssertFalse(focusManager.activeViews.contains(where: { $0 === bar.stopButton }))

        // Starting playback enables stopButton; WindowFocusManager must add it to the loop via KVO.
        bar.playPauseButton.performClick(nil)
        // #459: the bar enters Speaking on the handle's `.speaking` lifecycle, not at bind time.
        waitForCondition { backend.spokenGenerations.count == 1 && session.isActive }
        XCTAssertTrue(bar.stopButton.isEnabled)
        flushMainQueue()
        XCTAssertTrue(
            focusManager.activeViews.contains(where: { $0 === bar.stopButton }),
            "WindowFocusManager must automatically add stopButton to AIPreviewPanel's key-view loop when enabled"
        )

        // Focus stopButton, then stop playback so stopButton disables while focused.
        XCTAssertTrue(panel.makeFirstResponder(bar.stopButton))
        session.stop()
        XCTAssertFalse(bar.stopButton.isEnabled)
        flushMainQueue()

        XCTAssertFalse(focusManager.activeViews.contains(where: { $0 === bar.stopButton }))
        XCTAssertFalse(
            panel.firstResponder === bar.stopButton,
            "WindowFocusManager must repair focus off stopButton when playback stops"
        )
        let repairedView = panel.firstResponder as? NSView
        XCTAssertTrue(
            repairedView != nil && focusManager.activeViews.contains(where: { $0 === repairedView }),
            "Repaired firstResponder must be an eligible control in AIPreviewPanel's active loop"
        )

        AIPreviewPanel.close()
        XCTAssertFalse(focusManager.isAttached)
        XCTAssertEqual(
            focusManager.totalObserverCount,
            0,
            "Closing AIPreviewPanel must detach all WindowFocusManager KVO observers"
        )
    }

    func testSnippetInspectorPopoverWindowFocusManagerRebuildsRepairsFocusAndDetachesAcrossTransitions() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let controller = makeSpeechController(backend: backend)
        let inspector = SnippetInspectorPaneController(loc: .shared, speechController: controller)
        _ = inspector.view

        let snippet = SnippetModel(title: "Signoff", triggerKeyword: ";sig", replacementText: "Best regards from DevType")
        inspector.display(.single(.init(snippet: snippet, groupName: "General", groupID: nil)))

        let popoverWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        popoverWindow.isReleasedWhenClosed = false
        popoverWindow.contentView = inspector.view
        defer { popoverWindow.close() }

        inspector.configurePopoverKeyViewLoop(in: popoverWindow)
        let focusManager = inspector.popoverFocusManagerForTesting
        XCTAssertTrue(focusManager.isAttached)
        XCTAssertGreaterThan(focusManager.totalObserverCount, 0)
        XCTAssertFalse(inspector.speechControlBar.stopButton.isEnabled)
        XCTAssertFalse(focusManager.activeViews.contains(where: { $0 === inspector.speechControlBar.stopButton }))

        // Starting playback enables stopButton; KVO rebuild adds it to the popover key-view loop.
        XCTAssertTrue(inspector.startSpeechPlaybackIfEligible())
        // #459: the bar enters Speaking on the handle's `.speaking` lifecycle, not at bind time.
        waitForCondition { backend.spokenGenerations.count == 1 && inspector.speechSession.isActive }
        XCTAssertTrue(inspector.speechControlBar.stopButton.isEnabled)
        flushMainQueue()
        XCTAssertTrue(
            focusManager.activeViews.contains(where: { $0 === inspector.speechControlBar.stopButton }),
            "WindowFocusManager must automatically add stopButton to SnippetInspector popover's key-view loop"
        )

        // Focus stopButton, then stop playback so stopButton disables while focused.
        XCTAssertTrue(popoverWindow.makeFirstResponder(inspector.speechControlBar.stopButton))
        inspector.stopSpeechPlayback()
        XCTAssertFalse(inspector.speechControlBar.stopButton.isEnabled)
        flushMainQueue()

        XCTAssertFalse(focusManager.activeViews.contains(where: { $0 === inspector.speechControlBar.stopButton }))
        XCTAssertFalse(
            popoverWindow.firstResponder === inspector.speechControlBar.stopButton,
            "WindowFocusManager must repair focus off stopButton when playback stops in popover mode"
        )
        // A repaired NSTextField owns focus through the window's field editor, so resolve the editor
        // to its field the same way WindowFocusManager does before checking loop membership.
        let repairedView: NSView?
        if let editor = popoverWindow.firstResponder as? NSTextView, editor.isFieldEditor {
            repairedView = editor.delegate as? NSView
        } else {
            repairedView = popoverWindow.firstResponder as? NSView
        }
        XCTAssertTrue(
            repairedView != nil && focusManager.activeViews.contains(where: { $0 === repairedView }),
            "Repaired firstResponder must land on an eligible control in the popover loop"
        )

        // Transitioning from popover mode to docked mode detaches all KVO observers cleanly.
        inspector.detachPopoverFocusManager()
        XCTAssertFalse(focusManager.isAttached)
        XCTAssertEqual(focusManager.totalObserverCount, 0)

        // Re-entering popover mode re-attaches observers, and closing the popover window detaches them again.
        inspector.configurePopoverKeyViewLoop(in: popoverWindow)
        XCTAssertTrue(focusManager.isAttached)
        XCTAssertGreaterThan(focusManager.totalObserverCount, 0)
        popoverWindow.close()
        XCTAssertFalse(focusManager.isAttached)
        XCTAssertEqual(focusManager.totalObserverCount, 0)
    }

    // MARK: - Shared AccessibleProgressBarView & Group Semantics

    func testInlineSpeechControlBarAndActivityStatusHUDShareAccessibleProgressBarSemantics() throws {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let controller = makeSpeechController(backend: backend)
        let bar = InlineSpeechControlBar(speechController: controller)

        XCTAssertTrue(bar.isAccessibilityElement())
        XCTAssertEqual(bar.accessibilityRole(), .group)

        let inlineProgress: AccessibleProgressBarView = bar.progressBar
        XCTAssertTrue(inlineProgress.isAccessibilityElement())
        XCTAssertEqual(inlineProgress.accessibilityRole(), .progressIndicator)
        XCTAssertEqual(inlineProgress.accessibilityMinValue() as? Double, 0.0)
        XCTAssertEqual(inlineProgress.accessibilityMaxValue() as? Double, 1.0)
        XCTAssertEqual(inlineProgress.accessibilityValue() as? Double ?? -1, 0.0, accuracy: 0.001)

        let progress = SpeechSynthesisProgress(utf16Location: 5, utf16Length: 5, totalUTF16Length: 20)
        bar.update(state: .speaking, progress: progress, isEnabled: true)
        XCTAssertEqual(inlineProgress.accessibilityValue() as? Double ?? -1, 0.5, accuracy: 0.001)

        let center = AsyncOperationCenter()
        let hud = ActivityStatusHUDPanel(operationCenter: center)
        defer { hud.orderOut(nil) }

        let opID = try XCTUnwrap(
            center.begin(
                kind: .whisperModelDownload,
                title: "Downloading Model",
                progress: .determinate(0.45),
                showsInFloatingHUD: true,
                onCancel: nil
            )
        )
        defer { center.finish(id: opID) }

        let contentView = try XCTUnwrap(hud.contentView)
        let hudProgress = try XCTUnwrap(
            descendants(of: contentView).compactMap { $0 as? AccessibleProgressBarView }.first
        )
        XCTAssertTrue(hudProgress is AsyncProgressBarView)
        XCTAssertTrue(hudProgress.isAccessibilityElement())
        XCTAssertEqual(hudProgress.accessibilityRole(), .progressIndicator)
        XCTAssertEqual(hudProgress.accessibilityMinValue() as? Double, 0.0)
        XCTAssertEqual(hudProgress.accessibilityMaxValue() as? Double, 1.0)
        XCTAssertEqual(hudProgress.accessibilityValue() as? Double ?? -1, 0.45, accuracy: 0.001)
    }

    // MARK: - Shared SpokenWordHighlightStyle & Live ThemeEngine Refresh

    func testSpokenWordHighlightStyleAddsUnderlineUnderDifferentiateWithoutColorAndRefreshesLive() throws {
        _ = NSApplication.shared
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(increaseContrast: false, differentiateWithoutColor: false)
        )

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        textView.isEditable = false
        textView.allowsUndo = true
        textView.string = "Hello DevType world"
        textView.undoManager?.removeAllActions()

        let highlighter = SpokenWordRangeHighlighter(textView: textView)
        let progress = SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: 19)
        XCTAssertEqual(highlighter.apply(progress: progress, spokenText: "Hello DevType world"), NSRange(location: 6, length: 7))

        let layoutManager = try XCTUnwrap(textView.layoutManager)
        let standardInlineAttrs = layoutManager.temporaryAttributes(atCharacterIndex: 6, effectiveRange: nil)
        XCTAssertNil(standardInlineAttrs[.underlineStyle])
        XCTAssertNil(standardInlineAttrs[.underlineColor])
        XCTAssertNil(VoiceOverlayAccessibilityCoordinator.speakingHighlightAttributes()[.underlineStyle])

        // Live ThemeEngine update with Differentiate Without Color + Increase Contrast.
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(increaseContrast: true, differentiateWithoutColor: true)
        )

        let highContrastDWOInlineAttrs = layoutManager.temporaryAttributes(atCharacterIndex: 6, effectiveRange: nil)
        XCTAssertEqual(highContrastDWOInlineAttrs[.underlineStyle] as? Int, NSUnderlineStyle.single.rawValue)
        XCTAssertEqual(highContrastDWOInlineAttrs[.underlineColor] as? NSColor, DevTypeTheme.accentBright)
        let bgColor = try XCTUnwrap((highContrastDWOInlineAttrs[.backgroundColor] as? NSColor)?.usingColorSpace(.sRGB))
        XCTAssertEqual(bgColor.alphaComponent, SpokenWordHighlightStyle.increasedContrastBackgroundAlpha, accuracy: 0.01)

        let hudAttrs = VoiceOverlayAccessibilityCoordinator.speakingHighlightAttributes()
        XCTAssertEqual(hudAttrs[.underlineStyle] as? Int, NSUnderlineStyle.single.rawValue)
        XCTAssertEqual(hudAttrs[.underlineColor] as? NSColor, DevTypeTheme.accent)

        // Refreshing temporary highlights must never mutate textStorage or undo history.
        XCTAssertEqual(textView.string, "Hello DevType world")
        XCTAssertFalse(textView.undoManager?.canUndo ?? false)

        // Turning off Differentiate Without Color removes underline keys live.
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(increaseContrast: false, differentiateWithoutColor: false)
        )
        let revertedAttrs = layoutManager.temporaryAttributes(atCharacterIndex: 6, effectiveRange: nil)
        XCTAssertNil(revertedAttrs[.underlineStyle])
        XCTAssertNil(revertedAttrs[.underlineColor])
        let revertedBg = try XCTUnwrap((revertedAttrs[.backgroundColor] as? NSColor)?.usingColorSpace(.sRGB))
        XCTAssertEqual(revertedBg.alphaComponent, SpokenWordHighlightStyle.standardBackgroundAlpha, accuracy: 0.01)

        // Re-enable underline and verify clear() removes all temporary keys including underline keys.
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(differentiateWithoutColor: true))
        XCTAssertEqual(
            layoutManager.temporaryAttributes(atCharacterIndex: 6, effectiveRange: nil)[.underlineStyle] as? Int,
            NSUnderlineStyle.single.rawValue
        )
        highlighter.clear()
        let clearedAttrs = layoutManager.temporaryAttributes(atCharacterIndex: 6, effectiveRange: nil)
        XCTAssertNil(clearedAttrs[.backgroundColor])
        XCTAssertNil(clearedAttrs[.foregroundColor])
        XCTAssertNil(clearedAttrs[.underlineStyle])
        XCTAssertNil(clearedAttrs[.underlineColor])
    }

    // MARK: - InlineSpeechControlBar Dynamic Type & Contrast Scaling

    func testInlineSpeechControlBarScalesSymbolsAndProgressTrackUnderTextScaleAndIncreaseContrast() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let controller = makeSpeechController(backend: backend)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0, increaseContrast: false))
        let bar = InlineSpeechControlBar(compact: true, speechController: controller)

        XCTAssertEqual(bar.playPauseSymbolSizeForTesting, 11)
        XCTAssertEqual(bar.stopSymbolSizeForTesting, 10)
        XCTAssertEqual(bar.progressBar.currentTrackHeight, 4)
        XCTAssertEqual(bar.progressBar.intrinsicContentSize.height, 4)
        XCTAssertEqual(bar.progressBar.currentBorderWidth, 0.5, accuracy: 0.001)
        let basePlayImageHeight = bar.playPauseButton.image?.size.height ?? 0

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5, increaseContrast: true))
        XCTAssertEqual(bar.playPauseSymbolSizeForTesting, 17)
        XCTAssertEqual(bar.stopSymbolSizeForTesting, 15)
        XCTAssertGreaterThan(bar.playPauseButton.image?.size.height ?? 0, basePlayImageHeight)
        XCTAssertEqual(bar.progressBar.currentTrackHeight, 6)
        XCTAssertEqual(bar.progressBar.intrinsicContentSize.height, 6)
        XCTAssertEqual(bar.progressBar.currentBorderWidth, 0.75, accuracy: 0.001)

        // Dynamic Type scaling must stay capped at ThemeSnapshot.maximumTextScale (1.5x).
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 2.2, increaseContrast: true))
        XCTAssertEqual(bar.playPauseSymbolSizeForTesting, 17)
        XCTAssertEqual(bar.progressBar.currentTrackHeight, 6)
    }

    // MARK: - Live Read Aloud Toggle Observation

    func testInlineSpeechSessionLiveReadAloudToggleStopsPlaybackHidesBarAndRespectsEligibility() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeToggleableSpeechController(backend: backend, hud: hud, initiallyEnabled: true)
        let bar = InlineSpeechControlBar(compact: false, speechController: controller)
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        textView.string = "Hello DevType world"
        let session = InlineSpeechSessionController(
            controlBar: bar,
            textView: textView,
            speechController: controller
        )
        var visibilityEvents: [Bool] = []
        session.onVisibilityChanged = { visibilityEvents.append($0) }

        session.setContentEligibility(isVisible: true, isPlayable: true)
        XCTAssertFalse(bar.isHidden)
        XCTAssertTrue(bar.playPauseButton.isEnabled)

        XCTAssertNotNil(session.play(text: "Hello DevType world"))
        waitForCondition { backend.spokenGenerations.count == 1 && session.isActive }
        if let gen = backend.spokenGenerations.first {
            backend.emit(.willSpeak(utf16Location: 6, utf16Length: 7), generation: gen)
            waitForCondition { session.highlighter.highlightedRange == NSRange(location: 6, length: 7) }
        }
        XCTAssertEqual(session.highlighter.highlightedRange, NSRange(location: 6, length: 7))

        visibilityEvents.removeAll()
        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()

        XCTAssertTrue(bar.isHidden)
        XCTAssertFalse(session.isActive)
        XCTAssertNil(session.activeHandle)
        XCTAssertNil(session.highlighter.highlightedRange)
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(visibilityEvents, [false])

        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()

        XCTAssertFalse(bar.isHidden)
        XCTAssertTrue(bar.playPauseButton.isEnabled)
        XCTAssertEqual(visibilityEvents, [false, true])

        // Ineligible content must remain hidden when Read Aloud toggles off and back on.
        session.setContentEligibility(isVisible: false, isPlayable: false)
        XCTAssertTrue(bar.isHidden)
        visibilityEvents.removeAll()

        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()
        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()

        XCTAssertTrue(bar.isHidden)
        XCTAssertTrue(visibilityEvents.isEmpty)
    }

    func testSnippetInspectorLiveReadAloudToggleSyncsBarFollowAlongKeyLoopAndIneligibleStates() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeToggleableSpeechController(backend: backend, hud: hud, initiallyEnabled: true)
        let inspector = SnippetInspectorPaneController(loc: .shared, speechController: controller)
        _ = inspector.view

        var keyLoopUpdateCount = 0
        inspector.onKeyLoopNeedsUpdate = { keyLoopUpdateCount += 1 }

        let snippet = SnippetModel(title: "Signoff", triggerKeyword: ";sig", replacementText: "Best regards from DevType")
        inspector.display(.single(.init(snippet: snippet, groupName: "General", groupID: nil)))

        XCTAssertFalse(inspector.speechControlBar.isHidden)
        XCTAssertTrue(inspector.keyLoopControls.contains(where: { $0 === inspector.speechControlBar.playPauseButton }))

        XCTAssertTrue(inspector.startSpeechPlaybackIfEligible())
        waitForCondition { backend.spokenGenerations.count == 1 && inspector.speechSession.isActive }
        XCTAssertFalse(inspector.followAlongLabel.isHidden)
        if let gen = backend.spokenGenerations.first {
            backend.emit(.willSpeak(utf16Location: 5, utf16Length: 7), generation: gen)
            waitForCondition { inspector.speechSession.highlighter.highlightedRange == NSRange(location: 5, length: 7) }
        }

        let updatesBeforeDisable = keyLoopUpdateCount
        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()

        XCTAssertTrue(inspector.speechControlBar.isHidden)
        XCTAssertTrue(inspector.followAlongLabel.isHidden)
        XCTAssertFalse(inspector.speechSession.isActive)
        XCTAssertNil(inspector.speechSession.highlighter.highlightedRange)
        XCTAssertFalse(hud.isVisible)
        XCTAssertGreaterThan(keyLoopUpdateCount, updatesBeforeDisable)
        XCTAssertFalse(inspector.keyLoopControls.contains(where: { $0 === inspector.speechControlBar.playPauseButton }))
        XCTAssertFalse(inspector.keyLoopControls.contains(where: { $0 === inspector.speechControlBar.stopButton }))

        let updatesBeforeEnable = keyLoopUpdateCount
        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()

        XCTAssertFalse(inspector.speechControlBar.isHidden)
        XCTAssertTrue(inspector.followAlongLabel.isHidden)
        XCTAssertGreaterThan(keyLoopUpdateCount, updatesBeforeEnable)
        XCTAssertTrue(inspector.keyLoopControls.contains(where: { $0 === inspector.speechControlBar.playPauseButton }))

        // Secret, image, and empty selections stay hidden when Read Aloud toggles back on.
        let secret = SnippetModel(title: "Token", triggerKeyword: ";tok", replacementText: "", isSecret: true)
        inspector.display(.single(.init(snippet: secret, groupName: "Secrets", groupID: nil)))
        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()
        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()
        XCTAssertTrue(inspector.speechControlBar.isHidden)

        let image = SnippetModel(title: "Logo", triggerKeyword: ";logo", replacementText: "", imagePath: "logo.png")
        inspector.display(.single(.init(snippet: image, groupName: "Images", groupID: nil)))
        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()
        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()
        XCTAssertTrue(inspector.speechControlBar.isHidden)

        inspector.display(.empty)
        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()
        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()
        XCTAssertTrue(inspector.speechControlBar.isHidden)
    }

    func testAIPreviewPanelLiveReadAloudToggleSyncsConstraintsKeyLoopAndNonReadyGuards() throws {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeToggleableSpeechController(backend: backend, hud: hud, initiallyEnabled: true)

        AIPreviewPanel.present(
            input: "hello devtype world",
            kind: .removeMarkdown,
            sourceApp: nil,
            modelAvailable: false,
            loc: .shared,
            onReplace: { _, _ in },
            speechController: controller
        )

        waitForCondition { AIPreviewPanel.activeSpeechControlBar?.isHidden == false }
        let session = try XCTUnwrap(AIPreviewPanel.activeSpeechSession)
        let bar = try XCTUnwrap(AIPreviewPanel.activeSpeechControlBar)
        let focusManager = try XCTUnwrap(AIPreviewPanel.activeFocusManagerForTesting)

        XCTAssertFalse(bar.isHidden)
        XCTAssertEqual(AIPreviewPanel.activeResultBottomsPinnedToSpeechBarForTesting, true)
        XCTAssertEqual(AIPreviewPanel.activeResultBottomsPinnedToErrorForTesting, false)
        XCTAssertTrue(focusManager.activeViews.contains(where: { $0 === bar.playPauseButton }))

        bar.playPauseButton.performClick(nil)
        waitForCondition { backend.spokenGenerations.count == 1 && session.isActive }
        XCTAssertTrue(session.isActive)

        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()

        XCTAssertTrue(bar.isHidden)
        XCTAssertFalse(session.isActive)
        XCTAssertNil(session.activeHandle)
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(AIPreviewPanel.activeResultBottomsPinnedToSpeechBarForTesting, false)
        XCTAssertEqual(AIPreviewPanel.activeResultBottomsPinnedToErrorForTesting, true)
        XCTAssertFalse(focusManager.activeViews.contains(where: { $0 === bar.playPauseButton }))

        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()

        XCTAssertFalse(bar.isHidden)
        XCTAssertEqual(AIPreviewPanel.activeResultBottomsPinnedToSpeechBarForTesting, true)
        XCTAssertEqual(AIPreviewPanel.activeResultBottomsPinnedToErrorForTesting, false)
        XCTAssertTrue(focusManager.activeViews.contains(where: { $0 === bar.playPauseButton }))

        // Closed panels detach onVisibilityChanged and ignore late toggles.
        AIPreviewPanel.close()
        XCTAssertNil(session.onVisibilityChanged)
        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()
        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()

        // Non-ready (loading) preview stays hidden when Read Aloud toggles back on.
        AIPreviewPanel.present(
            input: "hello devtype world",
            kind: .rewrite,
            sourceApp: nil,
            modelAvailable: true,
            loc: .shared,
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, _, _, _ in
                AITransformDiscardHandle.unattached()
            },
            speechController: controller
        )
        let loadingBar = try XCTUnwrap(AIPreviewPanel.activeSpeechControlBar)
        XCTAssertTrue(loadingBar.isHidden)
        XCTAssertEqual(AIPreviewPanel.activeResultBottomsPinnedToSpeechBarForTesting, false)
        XCTAssertEqual(AIPreviewPanel.activeResultBottomsPinnedToErrorForTesting, true)

        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()
        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()

        XCTAssertTrue(loadingBar.isHidden)
        XCTAssertEqual(AIPreviewPanel.activeResultBottomsPinnedToSpeechBarForTesting, false)
        XCTAssertEqual(AIPreviewPanel.activeResultBottomsPinnedToErrorForTesting, true)
        AIPreviewPanel.close()
    }

    func testPalettePreviewPaneLiveReadAloudToggleSyncsConstraintsAndIneligibleStates() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeToggleableSpeechController(backend: backend, hud: hud, initiallyEnabled: true)
        let pane = PalettePreviewPaneView(
            frame: NSRect(x: 0, y: 0, width: 240, height: 320),
            speechController: controller
        )
        let loc = LocalizationManager.shared

        let textSnippet = SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello DevType world")
        let hit = SearchHit(snippet: textSnippet, groupID: UUID(), groupName: "General", score: 100)
        pane.configure(for: .snippet(hit), loc: loc)
        XCTAssertFalse(pane.speechControlBar.isHidden)
        XCTAssertTrue(pane.isBodyPinnedToSpeechBarForTesting)
        XCTAssertFalse(pane.isBodyPinnedToDividerForTesting)

        XCTAssertTrue(pane.startSpeechPlaybackIfEligible())
        waitForCondition { backend.spokenGenerations.count == 1 && pane.speechSession.isActive }
        if let gen = backend.spokenGenerations.first {
            backend.emit(.willSpeak(utf16Location: 6, utf16Length: 7), generation: gen)
            waitForCondition { pane.speechSession.highlighter.highlightedRange == NSRange(location: 6, length: 7) }
        }

        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()

        XCTAssertTrue(pane.speechControlBar.isHidden)
        XCTAssertFalse(pane.speechSession.isActive)
        XCTAssertNil(pane.speechSession.highlighter.highlightedRange)
        XCTAssertFalse(hud.isVisible)
        XCTAssertFalse(pane.isBodyPinnedToSpeechBarForTesting)
        XCTAssertTrue(pane.isBodyPinnedToDividerForTesting)

        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()

        XCTAssertFalse(pane.speechControlBar.isHidden)
        XCTAssertTrue(pane.isBodyPinnedToSpeechBarForTesting)
        XCTAssertFalse(pane.isBodyPinnedToDividerForTesting)

        // Secret, image, and empty rows stay hidden with divider-pinned constraints on live toggle.
        let secretSnippet = SnippetModel(title: "API Key", triggerKeyword: ";key", replacementText: "", isSecret: true)
        pane.configure(for: .snippet(SearchHit(snippet: secretSnippet, groupID: UUID(), groupName: "Secrets", score: 90)), loc: loc)
        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()
        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()
        XCTAssertTrue(pane.speechControlBar.isHidden)
        XCTAssertFalse(pane.isBodyPinnedToSpeechBarForTesting)
        XCTAssertTrue(pane.isBodyPinnedToDividerForTesting)

        let imageSnippet = SnippetModel(title: "Logo", triggerKeyword: ";logo", replacementText: "", imagePath: "logo.png")
        pane.configure(for: .snippet(SearchHit(snippet: imageSnippet, groupID: UUID(), groupName: "Images", score: 80)), loc: loc)
        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()
        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()
        XCTAssertTrue(pane.speechControlBar.isHidden)
        XCTAssertFalse(pane.isBodyPinnedToSpeechBarForTesting)
        XCTAssertTrue(pane.isBodyPinnedToDividerForTesting)

        pane.configure(for: nil, loc: loc)
        controller.setSpeechSynthesisEnabled(false)
        flushMainQueue()
        controller.setSpeechSynthesisEnabled(true)
        flushMainQueue()
        XCTAssertTrue(pane.speechControlBar.isHidden)
        XCTAssertFalse(pane.isBodyPinnedToSpeechBarForTesting)
        XCTAssertTrue(pane.isBodyPinnedToDividerForTesting)
    }

    // MARK: - Voice Fallback Notices & Inline Recovery Actions

    func testSpeechPlaybackHandlePropagatesVoiceMetadataAndFallbackWhenHUDSuppressedAndClearsOnTerminal() {
        _ = NSApplication.shared
        VoicePreferences.localSpeechVoiceOverride = nil
        VoicePreferences.speechSynthesisVoiceIdentifier = "com.apple.voice.enhanced.en-US.MissingSynced"

        let backend = InlineSpeechTestBackend()
        backend.autoEmitsPauseResume = true
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(backend: backend, hud: hud)
        var observedMetadata: [(String, SpeechVoiceFallbackInfo?)] = []

        let handle = controller.startPlayback("Fallback metadata propagation", suppressHUD: true)
        _ = handle.addVoiceMetadataObserver { voiceName, fallback in
            observedMetadata.append((voiceName, fallback))
        }

        waitForCondition { backend.spokenGenerations.count == 1 && handle.voiceFallback != nil }
        XCTAssertFalse(hud.isVisible, "suppressHUD playback must keep VoiceHUDPanel hidden")
        XCTAssertEqual(handle.voiceName, "Samantha")
        XCTAssertEqual(handle.voiceFallback?.removedVoiceIdentifier, "com.apple.voice.enhanced.en-US.MissingSynced")
        XCTAssertEqual(handle.voiceFallback?.fallbackVoiceName, "Samantha")
        XCTAssertEqual(handle.voiceFallback?.source, .synced)
        XCTAssertTrue(observedMetadata.contains(where: { $0.0 == "Samantha" && $0.1?.source == .synced }))

        // Pause preserves metadata on the handle.
        controller.togglePause()
        waitForCondition { handle.state == .paused }
        XCTAssertEqual(handle.voiceName, "Samantha")
        XCTAssertEqual(handle.voiceFallback?.source, .synced)

        // Terminal transition clears metadata and observers.
        handle.stop()
        waitForCondition { handle.state.isTerminal }
        XCTAssertTrue(handle.voiceName.isEmpty)
        XCTAssertNil(handle.voiceFallback)
    }

    func testSpeechSynthesisFailureSetupDestinationMatchesRecoverabilityExhaustively() {
        let allFailures: [SpeechSynthesisFailure] = [
            .disabled,
            .emptyText,
            .exceedsByteLimit(byteCount: 100, limit: 50),
            .secretRefused,
            .secureInputActive,
            .accessibilityUntrusted,
            .privacyRouteDenied,
            .noPermittedVoice,
            .voiceNotPermitted,
            .synthesizerUnavailable,
            .localTTSUnavailable,
            .outputDeviceUnavailable,
            .routeRecoveryExhausted,
            .invalidState
        ]

        for failure in allFailures {
            let destination = VoiceSpeechController.setupDestination(for: failure)
            switch failure.recoverability {
            case .userActionRequired:
                XCTAssertNotNil(destination, "Expected setup destination for recoverable failure \(failure)")
            case .notRecoverable:
                XCTAssertNil(destination, "Expected nil destination for non-recoverable failure \(failure)")
            }
        }

        XCTAssertEqual(VoiceSpeechController.setupDestination(for: .disabled), .voicePreferences)
        XCTAssertEqual(VoiceSpeechController.setupDestination(for: .noPermittedVoice), .voicePreferences)
        XCTAssertEqual(VoiceSpeechController.setupDestination(for: .voiceNotPermitted), .voicePreferences)
        XCTAssertEqual(VoiceSpeechController.setupDestination(for: .localTTSUnavailable), .voicePreferences)
        XCTAssertEqual(VoiceSpeechController.setupDestination(for: .outputDeviceUnavailable), .soundSettings)
        XCTAssertEqual(
            VoiceSpeechController.setupDestination(for: .accessibilityUntrusted),
            .systemSettings(.accessibility)
        )
    }

    func testInlineControlBarRegularFallbackPresentationTooltipActionDispatchAndAnnouncement() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        VoicePreferences.speechSynthesisVoiceIdentifier = nil
        VoicePreferences.localSpeechVoiceOverride = .voice("com.apple.voice.enhanced.en-US.MissingLocal")

        var announcements: [(String, NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announcements.append((message, priority))
        }

        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(backend: backend, hud: hud)
        let bar = InlineSpeechControlBar(compact: false, loc: loc, speechController: controller)
        let window = makeVisibleWindow(hosting: bar)
        defer { window.orderOut(nil) }

        var openedDestinations: [VoiceSetupDestination] = []
        bar.openSetupDestination = { destination in
            openedDestinations.append(destination)
        }

        var presentationChangeCount = 0
        let session = InlineSpeechSessionController(controlBar: bar, speechController: controller)
        session.onPresentationChanged = {
            presentationChangeCount += 1
        }
        session.setContentEligibility(isVisible: true, isPlayable: true)

        _ = session.play(text: "Hello DevType local fallback")
        waitForCondition { backend.spokenGenerations.count == 1 && bar.isShowingFallback }

        let expectedLabel = loc.s("voice.hud.voiceFallback.label", "Samantha")
        let expectedTooltip = loc.s("voice.hud.voiceFallback.tooltip.local", "MissingLocal", "Samantha")
        let expectedButtonTitle = loc.s("voice.hud.voicePreferences")

        XCTAssertFalse(hud.isVisible, "VoiceHUDPanel must remain suppressed for on-screen inline bar")
        XCTAssertFalse(bar.fallbackLabel.isHidden)
        XCTAssertEqual(bar.fallbackLabel.stringValue, expectedLabel)
        XCTAssertEqual(bar.fallbackLabel.toolTip, expectedTooltip)
        XCTAssertFalse(bar.recoveryButton.isHidden)
        XCTAssertTrue(bar.recoveryButton.isEnabled)
        XCTAssertEqual(bar.recoveryButton.title, expectedButtonTitle)
        XCTAssertTrue(bar.keyLoopControls.contains(where: { $0 === bar.recoveryButton }))
        XCTAssertGreaterThan(presentationChangeCount, 0)

        // Word progress updates must preserve fallback presentation without duplicating announcements.
        if let generation = backend.spokenGenerations.first {
            backend.emit(.willSpeak(utf16Location: 0, utf16Length: 5), generation: generation)
            flushMainQueue()
        }
        XCTAssertTrue(bar.isShowingFallback)
        XCTAssertFalse(bar.fallbackLabel.isHidden)

        // Clicking recovery button opens Voice Preferences.
        bar.recoveryButton.performClick(nil)
        XCTAssertEqual(openedDestinations, [.voicePreferences])

        let expectedAnnouncement = "\(expectedTooltip). \(loc.s("voice.hud.announced.actionAvailable", expectedButtonTitle))"
        XCTAssertEqual(announcements.filter { $0.0 == expectedAnnouncement }.count, 1)

        // Stopping clears fallback notice and hides recovery button.
        session.stop()
        XCTAssertFalse(bar.isShowingFallback)
        XCTAssertTrue(bar.fallbackLabel.isHidden)
        XCTAssertTrue(bar.recoveryButton.isHidden)
        XCTAssertFalse(bar.keyLoopControls.contains(where: { $0 === bar.recoveryButton }))
    }

    func testInlineControlBarCompactFallbackFitsPalettePreviewWidthAndOpensVoicePreferences() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        VoicePreferences.localSpeechVoiceOverride = nil
        VoicePreferences.speechSynthesisVoiceIdentifier = "com.apple.voice.enhanced.en-US.MissingSynced"

        let backend = InlineSpeechTestBackend()
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let controller = makeSpeechController(backend: backend, hud: hud)
        let pane = PalettePreviewPaneView(
            frame: NSRect(x: 0, y: 0, width: InlineSearchPanel.previewPaneWidth, height: 320),
            speechController: controller
        )
        let window = makeVisibleWindow(hosting: pane)
        defer { window.orderOut(nil) }

        var openedDestinations: [VoiceSetupDestination] = []
        pane.speechControlBar.openSetupDestination = { destination in
            openedDestinations.append(destination)
        }

        let snippet = SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello DevType world")
        let hit = SearchHit(snippet: snippet, groupID: UUID(), groupName: "General", score: 100)
        pane.configure(for: .snippet(hit), loc: loc)

        XCTAssertTrue(pane.startSpeechPlaybackIfEligible())
        waitForCondition { backend.spokenGenerations.count == 1 && pane.speechControlBar.isShowingFallback }

        let bar = pane.speechControlBar
        let expectedTooltip = loc.s("voice.hud.voiceFallback.tooltip.synced", "MissingSynced", "Samantha")
        XCTAssertFalse(hud.isVisible)
        XCTAssertFalse(bar.fallbackIndicator.isHidden, "Compact bar must show fallback indicator")
        XCTAssertEqual(bar.fallbackIndicator.toolTip, expectedTooltip)
        XCTAssertTrue(bar.fallbackLabel.isHidden, "Compact bar uses compact indicator instead of full label")
        XCTAssertFalse(bar.recoveryButton.isHidden)
        XCTAssertEqual(bar.recoveryButton.toolTip, loc.s("voice.hud.voicePreferences"))
        XCTAssertEqual(bar.recoveryButton.accessibilityLabel(), loc.s("voice.hud.voicePreferences"))
        XCTAssertTrue(bar.keyLoopControls.contains(where: { $0 === bar.recoveryButton }))

        // Compact bar must fit within PalettePreviewPaneView's 212pt content width without overflow.
        let fittingWidth = bar.fittingSize.width
        XCTAssertLessThanOrEqual(
            fittingWidth,
            InlineSearchPanel.previewPaneWidth - 28,
            "Compact fallback bar must fit within PalettePreviewPaneView without horizontal overflow"
        )

        bar.recoveryButton.performClick(nil)
        XCTAssertEqual(openedDestinations, [.voicePreferences])
        pane.stopSpeechPlayback()
    }

    func testInlineErrorRecoveryButtonTimingScalingFocusRetentionAndKeyLoop() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let suiteName = "InlineSpeechPlaybackTests.Timing.\(UUID().uuidString)"
        let originalDefaults = AccessibilityDisplayPreferences.defaults
        guard let testDefaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Expected isolated UserDefaults suite")
        }
        AccessibilityDisplayPreferences.defaults = testDefaults
        defer {
            AccessibilityDisplayPreferences.defaults.removePersistentDomain(forName: suiteName)
            AccessibilityDisplayPreferences.defaults = originalDefaults
            VoiceHUDPresentationTiming.resetToDefaults()
        }

        let backend = InlineSpeechTestBackend()
        let controller = makeSpeechController(backend: backend)
        let bar = InlineSpeechControlBar(compact: false, loc: loc, speechController: controller)
        let window = makeVisibleWindow(hosting: bar)
        defer { window.orderOut(nil) }

        // 1. Canonical timing uses VoiceHUDPresentationTiming * AccessibilityDisplayPreferences.messageDuration.multiplier.
        AccessibilityDisplayPreferences.messageDuration = .standard
        XCTAssertEqual(
            bar.resolvedErrorAutoClearDuration(isRecoverable: true),
            VoiceHUDPresentationTiming.errorHoldDuration(isRecoverable: true),
            accuracy: 0.001
        )
        XCTAssertEqual(
            bar.resolvedErrorAutoClearDuration(isRecoverable: false),
            VoiceHUDPresentationTiming.errorHoldDuration(isRecoverable: false),
            accuracy: 0.001
        )

        AccessibilityDisplayPreferences.messageDuration = .longest
        XCTAssertEqual(
            bar.resolvedErrorAutoClearDuration(isRecoverable: true),
            VoiceHUDPresentationTiming.errorHoldDuration(isRecoverable: true)
                * AccessibilityDisplayPreferences.messageDuration.multiplier,
            accuracy: 0.001
        )
        AccessibilityDisplayPreferences.messageDuration = .standard

        // 2. Dispatching VoiceSetupDestination on click works for every destination kind.
        var opened: [VoiceSetupDestination] = []
        bar.openSetupDestination = { opened.append($0) }

        bar.showError(message: "Accessibility needed", recoveryDestination: .systemSettings(.accessibility))
        XCTAssertFalse(bar.recoveryButton.isHidden)
        XCTAssertTrue(bar.keyLoopControls.contains(where: { $0 === bar.recoveryButton }))
        bar.recoveryButton.performClick(nil)
        XCTAssertEqual(opened, [.systemSettings(.accessibility)])

        // 3. Non-recoverable errors hide recoveryButton and exclude it from keyLoopControls.
        bar.showError(message: "Non-recoverable", recoveryDestination: nil)
        XCTAssertTrue(bar.recoveryButton.isHidden)
        XCTAssertFalse(bar.keyLoopControls.contains(where: { $0 === bar.recoveryButton }))

        // 4. Focusing recoveryButton holds the error open past the auto-clear interval, then clears once focus leaves.
        VoiceHUDPresentationTiming.recoverableErrorHoldDuration = 0.05
        bar.showError(message: "Check Sound settings", recoveryDestination: .soundSettings)
        XCTAssertTrue(window.makeFirstResponder(bar.recoveryButton))

        let holdDeadline = Date().addingTimeInterval(0.12)
        while Date() < holdDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNotNil(bar.errorMessage, "Error must remain visible while recoveryButton holds keyboard focus")

        _ = window.makeFirstResponder(nil)
        waitForCondition { bar.errorMessage == nil }
        XCTAssertTrue(bar.recoveryButton.isHidden)
    }

    func testAIPreviewPanelRecalculatesFittingHeightAndKeyLoopForInlineFallbackAndRecovery() throws {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let backend = InlineSpeechTestBackend()
        let controller = makeSpeechController(backend: backend)

        AIPreviewPanel.present(
            input: "hello devtype world",
            kind: .removeMarkdown,
            sourceApp: nil,
            modelAvailable: false,
            loc: loc,
            onReplace: { _, _ in },
            speechController: controller
        )
        defer { AIPreviewPanel.close() }

        waitForCondition { AIPreviewPanel.activeSpeechControlBar?.isHidden == false }
        let bar = try XCTUnwrap(AIPreviewPanel.activeSpeechControlBar)
        let focusManager = try XCTUnwrap(AIPreviewPanel.activeFocusManagerForTesting)
        let panel = try XCTUnwrap(bar.window as? FormKeyablePanel)

        let baselineBarHeight = bar.fittingSize.height
        let baselinePanelHeight = panel.frame.height

        bar.showError(
            message: loc.s(SpeechSynthesisFailure.outputDeviceUnavailable.localizationKey),
            recoveryDestination: .soundSettings,
            isEnabled: true
        )
        flushMainQueue()

        let expandedBarHeight = bar.fittingSize.height
        XCTAssertGreaterThan(
            expandedBarHeight,
            baselineBarHeight,
            "Regular inline bar must expand vertically to host the recovery button row without clipping"
        )
        XCTAssertGreaterThanOrEqual(
            panel.frame.height,
            baselinePanelHeight,
            "AIPreviewPanel must recalculate compact fitting height when inline recovery row appears"
        )
        XCTAssertTrue(
            bar.keyLoopControls.contains(where: { $0 === bar.recoveryButton })
        )
        XCTAssertTrue(
            focusManager.activeViews.contains(where: { $0 === bar.recoveryButton }),
            "AIPreviewPanel key-view loop must include recoveryButton when visible"
        )
    }
}
