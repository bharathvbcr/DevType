import ApplicationServices
import XCTest
@testable import ExpanderEngine

/// §3.1 undo hardening — the policies added after the "Sch`slm" incident (2026-08-11).
///
/// The incident class: an undo whose erase geometry assumes "the caret sits immediately after
/// `injectedText`" runs when that premise is false, eats the wrong span, and restores the trigger
/// onto a remnant. Four independent ways the premise breaks, four guards:
///
///  1. Text typed after the expansion, readable field  → strict precondition + widening
///     (`insertionPointFollowsExpectedText: false`, `widenedUndo`).
///  2. Text typed after the expansion, AX-opaque field → input-event counter refuses blind undo
///     (`undoEraseRefusalReason`).
///  3. Trailing keys / mid-text cursor placement       → no undo point recorded at all
///     (`undoPointAllowed`).
///  4. Caret moved by mouse click                      → record cleared at the tap
///     (EventTapEngine mouse branch — wiring, not unit-testable here).
final class UndoHardeningTests: XCTestCase {

    // MARK: - undoPointAllowed (guard 3)

    func testPlainExpansionIsUndoable() {
        XCTAssertTrue(ExpansionUndoPolicy.undoPointAllowed(
            trailingKeys: [], cursorOffset: nil, totalUTF16: 9
        ))
    }

    func testTrailingKeysForbidAnUndoPoint() {
        // An Enter posted after the text may have submitted a form; Tab may have moved focus.
        // Either way the caret is no longer ours to reason about, with or without {{cursor}}.
        XCTAssertFalse(ExpansionUndoPolicy.undoPointAllowed(
            trailingKeys: ["\r"], cursorOffset: nil, totalUTF16: 9
        ))
        XCTAssertFalse(ExpansionUndoPolicy.undoPointAllowed(
            trailingKeys: ["\t", "\t"], cursorOffset: nil, totalUTF16: 9
        ))
        XCTAssertFalse(ExpansionUndoPolicy.undoPointAllowed(
            trailingKeys: ["\r"], cursorOffset: 4, totalUTF16: 9
        ))
    }

    func testMidTextCursorPlacementAllowsAnUndoPoint() {
        // Mid-text {{cursor}} (0 <= cursorOffset <= totalUTF16) is undoable because performUndo
        // advances the caret to the end of injectedText before erasing.
        XCTAssertTrue(ExpansionUndoPolicy.undoPointAllowed(
            trailingKeys: [], cursorOffset: 0, totalUTF16: 9
        ))
        XCTAssertTrue(ExpansionUndoPolicy.undoPointAllowed(
            trailingKeys: [], cursorOffset: 4, totalUTF16: 9
        ))
    }

    func testOutOfBoundsCursorOffsetForbidsAnUndoPoint() {
        XCTAssertFalse(ExpansionUndoPolicy.undoPointAllowed(
            trailingKeys: [], cursorOffset: -1, totalUTF16: 9
        ))
        XCTAssertFalse(ExpansionUndoPolicy.undoPointAllowed(
            trailingKeys: [], cursorOffset: 10, totalUTF16: 9
        ))
    }

    func testCursorPlacedExactlyAtTheEndStaysUndoable() {
        // Offset == length is "caret after the last character" — the premise holds.
        XCTAssertTrue(ExpansionUndoPolicy.undoPointAllowed(
            trailingKeys: [], cursorOffset: 9, totalUTF16: 9
        ))
    }

    // MARK: - undoEraseRefusalReason (guard 2)

    func testCleanPreconditionProceedsRegardlessOfInputCount() {
        // A readable field that verifies is the strongest evidence there is — the counter is
        // only a stand-in for evidence AX cannot provide.
        XCTAssertNil(ExpansionUndoPolicy.undoEraseRefusalReason(
            result: .ok, inputEventsSinceExpansion: 12
        ))
    }

    func testMismatchAlwaysRefuses() {
        XCTAssertNotNil(ExpansionUndoPolicy.undoEraseRefusalReason(
            result: .mismatch("field holds other text"), inputEventsSinceExpansion: 0
        ))
    }

    func testOpaqueFieldWithNoInputSinceExpansionMayProceedBlind() {
        // Pre-existing §3.1 behaviour, now with its premise actually enforced: zero input events
        // (and clicks clear the record) mean the caret provably still sits after the injection.
        XCTAssertNil(ExpansionUndoPolicy.undoEraseRefusalReason(
            result: .unavailable("AXValue unreadable"), inputEventsSinceExpansion: 0
        ))
    }

