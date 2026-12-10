import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

private final class FakeSpeechSynthesisEngine: SpeechSynthesisEngine {
    var onFinished: ((UInt64) -> Void)?
    private(set) var spokenTexts: [String] = []
    private(set) var spokenTokens: [UInt64] = []
    private(set) var stopCount = 0

    func speak(_ text: String, token: UInt64) {
        spokenTexts.append(text)
        spokenTokens.append(token)
    }

    func stop() {
        stopCount += 1
    }

    func simulateFinish(token: UInt64) {
        onFinished?(token)
    }
}

@MainActor
final class SpeechTriggersTests: XCTestCase {

    private var fakeEngine: FakeSpeechSynthesisEngine!

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        fakeEngine = FakeSpeechSynthesisEngine()
        SpeechPlaybackController.shared.setEngineForTesting(fakeEngine)
    }

    override func tearDown() {
        SpeechPlaybackController.shared.setEngineForTesting(nil)
        fakeEngine = nil
        super.tearDown()
    }

    // MARK: - SpeechPlaybackController

    func testSpeechPlaybackControllerStartStopAndStaleCompletionGuard() {
        var states: [Bool] = []
        let token = SpeechPlaybackController.shared.addStateListener { states.append($0) }
        defer { SpeechPlaybackController.shared.removeStateListener(token) }

        XCTAssertFalse(SpeechPlaybackController.shared.speak("   \n\t  "))
        XCTAssertFalse(SpeechPlaybackController.shared.isSpeaking)
        XCTAssertTrue(fakeEngine.spokenTexts.isEmpty)

        XCTAssertTrue(SpeechPlaybackController.shared.speak("First utterance"))
        XCTAssertTrue(SpeechPlaybackController.shared.isSpeaking)
        XCTAssertEqual(fakeEngine.spokenTexts, ["First utterance"])
        XCTAssertEqual(states, [true])

        let firstToken = fakeEngine.spokenTokens[0]
        XCTAssertTrue(SpeechPlaybackController.shared.speak("Second utterance"))
        let secondToken = fakeEngine.spokenTokens[1]

        // A late cancel/finish callback from the first utterance must not clear the second.
        fakeEngine.simulateFinish(token: firstToken)
        XCTAssertTrue(SpeechPlaybackController.shared.isSpeaking)

        fakeEngine.simulateFinish(token: secondToken)
        XCTAssertFalse(SpeechPlaybackController.shared.isSpeaking)
        XCTAssertEqual(states, [true, false])

        XCTAssertTrue(SpeechPlaybackController.shared.speak("Third utterance"))
        XCTAssertTrue(SpeechPlaybackController.shared.isSpeaking)
        SpeechPlaybackController.shared.stop()
        XCTAssertFalse(SpeechPlaybackController.shared.isSpeaking)
        XCTAssertGreaterThanOrEqual(fakeEngine.stopCount, 1)
    }

    // MARK: - SnippetEditorSheet Listen / Stop pill

    func testSnippetEditorListenPillPlaysTogglesToStopAndStopsOnDismiss() throws {
        let loc = LocalizationManager.shared
        let snippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ":hi",
            replacementText: "Hello from DevType!"
        )
        let group = SnippetGroup(name: "General", snippets: [snippet])

        SnippetEditorSheet.present(
            from: nil,
            existing: snippet,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            completion: { _, _ in .refused(.failed("test host never persists")) }
        )

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)).contains("EditorKeyablePanel")
            }
        )
        let contentView = try XCTUnwrap(panel.contentView)
        contentView.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let views = descendants(of: contentView)
        let buttons = views.compactMap { $0 as? NSButton }
        let cancelButton = try XCTUnwrap(
            buttons.first(where: { $0.action == NSSelectorFromString("cancelTapped") })
        )
        let listenButton = try XCTUnwrap(
            buttons.first(where: { $0.action == NSSelectorFromString("toggleListen:") }) as? ComposerPillButton
        )

        defer {
            if panel.isVisible {
                cancelButton.performClick(nil)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }

        // Fixed panel size remains locked.
        XCTAssertEqual(panel.frame.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)

        // Initial idle state: enabled with Listen title.
        XCTAssertTrue(listenButton.isEnabled)
        XCTAssertEqual(listenButton.title, loc.s("editor.listen"))

        // Clicking Listen starts playback and toggles pill to Stop.
        listenButton.performClick(nil)
        XCTAssertTrue(SpeechPlaybackController.shared.isSpeaking)
        XCTAssertEqual(fakeEngine.spokenTexts, ["Hello from DevType!"])
        XCTAssertEqual(listenButton.title, loc.s("editor.listen.stop"))

        // Clicking Stop halts playback and toggles pill back to Listen.
        listenButton.performClick(nil)
        XCTAssertFalse(SpeechPlaybackController.shared.isSpeaking)
        XCTAssertEqual(listenButton.title, loc.s("editor.listen"))

        // Start playback again, then dismiss the sheet — onDismiss must silence playback.
        listenButton.performClick(nil)
        XCTAssertTrue(SpeechPlaybackController.shared.isSpeaking)
        cancelButton.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(SpeechPlaybackController.shared.isSpeaking)
    }

    // MARK: - Guardrail: no new global Carbon hotkeys

    func testNoNewBuiltInHotkeysWereAdded() {
        XCTAssertEqual(
            BuiltInHotkey.allCases,
            [.inlineSearch, .aiPalette, .voiceDictation],
            "Speech triggers must not register a new global Carbon hotkey."
        )
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }
}
