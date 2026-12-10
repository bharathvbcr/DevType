import Carbon.HIToolbox
import ExpanderEngine
import Foundation
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

final class SpeakSelectionHotkeyTests: XCTestCase {
    private var savedSpeakShortcut: Data?

    override func setUp() {
        super.setUp()
        savedSpeakShortcut = UserDefaults.standard.data(forKey: HotkeyPreferences.speakSelectionKey)
        UserDefaults.standard.removeObject(forKey: HotkeyPreferences.speakSelectionKey)
    }

    override func tearDown() {
        HotkeyBindingApply.commitApplyHook = nil
        if let savedSpeakShortcut {
            UserDefaults.standard.set(savedSpeakShortcut, forKey: HotkeyPreferences.speakSelectionKey)
        } else {
            UserDefaults.standard.removeObject(forKey: HotkeyPreferences.speakSelectionKey)
        }
        super.tearDown()
    }

    private final class MockSpeechSynthesizer: SpeechSynthesizing {
        private(set) var spokenTexts: [String] = []
        private(set) var stopCount = 0
        private var finishHandler: (() -> Void)?
        var isSpeaking: Bool = false

        func speak(_ text: String, onFinished: @escaping () -> Void) {
            spokenTexts.append(text)
            isSpeaking = true
            finishHandler = onFinished
        }

        func stopImmediate() {
            stopCount += 1
            isSpeaking = false
            finishHandler = nil
        }

        func simulateNaturalFinish() {
            isSpeaking = false
            let handler = finishHandler
            finishHandler = nil
            handler?()
        }
    }

    func testSpeakSelectionBuiltInHotkeyDefaultAndPersistence() {
        XCTAssertTrue(BuiltInHotkey.allCases.contains(.speakSelection))
        XCTAssertEqual(BuiltInHotkey.speakSelection.defaultsKey, HotkeyPreferences.speakSelectionKey)
        XCTAssertEqual(HotkeyPreferences.speakSelectionShortcut, .speakSelectionDefault)

        let custom = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_R),
            carbonModifiers: UInt32(controlKey | optionKey)
        )
        HotkeyPreferences.speakSelectionShortcut = custom
        XCTAssertEqual(HotkeyPreferences.speakSelectionShortcut, custom)

        HotkeyPreferences.resetSpeakSelectionShortcut()
        XCTAssertEqual(HotkeyPreferences.speakSelectionShortcut, .speakSelectionDefault)
    }

    func testToggleStartsPlaybackWhenIdleAndStopsImmediatelyWhenSpeaking() {
        let synth = MockSpeechSynthesizer()
        var readCount = 0
        let controller = SpeechPlaybackController(
            synthesizer: synth,
            readSelection: { completion in
                readCount += 1
                completion(.selection(SelectionReader.Result(
                    text: "Hello world",
                    bundleID: "com.apple.TextEdit",
                    isWeakAX: false,
                    source: .live,
                    via: .selectedText
                )))
            }
        )

        XCTAssertEqual(controller.state, .idle)

        // First press while idle reads selection and begins playback.
        controller.toggleSpeakSelection()
        XCTAssertEqual(readCount, 1)
        XCTAssertEqual(synth.spokenTexts, ["Hello world"])
        XCTAssertEqual(controller.state, .speaking)

        // Second press while speaking stops immediately without re-reading.
        controller.toggleSpeakSelection()
        XCTAssertEqual(readCount, 1, "Stopping speech must not read the selection again.")
        XCTAssertEqual(synth.stopCount, 1)
        XCTAssertEqual(controller.state, .idle)
    }

    func testToggleDuringInFlightCaptureCancelsLatePlayback() {
        let synth = MockSpeechSynthesizer()
        var pendingCompletion: ((SelectionReader.Outcome) -> Void)?
        let controller = SpeechPlaybackController(
            synthesizer: synth,
            readSelection: { completion in
                pendingCompletion = completion
            }
        )

        controller.toggleSpeakSelection()
        XCTAssertEqual(controller.state, .capturing)

        // Pressing again before selection capture completes cancels the capture.
        controller.toggleSpeakSelection()
        XCTAssertEqual(controller.state, .idle)

        // Late completion must be ignored.
        pendingCompletion?(.selection(SelectionReader.Result(
            text: "Stale selection",
            bundleID: "com.google.Chrome",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy
        )))
        XCTAssertTrue(synth.spokenTexts.isEmpty)
        XCTAssertEqual(controller.state, .idle)
    }

    func testSelectionFailureReturnsToIdleWithoutSpeaking() {
        let synth = MockSpeechSynthesizer()
        let controller = SpeechPlaybackController(
            synthesizer: synth,
            readSelection: { completion in
                completion(.failure(.emptySelection))
            }
        )

        controller.toggleSpeakSelection()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertTrue(synth.spokenTexts.isEmpty)
    }

    func testNaturalPlaybackFinishAllowsNextToggleToReadAgain() {
        let synth = MockSpeechSynthesizer()
        var readCount = 0
        let controller = SpeechPlaybackController(
            synthesizer: synth,
            readSelection: { completion in
                readCount += 1
                completion(.selection(SelectionReader.Result(
                    text: "Read \(readCount)",
                    bundleID: "com.apple.Safari",
                    isWeakAX: false,
                    source: .cached,
                    via: .selectedText
                )))
            }
        )

        controller.toggleSpeakSelection()
        XCTAssertEqual(controller.state, .speaking)
        XCTAssertEqual(synth.spokenTexts, ["Read 1"])

        synth.simulateNaturalFinish()
        XCTAssertEqual(controller.state, .idle)

        controller.toggleSpeakSelection()
        XCTAssertEqual(readCount, 2)
        XCTAssertEqual(synth.spokenTexts, ["Read 1", "Read 2"])
    }

    func testSpeechPlaybackControllerNeverActivatesAppAndUsesExplicitUserActionReader() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/SpeechPlaybackController.swift")
        XCTAssertFalse(
            source.contains("NSApp.activate"),
            "The speak-selection hotkey must preserve focus and never call NSApp.activate."
        )
        XCTAssertTrue(
            source.contains("SelectionReader.readSelectionForExplicitUserAction"),
            "Speak selection must use the generalized explicit user action selection reader."
        )
        XCTAssertFalse(
            source.contains("readSelectionForExplicitAIAction"),
            "Speak selection must not use the AI-only selection reader entry point."
        )
    }
}
