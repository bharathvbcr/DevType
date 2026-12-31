import AppKit
import CoreAudio
import SourceTreeTestSupport
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

private final class AppTestSpeechBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    private let lock = UnfairLock()
    private var handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?
    private var lastGeneration: SessionGeneration?
    private var generationSequences: [SessionGeneration: UInt64] = [:]
    private var speakCountStorage = 0
    private var pauseCountStorage = 0
    private var resumeCountStorage = 0
    private var stopCountStorage = 0
    private var speakShouldSucceedStorage = true
    private var autoEmitPauseResumeCallbacksStorage = true

    var speakCount: Int { lock.withLock { speakCountStorage } }
    var pauseCount: Int { lock.withLock { pauseCountStorage } }
    var resumeCount: Int { lock.withLock { resumeCountStorage } }
    var stopCount: Int { lock.withLock { stopCountStorage } }
    var speakShouldSucceed: Bool {
        get { lock.withLock { speakShouldSucceedStorage } }
        set { lock.withLock { speakShouldSucceedStorage = newValue } }
    }

    var autoEmitPauseResumeCallbacks: Bool {
        get { lock.withLock { autoEmitPauseResumeCallbacksStorage } }
        set { lock.withLock { autoEmitPauseResumeCallbacksStorage = newValue } }
    }

    func setEventHandler(_ handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    func availableVoices() -> [SynthesisVoiceCandidate] {
        [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US"
            )
        ]
    }

    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        return lock.withLock {
            speakCountStorage += 1
            lastGeneration = generation
            if generationSequences[generation] == nil {
                generationSequences[generation] = 0
            }
            return speakShouldSucceedStorage
        }
    }

    func pause() -> Bool {
        let genToEmit: SessionGeneration? = lock.withLock {
            pauseCountStorage += 1
            return autoEmitPauseResumeCallbacksStorage ? lastGeneration : nil
        }
        if let genToEmit {
            emit(.didPause, generation: genToEmit)
        }
        return true
    }

    func resume() -> Bool {
        let genToEmit: SessionGeneration? = lock.withLock {
            resumeCountStorage += 1
            return autoEmitPauseResumeCallbacksStorage ? lastGeneration : nil
        }
        if let genToEmit {
            emit(.didContinue, generation: genToEmit)
        }
        return true
    }

    @discardableResult
    func stopImmediately() -> Bool {
        lock.withLock { stopCountStorage += 1 }
        return true
    }

    func emit(
        _ event: SpeechSynthesisDelegateEvent,
        generation: SessionGeneration,
        sequence: UInt64? = nil
    ) {
        let resolved: (UInt64, (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) = lock.withLock {
            let nextSeq: UInt64
            if let sequence {
                nextSeq = sequence
                if sequence > (generationSequences[generation] ?? 0) {
                    generationSequences[generation] = sequence
                }
            } else {
                nextSeq = (generationSequences[generation] ?? 0) &+ 1
                generationSequences[generation] = nextSeq
            }
            return (nextSeq, handler)
        }
        resolved.1?(generation, resolved.0, event)
    }
}

private final class WeakDictationControllerBox: @unchecked Sendable {
    weak var controller: VoiceDictationController?
}

private final class LockedSpeechCounter: @unchecked Sendable {
    private let lock = UnfairLock()
    private var storage = 0

    func increment() {
        lock.withLock { storage += 1 }
    }

    var value: Int {
        lock.withLock { storage }
    }
}

private final class LockedSpeechValues<Element: Sendable>: @unchecked Sendable {
    private let lock = UnfairLock()
    private var storage: [Element] = []

    func append(_ element: Element) {
        lock.withLock { storage.append(element) }
    }

    var values: [Element] {
        lock.withLock { storage }
    }
}

