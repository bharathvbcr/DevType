import Carbon
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

final class InlineCompletionPopoverTests: XCTestCase {
    private var savedInlineCompletionShortcut: Any?

    override func setUp() {
        super.setUp()
        savedInlineCompletionShortcut = UserDefaults.standard.object(
            forKey: HotkeyPreferences.inlineCompletionKey
        )
        UserDefaults.standard.removeObject(forKey: HotkeyPreferences.inlineCompletionKey)
    }

    override func tearDown() {
        if let savedInlineCompletionShortcut {
            UserDefaults.standard.set(
                savedInlineCompletionShortcut,
                forKey: HotkeyPreferences.inlineCompletionKey
            )
        } else {
            UserDefaults.standard.removeObject(forKey: HotkeyPreferences.inlineCompletionKey)
        }
        super.tearDown()
    }

    // MARK: - Popover keyboard state

    func testPopoverStateSelectionNavigationAndBounds() {
        var state = InlineCompletionPopoverState()
        XCTAssertEqual(state.phase, .loading)
        XCTAssertNil(state.selectedCandidate)
        XCTAssertFalse(state.moveSelection(delta: 1))

        state.applyCandidates(["first", "second", "third", "fourth"])
        XCTAssertEqual(state.candidates, ["first", "second", "third"])
        XCTAssertEqual(state.selectedIndex, 0)
        XCTAssertEqual(state.selectedCandidate, "first")

        XCTAssertTrue(state.moveSelection(delta: 1))
        XCTAssertEqual(state.selectedCandidate, "second")

        XCTAssertTrue(state.moveSelection(delta: 1))
        XCTAssertEqual(state.selectedCandidate, "third")

        // Wraps from end back to 0.
        XCTAssertTrue(state.moveSelection(delta: 1))
        XCTAssertEqual(state.selectedCandidate, "first")

        // Wraps backward from 0 to last.
        XCTAssertTrue(state.moveSelection(delta: -1))
        XCTAssertEqual(state.selectedCandidate, "third")

        XCTAssertTrue(state.select(index: 1))
        XCTAssertEqual(state.selectedCandidate, "second")
        XCTAssertFalse(state.select(index: 5))
        XCTAssertFalse(state.select(index: -1))

        state.applyFailure("No suggestions")
        XCTAssertEqual(state.phase, .failed("No suggestions"))
        XCTAssertNil(state.selectedCandidate)
    }

    // MARK: - Inline completion hotkey default

    func testInlineCompletionHotkeyDefaultsToOptionSpace() {
        XCTAssertEqual(
            HotkeyPreferences.inlineCompletionShortcut,
            DevTypeShortcut.inlineCompletionDefault
        )
        XCTAssertEqual(DevTypeShortcut.inlineCompletionDefault.keyCode, UInt32(kVK_Space))
        XCTAssertEqual(DevTypeShortcut.inlineCompletionDefault.modifiers, UInt32(optionKey))
        XCTAssertEqual(BuiltInHotkey.inlineCompletion.fallback, .inlineCompletionDefault)
    }

    // MARK: - Phase 2 pause controller

    func testPauseControllerFiresAfterDelayForAllowlistedApp() {
        let queue = DispatchQueue(label: "test.inlineCompletion.pause.fire")
        let fired = expectation(description: "Pause trigger fires for allowlisted app")
        var triggeredBundle: String?

        let controller = InlineCompletionPauseController(
            delaySeconds: 0.03,
            queue: queue,
            isAllowed: { $0 == "com.apple.Notes" },
            isSecureInputActive: { false },
            isOverlayActive: { false },
            onPauseTriggered: { bundleID in
                triggeredBundle = bundleID
                fired.fulfill()
            }
        )

        controller.handleTypingActivity(bundleID: "com.apple.Notes", isTypingCharacter: true)
        XCTAssertTrue(controller.hasPendingTimer)

        wait(for: [fired], timeout: 1.0)
        XCTAssertEqual(triggeredBundle, "com.apple.Notes")
    }

    func testPauseControllerCancelsOnCaretResetSecureInputAndNonAllowlistedApp() {
        let queue = DispatchQueue(label: "test.inlineCompletion.pause.cancel")
        var fireCount = 0
        var secureInput = false

        let controller = InlineCompletionPauseController(
            delaySeconds: 0.04,
            queue: queue,
            isAllowed: { $0 == "com.apple.Notes" },
            isSecureInputActive: { secureInput },
            isOverlayActive: { false },
            onPauseTriggered: { _ in
                fireCount += 1
            }
        )

        // Non-allowlisted app never arms a timer.
        controller.handleTypingActivity(bundleID: "com.apple.Safari", isTypingCharacter: true)
        XCTAssertFalse(controller.hasPendingTimer)

        // Caret reset (non-typing key) cancels an armed timer immediately.
        controller.handleTypingActivity(bundleID: "com.apple.Notes", isTypingCharacter: true)
        XCTAssertTrue(controller.hasPendingTimer)
        controller.handleTypingActivity(bundleID: "com.apple.Notes", isTypingCharacter: false)
        XCTAssertFalse(controller.hasPendingTimer)

        // Secure Input active when timer fires blocks trigger.
        secureInput = true
        controller.handleTypingActivity(bundleID: "com.apple.Notes", isTypingCharacter: true)

        let settled = expectation(description: "Wait past debounce window")
        queue.asyncAfter(deadline: .now() + 0.1) {
            settled.fulfill()
        }
        wait(for: [settled], timeout: 1.0)
        XCTAssertEqual(fireCount, 0)
    }
}
