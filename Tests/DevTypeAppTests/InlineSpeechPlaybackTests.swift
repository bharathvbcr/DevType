import AppKit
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

    var spokenGenerations: [SessionGeneration] { lock.withLock { spokenGenerationsStorage } }
    var spokenTexts: [String] { lock.withLock { spokenTextsStorage } }
    var stopCount: Int { lock.withLock { stopCountStorage } }
    var speakShouldSucceed: Bool {
        get { lock.withLock { speakShouldSucceedStorage } }
        set { lock.withLock { speakShouldSucceedStorage = newValue } }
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
        _ = (voiceIdentifier, rate, pitchMultiplier, volume)
        return lock.withLock { () -> Bool in
            guard speakShouldSucceedStorage else { return false }
            spokenTextsStorage.append(text)
            spokenGenerationsStorage.append(generation)
            return true
        }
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

@MainActor
final class InlineSpeechPlaybackTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
        AIPreviewPanel.close()
        VoicePreferences.resetAllForTesting()
    }

    private func makeSpeechController(
        backend: InlineSpeechTestBackend,
        hud: VoiceHUDPanel? = nil,
        isEnabled: Bool = true
    ) -> VoiceSpeechController {
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { isEnabled },
            preferredLanguageProvider: { "en-US" }
        )
        return VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud ?? VoiceHUDPanel() }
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

    // MARK: - Handle-scoped inline presenter registry

    private func makeVisibleWindow(hosting bar: InlineSpeechControlBar) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(bar)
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
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(hud.isVisible, "Active visible inline bar must suppress VoiceHUDPanel while speaking")

        controller.pause()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        backend.emit(.didPause, generation: generation)
        waitForCondition { controller.isPaused }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(hud.isVisible, "Active visible inline bar must suppress VoiceHUDPanel while paused")

        controller.resume()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        backend.emit(.didContinue, generation: generation)
        waitForCondition { controller.isSpeaking && !controller.isPaused }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(hud.isVisible, "Active visible inline bar must keep suppressing VoiceHUDPanel after resume")

        // Normal stop must unregister cleanly without flashing VoiceHUDPanel.
        session.stop()
        waitForCondition { !controller.isSpeaking }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(controller.hasInlinePresenter(for: handle.id))
        XCTAssertFalse(controller.hasAnyInlinePresenter)
        XCTAssertFalse(hud.isVisible, "Normal inline stop must not flash VoiceHUDPanel")

        // Startup failure for an active inline handle must also stay suppressed on VoiceHUDPanel.
        backend.speakShouldSucceed = false
        guard let failedHandle = session.play(text: "Failing inline playback") else {
            return XCTFail("Expected inline session to issue handle")
        }
        waitForCondition { failedHandle.state == .failed(.synthesizerUnavailable) && !controller.hasAnyInlinePresenter }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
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
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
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
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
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
        XCTAssertFalse(inspector.followAlongLabel.isHidden)
        waitForCondition { backend.spokenGenerations.count == 1 }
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
        waitForCondition { backend.spokenGenerations.count == 1 }
        XCTAssertTrue(session.isActive)

        AIPreviewPanel.close()
        XCTAssertFalse(session.isActive)
        XCTAssertNil(session.activeHandle)
    }
}