@MainActor
final class VoiceSpeechControllerTests: XCTestCase {
    /// Suspends the test so queued main-queue and main-actor work can run. A nested
    /// `RunLoop.main.run(until:)` inside an async `@MainActor` test drains neither, so
    /// observer callbacks and HUD updates hopped to the main thread never land during it.
    private func yieldMainActor(for seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func descendants(of view: NSView) -> [NSView] {
        var result: [NSView] = [view]
        for subview in view.subviews {
            result.append(contentsOf: descendants(of: subview))
        }
        return result
    }

    private final class StaticOutputInspector: OutputDeviceInspecting, @unchecked Sendable {
        func defaultOutputDevice() -> AudioObjectID? { 10 }
        func transportType(of device: AudioObjectID) -> UInt32? {
            _ = device
            return kAudioDeviceTransportTypeBuiltIn
        }

        func currentOutputRoute() -> AudioDeviceRoute {
            AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        }

        func startObservingDefaultOutputChanges(_ onChange: @escaping @Sendable (AudioDeviceRoute) -> Void) {
            _ = onChange
        }

        func stopObservingDefaultOutputChanges() {}
    }

    private final class MutableOutputInspector: OutputDeviceInspecting, @unchecked Sendable {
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

    private struct NoOpCuePlayer: VoiceSoundCuePlaying {
        func play(_ cue: VoiceSoundCue) async {
            _ = cue
        }
    }

    private func makeArbitrator(
        outputInspector: any OutputDeviceInspecting = StaticOutputInspector()
    ) -> VoiceAudioArbitrator {
        VoiceAudioArbitrator(
            outputInspector: outputInspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: NoOpCuePlayer(),
            startCueSettlingNanoseconds: 0
        )
    }

    func testStartingDictationHandoffStopsActiveSpeechSynthesis() async {
        _ = NSApplication.shared
        let arbitrator = makeArbitrator()
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        let dictationController = VoiceDictationController(audioArbitrator: arbitrator)

        let speakTask = speechController.speak("Reading snippet aloud")
        await speakTask.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(speechController.isSpeaking)
        let activeState = await coordinator.currentState
        XCTAssertTrue(activeState.isActive)
        let leaseActiveBefore = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(leaseActiveBefore)

        // Arbitrator-driven dictation preemption must stop active speech before opening the microphone.
        await dictationController.preemptActiveSpeechForDictation()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(speechController.isSpeaking)
        let stoppedState = await coordinator.currentState
        XCTAssertEqual(stoppedState, .idle)
        let leaseActiveAfter = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseActiveAfter)
        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertFalse(hud.isVisible, "HUD must dismiss cleanly after dictation preemption stops playback")
    }

    func testVoiceSpeechControllerAndPreviewServiceAcquireLeaseAndPreemptForDictation() async throws {
        _ = NSApplication.shared
        let arbitrator = makeArbitrator()
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        // `SpeechPlaybackController` was retired by #150; the Command Palette, Snippet Editor and
        // Speak Selection surfaces now speak through `VoiceSpeechController` directly.
        let playbackController = VoiceSpeechController(coordinator: coordinator, hudProvider: { hud })
        let previewService = AVSpeechOutputService(
            coordinator: coordinator,
            availableVoicesProvider: {
                [
                    SynthesisVoiceCandidate(
                        identifier: "com.apple.voice.compact.en-US.Samantha",
                        name: "Samantha",
                        language: "en-US"
                    )
                ]
            }
        )
        let dictationController = VoiceDictationController(audioArbitrator: arbitrator)

        // 1. VoiceSpeechController (Command Palette, Snippet Editor, Speak Selection hotkey)
        _ = playbackController.speak("Snippet audition via unified coordinator")
        let deadline1 = Date().addingTimeInterval(10)
        while backend.speakCount < 1 && Date() < deadline1 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(backend.speakCount, 1)
        XCTAssertTrue(playbackController.isSpeaking)
        let leaseActive1 = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(leaseActive1)

        await dictationController.preemptActiveSpeechForDictation()
        let stopDeadline1 = Date().addingTimeInterval(10)
        while playbackController.isSpeaking && Date() < stopDeadline1 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(playbackController.isSpeaking)
        let leaseAfter1 = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseAfter1)

        // 2. AVSpeechOutputService (Voice Preferences preview)
        XCTAssertTrue(previewService.speak("Preferences voice sample", configuration: .defaults))
        let deadline2 = Date().addingTimeInterval(10)
        while backend.speakCount < 2 && Date() < deadline2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(backend.speakCount, 2)
        let leaseActive2 = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(leaseActive2)

        await dictationController.preemptActiveSpeechForDictation()
        let stopDeadline2 = Date().addingTimeInterval(10)
        while previewService.isSpeaking && Date() < stopDeadline2 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(previewService.isSpeaking)
        let leaseAfter2 = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseAfter2)
    }

    func testAllDictationEntryPointsPreemptViaArbitratorAndLegacySynthesizerIsRetired() throws {
        // #142 and #150 merged: every entry point awaits `performSpeechHandoff()` before starting
        // dictation (#150), and the handoff preempts the arbitrator's output lease first (#142).
        let dictationSource = try SourceTree.text("Sources/DevTypeAppCore/VoiceDictationController.swift")
        let preemptBody = try SourceTree.functionBody("func preemptActiveSpeechForDictation(", in: dictationSource)
        XCTAssertTrue(
            preemptBody.contains("speechOutputCoordinator.preemptForDictation()"),
            "Dictation must preempt all active speech engines via SpeechOutputCoordinator"
        )
        XCTAssertTrue(
            preemptBody.contains("audioArbitrator.preemptActiveOutput("),
            "Dictation must preempt active speech via VoiceAudioArbitrator"
        )
        let handoffBody = try SourceTree.functionBody("func performSpeechHandoff(", in: dictationSource)
        let preempt = try XCTUnwrap(
            handoffBody.range(of: "await preemptActiveSpeechForDictation()"),
            "performSpeechHandoff must preempt the arbitrator output lease"
        )
        let controllerStop = try XCTUnwrap(
            handoffBody.range(of: "await speechHandoff()"),
            "performSpeechHandoff must still stop VoiceSpeechController-owned speech"
        )
        XCTAssertLessThan(preempt.lowerBound, controllerStop.lowerBound)
        // #212 unified the three entry points behind beginDictationAttempt; the handoff must be
        // awaited there, before startDictation, and every entry point must route through it.
        let beginBody = try SourceTree.functionBody("private func beginDictationAttempt(", in: dictationSource)
        let awaitedHandoff = try XCTUnwrap(
            beginBody.range(of: "await self.performSpeechHandoff()"),
            "beginDictationAttempt must preempt active speech before starting dictation"
        )
        let start = try XCTUnwrap(beginBody.range(of: "self.startDictation("))
        XCTAssertLessThan(awaitedHandoff.lowerBound, start.lowerBound)
        let ifIdleBody = try SourceTree.functionBody("private func beginDictationIfIdle(", in: dictationSource)
        XCTAssertTrue(ifIdleBody.contains("beginDictationAttempt("))
        for (signature, route) in [
            ("public func toggleDictation(", "beginDictationAttempt("),
            ("public func startHoldDictation(", "beginDictationIfIdle("),
            ("public func startHandsFreeDictation(", "beginDictationIfIdle(")
        ] {
            let body = try SourceTree.functionBody(signature, in: dictationSource)
            XCTAssertTrue(
                body.contains(route),
                "\(signature) must start through the shared handoff-awaiting path"
            )
            XCTAssertFalse(body.contains("startDictation("), "\(signature) must not bypass the handoff")
            XCTAssertFalse(
                body.contains("cancelActiveSynthesis("),
                "\(signature) must rely on unified performSpeechHandoff() instead of separate synthesis cancel calls"
            )
        }

        XCTAssertThrowsError(
            try SourceTree.text("Sources/DevTypeAppCore/SpeechPlaybackController.swift"),
            "SpeechPlaybackController (and its NSSpeechSynthesizer) must stay retired"
        )

        let previewSource = try SourceTree.text("Sources/ExpanderEngine/Voice/SpeechOutputService.swift")
        XCTAssertFalse(
            previewSource.contains("AVSpeechSynthesizer("),
            "AVSpeechOutputService must retire its separate AVSpeechSynthesizer instance"
        )
    }

    func testVoiceHUDPanelUpdatesWithSpeakingProgressAndDismissesOnCompletion() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let text = "Hello offline speech"
        let speakTask = speechController.speak(text)
        await speakTask.value
        let gen = await coordinator.currentGeneration
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 7), generation: gen)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(hud.isVisible)
        let loc = LocalizationManager.shared
        XCTAssertEqual(hud.accessibilityLabel(), loc.s("voice.hud.status.speaking"))
        XCTAssertEqual(hud.accessibilityValue() as? String, text)

        let buttons = descendants(of: hud.contentView!).compactMap { $0 as? NSButton }
        let cancelBtn = buttons.first { $0.action == NSSelectorFromString("cancelRecording") }
        XCTAssertEqual(cancelBtn?.toolTip, loc.s("voice.hud.stopSpeaking"))

        // Completion dismisses the HUD cleanly.
        await coordinator.handleDelegateEvent(.didFinish, generation: gen)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(hud.isVisible, "HUD must dismiss cleanly when speech playback completes")
    }

    func testVoiceHUDPanelCancelButtonStopsActiveSpeechAndDismisses() async throws {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let speakTask = speechController.speak("Cancel me right away")
        await speakTask.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(hud.isVisible)

        let cancelBtn = try XCTUnwrap(
            descendants(of: try XCTUnwrap(hud.contentView))
                .compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString("cancelRecording") }
        )
        cancelBtn.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertFalse(hud.isVisible)
        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(backend.stopCount, 1)
    }

    func testCancelActiveSpeechIfNeededReturnsFalseWhenIdle() {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(speechController.cancelActiveSpeechIfNeeded())
        XCTAssertEqual(backend.stopCount, 0)
        XCTAssertFalse(hud.isVisible)
    }

    func testCancelActiveSpeechIfNeededStopsActiveSpeechDismissesHUDAndPassesSecondEscapeThrough() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let speakTask = speechController.speak("Cancel via Escape")
        await speakTask.value
        await yieldMainActor(for: 0.05)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)

        XCTAssertTrue(
            speechController.cancelActiveSpeechIfNeeded(),
            "First bare Escape while speaking must stop playback and consume the key"
        )
        XCTAssertFalse(
            speechController.isSpeaking,
            "Active playback state must clear synchronously so a rapid second Escape is not swallowed"
        )
        XCTAssertFalse(
            speechController.cancelActiveSpeechIfNeeded(),
            "Rapid second Escape must pass through once cancellation is already in flight"
        )

        await yieldMainActor(for: 0.1)

        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertFalse(hud.isVisible, "HUD must dismiss cleanly after Escape stops playback")
    }

    func testCancelActiveSpeechIfNeededTellsStateObserversPlaybackEnded() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let speechController = VoiceSpeechController(coordinator: coordinator, hudProvider: { nil })
        var observedStates: [SpeechPlaybackState] = []
        let token = speechController.addStateObserver { observedStates.append($0) }
        defer { speechController.removeStateObserver(token) }

        await speechController.speak("Cancel via Escape").value
        await yieldMainActor(for: 0.05)
        XCTAssertEqual(observedStates, [.speaking])

        XCTAssertTrue(speechController.cancelActiveSpeechIfNeeded())
        await yieldMainActor(for: 0.1)
        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(
            observedStates,
            [.speaking, .idle],
            "Escape-cancelled speech must clear the menu-bar speaking status like any other stop"
        )
    }

    func testCancelActiveSpeechIfNeededCancelsPendingPlaybackBeforeStartupCompletes() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        var observedStates: [SpeechPlaybackState] = []
        let token = speechController.addStateObserver { observedStates.append($0) }
        defer { speechController.removeStateObserver(token) }

        let handle = speechController.startPlayback("Cancel while pending")
        XCTAssertEqual(handle.state, .pending)
        XCTAssertFalse(speechController.isSpeaking)

        XCTAssertTrue(
            speechController.cancelActiveSpeechIfNeeded(),
            "Escape during pending playback startup must cancel the pending handle and consume the key"
        )
        XCTAssertEqual(handle.state, .finished)
        XCTAssertFalse(
            speechController.cancelActiveSpeechIfNeeded(),
            "Rapid second Escape after pending cancellation must pass through"
        )

        await handle.startupTask.value
        await yieldMainActor(for: 0.1)

        XCTAssertFalse(speechController.isSpeaking)
        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(backend.speakCount, 0)
        XCTAssertTrue(
            observedStates.isEmpty,
            "Pending-only cancellation must not emit duplicate .idle notifications"
        )
        XCTAssertFalse(hud.isVisible)
    }

    func testCancelActiveSpeechIfNeededPreservesUnrelatedHUDDuringSuppressedPlayback() async {
        _ = NSApplication.shared
        DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController")
        defer { DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController") }

        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        // Show an unrelated VoiceHUDPanel state before starting HUD-suppressed speech playback.
        hud.updateState(.transcribing(modelName: "Whisper"))
        XCTAssertTrue(hud.isVisible)

        let handle = speechController.startPlayback("Preferences preview sample", suppressHUD: true)
        await handle.startupTask.value
        await yieldMainActor(for: 0.05)

        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)

        XCTAssertTrue(speechController.cancelActiveSpeechIfNeeded())
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertEqual(handle.state, .finished)

        await yieldMainActor(for: 0.1)

        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertFalse(
            DevTypeAccessibility.isSpeechPlaybackActive,
            "Escape-cancelled HUD-suppressed playback must still clear VoiceOver suppression"
        )
        XCTAssertTrue(
            hud.isVisible,
            "Cancelling suppressHUD playback via Escape must not hide an unrelated visible VoiceHUDPanel"
        )
    }

    func testCancelActiveSpeechIfNeededThenImmediateSpeakDoesNotStopNewUtterance() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let firstHandle = speechController.startPlayback("First Escape utterance")
        await firstHandle.startupTask.value
        await yieldMainActor(for: 0.05)
        XCTAssertEqual(firstHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)

        XCTAssertTrue(speechController.cancelActiveSpeechIfNeeded())
        XCTAssertFalse(speechController.isSpeaking)

        // Immediately start a new utterance before Escape's async stop task runs.
        let secondHandle = speechController.startPlayback("Second Escape utterance")
        await secondHandle.startupTask.value
        await yieldMainActor(for: 0.1)

        XCTAssertEqual(firstHandle.state, .finished)
        XCTAssertEqual(secondHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertEqual(speechController.playbackState, .speaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.accessibilityValue() as? String, "Second Escape utterance")
        let coordState = await coordinator.currentState
        XCTAssertTrue(coordState.isActive)
        XCTAssertEqual(backend.speakCount, 2)

        await speechController.stopForDictationHandoff()
    }

    func testSecretSnippetRefusalShowsErrorNoticeWithoutInvokingSynthesizer() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let secretSnippet = SnippetModel(
            title: "API Secret",
            triggerKeyword: ";sec",
            replacementText: "never-spoken",
            isSecret: true
        )
        let task = speechController.speak(snippet: secretSnippet)
        await task.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(backend.speakCount, 0)
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertEqual(
            hud.accessibilityValue() as? String,
            LocalizationManager.shared.s("voice.error.synthesisSecretRefused")
        )
    }

    func testSpeechPlaybackControllingObserversReceiveMainThreadStateTransitions() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        let playback: SpeechPlaybackControlling = speechController

        var observedStates: [SpeechPlaybackState] = []
        var allOnMainThread = true
        let token = playback.addStateObserver { state in
            allOnMainThread = allOnMainThread && Thread.isMainThread
            observedStates.append(state)
        }

        playback.speak("Speak through protocol conformance")
        await yieldMainActor(for: 0.08)
        XCTAssertTrue(playback.isSpeaking)
        XCTAssertEqual(playback.playbackState, .speaking)
        XCTAssertEqual(observedStates, [.speaking])

        let gen = await coordinator.currentGeneration
        await coordinator.handleDelegateEvent(.didFinish, generation: gen)
        await yieldMainActor(for: 0.08)

        XCTAssertFalse(playback.isSpeaking)
        XCTAssertEqual(playback.playbackState, .idle)
        XCTAssertEqual(observedStates, [.speaking, .idle])
        XCTAssertTrue(allOnMainThread)

        playback.removeStateObserver(token)
        playback.speak("After removing observer")
        await yieldMainActor(for: 0.08)
        XCTAssertEqual(observedStates, [.speaking, .idle])

        await speechController.stopForDictationHandoff()
    }

    func testPreviewSynthesizerSuppressesHUDAndStopsActiveLiveSpeech() async {
        _ = NSApplication.shared
        let appleVoice = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US"
        )
        let thirdPartyVoice = SynthesisVoiceCandidate(
            identifier: "com.thirdparty.voice.Remote",
            name: "Remote",
            language: "en-US",
            isThirdPartyAudioUnitExtension: true
        )
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let liveTask = speechController.speak("Live speech showing HUD")
        await liveTask.value
        await yieldMainActor(for: 0.05)
        XCTAssertTrue(hud.isVisible)

        let preview = speechController.makePreviewSynthesizer(
            availableVoicesProvider: { [appleVoice, thirdPartyVoice] }
        )
        XCTAssertEqual(preview.availableVoices().map(\.identifier), [appleVoice.identifier])

        let started = preview.speak(
            "Preferences preview sample",
            configuration: SpeechOutputConfiguration(voiceIdentifier: appleVoice.identifier)
        )
        XCTAssertTrue(started)
        await yieldMainActor(for: 0.08)

        XCTAssertFalse(hud.isVisible, "Preferences preview must suppress VoiceHUDPanel and hide any prior live HUD")
        XCTAssertEqual(backend.stopCount, 1, "Preview must stop active live speech on the shared coordinator")
        XCTAssertEqual(backend.speakCount, 2)

        preview.stop()
        await yieldMainActor(for: 0.08)
        XCTAssertFalse(preview.isSpeaking)
        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
    }

    func testHoldAndHandsFreeDictationInvokeSpeechHandoff() async {
        _ = NSApplication.shared
        defer { EventTapEngine.shared.setVoiceSessionActive(false) }

        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        // Hold dictation trigger must stop active speech via handoff.
        let holdBox = WeakDictationControllerBox()
        let holdExpectation = expectation(description: "hold dictation runs speech handoff")
        let holdDictation = VoiceDictationController(speechHandoff: {
            await speechController.stopForDictationHandoff()
            holdBox.controller?.cancelDictation()
            holdExpectation.fulfill()
        })
        holdBox.controller = holdDictation

        let firstSpeak = speechController.speak("Speaking before hold dictation")
        await firstSpeak.value
        XCTAssertTrue(speechController.isSpeaking)

        holdDictation.startHoldDictation()
        await fulfillment(of: [holdExpectation], timeout: 10)
        XCTAssertFalse(speechController.isSpeaking)
        let holdState = await coordinator.currentState
        XCTAssertEqual(holdState, .idle)

        // Hands-free dictation trigger must stop active speech via handoff.
        let handsFreeBox = WeakDictationControllerBox()
        let handsFreeExpectation = expectation(description: "hands-free dictation runs speech handoff")
        let handsFreeDictation = VoiceDictationController(speechHandoff: {
            await speechController.stopForDictationHandoff()
            handsFreeBox.controller?.cancelDictation()
            handsFreeExpectation.fulfill()
        })
        handsFreeBox.controller = handsFreeDictation

        let secondSpeak = speechController.speak("Speaking before hands-free dictation")
        await secondSpeak.value
        XCTAssertTrue(speechController.isSpeaking)

        handsFreeDictation.startHandsFreeDictation()
        await fulfillment(of: [handsFreeExpectation], timeout: 10)
        XCTAssertFalse(speechController.isSpeaking)
        let handsFreeState = await coordinator.currentState
        XCTAssertEqual(handsFreeState, .idle)
    }

    func testStopForTerminationStopsActiveSpeechAndHidesHUDWithoutDeadlockingMainThread() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let speakTask = speechController.speak("Stopping on quit")
        await speakTask.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)

        let completed = speechController.stopForTermination(timeout: DurableVoiceCapture.drainJoinTimeout)
        XCTAssertTrue(completed, "Termination speech stop must finish without deadlocking the main thread.")
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(hud.isVisible, "HUD must hide synchronously on the main actor during termination.")
        XCTAssertEqual(backend.stopCount, 1)

        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
    }

    func testStopForTerminationWaitsForCoordinatorAndRespectsTimeout() {
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { nil }
        )
        let stopCalls = LockedSpeechCounter()

        let completed = speechController.stopForTermination(timeout: 1.0) {
            stopCalls.increment()
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(stopCalls.value, 1)

        let timedOutResult = speechController.stopForTermination(timeout: 0.05) {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTAssertFalse(
            timedOutResult,
            "Termination speech stop must remain bounded instead of hanging indefinitely."
        )
    }

    func testStopForTerminationNotifiesObserversAndClearsAccessibilityPlayback() async {
        _ = NSApplication.shared
        let coordinator = SpeechSynthesisCoordinator(
            backend: AppTestSpeechBackend(),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let speechController = VoiceSpeechController(coordinator: coordinator, hudProvider: { nil })
        var observedStates: [SpeechPlaybackState] = []
        let token = speechController.addStateObserver { observedStates.append($0) }
        defer {
            speechController.removeStateObserver(token)
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController")
        }

        await speechController.speak("Reading when the app quits").value
        await yieldMainActor(for: 0.05)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertEqual(observedStates, [.speaking])
        DevTypeAccessibility.setSpeechPlaybackActive(true, source: "voiceSpeechController")

        XCTAssertTrue(speechController.stopForTermination(timeout: 1.0) {})

        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertEqual(observedStates, [.speaking, .idle], "Quitting must clear the menu-bar speaking status")
        XCTAssertFalse(
            DevTypeAccessibility.isSpeechPlaybackActive,
            "Quitting mid-speech must not leave VoiceOver announcements suppressed"
        )
    }

    func testHUDSuppressedPreviewStillMarksSpeechPlaybackActiveForVoiceOver() async {
        _ = NSApplication.shared
        let coordinator = SpeechSynthesisCoordinator(
            backend: AppTestSpeechBackend(),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let speechController = VoiceSpeechController(coordinator: coordinator, hudProvider: { nil })
        DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController")
        defer { DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController") }

        await speechController.speak("Preferences preview sample", suppressHUD: true).value
        let generation = await coordinator.currentGeneration
        await coordinator.handleDelegateEvent(.didStart, generation: generation)
        await yieldMainActor(for: 0.05)
        XCTAssertTrue(
            DevTypeAccessibility.isSpeechPlaybackActive,
            "VoiceOver announcements must not talk over a preview just because its HUD is hidden"
        )

        await coordinator.handleDelegateEvent(.didFinish, generation: generation)
        await yieldMainActor(for: 0.05)
        XCTAssertFalse(DevTypeAccessibility.isSpeechPlaybackActive)
    }

    func testSpeakSelectionIsEnforcedByTheCoordinatorEvenWithoutACallerCheck() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let speechController = VoiceSpeechController(coordinator: coordinator, hudProvider: { nil })

        let concealed = SelectionReader.Result(
            text: "password-from-a-vault",
            bundleID: "com.example.vault",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.concealed]
        )
        await speechController.speak(selection: concealed).value
        XCTAssertEqual(backend.speakCount, 0, "A concealed selection must never reach the synthesizer")
        XCTAssertFalse(speechController.isSpeaking)

        let allowed = SelectionReader.Result(
            text: "Plain selected text",
            bundleID: "com.example.editor",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.transient]
        )
        await speechController.speak(selection: allowed).value
        XCTAssertEqual(backend.speakCount, 1)
        XCTAssertTrue(speechController.isSpeaking)
        await coordinator.stop()
    }

    func testSystemLifecycleObserverStopsActiveVoiceSpeechOnSleepAndLock() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let observer = VoiceSystemLifecycleObserver(
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter
        ) {
            speechController.stop()
        }
        defer { observer.invalidate() }

        let sleepSpeakTask = speechController.speak("Reading before sleep")
        await sleepSpeakTask.value
        await yieldMainActor(for: 0.05)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)

        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        await yieldMainActor(for: 0.1)

        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(backend.stopCount, 1)
        let stateAfterSleep = await coordinator.currentState
        XCTAssertEqual(stateAfterSleep, .idle)

        let lockSpeakTask = speechController.speak("Reading before lock")
        await lockSpeakTask.value
        await yieldMainActor(for: 0.05)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)

        distributedCenter.post(name: VoiceSystemLifecycleObserver.screenIsLockedNotification, object: nil)
        await yieldMainActor(for: 0.1)

        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(backend.stopCount, 2)
        let stateAfterLock = await coordinator.currentState
        XCTAssertEqual(stateAfterLock, .idle)
    }

    func testPreviewSynthesizerRanksVoicesByQualityAndKeepsTheirTier() {
        let standard = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            quality: 1
        )
        let enhanced = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.enhanced.en-US.Zoe",
            name: "Zoe",
            language: "en-US",
            quality: 2
        )
        let premium = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.premium.en-US.Ava",
            name: "Ava",
            language: "en-US",
            quality: 3
        )
        let thirdParty = SynthesisVoiceCandidate(
            identifier: "com.example.voice.Alice",
            name: "Alice",
            language: "en-US",
            quality: 3
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: AppTestSpeechBackend(),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let speechController = VoiceSpeechController(coordinator: coordinator, hudProvider: { nil })
        let preview = speechController.makePreviewSynthesizer(
            availableVoicesProvider: { [standard, thirdParty, enhanced, premium] }
        )

        let voices = preview.availableVoices()
        XCTAssertEqual(voices.map(\.identifier), [premium.identifier, enhanced.identifier, standard.identifier])
        XCTAssertEqual(voices.map(\.qualityTier), [.premium, .enhanced, .standard])
    }

    func testSharedControllerDrivesTheSharedCoordinatorSoPreviewAndLiveSpeechCannotOverlap() {
        XCTAssertTrue(
            VoiceSpeechController.shared.coordinatorForTesting === SpeechSynthesisCoordinator.shared,
            "Live speech and AVSpeechOutputService previews must share one coordinator, or a preview cannot stop live speech"
        )
    }

    func testVoiceSpeechControllerPauseResumeToggleAndHUDControls() async {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        var announcements: [String] = []
        let hud = VoiceHUDPanel(announcer: { message, _ in
            announcements.append(message)
        })
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        var observedStates: [SpeechPlaybackState] = []
        let token = speechController.addStateObserver { observedStates.append($0) }
        defer { speechController.removeStateObserver(token) }

        let speakTask = speechController.speak("Long passage for pause and resume verification")
        await speakTask.value
        await yieldMainActor(for: 0.1)

        XCTAssertTrue(hud.isVisible)
        XCTAssertFalse(hud.canBecomeKey, "Voice HUD must remain non-activating during speech playback")
        XCTAssertFalse(hud.canBecomeMain, "Voice HUD must remain non-activating during speech playback")
        XCTAssertEqual(speechController.playbackState, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertFalse(speechController.isPaused)
        XCTAssertEqual(observedStates, [.speaking])

        let pauseBtn = hud.pauseButtonForTesting
        XCTAssertFalse(pauseBtn.isHidden, "Pause button must be visible while speaking")
        XCTAssertEqual(pauseBtn.toolTip, loc.s("voice.hud.pauseSpeaking"))
        XCTAssertEqual(pauseBtn.accessibilityLabel(), loc.s("voice.hud.pauseSpeaking"))
        XCTAssertTrue(announcements.contains(loc.s("voice.hud.status.speaking")))

        // Click pause button -> pauses playback without dismissing HUD.
        pauseBtn.performClick(nil)
        await yieldMainActor(for: 0.1)

        XCTAssertEqual(backend.pauseCount, 1)
        XCTAssertEqual(speechController.playbackState, .paused)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(speechController.isPaused)
        XCTAssertEqual(observedStates, [.speaking, .paused])
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.accessibilityLabel(), loc.s("voice.hud.status.paused"))
        XCTAssertEqual(pauseBtn.toolTip, loc.s("voice.hud.resumeSpeaking"))
        XCTAssertEqual(pauseBtn.accessibilityLabel(), loc.s("voice.hud.resumeSpeaking"))
        XCTAssertTrue(announcements.contains(loc.s("voice.hud.status.paused")))

        // Click pause button again -> resumes playback.
        pauseBtn.performClick(nil)
        await yieldMainActor(for: 0.1)

        XCTAssertEqual(backend.resumeCount, 1)
        XCTAssertEqual(speechController.playbackState, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertFalse(speechController.isPaused)
        XCTAssertEqual(observedStates, [.speaking, .paused, .speaking])
        XCTAssertEqual(hud.accessibilityLabel(), loc.s("voice.hud.status.speaking"))
        XCTAssertEqual(pauseBtn.toolTip, loc.s("voice.hud.pauseSpeaking"))
        XCTAssertEqual(pauseBtn.accessibilityLabel(), loc.s("voice.hud.pauseSpeaking"))
        XCTAssertEqual(announcements.last, loc.s("voice.hud.status.speaking"))

        // Stopping clears pause state and hides both HUD and pause button.
        speechController.stop()
        await yieldMainActor(for: 0.1)

        XCTAssertFalse(hud.isVisible)
        XCTAssertTrue(pauseBtn.isHidden)
        XCTAssertEqual(speechController.playbackState, .idle)
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(speechController.isPaused)
        XCTAssertEqual(observedStates, [.speaking, .paused, .speaking, .idle])
        XCTAssertEqual(backend.stopCount, 1)
    }

    func testOutputDeviceDisconnectShowsHUDErrorAnnouncesHighPriorityAndPublishesActivitySignal() async throws {
        _ = NSApplication.shared
        let savedLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        defer {
            LocalizationManager.shared.language = savedLanguage
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController")
        }
        let loc = LocalizationManager.shared

        let inspector = MutableOutputInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = makeArbitrator(outputInspector: inspector)
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 10_000_000,
            maximumRouteRecoveryAttempts: 2
        )

        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        let hud = VoiceHUDPanel(announcer: { message, priority in
            announcements.append((message, priority))
        })
        defer { hud.hide() }

        let publishedSignals = LockedSpeechValues<ActivitySignal>()
        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud },
            activityPublisher: { publishedSignals.append($0) }
        )

        var observedStates: [SpeechPlaybackState] = []
        let observerToken = speechController.addStateObserver { observedStates.append($0) }
        defer { speechController.removeStateObserver(observerToken) }

        let spokenText = "Confidential paragraph spoken while headphones are plugged in"
        await speechController.speak(spokenText).value
        await yieldMainActor(for: 0.08)

        XCTAssertTrue(hud.isVisible)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: nil, transportType: nil))
        let deadline = Date().addingTimeInterval(10)
        while await coordinator.currentState != .idle && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await yieldMainActor(for: 0.1)

        let expectedMessage = loc.s("voice.error.synthesisOutputInterrupted")
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(DevTypeAccessibility.isSpeechPlaybackActive)
        XCTAssertEqual(observedStates, [.speaking, .idle])
        XCTAssertTrue(hud.isVisible, "VoiceHUDPanel must stay visible with an error banner after route abort")
        // Main's state-gated focus contract (VoiceHUDAccessibilityTests) lets a terminal error HUD
        // accept key when the user explicitly focuses it, so canBecomeKey is true here; what must
        // not happen is the banner taking key on its own.
        XCTAssertFalse(hud.isKeyWindow, "Error banner must not steal key focus")
        XCTAssertFalse(hud.canBecomeMain, "Error banner must not steal main window focus")
        XCTAssertEqual(hud.accessibilityValue() as? String, expectedMessage)
        XCTAssertTrue(
            announcements.contains {
                $0.message.contains(expectedMessage) && $0.priority == .high
            },
            "Route abort must trigger a high-priority VoiceOver announcement with the interruption message"
        )

        XCTAssertEqual(publishedSignals.values.count, 1)
        guard case .voiceTerminal(let diagnostic) = publishedSignals.values.first else {
            return XCTFail("Expected .voiceTerminal activity signal")
        }
        XCTAssertEqual(diagnostic.stage, .synthesis)
        XCTAssertEqual(diagnostic.provider, .appleSpeechSynthesis)
        XCTAssertEqual(diagnostic.code, .failure(.deviceChangeInterrupted))
        XCTAssertEqual(diagnostic.recoverability, .userActionRequired)
        XCTAssertFalse(
            String(describing: diagnostic).contains(spokenText),
            "Activity diagnostics must remain content-free"
        )
    }

    func testRouteRecoveryExhaustionAndSpeakFailureShowLocalizedHUDErrorAndPublishDiagnostics() async throws {
        _ = NSApplication.shared
        let savedLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        defer {
            LocalizationManager.shared.language = savedLanguage
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController")
        }
        let loc = LocalizationManager.shared

        // 1. Exhausted route recovery retries -> voice.error.synthesisOutputInterrupted
        let exhaustionInspector = MutableOutputInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let exhaustionCoordinator = SpeechSynthesisCoordinator(
            backend: AppTestSpeechBackend(),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(outputInspector: exhaustionInspector),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 10_000_000,
            maximumRouteRecoveryAttempts: 0
        )
        let exhaustionHUD = VoiceHUDPanel()
        defer { exhaustionHUD.hide() }
        let exhaustionSignals = LockedSpeechValues<ActivitySignal>()
        let exhaustionController = VoiceSpeechController(
            coordinator: exhaustionCoordinator,
            hudProvider: { exhaustionHUD },
            activityPublisher: { exhaustionSignals.append($0) }
        )

        await exhaustionController.speak("Route retry exhaustion utterance").value
        await yieldMainActor(for: 0.08)
        exhaustionInspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeUSB)
        )
        let exhaustionDeadline = Date().addingTimeInterval(10)
        while await exhaustionCoordinator.currentState != .idle && Date() < exhaustionDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await yieldMainActor(for: 0.1)

        XCTAssertTrue(exhaustionHUD.isVisible)
        XCTAssertEqual(
            exhaustionHUD.accessibilityValue() as? String,
            loc.s("voice.error.synthesisOutputInterrupted")
        )
        XCTAssertEqual(exhaustionSignals.values.count, 1)
        if case .voiceTerminal(let diagnostic) = exhaustionSignals.values.first {
            XCTAssertEqual(diagnostic.stage, .synthesis)
            XCTAssertEqual(diagnostic.code, .failure(.deviceChangeInterrupted))
            XCTAssertEqual(diagnostic.recoverability, .notRecoverable)
        } else {
            XCTFail("Expected .voiceTerminal diagnostic on route recovery exhaustion")
        }

        // 2. Recovery backend.speak failure -> voice.error.synthesisFailed
        let speakFailInspector = MutableOutputInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let speakFailBackend = AppTestSpeechBackend()
        let speakFailCoordinator = SpeechSynthesisCoordinator(
            backend: speakFailBackend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(outputInspector: speakFailInspector),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 10_000_000,
            maximumRouteRecoveryAttempts: 2
        )
        let speakFailHUD = VoiceHUDPanel()
        defer { speakFailHUD.hide() }
        let speakFailSignals = LockedSpeechValues<ActivitySignal>()
        let speakFailController = VoiceSpeechController(
            coordinator: speakFailCoordinator,
            hudProvider: { speakFailHUD },
            activityPublisher: { speakFailSignals.append($0) }
        )

        await speakFailController.speak("Recovery backend speak failure utterance").value
        await yieldMainActor(for: 0.08)
        speakFailBackend.speakShouldSucceed = false
        speakFailInspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 21, transportType: kAudioDeviceTransportTypeUSB)
        )
        let speakFailDeadline = Date().addingTimeInterval(10)
        while await speakFailCoordinator.currentState != .idle && Date() < speakFailDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await yieldMainActor(for: 0.1)

        XCTAssertTrue(speakFailHUD.isVisible)
        XCTAssertEqual(
            speakFailHUD.accessibilityValue() as? String,
            loc.s("voice.error.synthesisFailed")
        )
        XCTAssertEqual(speakFailSignals.values.count, 1)
        if case .voiceTerminal(let diagnostic) = speakFailSignals.values.first {
            XCTAssertEqual(diagnostic.stage, .synthesis)
            XCTAssertEqual(diagnostic.code, .failure(.synthesisFailed))
            XCTAssertEqual(diagnostic.recoverability, .notRecoverable)
        } else {
            XCTFail("Expected .voiceTerminal diagnostic on recovery speak failure")
        }
    }

    func testRouteAbortDuringHUDSuppressedPreviewKeepsHUDHiddenAndPublishesTerminalDiagnostic() async throws {
        _ = NSApplication.shared
        defer { DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController") }

        let inspector = MutableOutputInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = makeArbitrator(outputInspector: inspector)
        let coordinator = SpeechSynthesisCoordinator(
            backend: AppTestSpeechBackend(),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 10_000_000,
            maximumRouteRecoveryAttempts: 2
        )

        var announcements: [String] = []
        let hud = VoiceHUDPanel(announcer: { message, _ in
            announcements.append(message)
        })
        defer { hud.hide() }

        let publishedSignals = LockedSpeechValues<ActivitySignal>()
        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud },
            activityPublisher: { publishedSignals.append($0) }
        )

        await speechController.speak("Voice Preferences preview sample", suppressHUD: true).value
        await yieldMainActor(for: 0.08)
        XCTAssertFalse(hud.isVisible)
        XCTAssertTrue(speechController.isSpeaking)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: nil, transportType: nil))
        let deadline = Date().addingTimeInterval(10)
        while await coordinator.currentState != .idle && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await yieldMainActor(for: 0.1)

        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(DevTypeAccessibility.isSpeechPlaybackActive)
        XCTAssertFalse(hud.isVisible, "HUD must remain hidden during HUD-suppressed Preferences previews")
        XCTAssertTrue(announcements.isEmpty)

        let leaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseActive)

        XCTAssertEqual(publishedSignals.values.count, 1)
        guard case .voiceTerminal(let diagnostic) = publishedSignals.values.first else {
            return XCTFail("Expected .voiceTerminal diagnostic to be published even when HUD is suppressed")
        }
        XCTAssertEqual(diagnostic.stage, .synthesis)
        XCTAssertEqual(diagnostic.code, .failure(.deviceChangeInterrupted))
    }

    func testStartTimeSecretRefusalPublishesSingleTerminalDiagnosticWithoutDuplicateHUDUpdates() async {
        _ = NSApplication.shared
        let savedLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        defer { LocalizationManager.shared.language = savedLanguage }
        let loc = LocalizationManager.shared

        let coordinator = SpeechSynthesisCoordinator(
            backend: AppTestSpeechBackend(),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        let hud = VoiceHUDPanel(announcer: { message, priority in
            announcements.append((message, priority))
        })
        defer { hud.hide() }

        let publishedSignals = LockedSpeechValues<ActivitySignal>()
        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud },
            activityPublisher: { publishedSignals.append($0) }
        )

        await speechController.speak(secret: SecretModel(title: "Prod API Key")).value
        await yieldMainActor(for: 0.08)

        let expectedMessage = loc.s("voice.error.synthesisSecretRefused")
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.accessibilityValue() as? String, expectedMessage)
        XCTAssertEqual(announcements.count, 1, "Start-time refusal must produce a single HUD error announcement")
        XCTAssertEqual(announcements.first?.priority, .high)
        XCTAssertTrue(announcements.first?.message.contains(expectedMessage) == true)

        XCTAssertEqual(publishedSignals.values.count, 1)
        guard case .voiceTerminal(let diagnostic) = publishedSignals.values.first else {
            return XCTFail("Expected .voiceTerminal diagnostic on start-time refusal")
        }
        XCTAssertEqual(diagnostic.stage, .synthesis)
        XCTAssertEqual(diagnostic.code, .failure(.synthesisSecretRefused))
    }

    func testPreemptingPreviewDeliversPreemptedImmediatelyAndTeardownNeverStopsLiveSpeech() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        var previewStates: [Bool] = []
        var preview: SpeechSynthesizing? = speechController.makePreviewSynthesizer(
            availableVoicesProvider: { backend.availableVoices() }
        )
        preview?.onSpeakingStateChanged = { previewStates.append($0) }

        XCTAssertTrue(preview?.speak("Preferences voice preview", configuration: .defaults) == true)
        await yieldMainActor(for: 0.08)
        XCTAssertEqual(preview?.isSpeaking, true)
        XCTAssertEqual(backend.speakCount, 1)
        XCTAssertFalse(hud.isVisible)

        // Live speech preempts the preview handle immediately.
        let liveHandle = speechController.startPlayback("Live speech from global hotkey")
        await liveHandle.startupTask.value
        await yieldMainActor(for: 0.08)

        XCTAssertEqual(liveHandle.state, .speaking)
        XCTAssertEqual(preview?.isSpeaking, false, "Preempted preview must reset immediately without waiting for idle")
        XCTAssertEqual(previewStates, [true, false])
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.accessibilityValue() as? String, "Live speech from global hotkey")
        let stopCountAfterPreemption = backend.stopCount

        // Stopping and deallocating the preempted preview must never stop live speech.
        preview?.stop()
        preview = nil
        await yieldMainActor(for: 0.08)

        XCTAssertEqual(liveHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(backend.stopCount, stopCountAfterPreemption)
        let coordState = await coordinator.currentState
        XCTAssertTrue(coordState.isActive)

        await speechController.stopForDictationHandoff()
    }

    func testPreviewSynthesizerForwardsFullLifecycleStatesOnMainThreadWithSuppressedHUD() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        var lifecycleStates: [SpeechUtteranceLifecycleState] = []
        var allDeliveredOnMainThread = true
        let preview = speechController.makePreviewSynthesizer(
            availableVoicesProvider: { backend.availableVoices() }
        )
        preview.onLifecycleStateChanged = { state in
            if !Thread.isMainThread {
                allDeliveredOnMainThread = false
            }
            lifecycleStates.append(state)
        }

        XCTAssertTrue(preview.speak("Preferences voice preview", configuration: .defaults))
        await yieldMainActor(for: 0.08)
        XCTAssertFalse(hud.isVisible)
        XCTAssertTrue(lifecycleStates.contains(.pending))
        XCTAssertTrue(lifecycleStates.contains(.speaking))

        // Live speech preempts the preview with .preempted rather than collapsing to false.
        let liveHandle = speechController.startPlayback("Live speech preempts preview")
        await liveHandle.startupTask.value
        await yieldMainActor(for: 0.08)
        XCTAssertEqual(lifecycleStates.last, .preempted)
        XCTAssertFalse(preview.isSpeaking)
        await speechController.stopForDictationHandoff()
        hud.hide()

        // A startup failure forwards .failed(failure) without showing the HUD.
        let failingCoordinator = SpeechSynthesisCoordinator(
            backend: AppTestSpeechBackend(),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let failingController = VoiceSpeechController(
            coordinator: failingCoordinator,
            hudProvider: { hud }
        )
        var failureStates: [SpeechUtteranceLifecycleState] = []
        let failingPreview = failingController.makePreviewSynthesizer(
            availableVoicesProvider: { backend.availableVoices() }
        )
        failingPreview.onLifecycleStateChanged = { state in
            if !Thread.isMainThread {
                allDeliveredOnMainThread = false
            }
            failureStates.append(state)
        }

        XCTAssertTrue(failingPreview.speak("Blocked preview", configuration: .defaults))
        await yieldMainActor(for: 0.08)

        XCTAssertTrue(allDeliveredOnMainThread)
        XCTAssertEqual(failureStates.first, .pending)
        XCTAssertEqual(failureStates.last, .failed(.secureInputActive))
        XCTAssertFalse(failingPreview.isSpeaking)
        XCTAssertFalse(hud.isVisible, "HUD must remain suppressed when preview fails")
    }

    func testLocalVoicePreviewAndSnippetPlaybackSucceedWhenAccessibilityUntrusted() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(
                isSecureEventInputEnabled: { false },
                externalAXFocusStatus: { _ in .accessibilityUntrusted }
            ),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer {
            hud.hide()
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController")
        }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let preview = speechController.makePreviewSynthesizer(
            availableVoicesProvider: { backend.availableVoices() }
        )
        XCTAssertTrue(preview.speak("Preview without Accessibility", configuration: .defaults))
        await yieldMainActor(for: 0.08)
        XCTAssertEqual(backend.speakCount, 1)

        let snippet = SnippetModel(
            title: "Status Update",
            triggerKeyword: ";status",
            replacementText: "Snippet playback without Accessibility"
        )
        let snippetHandle = speechController.startPlayback(snippet: snippet)
        await snippetHandle.startupTask.value
        await yieldMainActor(for: 0.08)
        XCTAssertEqual(backend.speakCount, 2)
        XCTAssertEqual(snippetHandle.state, .speaking)
    }

    func testValidationFailureWhileActiveIsolatesFailedHandleAndPreservesActivePlaybackAndHUD() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer {
            hud.hide()
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController")
        }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let activeHandle = speechController.startPlayback("Active utterance stays intact")
        await activeHandle.startupTask.value
        await yieldMainActor(for: 0.08)

        XCTAssertEqual(activeHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.accessibilityValue() as? String, "Active utterance stays intact")
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)

        // Failing validation with a secret snippet must fail only the new handle.
        let secretSnippet = SnippetModel(
            title: "Secret Key",
            triggerKeyword: ";sec",
            replacementText: "top-secret-token",
            isSecret: true
        )
        let secretHandle = speechController.startPlayback(snippet: secretSnippet)
        await secretHandle.startupTask.value
        await yieldMainActor(for: 0.05)

        XCTAssertEqual(secretHandle.state, .failed(.secretRefused))
        XCTAssertEqual(activeHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.accessibilityValue() as? String, "Active utterance stays intact")
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)

        // Failing validation with empty text must also leave the active handle and HUD untouched.
        let emptyHandle = speechController.startPlayback("   ")
        await emptyHandle.startupTask.value
        await yieldMainActor(for: 0.05)

        XCTAssertEqual(emptyHandle.state, .failed(.emptyText))
        XCTAssertEqual(activeHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.accessibilityValue() as? String, "Active utterance stays intact")
        XCTAssertEqual(backend.speakCount, 1)

        await speechController.stopForDictationHandoff()
    }

    func testStoppingPreemptedHandleIsNoOpWhileStoppingActiveHandleStopsPlayback() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let firstHandle = speechController.startPlayback("First utterance")
        await firstHandle.startupTask.value
        await yieldMainActor(for: 0.05)
        XCTAssertEqual(firstHandle.state, .speaking)

        let secondHandle = speechController.startPlayback("Second utterance")
        await secondHandle.startupTask.value
        await yieldMainActor(for: 0.05)

        XCTAssertEqual(firstHandle.state, .preempted)
        XCTAssertEqual(secondHandle.state, .speaking)
        let stopCountAfterPreempt = backend.stopCount

        // Stopping the superseded handle must be a no-op.
        firstHandle.stop()
        await yieldMainActor(for: 0.05)
        XCTAssertEqual(secondHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertEqual(backend.stopCount, stopCountAfterPreempt)

        // Stopping the active handle stops playback cleanly.
        secondHandle.stop()
        await yieldMainActor(for: 0.08)
        XCTAssertEqual(secondHandle.state, .finished)
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(hud.isVisible)
        let coordState = await coordinator.currentState
        XCTAssertEqual(coordState, .idle)
    }

    func testMidUtteranceRouteFailureFailsTheActiveHandleAndReleasesOwnership() async throws {
        _ = NSApplication.shared
        defer { DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController") }

        let inspector = MutableOutputInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: AppTestSpeechBackend(),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(outputInspector: inspector),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 10_000_000,
            maximumRouteRecoveryAttempts: 2
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }
        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud },
            activityPublisher: { _ in }
        )

        let handle = speechController.startPlayback("Utterance whose output device disappears")
        await handle.startupTask.value
        await yieldMainActor(for: 0.08)
        XCTAssertEqual(handle.state, .speaking)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: nil, transportType: nil))
        let deadline = Date().addingTimeInterval(10)
        while await coordinator.currentState != .idle && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await yieldMainActor(for: 0.1)

        XCTAssertEqual(
            handle.state,
            .failed(.outputDeviceUnavailable),
            "A mid-utterance failure must fail the owning handle, not finish it"
        )
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible, "The .idle that follows the failure must not hide the error notice")
    }

    func testDisablingReadAloudFinishesTheActiveHandleSynchronously() async {
        _ = NSApplication.shared
        defer { DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController") }

        final class EnabledFlag: @unchecked Sendable {
            private let lock = UnfairLock()
            private var value = true
            var isEnabled: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let flag = EnabledFlag()
        let coordinator = SpeechSynthesisCoordinator(
            backend: AppTestSpeechBackend(),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { flag.isEnabled },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }
        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud },
            isEnabledProvider: { flag.isEnabled },
            setEnabledHandler: { flag.isEnabled = $0 },
            notificationCenter: NotificationCenter()
        )

        let handle = speechController.startPlayback("Live utterance while Read Aloud turns off")
        await handle.startupTask.value
        await yieldMainActor(for: 0.08)
        XCTAssertEqual(handle.state, .speaking)
        XCTAssertTrue(hud.isVisible)

        speechController.setSpeechSynthesisEnabled(false)

        // Checked before any suspension: disabling releases the handle on the calling thread.
        XCTAssertEqual(handle.state, .finished)
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(hud.isVisible)

        await yieldMainActor(for: 0.1)
        let coordState = await coordinator.currentState
        XCTAssertEqual(coordState, .idle)
        XCTAssertEqual(handle.state, .finished)
    }

    func testLongSpokenPassageLoadsOncePatchesHighlightsInPlaceAndAutoScrolls() throws {
        _ = NSApplication.shared
        DevTypeAccessibility.reduceMotionOverride = true
        defer { DevTypeAccessibility.reduceMotionOverride = nil }

        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        let lines = (1...24).map { "Sentence number \($0) contains enough words to wrap across multiple lines in the HUD." }
        let passage = lines.joined(separator: "\n")
        let totalUTF16 = (passage as NSString).length

        let firstRange = (passage as NSString).range(of: "Sentence")
        hud.updateState(.speaking(
            text: passage,
            progress: SpeechSynthesisProgress(
                utf16Location: firstRange.location,
                utf16Length: firstRange.length,
                totalUTF16Length: totalUTF16
            ),
            isPaused: false,
            voiceName: "Samantha"
        ))

        XCTAssertFalse(hud.speakingScrollViewForTesting.isHidden)
        XCTAssertTrue(hud.transcriptLabelForTesting.isHidden)
        XCTAssertEqual(hud.speakingTextLoadCountForTesting, 1)

        let textView = hud.speakingTextViewForTesting
        let storage = try XCTUnwrap(textView.textStorage)
        XCTAssertEqual(storage.string, passage)

        // Advance to a word near the end of the passage via updateSpeakingProgress.
        let lateRange = (passage as NSString).range(of: "number 23")
        let keyLoopCountBefore = hud.keyViewLoopUpdateCountForTesting
        let resizeCountBefore = hud.scheduledResizeCountForTesting

        hud.updateSpeakingProgress(SpeechSynthesisProgress(
            utf16Location: lateRange.location,
            utf16Length: lateRange.length,
            totalUTF16Length: totalUTF16
        ))

        XCTAssertEqual(hud.speakingTextLoadCountForTesting, 1, "Per-word updates must patch in place without reloading text storage")
        XCTAssertEqual(hud.keyViewLoopUpdateCountForTesting, keyLoopCountBefore)
        XCTAssertEqual(hud.scheduledResizeCountForTesting, resizeCountBefore)

        // Previous range should be restored to regular font and textPrimary; new range should be semibold and accent.
        let previousColor = storage.attribute(.foregroundColor, at: firstRange.location, effectiveRange: nil) as? NSColor
        let currentColor = storage.attribute(.foregroundColor, at: lateRange.location, effectiveRange: nil) as? NSColor
        XCTAssertEqual(previousColor, DevTypeTheme.textPrimary)
        XCTAssertEqual(currentColor, DevTypeTheme.accent)

        // Active range must be scrolled inside the visible rect.
        let layoutManager = try XCTUnwrap(textView.layoutManager)
        let textContainer = try XCTUnwrap(textView.textContainer)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: lateRange, actualCharacterRange: nil)
        var targetRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        targetRect.origin.x += textView.textContainerOrigin.x
        targetRect.origin.y += textView.textContainerOrigin.y
        let visibleRect = hud.speakingScrollViewForTesting.documentVisibleRect
        XCTAssertGreaterThan(visibleRect.origin.y, 0, "Long passage must scroll down to reveal later lines")
        XCTAssertTrue(
            visibleRect.intersects(targetRect),
            "Active spoken range must remain inside the visible scroll rect"
        )
    }

    func testCompactModeToggleHidesAndRestoresSpeakingScrollViewAndErrorRecoveryRestoresWaveform() {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        // Actionable error hides fluidWaveView.
        hud.updateState(.error(
            message: "Delivery failed",
            action: .recoverTranscript(sessionID: VoiceSessionID(), characterCount: 20, recordedAt: Date())
        ))
        XCTAssertTrue(hud.fluidWaveViewForTesting.isHidden)

        // Transitioning into .speaking restores fluidWaveView and shows speakingScrollView.
        let text = "Recovered playback passage"
        hud.updateState(.speaking(
            text: text,
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 9, totalUTF16Length: text.utf16.count),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertFalse(hud.fluidWaveViewForTesting.isHidden, "Entering .speaking after an actionable .error must restore fluidWaveView")
        XCTAssertFalse(hud.speakingScrollViewForTesting.isHidden)
        XCTAssertTrue(hud.transcriptLabelForTesting.isHidden)

        // Toggling compact mode hides speakingScrollView and keeps transcriptLabel hidden.
        hud.compactButtonForTesting.performClick(nil)
        XCTAssertTrue(hud.speakingScrollViewForTesting.isHidden)
        XCTAssertTrue(hud.transcriptLabelForTesting.isHidden)

        // Toggling compact mode back restores speakingScrollView while keeping transcriptLabel hidden.
        hud.compactButtonForTesting.performClick(nil)
        XCTAssertFalse(hud.speakingScrollViewForTesting.isHidden)
        XCTAssertTrue(hud.transcriptLabelForTesting.isHidden)
    }

    func testConsecutiveSpeakingWordTicksAvoidKeyViewLoopAndResizeScheduling() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let text = "One two three four five"
        await speechController.speak(text).value
        let gen = await coordinator.currentGeneration
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 0, utf16Length: 3), generation: gen)
        await yieldMainActor(for: 0.08)

        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.speakingTextLoadCountForTesting, 1)
        let keyLoopCountAfterStart = hud.keyViewLoopUpdateCountForTesting
        let resizeCountAfterStart = hud.scheduledResizeCountForTesting

        // Consecutive word ticks must use updateSpeakingProgress(_:) without key-loop or resize churn.
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 4, utf16Length: 3), generation: gen)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 8, utf16Length: 5), generation: gen)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 14, utf16Length: 4), generation: gen)
        await yieldMainActor(for: 0.08)

        XCTAssertEqual(hud.speakingTextLoadCountForTesting, 1)
        XCTAssertEqual(hud.keyViewLoopUpdateCountForTesting, keyLoopCountAfterStart)
        XCTAssertEqual(hud.scheduledResizeCountForTesting, resizeCountAfterStart)
    }

    func testTogglePauseDuringPausingAndResumingQueuesIntentAndPreservesVoiceOverSuppression() async {
        _ = NSApplication.shared
        DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController")
        defer { DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController") }

        let backend = AppTestSpeechBackend()
        backend.autoEmitPauseResumeCallbacks = false
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            transitionTimeoutNanoseconds: 5_000_000_000
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        await speechController.speak("Rapid pause and resume voiceover suppression test").value
        let gen = await coordinator.currentGeneration
        await yieldMainActor(for: 0.08)

        XCTAssertEqual(speechController.playbackState, .speaking)
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)

        // First togglePause -> enters `.pausing`, VoiceOver suppression stays active.
        speechController.togglePause()
        await yieldMainActor(for: 0.08)

        let stateWhilePausing = await coordinator.currentState
        guard case .pausing = stateWhilePausing else {
            return XCTFail("Expected .pausing, got \(stateWhilePausing)")
        }
        XCTAssertEqual(backend.pauseCount, 1)
        XCTAssertEqual(backend.resumeCount, 0)
        XCTAssertTrue(
            DevTypeAccessibility.isSpeechPlaybackActive,
            "VoiceOver suppression must stay active while pausing until didPause confirms"
        )

        // Second togglePause while `.pausing` -> queues resume without calling backend.resume() yet.
        speechController.togglePause()
        await yieldMainActor(for: 0.08)

        XCTAssertEqual(
            backend.resumeCount,
            0,
            "togglePause() during .pausing must not call backend.resume() before .didPause confirms"
        )

        // Backend confirms `.didPause` -> coordinator immediately transitions to `.resuming` and calls backend.resume().
        backend.emit(.didPause, generation: gen)
        await yieldMainActor(for: 0.08)

        XCTAssertEqual(backend.resumeCount, 1)
        let stateWhileResuming = await coordinator.currentState
        guard case .resuming = stateWhileResuming else {
            return XCTFail("Expected .resuming, got \(stateWhileResuming)")
        }
        XCTAssertTrue(
            DevTypeAccessibility.isSpeechPlaybackActive,
            "VoiceOver suppression must be active while resuming audio"
        )

        // Backend confirms `.didContinue` -> coordinator commits `.speaking`.
        backend.emit(.didContinue, generation: gen)
        await yieldMainActor(for: 0.08)

        XCTAssertEqual(speechController.playbackState, .speaking)
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)

        speechController.stop()
        await yieldMainActor(for: 0.08)
    }

    func testStopDetachesActiveHandleSynchronouslyAndNotifiesObserversOnce() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        var observedStates: [SpeechPlaybackState] = []
        let token = speechController.addStateObserver { observedStates.append($0) }
        defer { speechController.removeStateObserver(token) }

        let handle = speechController.startPlayback("Stop synchronously")
        await handle.startupTask.value
        await yieldMainActor(for: 0.05)

        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertEqual(speechController.playbackState, .speaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(observedStates, [.speaking])

        speechController.stop()

        // Checked before any suspension so rapid hotkey toggles immediately observe idle state.
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertEqual(speechController.playbackState, .idle)
        XCTAssertEqual(handle.state, .finished)
        XCTAssertEqual(observedStates, [.speaking, .idle])

        // Repeated stop() while idle must not emit duplicate .idle notifications.
        speechController.stop()
        await yieldMainActor(for: 0.1)

        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(observedStates, [.speaking, .idle])
    }

    func testHUDCancelIgnoresInFlightSpeakingProgressAndStaysHidden() async throws {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let speakTask = speechController.speak("HUD cancel ignores late speaking ticks")
        await speakTask.value
        let gen = await coordinator.currentGeneration
        await yieldMainActor(for: 0.05)
        XCTAssertTrue(hud.isVisible)

        let cancelBtn = try XCTUnwrap(
            descendants(of: try XCTUnwrap(hud.contentView))
                .compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString("cancelRecording") }
        )

        // Enqueue an in-flight .speaking HUD update before clicking Cancel so it lands after hide().
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 0, utf16Length: 3), generation: gen)
        cancelBtn.performClick(nil)

        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(hud.isVisible)

        // Emit another late .willSpeak event before coordinator cleanup drains.
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 4, utf16Length: 6), generation: gen)
        await yieldMainActor(for: 0.1)

        XCTAssertFalse(hud.isVisible, "In-flight .speaking callbacks must not reopen a dismissed HUD")
        XCTAssertFalse(speechController.isSpeaking)
        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(backend.stopCount, 1)
    }

    func testRapidStopThenSpeakStartsNewUtteranceWithoutBeingCancelledByDelayedStop() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let firstHandle = speechController.startPlayback("First utterance")
        await firstHandle.startupTask.value
        await yieldMainActor(for: 0.05)
        XCTAssertEqual(firstHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)

        speechController.stop()
        XCTAssertFalse(speechController.isSpeaking)

        // Immediately start a new utterance before stop()'s async cleanup task runs.
        let secondHandle = speechController.startPlayback("Second utterance")
        await secondHandle.startupTask.value
        await yieldMainActor(for: 0.1)

        XCTAssertEqual(firstHandle.state, .finished)
        XCTAssertEqual(secondHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertEqual(speechController.playbackState, .speaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.accessibilityValue() as? String, "Second utterance")
        let coordState = await coordinator.currentState
        XCTAssertTrue(coordState.isActive)
        XCTAssertEqual(backend.speakCount, 2)

        await speechController.stopForDictationHandoff()
    }

    func testLateDidPauseAfterResumeDoesNotRevertHUDOrDropVoiceOverSuppression() async {
        _ = NSApplication.shared
        DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController")
        defer { DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController") }

        let backend = AppTestSpeechBackend()
        backend.autoEmitPauseResumeCallbacks = false
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            transitionTimeoutNanoseconds: 5_000_000_000
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        await speechController.speak("Verify late didPause cannot desync HUD").value
        let gen = await coordinator.currentGeneration
        await yieldMainActor(for: 0.08)

        // Pause -> confirm -> resume -> confirm.
        speechController.togglePause()
        await yieldMainActor(for: 0.06)
        backend.emit(.didPause, generation: gen)
        await yieldMainActor(for: 0.06)
        XCTAssertEqual(speechController.playbackState, .paused)
        XCTAssertFalse(DevTypeAccessibility.isSpeechPlaybackActive)

        speechController.togglePause()
        await yieldMainActor(for: 0.06)
        backend.emit(.didContinue, generation: gen)
        await yieldMainActor(for: 0.06)
        XCTAssertEqual(speechController.playbackState, .speaking)
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)

        // A late `.didPause` arriving while speaking must be ignored.
        backend.emit(.didPause, generation: gen)
        await yieldMainActor(for: 0.08)

        XCTAssertEqual(speechController.playbackState, .speaking)
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)

        speechController.stop()
        await yieldMainActor(for: 0.08)
    }

    func testRapidBackToBackStartPlaybackSupersedesEarlierPendingHandles() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let firstHandle = speechController.startPlayback("First rapid utterance")
        let secondHandle = speechController.startPlayback("Second rapid utterance")
        let thirdHandle = speechController.startPlayback("Third rapid utterance")

        XCTAssertEqual(firstHandle.state, .preempted)
        XCTAssertEqual(secondHandle.state, .preempted)
        XCTAssertEqual(thirdHandle.state, .pending)

        await firstHandle.startupTask.value
        await secondHandle.startupTask.value
        await thirdHandle.startupTask.value
        await yieldMainActor(for: 0.08)

        XCTAssertEqual(firstHandle.state, .preempted)
        XCTAssertEqual(secondHandle.state, .preempted)
        XCTAssertEqual(thirdHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertEqual(speechController.playbackState, .speaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.accessibilityValue() as? String, "Third rapid utterance")

        speechController.stop()
        await yieldMainActor(for: 0.08)

        XCTAssertEqual(thirdHandle.state, .finished)
        XCTAssertFalse(speechController.isSpeaking)
        let finalCoordState = await coordinator.currentState
        XCTAssertEqual(finalCoordState, .idle)
    }

    func testSecretRefusalDoesNotSupersedePendingNormalPlayback() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let normalHandle = speechController.startPlayback("Pending normal utterance")
        let secretHandle = speechController.startPlayback(secret: SecretModel(title: "API Key"))

        XCTAssertEqual(normalHandle.state, .pending)

        await secretHandle.startupTask.value
        await normalHandle.startupTask.value
        await yieldMainActor(for: 0.08)

        XCTAssertEqual(secretHandle.state, .failed(.secretRefused))
        XCTAssertEqual(normalHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.accessibilityValue() as? String, "Pending normal utterance")

        await speechController.stopForDictationHandoff()
    }

    func testPreviewSynthesizerRapidRestartsKeepLatestActiveAndStoppable() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        var previewStates: [Bool] = []
        let preview = speechController.makePreviewSynthesizer(
            availableVoicesProvider: { backend.availableVoices() }
        )
        preview.onSpeakingStateChanged = { previewStates.append($0) }

        // Rapid restarts while previous preview handles are still pending.
        for index in 1...6 {
            XCTAssertTrue(preview.speak("Preview sample \(index)", configuration: .defaults))
        }
        await yieldMainActor(for: 0.1)

        XCTAssertTrue(preview.isSpeaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertFalse(hud.isVisible)
        XCTAssertFalse(
            previewStates.contains(false),
            "Rapid preview restarts must not emit a spurious false speaking state"
        )

        // Restart once the prior preview handle is already actively speaking.
        XCTAssertTrue(preview.speak("Preview after active", configuration: .defaults))
        await yieldMainActor(for: 0.1)

        XCTAssertTrue(preview.isSpeaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertFalse(previewStates.contains(false))

        preview.stop()
        await yieldMainActor(for: 0.1)

        XCTAssertFalse(preview.isSpeaking)
        XCTAssertFalse(speechController.isSpeaking)
        let finalState = await coordinator.currentState
        XCTAssertEqual(finalState, .idle)
    }

    func testMissingSyncedVoiceSurfacesFallbackStatusInHUDPersistsAcrossPauseResumeAndClearsOnIdle() async {
        _ = NSApplication.shared
        let savedSyncedVoice = VoicePreferences.speechSynthesisVoiceIdentifier
        let savedLocalOverride = VoicePreferences.localSpeechVoiceOverride
        defer {
            VoicePreferences.speechSynthesisVoiceIdentifier = savedSyncedVoice
            VoicePreferences.localSpeechVoiceOverride = savedLocalOverride
        }
        VoicePreferences.localSpeechVoiceOverride = nil
        VoicePreferences.speechSynthesisVoiceIdentifier = "com.apple.voice.enhanced.en-US.MissingSynced"

        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let loc = LocalizationManager.shared
        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud },
            localization: loc
        )

        await speechController.speak("Synced fallback playback").value
        await yieldMainActor(for: 0.08)

        let expectedLabel = loc.s("voice.hud.voiceFallback.label", "Samantha")
        let expectedTooltip = loc.s("voice.hud.voiceFallback.tooltip.synced", "MissingSynced", "Samantha")

        XCTAssertTrue(hud.isVisible)
        XCTAssertFalse(hud.voiceNameLabelForTesting.isHidden)
        XCTAssertEqual(hud.voiceNameLabelForTesting.stringValue, expectedLabel)
        XCTAssertEqual(hud.voiceNameLabelForTesting.toolTip, expectedTooltip)
        XCTAssertFalse(hud.recoverButtonForTesting.isHidden)
        XCTAssertEqual(hud.recoverButtonForTesting.title, loc.s("voice.hud.voicePreferences"))

        // Pause preserves fallback label, tooltip, and Voice Preferences action.
        speechController.togglePause()
        await yieldMainActor(for: 0.08)
        XCTAssertTrue(speechController.isPaused)
        XCTAssertEqual(hud.voiceNameLabelForTesting.stringValue, expectedLabel)
        XCTAssertEqual(hud.voiceNameLabelForTesting.toolTip, expectedTooltip)
        XCTAssertFalse(hud.recoverButtonForTesting.isHidden)

        // Resume preserves fallback label, tooltip, and Voice Preferences action.
        speechController.togglePause()
        await yieldMainActor(for: 0.08)
        XCTAssertFalse(speechController.isPaused)
        XCTAssertEqual(hud.voiceNameLabelForTesting.stringValue, expectedLabel)
        XCTAssertEqual(hud.voiceNameLabelForTesting.toolTip, expectedTooltip)
        XCTAssertFalse(hud.recoverButtonForTesting.isHidden)

        // Returning to idle clears fallback label, tooltip, and header action.
        let gen = await coordinator.currentGeneration
        await coordinator.handleDelegateEvent(.didFinish, generation: gen)
        await yieldMainActor(for: 0.08)

        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(hud.voiceNameLabelForTesting.stringValue, "")
        XCTAssertNil(hud.voiceNameLabelForTesting.toolTip)
        XCTAssertTrue(hud.recoverButtonForTesting.isHidden)
    }

    func testMissingLocalOverrideSurfacesLocalFallbackTooltipAndClearsWhenSwitchingToInstalledVoice() async {
        _ = NSApplication.shared
        let savedSyncedVoice = VoicePreferences.speechSynthesisVoiceIdentifier
        let savedLocalOverride = VoicePreferences.localSpeechVoiceOverride
        defer {
            VoicePreferences.speechSynthesisVoiceIdentifier = savedSyncedVoice
            VoicePreferences.localSpeechVoiceOverride = savedLocalOverride
        }
        VoicePreferences.speechSynthesisVoiceIdentifier = nil
        VoicePreferences.localSpeechVoiceOverride = .voice("com.apple.voice.enhanced.en-US.MissingLocal")

        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let loc = LocalizationManager.shared
        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud },
            localization: loc
        )

        await speechController.speak("Local fallback playback").value
        await yieldMainActor(for: 0.08)

        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(
            hud.voiceNameLabelForTesting.stringValue,
            loc.s("voice.hud.voiceFallback.label", "Samantha")
        )
        XCTAssertEqual(
            hud.voiceNameLabelForTesting.toolTip,
            loc.s("voice.hud.voiceFallback.tooltip.local", "MissingLocal", "Samantha")
        )
        XCTAssertFalse(hud.recoverButtonForTesting.isHidden)

        // Switching directly to an installed voice clears fallback label, tooltip, and header action.
        VoicePreferences.localSpeechVoiceOverride = .voice("com.apple.voice.compact.en-US.Samantha")
        await speechController.speak("Installed voice playback").value
        await yieldMainActor(for: 0.08)

        XCTAssertTrue(hud.isVisible)
        XCTAssertFalse(hud.voiceNameLabelForTesting.isHidden)
        XCTAssertEqual(hud.voiceNameLabelForTesting.stringValue, "Samantha")
        XCTAssertNil(hud.voiceNameLabelForTesting.toolTip)
        XCTAssertTrue(hud.recoverButtonForTesting.isHidden)

        await speechController.stopForDictationHandoff()
    }

    func testSetupDestinationMatchesRecoverabilityForEverySpeechSynthesisFailure() {
        let cases: [(SpeechSynthesisFailure, VoiceSetupDestination?)] = [
            (.disabled, .voicePreferencesSection(.speechOutput)),
            (.noPermittedVoice, .voicePreferencesSection(.speechOutput)),
            (.voiceNotPermitted, .voicePreferencesSection(.speechOutput)),
            (.localTTSUnavailable, .voicePreferencesSection(.localTTS)),
            (.outputDeviceUnavailable, .soundSettings),
            (.accessibilityUntrusted, .systemSettings(.accessibility)),
            (.emptyText, nil),
            (.exceedsByteLimit(byteCount: 100, limit: 50), nil),
            (.secretRefused, nil),
            (.secureInputActive, nil),
            (.privacyRouteDenied, nil),
            (.synthesizerUnavailable, nil),
            (.routeRecoveryExhausted, nil),
            (.invalidState, nil)
        ]

        for (failure, expectedDestination) in cases {
            XCTAssertEqual(
                VoiceSpeechController.setupDestination(for: failure),
                expectedDestination,
                failure.diagnosticLabel
            )
            XCTAssertEqual(
                VoiceSpeechController.setupAction(for: failure),
                expectedDestination.map { .setup($0) },
                failure.diagnosticLabel
            )
            XCTAssertEqual(
                VoiceSpeechController.setupAction(for: failure) != nil,
                failure.recoverability == .userActionRequired,
                "HUD action presence must match recoverability for \(failure.diagnosticLabel)"
            )
        }
    }

    func testSpeechFailureSurfacesRecoverableHUDActionAndHidesButtonForNonRecoverableFailure() async {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let hud = VoiceHUDPanel()
        defer { hud.hide() }
        var opened: [VoiceSetupDestination] = []
        hud.openSetupDestination = { opened.append($0) }

        // Start-time recoverable failure (.disabled) routes to Voice -> Speech Output.
        let disabledCoordinator = SpeechSynthesisCoordinator(
            backend: AppTestSpeechBackend(),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { false },
            preferredLanguageProvider: { "en-US" }
        )
        let disabledController = VoiceSpeechController(
            coordinator: disabledCoordinator,
            hudProvider: { hud },
            localization: loc,
            isEnabledProvider: { false }
        )
        await disabledController.speak("Disabled read aloud").value
        await yieldMainActor(for: 0.08)

        XCTAssertFalse(hud.recoverButtonForTesting.isHidden)
        XCTAssertEqual(hud.recoverButtonForTesting.title, loc.s("voice.hud.voicePreferences"))
        hud.recoverButtonForTesting.performClick(nil)
        XCTAssertEqual(opened, [.voicePreferencesSection(.speechOutput)])

        // Mid-utterance recoverable failure (.outputDeviceUnavailable) routes to Sound settings.
        let activeCoordinator = SpeechSynthesisCoordinator(
            backend: AppTestSpeechBackend(),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let activeController = VoiceSpeechController(
            coordinator: activeCoordinator,
            hudProvider: { hud },
            localization: loc
        )
        await activeController.speak("Mid-utterance route loss").value
        await yieldMainActor(for: 0.08)

        let firstGeneration = await activeCoordinator.currentGeneration
        await activeCoordinator.handleDelegateEvent(.didFail(.outputDeviceUnavailable), generation: firstGeneration)
        await yieldMainActor(for: 0.08)

        XCTAssertFalse(hud.recoverButtonForTesting.isHidden)
        XCTAssertEqual(hud.recoverButtonForTesting.title, loc.s("prefs.voice.mic.openSound"))
        hud.recoverButtonForTesting.performClick(nil)
        XCTAssertEqual(opened, [.voicePreferencesSection(.speechOutput), .soundSettings])

        // Mid-utterance non-recoverable failure (.routeRecoveryExhausted) keeps recoverBtn hidden.
        await activeController.speak("Exhausted route recovery").value
        await yieldMainActor(for: 0.08)

        let secondGeneration = await activeCoordinator.currentGeneration
        await activeCoordinator.handleDelegateEvent(.didFail(.routeRecoveryExhausted), generation: secondGeneration)
        await yieldMainActor(for: 0.08)

        XCTAssertTrue(hud.recoverButtonForTesting.isHidden)
    }
}
