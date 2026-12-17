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
        return lock.withLock {
            spokenTextsStorage.append(text)
            spokenGenerationsStorage.append(generation)
            return speakShouldSucceedStorage
        }
    }

    func pause() -> Bool {
        if let generation = lock.withLock({ spokenGenerationsStorage.last }) {
            emit(.didPause, generation: generation)
        }
        return true
    }

    func resume() -> Bool {
        if let generation = lock.withLock({ spokenGenerationsStorage.last }) {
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

    // MARK: - Per-handle HUD suppression with a visible inline bar

    func testVisibleIdleInlineBarDoesNotSuppressHUDForHUDBackedPlayback() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let backend = InlineSpeechTestBackend()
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

        // Preemption by an inline playback handle (suppressHUD: true) hides the HUD.
        let secondHandle = controller.startPlayback("Snippet Editor Listen text", suppressHUD: false)
        waitForCondition { backend.spokenGenerations.count == 2 && hud.isVisible }
        XCTAssertTrue(hud.isVisible)

        let inlineHandle = session.play(text: "Inline preview text")
        XCTAssertEqual(inlineHandle?.suppressHUD, true)
        waitForCondition { backend.spokenGenerations.count == 3 && !hud.isVisible }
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
        XCTAssertTrue(handle.suppressHUD)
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
        XCTAssertTrue(failedHandle.suppressHUD)
        waitForCondition { failedHandle.state.isTerminal }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(hud.isVisible, "Inline playback failure must keep VoiceHUDPanel hidden")
        XCTAssertFalse(session.isActive)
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
