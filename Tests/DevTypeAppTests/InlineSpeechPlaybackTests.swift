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

    var spokenGenerations: [SessionGeneration] { lock.withLock { spokenGenerationsStorage } }
    var spokenTexts: [String] { lock.withLock { spokenTextsStorage } }
    var stopCount: Int { lock.withLock { stopCountStorage } }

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
        isEnabled: Bool = true,
        speechRenderer: SnippetSpeechRenderer? = nil,
        snippetLookup: (@Sendable (String) -> String?)? = nil
    ) -> VoiceSpeechController {
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            speechRenderer: speechRenderer,
            snippetLookup: snippetLookup,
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
        waitForCondition { backend.spokenGenerations.count == 1 }
        XCTAssertTrue(session.isActive)

        AIPreviewPanel.close()
        XCTAssertFalse(session.isActive)
        XCTAssertNil(session.activeHandle)
    }
}
