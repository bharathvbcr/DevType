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
        lock.withLock {
            spokenTextsStorage.append(text)
            spokenGenerationsStorage.append(generation)
        }
        return true
    }

    func pause() -> Bool { true }
    func resume() -> Bool { true }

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

@MainActor
final class InlineSpeechPlaybackTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
        AIPreviewPanel.close()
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

    private func makeSpeechController(
        backend: InlineSpeechTestBackend,
        hud: VoiceHUDPanel? = nil,
        isEnabled: Bool = true,
        admissionGate: SpeechSynthesisAdmissionGate = SpeechSynthesisAdmissionGate(isSecureContext: { false }),
        audioArbitrator: VoiceAudioArbitrator = .shared,
        routeRecoveryDebounceNanoseconds: UInt64 = SpeechSynthesisCoordinator.defaultRouteRecoveryDebounceNanoseconds,
        maximumRouteRecoveryAttempts: Int = SpeechSynthesisCoordinator.defaultMaximumRouteRecoveryAttempts
    ) -> VoiceSpeechController {
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: admissionGate,
            audioArbitrator: audioArbitrator,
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

    private func waitForCondition(
        timeout: TimeInterval = 1.5,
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

    // MARK: - Global HUD suppression follows on-screen visibility

    func testInlineBarSuppressesTheHUDOnlyWhileItsWindowIsOnScreen() {
        _ = NSApplication.shared
        let backend = InlineSpeechTestBackend()
        let controller = makeSpeechController(backend: backend)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }

        let bar = InlineSpeechControlBar(speechController: controller)
        window.contentView?.addSubview(bar)
        XCTAssertFalse(controller.hasVisibleInlineBar, "A bar in a window that was never shown must not suppress the HUD")

        window.orderFront(nil)
        waitForCondition { controller.hasVisibleInlineBar }
        XCTAssertTrue(controller.hasVisibleInlineBar)

        window.orderOut(nil)
        waitForCondition { !controller.hasVisibleInlineBar }
        XCTAssertFalse(controller.hasVisibleInlineBar, "An ordered-out window's bar must stop suppressing the HUD")

        window.orderFront(nil)
        waitForCondition { controller.hasVisibleInlineBar }
        XCTAssertTrue(controller.hasVisibleInlineBar)

        bar.isHidden = true
        XCTAssertFalse(controller.hasVisibleInlineBar)
        bar.isHidden = false
        XCTAssertTrue(controller.hasVisibleInlineBar)

        window.close()
        waitForCondition { !controller.hasVisibleInlineBar }
        XCTAssertFalse(controller.hasVisibleInlineBar, "A closed window's bar must stop suppressing the HUD")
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
            XCTAssertEqual(announcements.first?.0, expectedMessage)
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
        XCTAssertEqual(announcements.last?.0, expectedMessage)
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
        bar.errorAutoClearDuration = InlineSpeechControlBar.defaultErrorAutoClearDuration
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
}