    func testOpaqueFieldWithInputSinceExpansionRefusesBlindUndo() {
        // The "Sch`slm" shape in a host where no precondition read can catch it: input landed,
        // the field cannot be read, so the erase span is unknowable. Refuse.
        let reason = ExpansionUndoPolicy.undoEraseRefusalReason(
            result: .unavailable("AXValue unreadable"), inputEventsSinceExpansion: 3
        )
        XCTAssertNotNil(reason)
        XCTAssertTrue(
            reason?.contains("3 input event") == true,
            "The refusal must carry the evidence count for diagnostics, got \(reason ?? "nil")"
        )
    }

    func testSingleInputEventIsEnoughToRefuseBlindUndo() {
        // The type-ahead replay case: one held character replayed after delivery is one unit
        // sitting between the injected text and the caret — one unit of mis-erase.
        XCTAssertNotNil(ExpansionUndoPolicy.undoEraseRefusalReason(
            result: .unavailable("no focused element"), inputEventsSinceExpansion: 1
        ))
    }

    // MARK: - Mid-text {{cursor}} prepareUndo

    func testMidTextCursorPrepareUndoVerifiesFullSpanAroundCursor() {
        let injected = "func () {\n\n}"
        let record = TextInjectionPipeline.LastExpansion(
            erasePlan: ErasePlan(text: ":func"),
            injectedText: injected,
            triggerText: ":func",
            bundleID: "com.apple.TextEdit",
            cursorOffset: 5
        )
        let fieldValue = "let x = 1\n" + injected
        let caretAtMidText = "let x = 1\n".utf16.count + 5

        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record,
                originalRange: NSRange(location: caretAtMidText, length: 0),
                inputEvents: 0,
                field: (fieldValue, caretAtMidText, 0)
            ),
            .replacement(ErasePlan(text: injected), ":func")
        )
    }

    func testMidTextCursorPrepareUndoAtStartOfInjectedText() {
        let injected = "a😀b"
        let record = TextInjectionPipeline.LastExpansion(
            erasePlan: ErasePlan(text: ":em"),
            injectedText: injected,
            triggerText: ":em",
            bundleID: "com.apple.TextEdit",
            cursorOffset: 0
        )
        let fieldValue = "hi " + injected
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record,
                originalRange: NSRange(location: 3, length: 0),
                inputEvents: 0,
                field: (fieldValue, 3, 0)
            ),
            .replacement(ErasePlan(text: injected), ":em")
        )
    }

    func testMidTextCursorPrepareUndoRefusesMismatchOrShortTailInReadableField() {
        let injected = "func () {}"
        let record = TextInjectionPipeline.LastExpansion(
            erasePlan: ErasePlan(text: ":func"),
            injectedText: injected,
            triggerText: ":func",
            bundleID: "com.apple.TextEdit",
            cursorOffset: 5
        )
        // Surrounding text changed.
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record,
                originalRange: NSRange(location: 5, length: 0),
                inputEvents: 0,
                field: ("func xx {}", 5, 0)
            ),
            .refused(.verification)
        )
        // Caret moved near end so fewer than utf16AfterCursor units remain in readable field.
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record,
                originalRange: NSRange(location: 8, length: 0),
                inputEvents: 0,
                field: ("prefix func () {}", 15, 0)
            ),
            .refused(.verification)
        )
        // Active selection always refuses.
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record,
                originalRange: NSRange(location: 5, length: 0),
                inputEvents: 0,
                field: ("func () {}", 5, 2)
            ),
            .refused(.selection)
        )
    }

    func testMidTextCursorPrepareUndoProceedsInOpaqueFieldOnlyWithZeroInput() {
        let injected = "func () {}"
        let record = TextInjectionPipeline.LastExpansion(
            erasePlan: ErasePlan(text: ":func"),
            injectedText: injected,
            triggerText: ":func",
            bundleID: "com.google.Chrome",
            cursorOffset: 5
        )
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record,
                originalRange: nil,
                inputEvents: 0,
                field: (nil, nil, nil)
            ),
            .replacement(ErasePlan(text: injected), ":func")
        )
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record,
                originalRange: nil,
                inputEvents: 1,
                field: (nil, nil, nil)
            ),
            .refused(.verification)
        )
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record,
                originalRange: NSRange(location: 5, length: 0),
                inputEvents: 1,
                field: ("func a() {}", 6, 0)
            ),
            .refused(.verification)
        )
    }

    // MARK: - HIDKeyPoster.rightArrowCount

    func testRightArrowCountMatchesGraphemesAfterCursorOffset() {
        XCTAssertEqual(HIDKeyPoster.rightArrowCount(text: "func () {}", cursorOffset: 5), 5)
        XCTAssertEqual(HIDKeyPoster.rightArrowCount(text: "a😀b", cursorOffset: 1), 2)
        XCTAssertEqual(HIDKeyPoster.rightArrowCount(text: "a😀b", cursorOffset: 0), 3)
        XCTAssertEqual(HIDKeyPoster.rightArrowCount(text: "x👨‍👩‍👧", cursorOffset: 1), 1)
        XCTAssertEqual(HIDKeyPoster.rightArrowCount(text: "前\u{20BB7}後", cursorOffset: 1), 2)
        XCTAssertEqual(HIDKeyPoster.rightArrowCount(text: "cafe\u{0301}", cursorOffset: 3), 1)
        XCTAssertEqual(HIDKeyPoster.rightArrowCount(text: "go 🇺🇸", cursorOffset: 3), 1)
        // End and out-of-bounds offsets need zero right arrows.
        XCTAssertEqual(HIDKeyPoster.rightArrowCount(text: "abc", cursorOffset: 3), 0)
        XCTAssertEqual(HIDKeyPoster.rightArrowCount(text: "abc", cursorOffset: 99), 0)
        XCTAssertEqual(HIDKeyPoster.rightArrowCount(text: "abc", cursorOffset: -1), 0)
        XCTAssertEqual(HIDKeyPoster.rightArrowCount(text: "", cursorOffset: 0), 0)
    }

    func testRightArrowCountIsInverseOfLeftArrowCount() {
        let samples = ["func () {\n\n}", "a😀b", "x👨‍👩‍👧y", "前\u{20BB7}後", "cafe\u{0301}!", "go 🇺🇸🇰🇷"]
        for text in samples {
            let total = text.utf16.count
            for offset in 0..<total {
                XCTAssertEqual(
                    HIDKeyPoster.rightArrowCount(text: text, cursorOffset: offset),
                    HIDKeyPoster.leftArrowCount(text: text, utf16OffsetFromEnd: total - offset),
                    "text=\(text) offset=\(offset)"
                )
            }
        }
    }

    // MARK: - AXTextWriter.attemptAXAdvanceCaret

    func testAttemptAXAdvanceCaretMovesCollapsedCaretAndRejectsUnsafeStates() {
        let element = AXUIElementCreateApplication(4_242)
        var currentRange = CFRange(location: 5, length: 0)
        var writtenRange: CFRange?
        let writer = AXTextWriter(access: .init(
            role: { _ in "AXTextArea" },
            selectedRange: { _ in currentRange },
            setSelectedRange: { _, range in
                writtenRange = range
                currentRange = range
                return .success
            },
            value: { _ in "func () {}" },
            setSelectedText: { _, _ in .success },
            selectedText: { _ in nil }
        ))
        XCTAssertTrue(writer.attemptAXAdvanceCaret(byUTF16Offset: 5, focus: .resolved(element)))
        XCTAssertEqual(writtenRange?.location, 10)
        XCTAssertEqual(writtenRange?.length, 0)

        // Non-empty selection must fail closed without writing.
        writtenRange = nil
        let selectedWriter = AXTextWriter(access: .init(
            role: { _ in "AXTextArea" },
            selectedRange: { _ in CFRange(location: 5, length: 2) },
            setSelectedRange: { _, range in
                writtenRange = range
                return .success
            },
            value: { _ in "func () {}" },
            setSelectedText: { _, _ in .success },
            selectedText: { _ in nil }
        ))
        XCTAssertFalse(selectedWriter.attemptAXAdvanceCaret(byUTF16Offset: 5, focus: .resolved(element)))
        XCTAssertNil(writtenRange)

        // Readable AXValue shorter than target location falls back to HID.
        let shortValueWriter = AXTextWriter(access: .init(
            role: { _ in "AXTextArea" },
            selectedRange: { _ in CFRange(location: 5, length: 0) },
            setSelectedRange: { _, range in
                writtenRange = range
                return .success
            },
            value: { _ in "func " },
            setSelectedText: { _, _ in .success },
            selectedText: { _ in nil }
        ))
        XCTAssertFalse(shortValueWriter.attemptAXAdvanceCaret(byUTF16Offset: 5, focus: .resolved(element)))
        XCTAssertNil(writtenRange)
    }

    // MARK: - Image snippet prepareUndo

    func testImageExpansionPrepareUndoReturnsCountedSingleBackspace() {
        let record = TextInjectionPipeline.LastExpansion(
            erasePlan: ErasePlan(text: ":logo"),
            injectedText: "",
            triggerText: ":logo ",
            bundleID: "com.apple.Notes",
            isImageExpansion: true
        )
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record,
                originalRange: nil,
                inputEvents: 0,
                field: (nil, nil, nil)
            ),
            .replacement(.counted(1), ":logo ")
        )
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record,
                originalRange: NSRange(location: 1, length: 0),
                inputEvents: 0,
                field: ("\u{FFFC}", 1, 0)
            ),
            .replacement(.counted(1), ":logo ")
        )
    }

    func testImageExpansionPrepareUndoRefusesAfterInputOrSelection() {
        let record = TextInjectionPipeline.LastExpansion(
            erasePlan: ErasePlan(text: ":logo"),
            injectedText: "",
            triggerText: ":logo",
            bundleID: "com.apple.Notes",
            isImageExpansion: true
        )
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record,
                originalRange: nil,
                inputEvents: 1,
                field: (nil, nil, nil)
            ),
            .refused(.verification)
        )
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record,
                originalRange: NSRange(location: 0, length: 1),
                inputEvents: 0,
                field: ("\u{FFFC}", 0, 1)
            ),
            .refused(.selection)
        )
    }

    func testImageExpansionPrepareUndoRefusesWhenNoAttachmentPrecedesTheCaret() {
        let record = TextInjectionPipeline.LastExpansion(
            erasePlan: ErasePlan(text: ":logo"),
            injectedText: "",
            triggerText: ":logo",
            bundleID: "com.apple.Notes",
            isImageExpansion: true
        )
        // The paste never landed: the character before the caret is the user's own text, and
        // the single undo Backspace would delete it.
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record, originalRange: nil, inputEvents: 0, field: ("hello", 5, 0)
            ),
            .refused(.verification)
        )
        // The attachment is in the field but not right before the caret.
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record, originalRange: nil, inputEvents: 0, field: ("a\u{FFFC}b", 3, 0)
            ),
            .refused(.verification)
        )
        // Caret at the very start: nothing to delete.
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record, originalRange: nil, inputEvents: 0, field: ("\u{FFFC}", 0, 0)
            ),
            .refused(.verification)
        )
        // The attachment right before the caret is what the Backspace may remove.
        XCTAssertEqual(
            ExpansionUndoPolicy.prepareUndo(
                record: record, originalRange: nil, inputEvents: 0, field: ("a\u{FFFC}b", 2, 0)
            ),
            .replacement(.counted(1), ":logo")
        )
    }

    func testImageUndoPointRequiresAConfirmedPaste() {
        XCTAssertTrue(ExpansionUndoPolicy.imageUndoPointAllowed(outcome: .succeeded))
        XCTAssertFalse(
            ExpansionUndoPolicy.imageUndoPointAllowed(outcome: .postedUnverified),
            "an unverified paste may never have landed; its blind Backspace would eat the user's text"
        )
        XCTAssertFalse(ExpansionUndoPolicy.imageUndoPointAllowed(outcome: .failedSilent))
    }

    // MARK: - Cursor placement after an arrow burst

    func testAPartialArrowBurstLeavesNoUndoPoint() {
        XCTAssertEqual(
            TextInjectionPipeline.CursorPlacement.afterArrowBurst(offset: 5, requested: 5, posted: 5),
            .placed(5)
        )
        // Nothing posted: the caret stayed at the end of the injected text.
        XCTAssertEqual(
            TextInjectionPipeline.CursorPlacement.afterArrowBurst(offset: 5, requested: 5, posted: 0),
            .atEnd
        )
        // Stopped partway: the caret is at an unrecorded mid-text position.
        let partial = TextInjectionPipeline.CursorPlacement.afterArrowBurst(offset: 5, requested: 5, posted: 2)
        XCTAssertEqual(partial, .lost)
        XCTAssertFalse(partial.caretKnown)
        XCTAssertNil(partial.offset)
    }
}
