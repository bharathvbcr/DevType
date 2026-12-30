import Carbon.HIToolbox
import XCTest
@testable import ExpanderEngine

/// The tap is the only observer that can tell a dismissed selection from one that was typed over.
/// It must report clicks and caret moves that reach the field, and nothing else.
final class TapSelectionDismissalTests: TapEventTestCase {
    private var dismissals = 0

    override func setUp() {
        super.setUp()
        dismissals = 0
        engine.onSelectionDismissed = { [weak self] in self?.dismissals += 1 }
    }

    func testClickAndCaretKeysDismissTheSelection() {
        click()
        XCTAssertEqual(dismissals, 1)

        let keys = [
            kVK_Escape, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
            kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown
        ]
        for keyCode in keys {
            dismissals = 0
            key("", keyCode: Int64(keyCode))
            XCTAssertEqual(dismissals, 1, "key code \(keyCode)")
        }
    }

    func testTypingChordsAndSelectionExtensionDoNotDismiss() {
        type("`sl")
        key("c", keyCode: Int64(kVK_ANSI_C), flags: .maskCommand)
        key("\u{7F}", keyCode: Int64(kVK_Delete))
        key("", keyCode: Int64(kVK_F5))
        key("", keyCode: Int64(kVK_RightArrow), flags: .maskShift)
        XCTAssertEqual(dismissals, 0)
    }

    func testKeysThatNeverReachTheFieldDoNotDismiss() {
        key("", keyCode: Int64(kVK_LeftArrow), synthetic: true)
        engine.onEscapeKey = { true }
        key("", keyCode: Int64(kVK_Escape))
        engine.onEscapeKey = nil
        XCTAssertEqual(dismissals, 0)
    }
}
