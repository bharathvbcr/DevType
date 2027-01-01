import AppKit
import ApplicationServices
import XCTest
@testable import ExpanderEngine

/// The brokered ⌘C tier — the read of last resort behind the whole AX ladder.
///
/// The policy under test is deliberately narrow: the fallback may run **only** when the app
/// published no focused AX element at all. An AX answer of "focus is readable and nothing is
/// selected" must be believed — VS Code-family editors treat ⌘C with no selection as "copy the
/// current line", and surfacing that line as the user's "selection" would hand the transform
/// text the user never chose.
final class ClipboardFallbackTests: XCTestCase {

    // MARK: - Gate policy

    func testFallbackRunsOnlyForNoFocusedElementAndUnsupportedSelectionAttribute() {
        for allowed in [
            SelectionReader.Failure.noFocusedElement,
            SelectionReader.Failure.selectionAttributeUnsupported
        ] {
            XCTAssertTrue(
                SelectionReader.shouldAttemptClipboardFallback(
                    failure: allowed,
                    frontmostIsOwnProcess: false,
                    canPostEvents: true,
                    secureInputActive: false,
                    sourceAppStillFrontmost: true
                ),
                "\(allowed.diagnosticLabel) should authorize the brokered copy fallback"
            )
        }
        // Every other failure keeps its own meaning. `.emptySelection` above all — that is the
        // VS Code copy-a-line-you-never-selected case.
        let never: [SelectionReader.Failure] = [
            .emptySelection, .accessibilityUntrusted, .secureInputActive,
            .concealedSelection, .appMuted("com.example"), .noSourceSelection,
            .selectionTooLarge(1)
        ]
        for failure in never {
            XCTAssertFalse(
                SelectionReader.shouldAttemptClipboardFallback(
                    failure: failure,
                    frontmostIsOwnProcess: false,
                    canPostEvents: true,
                    secureInputActive: false,
                    sourceAppStillFrontmost: true
                ),
                "\(failure.diagnosticLabel) must never trigger a synthetic copy"
            )
        }
    }

    func testEveryGateBlocksIndependently() {
        // Our own panel frontmost: the ⌘C would land on DevType itself.
        XCTAssertFalse(
            SelectionReader.shouldAttemptClipboardFallback(
                failure: .noFocusedElement,
                frontmostIsOwnProcess: true,
                canPostEvents: true,
                secureInputActive: false,
                sourceAppStillFrontmost: true
            )
        )
        // Post Events revoked mid-session: nothing to post with.
        XCTAssertFalse(
            SelectionReader.shouldAttemptClipboardFallback(
                failure: .noFocusedElement,
                frontmostIsOwnProcess: false,
                canPostEvents: false,
                secureInputActive: false,
                sourceAppStillFrontmost: true
            )
        )
        // Secure Input engaged while the AX ladder was failing: the re-check is live, not the
        // value captured at read start.
        XCTAssertFalse(
            SelectionReader.shouldAttemptClipboardFallback(
                failure: .noFocusedElement,
                frontmostIsOwnProcess: false,
                canPostEvents: true,
                secureInputActive: true,
                sourceAppStillFrontmost: true
            )
        )
        // The user moved to another app while AX probing was in flight.
        XCTAssertFalse(
            SelectionReader.shouldAttemptClipboardFallback(
                failure: .noFocusedElement,
                frontmostIsOwnProcess: false,
                canPostEvents: true,
                secureInputActive: false,
                sourceAppStillFrontmost: false
            )
        )
    }

    func testFallbackPolicyExhaustiveBooleanMatrixHasExactlyTwoAuthorizedStates() {
        let failures: [SelectionReader.Failure] = [
            .accessibilityUntrusted,
            .secureInputActive,
            .concealedSelection,
            .appMuted("muted.example"),
            .noFocusedElement,
            .selectionAttributeUnsupported,
            .noSourceSelection,
            .emptySelection,
            .selectionTooLarge(SelectionReader.maxSelectionCharacters + 1)
        ]
        var authorized: [(SelectionReader.Failure, Bool, Bool, Bool, Bool)] = []

        for failure in failures {
            for ownProcess in [false, true] {
                for canPost in [false, true] {
                    for secureInput in [false, true] {
                        for sourceMatches in [false, true] {
                            if SelectionReader.shouldAttemptClipboardFallback(
                                failure: failure,
                                frontmostIsOwnProcess: ownProcess,
                                canPostEvents: canPost,
                                secureInputActive: secureInput,
                                sourceAppStillFrontmost: sourceMatches
                            ) {
                                authorized.append((
                                    failure, ownProcess, canPost, secureInput, sourceMatches
                                ))
                            }
                        }
                    }
                }
            }
        }

        XCTAssertEqual(authorized.count, 2)
        XCTAssertEqual(
            authorized.map(\.0),
            [.noFocusedElement, .selectionAttributeUnsupported]
        )
        for state in authorized {
            XCTAssertFalse(state.1)
            XCTAssertTrue(state.2)
            XCTAssertFalse(state.3)
            XCTAssertTrue(state.4)
        }
    }

    // MARK: - Source-focus recovery

    func testFocusRecoveryReadsOnlyTheExactLiveSourceProcess() {
        XCTAssertEqual(
            SelectionReader.sourceFocusRetryDecision(
                sourcePID: 42,
                frontmostPID: 42,
                sourceTerminated: false,
                remainingPolls: 0
            ),
            .read,
            "An exact match is safe even on the last permitted poll."
        )
        XCTAssertEqual(
            SelectionReader.sourceFocusRetryDecision(
                sourcePID: 42,
                frontmostPID: 7,
                sourceTerminated: false,
                remainingPolls: 2
            ),
            .wait(remainingPolls: 1)
        )
        XCTAssertEqual(
            SelectionReader.sourceFocusRetryDecision(
                sourcePID: 42,
                frontmostPID: nil,
                sourceTerminated: false,
                remainingPolls: 1
            ),
            .wait(remainingPolls: 0),
            "A transient nil from NSWorkspace consumes budget; it never authorizes a read."
        )
    }

    func testFocusRecoveryFailsClosedForTerminationInvalidPIDsAndInvalidBudgets() {
        let failures: [SelectionReader.SourceFocusRetryDecision] = [
            SelectionReader.sourceFocusRetryDecision(
                sourcePID: 42,
                frontmostPID: 42,
                sourceTerminated: true,
                remainingPolls: 1
            ),
            SelectionReader.sourceFocusRetryDecision(
                sourcePID: 0,
                frontmostPID: 0,
                sourceTerminated: false,
                remainingPolls: 1
            ),
            SelectionReader.sourceFocusRetryDecision(
                sourcePID: -1,
                frontmostPID: -1,
                sourceTerminated: false,
                remainingPolls: 1
            ),
            SelectionReader.sourceFocusRetryDecision(
                sourcePID: 42,
                frontmostPID: 7,
                sourceTerminated: false,
                remainingPolls: 0
            ),
            SelectionReader.sourceFocusRetryDecision(
                sourcePID: 42,
                frontmostPID: 7,
                sourceTerminated: false,
                remainingPolls: -1
            ),
            SelectionReader.sourceFocusRetryDecision(
                sourcePID: 42,
                frontmostPID: 7,
                sourceTerminated: false,
                remainingPolls: SelectionReader.sourceFocusMaxPolls + 1
            ),
        ]
        XCTAssertEqual(failures, Array(repeating: .fail, count: failures.count))
    }

    func testFocusRecoveryBudgetIsPositiveAndCappedAtOneSecond() {
        XCTAssertGreaterThan(SelectionReader.sourceFocusMaxPolls, 0)
        XCTAssertGreaterThan(SelectionReader.sourceFocusPollInterval, 0)
        XCTAssertLessThanOrEqual(
            Double(SelectionReader.sourceFocusMaxPolls)
                * SelectionReader.sourceFocusPollInterval,
            1.0
        )
    }

    func testFrontmostProcessMatchFailsClosedForUnknownAndInvalidIdentities() {
        XCTAssertTrue(PasteboardBroker.frontmostProcessMatches(expectedPID: 42, actualPID: 42))
        XCTAssertFalse(PasteboardBroker.frontmostProcessMatches(expectedPID: 42, actualPID: 7))
        XCTAssertFalse(PasteboardBroker.frontmostProcessMatches(expectedPID: 42, actualPID: nil))
        XCTAssertFalse(PasteboardBroker.frontmostProcessMatches(expectedPID: 0, actualPID: 0))
        XCTAssertFalse(PasteboardBroker.frontmostProcessMatches(expectedPID: -1, actualPID: -1))
    }

    // MARK: - Capture → outcome

    func testCapturedTextBecomesAClipboardSourcedSelection() {
        let outcome = SelectionReader.outcomeForClipboardCapture(
            text: "make this prompt sharper",
            bundleID: "com.google.antigravity",
            isWeakAX: { _ in true }
        )
        XCTAssertEqual(outcome?.result?.text, "make this prompt sharper")
        XCTAssertEqual(outcome?.result?.source, .clipboard)
        XCTAssertEqual(outcome?.result?.via, .clipboardCopy)
        XCTAssertEqual(outcome?.result?.bundleID, "com.google.antigravity")
        XCTAssertEqual(outcome?.result?.isWeakAX, true)
        if let outcome {
            XCTAssertEqual(
                SelectionReader.describe(outcome), "clipboard",
                "The diagnostic outcome label must say the text came off the board, not from AX."
            )
        }
    }

    func testBlankCaptureKeepsTheOriginalFailure() {
        XCTAssertNil(SelectionReader.outcomeForClipboardCapture(text: nil, bundleID: "a"))
        XCTAssertNil(SelectionReader.outcomeForClipboardCapture(text: "", bundleID: "a"))
        XCTAssertNil(
            SelectionReader.outcomeForClipboardCapture(text: " \n\u{200B}", bundleID: "a"),
            "A whitespace answer to ⌘C is not a selection, and must not repaint the failure "
                + "as emptySelection either."
        )
    }

    func testOversizedCaptureIsRefusedByNameNotSilentlyDropped() {
        let huge = String(repeating: "x", count: SelectionReader.maxSelectionCharacters + 1)
        let outcome = SelectionReader.outcomeForClipboardCapture(text: huge, bundleID: "a")
        XCTAssertEqual(outcome?.failure, .selectionTooLarge(huge.count))

        let atLimit = String(repeating: "y", count: SelectionReader.maxSelectionCharacters)
        XCTAssertNotNil(
            SelectionReader.outcomeForClipboardCapture(text: atLimit, bundleID: "a")?.result
        )
    }

    // MARK: - Labels

    func testClipboardLabelsAreDistinctAndStable() {
        XCTAssertEqual(SelectionReader.ReadVia.clipboardCopy.rawValue, "clipboardCopy")
        XCTAssertEqual(SelectionReader.Source.clipboard.rawValue, "clipboard")

        let outcomes: [PasteboardBroker.CopyCaptureOutcome] = [
            .captured("x"), .boardUnchanged, .noStringOnBoard, .concealedPayload, .postFailed,
            .sourceAppChanged, .secureInputActive, .clipboardChanged
        ]
        XCTAssertEqual(PasteboardBroker.CopyCaptureOutcome.concealedPayload.diagnosticLabel, "concealed")
        XCTAssertEqual(Set(outcomes.map(\.diagnosticLabel)).count, outcomes.count)
    }

    // MARK: - Restore verification policy

    func testRestoreOnlyWhenTheBoardStillShowsOurObservedCopy() {
        XCTAssertTrue(
            PasteboardBroker.shouldRestoreAfterCopyCapture(
                changeCountNow: 7, changeCountAfterCopy: 7
            )
        )
        XCTAssertFalse(
            PasteboardBroker.shouldRestoreAfterCopyCapture(
                changeCountNow: 8, changeCountAfterCopy: 7
            ),
            "Another writer got there after the capture; restoring would eat their data to "
                + "clean up after ours."
        )
    }

    // MARK: - Capture mechanics against a real (private) pasteboard

    /// A unique named pasteboard per test: the general board belongs to the user running the
    /// tests, and these tests exist precisely to prove we do not trample clipboards.
    private func makePasteboard(_ function: String = #function) -> NSPasteboard {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("devtype.test.\(function).\(UUID().uuidString)"))
        pasteboard.clearContents()
        return pasteboard
    }

    func testFocusTheftStopsBeforePostingOrTouchingTheClipboard() {
        let pasteboard = makePasteboard()
        pasteboard.setString("user clipboard", forType: .string)
        let before = pasteboard.changeCount
        var postRan = false

        let outcome = PasteboardBroker().captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 42,
            timeout: 5,
            pollInterval: 0.005,
            frontmostPIDProvider: { 7 },
            secureInputProvider: { false },
            postCopy: {
                postRan = true
                return true
            }
        )

        XCTAssertEqual(outcome, .sourceAppChanged)
        XCTAssertFalse(postRan)
        XCTAssertEqual(pasteboard.changeCount, before)
        XCTAssertEqual(pasteboard.string(forType: .string), "user clipboard")
    }

    func testLateSecureInputStopsBeforePostingOrTouchingTheClipboard() {
        let pasteboard = makePasteboard()
        pasteboard.setString("user clipboard", forType: .string)
        let before = pasteboard.changeCount
        var postRan = false

        let outcome = PasteboardBroker().captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 42,
            timeout: 5,
            pollInterval: 0.005,
            frontmostPIDProvider: { 42 },
            secureInputProvider: { true },
            postCopy: {
                postRan = true
                return true
            }
        )

        XCTAssertEqual(outcome, .secureInputActive)
        XCTAssertFalse(postRan)
        XCTAssertEqual(pasteboard.changeCount, before)
        XCTAssertEqual(pasteboard.string(forType: .string), "user clipboard")
    }

    func testCaptureReadsTheCopyAndRestoresThePriorClipboard() {
        let pasteboard = makePasteboard()
        pasteboard.setString("user's precious clipboard", forType: .string)

        let broker = PasteboardBroker()
        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                // The "target app" answering ⌘C.
                pasteboard.clearContents()
                pasteboard.setString("the selection", forType: .string)
                return true
            }
        )

        XCTAssertEqual(outcome, .captured("the selection"))
        XCTAssertEqual(
            pasteboard.string(forType: .string), "user's precious clipboard",
            "The capture is a read, not a clipboard mutation the user can observe afterwards."
        )
    }

    func testUnansweredCopyLeavesTheBoardCompletelyUntouched() {
        let pasteboard = makePasteboard()
        pasteboard.setString("still here", forType: .string)
        let before = pasteboard.changeCount

        let broker = PasteboardBroker()
        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.05,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: { true }  // posted, but the app never writes the board
        )

        XCTAssertEqual(outcome, .boardUnchanged)
        XCTAssertEqual(
            pasteboard.changeCount, before,
            "No write happened, so not even a restore may touch the board."
        )
        XCTAssertEqual(pasteboard.string(forType: .string), "still here")
    }

    /// An expansion's scheduled restore moves `changeCount` just as an answered ⌘C does. Firing
    /// mid-capture it used to return the user's old clipboard as their selection.
    func testPendingRestoreFiringDuringCaptureIsNotReadAsTheSelection() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString("old clipboard", forType: .string)
        let broker = PasteboardBroker()
        let ticket = try XCTUnwrap(broker.publishPayload(
            on: pasteboard, representations: [(.string, Data("expansion payload".utf8))]
        ))

        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.05,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                broker.restore(ticket) // the scheduled restore; the app itself never answers
                return true
            }
        )

        XCTAssertEqual(outcome, .boardUnchanged)
        XCTAssertEqual(pasteboard.string(forType: .string), "old clipboard")
    }

    func testCaptureOverAPendingPayloadReturnsTheUsersClipboardAfterwards() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString("old clipboard", forType: .string)
        let broker = PasteboardBroker()
        let ticket = try XCTUnwrap(broker.publishPayload(
            on: pasteboard, representations: [(.string, Data("expansion payload".utf8))]
        ))

        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                pasteboard.clearContents()
                pasteboard.setString("the selection", forType: .string)
                return true
            }
        )
        XCTAssertEqual(outcome, .captured("the selection"))
        XCTAssertEqual(pasteboard.string(forType: .string), "old clipboard")

        broker.restore(ticket)
        XCTAssertEqual(pasteboard.string(forType: .string), "old clipboard", "The late restore has nothing left to do")
    }

    /// A capture that was never going to post must not take the payload from the host reading it.
    func testRefusedCaptureLeavesAPendingPayloadAlone() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString("old clipboard", forType: .string)
        let broker = PasteboardBroker()
        let ticket = try XCTUnwrap(broker.publishPayload(
            on: pasteboard, representations: [(.string, Data("expansion payload".utf8))]
        ))

        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            frontmostPIDProvider: { 7 },
            secureInputProvider: { false },
            postCopy: { true }
        )
        XCTAssertEqual(outcome, .sourceAppChanged)
        XCTAssertEqual(pasteboard.string(forType: .string), "expansion payload")

        broker.restore(ticket)
        XCTAssertEqual(pasteboard.string(forType: .string), "old clipboard")
    }

    func testFailedPostShortCircuitsBeforeAnyWaiting() {
        let pasteboard = makePasteboard()
        let started = Date()
        let outcome = PasteboardBroker().captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 5.0,  // deliberately huge: a failed post must not wait on it
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: { false }
        )
        XCTAssertEqual(outcome, .postFailed)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
    }

    func testNonStringCopyIsReportedAndTheClipboardStillRestored() {
        let pasteboard = makePasteboard()
        pasteboard.setString("original", forType: .string)

        let broker = PasteboardBroker()
        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                pasteboard.clearContents()
                pasteboard.setData(Data([0x89, 0x50, 0x4E, 0x47]), forType: .png)
                return true
            }
        )

        XCTAssertEqual(outcome, .noStringOnBoard)
        XCTAssertEqual(
            pasteboard.string(forType: .string), "original",
            "An image copy is not usable, but the user's clipboard still comes back."
        )
    }

    func testCaptureWithEmptyPriorClipboardRestoresToEmpty() {
        let pasteboard = makePasteboard()  // nothing on it

        let broker = PasteboardBroker()
        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                pasteboard.clearContents()
                pasteboard.setString("transient selection", forType: .string)
                return true
            }
        )

        XCTAssertEqual(outcome, .captured("transient selection"))
        XCTAssertNil(
            pasteboard.string(forType: .string),
            "Leaving the captured selection on an empty board hands it to every clipboard "
                + "manager watching."
        )
    }

    func testCopyCaptureRestoreClearsPasteboardOnceForNonEmptyAndEmptySnapshots() {
        let nonEmptyBoard = makePasteboard()
        nonEmptyBoard.setString("prior clipboard", forType: .string)
        var afterCopyCountNonEmpty = 0

        let nonEmptyOutcome = PasteboardBroker().captureSelectionViaCopy(
            pasteboard: nonEmptyBoard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                nonEmptyBoard.clearContents()
                nonEmptyBoard.setString("captured text", forType: .string)
                afterCopyCountNonEmpty = nonEmptyBoard.changeCount
                return true
            }
        )

        XCTAssertEqual(nonEmptyOutcome, .captured("captured text"))
        XCTAssertEqual(nonEmptyBoard.string(forType: .string), "prior clipboard")
        XCTAssertEqual(
            nonEmptyBoard.changeCount,
            afterCopyCountNonEmpty + 1,
            "Restoring a non-empty snapshot must invoke clearContents() exactly once."
        )

        let emptyBoard = makePasteboard()
        var afterCopyCountEmpty = 0

        let emptyOutcome = PasteboardBroker().captureSelectionViaCopy(
            pasteboard: emptyBoard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                emptyBoard.clearContents()
                emptyBoard.setString("captured text", forType: .string)
                afterCopyCountEmpty = emptyBoard.changeCount
                return true
            }
        )

        XCTAssertEqual(emptyOutcome, .captured("captured text"))
        XCTAssertNil(emptyBoard.string(forType: .string))
        XCTAssertEqual(
            emptyBoard.changeCount,
            afterCopyCountEmpty + 1,
            "Restoring an empty snapshot must invoke clearContents() exactly once."
        )
    }

    func testBoundaryFailureDuringPollingPreservesExternalClipboardWrite() {
        let focusBoard = makePasteboard()
        focusBoard.setString("prior clipboard", forType: .string)
        var activePID: pid_t = 4_242
        var externalWriteCountFocus = 0

        let focusOutcome = PasteboardBroker().captureSelectionViaCopy(
            pasteboard: focusBoard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { activePID },
            secureInputProvider: { false },
            postCopy: {
                activePID = 9_999
                focusBoard.clearContents()
                focusBoard.setString("newly focused app copy", forType: .string)
                externalWriteCountFocus = focusBoard.changeCount
                return true
            }
        )

        XCTAssertEqual(focusOutcome, .sourceAppChanged)
        XCTAssertEqual(focusBoard.string(forType: .string), "newly focused app copy")
        XCTAssertEqual(
            focusBoard.changeCount,
            externalWriteCountFocus,
            "Early focus-loss aborts before observing a copy must not overwrite the new clipboard."
        )

        let secureBoard = makePasteboard()
        secureBoard.setString("prior clipboard", forType: .string)
        var secureActive = false
        var externalWriteCountSecure = 0

        let secureOutcome = PasteboardBroker().captureSelectionViaCopy(
            pasteboard: secureBoard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { secureActive },
            postCopy: {
                secureActive = true
                secureBoard.clearContents()
                secureBoard.setString("password manager copy", forType: .string)
                externalWriteCountSecure = secureBoard.changeCount
                return true
            }
        )

        XCTAssertEqual(secureOutcome, .secureInputActive)
        XCTAssertEqual(secureBoard.string(forType: .string), "password manager copy")
        XCTAssertEqual(
            secureBoard.changeCount,
            externalWriteCountSecure,
            "Early Secure Input aborts before observing a copy must not overwrite the new clipboard."
        )
    }

    func testBoundaryFailureDuringPollingWithEmptyPriorSnapshotPreservesExternalWrite() {
        let focusBoard = makePasteboard()
        var activePID: pid_t = 4_242
        var externalWriteCountFocus = 0

        let focusOutcome = PasteboardBroker().captureSelectionViaCopy(
            pasteboard: focusBoard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { activePID },
            secureInputProvider: { false },
            postCopy: {
                activePID = 9_999
                focusBoard.clearContents()
                focusBoard.setString("external write over empty prior board", forType: .string)
                externalWriteCountFocus = focusBoard.changeCount
                return true
            }
        )

        XCTAssertEqual(focusOutcome, .sourceAppChanged)
        XCTAssertEqual(focusBoard.string(forType: .string), "external write over empty prior board")
        XCTAssertEqual(focusBoard.changeCount, externalWriteCountFocus)

        let secureBoard = makePasteboard()
        var secureActive = false
        var externalWriteCountSecure = 0

        let secureOutcome = PasteboardBroker().captureSelectionViaCopy(
            pasteboard: secureBoard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { secureActive },
            postCopy: {
                secureActive = true
                secureBoard.clearContents()
                secureBoard.setString("password manager write over empty board", forType: .string)
                externalWriteCountSecure = secureBoard.changeCount
                return true
            }
        )

        XCTAssertEqual(secureOutcome, .secureInputActive)
        XCTAssertEqual(secureBoard.string(forType: .string), "password manager write over empty board")
        XCTAssertEqual(secureBoard.changeCount, externalWriteCountSecure)
    }

    func testConcurrentExpansionDuringCopyCapturePollingAbortsWithoutOverwritingPayload() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString("prior clipboard", forType: .string)
        var environment = PasteboardBroker.Environment()
        environment.pasteboard = { pasteboard }
        let broker = PasteboardBroker(hid: HIDKeyPoster.shared, environment: environment)
        var expansionTicket: PasteboardBroker.ClipboardTicket?

        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                expansionTicket = broker.publishPayload(
                    on: pasteboard,
                    representations: [(.string, Data("concurrent expansion".utf8))]
                )
                return true
            }
        )

        XCTAssertEqual(outcome, .clipboardChanged)
        XCTAssertEqual(pasteboard.string(forType: .string), "concurrent expansion")
        let ticket = try XCTUnwrap(expansionTicket)
        broker.restore(ticket)
        XCTAssertEqual(pasteboard.string(forType: .string), "prior clipboard")
    }

    func testConcurrentExpansionDuringCopyCaptureRestoreRetryInheritsOriginalUserClipboard() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString("user original clipboard", forType: .string)
        var writeAttempts = 0
        var environment = PasteboardBroker.Environment()
        environment.pasteboard = { pasteboard }
        environment.writeObjects = { board, items in
            writeAttempts += 1
            if writeAttempts == 1 {
                return false
            }
            return board.writeObjects(items)
        }
        let broker = PasteboardBroker(hid: HIDKeyPoster.shared, environment: environment)

        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                pasteboard.clearContents()
                pasteboard.setString("captured selection", forType: .string)
                return true
            }
        )

        XCTAssertEqual(outcome, .captured("captured selection"))
        XCTAssertNil(
            pasteboard.string(forType: .string),
            "The board should be cleared while the failed restore awaits its scheduled retry."
        )

        let expansionTicket = try XCTUnwrap(broker.publishPayload(
            on: pasteboard,
            representations: [(.string, Data("expansion snippet".utf8))]
        ))
        XCTAssertEqual(pasteboard.string(forType: .string), "expansion snippet")

        RunLoop.main.run(until: Date().addingTimeInterval(InjectTiming.pasteboardRestoreRetryDelay * 3))
        XCTAssertEqual(
            pasteboard.string(forType: .string),
            "expansion snippet",
            "The superseded copy-capture retry must not overwrite the concurrent expansion."
        )

        broker.restore(expansionTicket)
        XCTAssertEqual(
            pasteboard.string(forType: .string),
            "user original clipboard",
            "The concurrent expansion must inherit the original user clipboard instead of snapshotting the cleared board."
        )
    }

    func testInvalidatePendingRestoreCancelsCopyCaptureRestoreRetry() {
        let pasteboard = makePasteboard()
        pasteboard.setString("user original clipboard", forType: .string)
        var writeAttempts = 0
        var environment = PasteboardBroker.Environment()
        environment.pasteboard = { pasteboard }
        environment.writeObjects = { board, items in
            writeAttempts += 1
            if writeAttempts == 1 {
                return false
            }
            return board.writeObjects(items)
        }
        let broker = PasteboardBroker(hid: HIDKeyPoster.shared, environment: environment)

        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                pasteboard.clearContents()
                pasteboard.setString("captured selection", forType: .string)
                return true
            }
        )

        XCTAssertEqual(outcome, .captured("captured selection"))
        XCTAssertEqual(writeAttempts, 1)

        broker.invalidatePendingRestore()
        let countAfterInvalidate = pasteboard.changeCount

        RunLoop.main.run(until: Date().addingTimeInterval(InjectTiming.pasteboardRestoreRetryDelay * 3))
        XCTAssertEqual(writeAttempts, 1, "invalidatePendingRestore must cancel the scheduled copy-capture retry.")
        XCTAssertEqual(pasteboard.changeCount, countAfterInvalidate)
        XCTAssertNil(pasteboard.string(forType: .string))
    }

    func testRestorePendingClipboardForTerminationFlushesCopyCaptureRestoreDuringRetryDelay() {
        let pasteboard = makePasteboard()
        pasteboard.setString("user original clipboard", forType: .string)
        var writeAttempts = 0
        var environment = PasteboardBroker.Environment()
        environment.pasteboard = { pasteboard }
        environment.writeObjects = { board, items in
            writeAttempts += 1
            if writeAttempts == 1 {
                return false
            }
            return board.writeObjects(items)
        }
        let broker = PasteboardBroker(hid: HIDKeyPoster.shared, environment: environment)

        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                pasteboard.clearContents()
                pasteboard.setString("captured selection", forType: .string)
                return true
            }
        )

        XCTAssertEqual(outcome, .captured("captured selection"))
        XCTAssertNil(pasteboard.string(forType: .string))

        broker.restorePendingClipboardForTermination()
        XCTAssertEqual(pasteboard.string(forType: .string), "user original clipboard")
        let countAfterTerminationFlush = pasteboard.changeCount

        RunLoop.main.run(until: Date().addingTimeInterval(InjectTiming.pasteboardRestoreRetryDelay * 3))
        XCTAssertEqual(pasteboard.changeCount, countAfterTerminationFlush)
        XCTAssertEqual(pasteboard.string(forType: .string), "user original clipboard")
    }

    func testBoundaryFailureInsideReadObservedCopyRestoresSavedClipboardSnapshot() {
        let focusBoard = makePasteboard()
        focusBoard.setString("prior clipboard", forType: .string)
        var postRanFocus = false
        var pidChecksAfterPost = 0

        let focusOutcome = PasteboardBroker().captureSelectionViaCopy(
            pasteboard: focusBoard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: {
                if postRanFocus {
                    pidChecksAfterPost += 1
                    // Call 1: poll loop check; call 2: post-loop check; call 3: inside
                    // readObservedCopy after `afterCopy` has been recorded.
                    if pidChecksAfterPost >= 3 {
                        return 9_999
                    }
                }
                return 4_242
            },
            secureInputProvider: { false },
            postCopy: {
                postRanFocus = true
                focusBoard.clearContents()
                focusBoard.setString("leaked copy", forType: .string)
                return true
            }
        )

        XCTAssertEqual(focusOutcome, .sourceAppChanged)
        XCTAssertEqual(focusBoard.string(forType: .string), "prior clipboard")

        let secureBoard = makePasteboard()
        secureBoard.setString("prior clipboard", forType: .string)
        var postRanSecure = false
        var secureChecksAfterPost = 0

        let secureOutcome = PasteboardBroker().captureSelectionViaCopy(
            pasteboard: secureBoard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: {
                if postRanSecure {
                    secureChecksAfterPost += 1
                    if secureChecksAfterPost >= 3 {
                        return true
                    }
                }
                return false
            },
            postCopy: {
                postRanSecure = true
                secureBoard.clearContents()
                secureBoard.setString("leaked copy", forType: .string)
                return true
            }
        )

        XCTAssertEqual(secureOutcome, .secureInputActive)
        XCTAssertEqual(secureBoard.string(forType: .string), "prior clipboard")
    }

    private final class TrackingPasteboardDataProvider: NSObject, NSPasteboardItemDataProvider {
        var didProvideString = false

        func pasteboard(
            _ pasteboard: NSPasteboard?,
            item: NSPasteboardItem,
            provideDataForType type: NSPasteboard.PasteboardType
        ) {
            if type == .string {
                didProvideString = true
                item.setString("top-secret-password", forType: .string)
            }
        }
    }

    func testConcealedCopyReturnsConcealedPayloadWithoutReadingStringAndRestoresPriorClipboard() {
        let pasteboard = makePasteboard()
        pasteboard.setString("prior clipboard", forType: .string)
        let provider = TrackingPasteboardDataProvider()

        let broker = PasteboardBroker()
        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                pasteboard.clearContents()
                let item = NSPasteboardItem()
                item.setData(Data(), forType: PasteboardBroker.concealedType)
                item.setDataProvider(provider, forTypes: [.string])
                pasteboard.writeObjects([item])
                return true
            }
        )

        XCTAssertEqual(outcome, .concealedPayload)
        XCTAssertFalse(
            provider.didProvideString,
            "Concealed pasteboard payloads must be refused before materializing .string bytes."
        )
        XCTAssertEqual(
            pasteboard.string(forType: .string), "prior clipboard",
            "The prior user clipboard must be restored after refusing a concealed capture."
        )

        var readStringCalled = false
        let observed = PasteboardBroker.readObservedCopy(
            expectedChangeCount: 10,
            currentChangeCount: { 10 },
            boundaryFailure: { nil },
            readTypes: { [PasteboardBroker.concealedType, .string] },
            readString: {
                readStringCalled = true
                return "must-never-be-read"
            }
        )
        XCTAssertEqual(observed, .concealedPayload)
        XCTAssertFalse(readStringCalled)
    }

    func testCapturePreservesTransientAndAutoGeneratedMarkersWhenConcealedIsAbsent() {
        let pasteboard = makePasteboard()
        pasteboard.setString("prior clipboard", forType: .string)

        let broker = PasteboardBroker()
        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                pasteboard.clearContents()
                pasteboard.setData(Data(), forType: PasteboardBroker.transientType)
                pasteboard.setData(Data(), forType: PasteboardBroker.autoGeneratedType)
                pasteboard.setString("copied from custom editor", forType: .string)
                return true
            }
        )

        XCTAssertEqual(
            outcome,
            .captured("copied from custom editor", markers: [.transient, .autoGenerated])
        )
        XCTAssertEqual(pasteboard.string(forType: .string), "prior clipboard")
    }

    func testOutcomeForClipboardCapturePropagatesMarkersAndRefusesConcealed() {
        let transientOutcome = SelectionReader.outcomeForClipboardCapture(
            text: "editor selection",
            bundleID: "com.example.editor",
            clipboardPrivacyMarkers: [.transient, .autoGenerated]
        )
        XCTAssertEqual(
            transientOutcome?.result?.clipboardPrivacyMarkers,
            [.transient, .autoGenerated]
        )

        let concealedOutcome = SelectionReader.outcomeForClipboardCapture(
            text: "secret-value",
            bundleID: "com.example.editor",
            clipboardPrivacyMarkers: [.concealed]
        )
        XCTAssertEqual(concealedOutcome, .failure(.concealedSelection))
    }

    func testConcealedCopyIsRefusedClearedAndRestoresPriorUserClipboard() {
        let pasteboard = makePasteboard()
        pasteboard.setString("user's prior clipboard", forType: .string)

        let broker = PasteboardBroker()
        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                pasteboard.clearContents()
                let item = NSPasteboardItem()
                item.setData(Data(), forType: PasteboardBroker.concealedType)
                item.setString("super-secret-password", forType: .string)
                pasteboard.writeObjects([item])
                return true
            }
        )

        XCTAssertEqual(outcome, .concealedPayload)
        XCTAssertEqual(
            pasteboard.string(forType: .string), "user's prior clipboard",
            "The concealed copy must be cleared and the user's prior non-concealed clipboard restored."
        )
        XCTAssertFalse(PasteboardBroker.hasConcealedPayload(on: pasteboard))
    }

    func testConcealedCopyOnSecondaryItemOfMultiItemBoardIsRefused() {
        let pasteboard = makePasteboard()
        pasteboard.setString("user's prior clipboard", forType: .string)

        let broker = PasteboardBroker()
        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                pasteboard.clearContents()
                let first = NSPasteboardItem()
                first.setString("super-secret-password", forType: .string)
                let second = NSPasteboardItem()
                second.setData(Data(), forType: PasteboardBroker.concealedType)
                pasteboard.writeObjects([first, second])
                return true
            }
        )

        XCTAssertEqual(outcome, .concealedPayload)
        XCTAssertEqual(pasteboard.string(forType: .string), "user's prior clipboard")
        XCTAssertFalse(PasteboardBroker.hasConcealedPayload(on: pasteboard))
    }

    func testConcealedCopyWithEmptyOrConcealedPriorClipboardRestoresToEmpty() {
        let pasteboard = makePasteboard()
        let priorSecret = NSPasteboardItem()
        priorSecret.setData(Data(), forType: PasteboardBroker.concealedType)
        priorSecret.setString("prior-secret", forType: .string)
        pasteboard.writeObjects([priorSecret])

        let broker = PasteboardBroker()
        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                pasteboard.clearContents()
                let item = NSPasteboardItem()
                item.setData(Data(), forType: PasteboardBroker.concealedType)
                item.setString("new-secret", forType: .string)
                pasteboard.writeObjects([item])
                return true
            }
        )

        XCTAssertEqual(outcome, .concealedPayload)
        XCTAssertNil(
            pasteboard.string(forType: .string),
            "A prior concealed clipboard must never be adopted or restored, and the new concealed copy must be cleared."
        )
    }

    func testConcealedCopyAbandonsRestoreWhenAnotherWriterSupersedesTheBoard() {
        let pasteboard = makePasteboard()
        pasteboard.setString("user's prior clipboard", forType: .string)

        var postRan = false
        var secureChecksAfterPost = 0
        let broker = PasteboardBroker()
        let outcome = broker.captureSelectionViaCopy(
            pasteboard: pasteboard,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: {
                if postRan {
                    secureChecksAfterPost += 1
                    // Call 1: poll loop check; call 2: post-loop check; call 3: inside
                    // readObservedCopy after `afterCopy` has been recorded.
                    if secureChecksAfterPost == 3 {
                        pasteboard.clearContents()
                        pasteboard.setString("superseding writer", forType: .string)
                    }
                }
                return false
            },
            postCopy: {
                postRan = true
                pasteboard.clearContents()
                let item = NSPasteboardItem()
                item.setData(Data(), forType: PasteboardBroker.concealedType)
                item.setString("super-secret-password", forType: .string)
                pasteboard.writeObjects([item])
                return true
            }
        )

        XCTAssertEqual(outcome, .clipboardChanged)
        XCTAssertEqual(
            pasteboard.string(forType: .string), "superseding writer",
            "When another writer supersedes the board, restore must be abandoned so their data is preserved."
        )
    }

    func testReadObservedCopyDoesNotInvokeReadStringWhenConcealedBeforeRead() {
        var readStringCalled = false
        let outcome = PasteboardBroker.readObservedCopy(
            expectedChangeCount: 10,
            currentChangeCount: { 10 },
            boundaryFailure: { nil },
            hasConcealedType: {
                PasteboardBroker.hasConcealedPayload(
                    types: [.string, PasteboardBroker.concealedType]
                )
            },
            readString: {
                readStringCalled = true
                return "secret-must-not-be-read"
            }
        )

        XCTAssertEqual(outcome, .concealedPayload)
        XCTAssertFalse(
            readStringCalled,
            "readObservedCopy must never invoke readString when org.nspasteboard.ConcealedType is already present."
        )
    }

    func testReadObservedCopyRefusesWhenLazyProviderAddsConcealedTypeDuringRead() {
        var concealed = false
        var readStringCalled = false
        let outcome = PasteboardBroker.readObservedCopy(
            expectedChangeCount: 10,
            currentChangeCount: { 10 },
            boundaryFailure: { nil },
            hasConcealedType: { concealed },
            readString: {
                readStringCalled = true
                concealed = true
                return "lazy-secret"
            }
        )

        XCTAssertTrue(readStringCalled)
        XCTAssertEqual(outcome, .concealedPayload)
    }

    // MARK: - Reader integration

    private func makeNoFocusChecker() -> AXContextChecker {
        AXContextChecker(
            settle: AXSettleRetry(
                delay: 0,
                isMainThread: { false },
                sleep: { _ in },
                scheduleOnMain: { _, work in work() }
            ),
            focusProbes: { _ in
                .init(candidates: [], summary: "systemWide:noValue appScoped:noValue chain:noValue")
            },
            manualAccessibilityWrite: { _ in .attributeUnsupported }
        )
    }

    private func makeExternalPlatform(pid: pid_t = 4_242) -> SelectionReader.Platform {
        SelectionReader.Platform(
            frontmostApp: { .init(pid: pid, bundleID: "com.example.password-manager") },
            isAXTrusted: { _ in true },
            canPostEvents: { true },
            isSecureInputActive: { false },
            isElementSecure: { _, _ in false },
            isProcessFrontmost: { $0 == pid }
        )
    }

    func testReadExplicitUserActionFailsClosedOnConcealedClipboardCapture() {
        let diagnostics = AIDiagnosticsStore()
        let monitor = SelectionMonitor(
            defaults: UserDefaults(suiteName: "ClipboardFallbackTests.user.\(UUID().uuidString)")!,
            environment: .fixed()
        )
        let muteStore = AppMuteStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("clipboard-fallback-mute-\(UUID().uuidString).json")
        )
        let delivered = expectation(description: "explicit user action delivered")
        var outcome: SelectionReader.Outcome?
        SelectionReader.readExplicitUserAction(
            checker: makeNoFocusChecker(),
            muteStore: muteStore,
            monitor: monitor,
            now: Date(),
            diagnostics: diagnostics,
            clipboardCapture: { .concealedPayload },
            platform: makeExternalPlatform(),
            completion: {
                outcome = $0
                delivered.fulfill()
            }
        )
        wait(for: [delivered], timeout: SelectionReader.readBudgetSeconds + 5)

        XCTAssertEqual(outcome?.failure, .concealedSelection)
        XCTAssertNil(outcome?.result)
        let record = diagnostics.recentSelectionReads().last
        XCTAssertEqual(record?.outcome, "concealedSelection")
        XCTAssertEqual(record?.characters, 0)
        XCTAssertEqual(record?.probeSummary.contains("clipboard:concealed"), true)
    }

    func testReadExplicitAIActionFailsClosedOnConcealedClipboardCapture() {
        let diagnostics = AIDiagnosticsStore()
        let monitor = SelectionMonitor(
            defaults: UserDefaults(suiteName: "ClipboardFallbackTests.ai.\(UUID().uuidString)")!,
            environment: .fixed()
        )
        let muteStore = AppMuteStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("clipboard-fallback-mute-\(UUID().uuidString).json")
        )
        let delivered = expectation(description: "explicit AI action delivered")
        var outcome: SelectionReader.Outcome?
        SelectionReader.readExplicitAIAction(
            checker: makeNoFocusChecker(),
            muteStore: muteStore,
            monitor: monitor,
            now: Date(),
            diagnostics: diagnostics,
            clipboardCapture: { .concealedPayload },
            platform: makeExternalPlatform(),
            completion: {
                outcome = $0
                delivered.fulfill()
            }
        )
        wait(for: [delivered], timeout: SelectionReader.readBudgetSeconds + 5)

        XCTAssertEqual(outcome?.failure, .concealedSelection)
        XCTAssertNil(outcome?.result)
        let record = diagnostics.recentSelectionReads().last
        XCTAssertEqual(record?.outcome, "concealedSelection")
        XCTAssertEqual(record?.characters, 0)
        XCTAssertEqual(record?.probeSummary.contains("clipboard:concealed"), true)
    }

    /// End-to-end through `readSelection`'s fallback branch is not reachable headless (it needs
    /// a frontmost app that is not the test runner and live AX). What is checkable is the
    /// contract: the reader must never invoke the capture unless the caller opted in — the
    /// palette-open path reads selections too and must never post keys.
    func testReaderDefaultsToNoClipboardFallback() {
        var captureRan = false
        let delivered = expectation(description: "read delivered")
        SelectionReader.readSelection(
            diagnostics: nil,
            clipboardCapture: {
                captureRan = true
                return .boardUnchanged
            },
            completion: { _ in delivered.fulfill() }
        )
        wait(for: [delivered], timeout: SelectionReader.readBudgetSeconds + 5)
        XCTAssertFalse(
            captureRan,
            "The ordinary reader is AX-only; only the named explicit-AI entry point may copy."
        )
    }

    func testVSCodeStyleEmptySelectedTextDoesNotTriggerSyntheticCopyCapture() {
        let externalPID: pid_t = 4_242
        let focusedElement = AXUIElementCreateApplication(externalPID)
        let checker = AXContextChecker(
            settle: AXSettleRetry(
                delay: 0,
                isMainThread: { false },
                sleep: { _ in },
                scheduleOnMain: { _, work in work() }
            ),
            focusProbes: { _ in
                .init(candidates: [focusedElement], summary: "systemWide:available")
            },
            manualAccessibilityWrite: { _ in .attributeUnsupported }
        )
        let platform = SelectionReader.Platform(
            frontmostApp: { .init(pid: externalPID, bundleID: "com.microsoft.VSCode") },
            isAXTrusted: { _ in true },
            canPostEvents: { true },
            isSecureInputActive: { false },
            isElementSecure: { _, _ in false },
            isProcessFrontmost: { $0 == externalPID },
            readElementSelection: { _, _, _, _ in
                // Simulates VS Code answering kAXSelectedTextAttribute with .success and "".
                SelectionReader.ElementRead(
                    text: nil,
                    timedOut: false,
                    via: .unknown,
                    supportsSelectionAttributes: true
                )
            }
        )
        let monitor = SelectionMonitor(
            defaults: UserDefaults(suiteName: "ClipboardFallbackTests.vscode.\(UUID().uuidString)")!,
            environment: .fixed()
        )
        let muteStore = AppMuteStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("clipboard-fallback-vscode-\(UUID().uuidString).json")
        )
        var copyRan = false
        let delivered = expectation(description: "VS Code read delivered")
        var outcome: SelectionReader.Outcome?

        SelectionReader.readExplicitAIAction(
            checker: checker,
            muteStore: muteStore,
            monitor: monitor,
            now: Date(),
            diagnostics: nil,
            clipboardCapture: {
                copyRan = true
                return .captured("whole current line")
            },
            platform: platform,
            completion: {
                outcome = $0
                delivered.fulfill()
            }
        )
        wait(for: [delivered], timeout: SelectionReader.readBudgetSeconds + 5)

        XCTAssertEqual(outcome?.failure, .emptySelection)
        XCTAssertFalse(
            copyRan,
            "VS Code-style empty AXSelectedText must be trusted as emptySelection, never triggering synthetic copy."
        )
    }

    func testUnsupportedSelectionAttributesTriggersSyntheticCopyCapture() {
        let externalPID: pid_t = 4_242
        let focusedElement = AXUIElementCreateApplication(externalPID)
        let checker = AXContextChecker(
            settle: AXSettleRetry(
                delay: 0,
                isMainThread: { false },
                sleep: { _ in },
                scheduleOnMain: { _, work in work() }
            ),
            focusProbes: { _ in
                .init(candidates: [focusedElement], summary: "systemWide:available")
            },
            manualAccessibilityWrite: { _ in .attributeUnsupported }
        )
        let platform = SelectionReader.Platform(
            frontmostApp: { .init(pid: externalPID, bundleID: "com.jetbrains.intellij") },
            isAXTrusted: { _ in true },
            canPostEvents: { true },
            isSecureInputActive: { false },
            isElementSecure: { _, _ in false },
            isProcessFrontmost: { $0 == externalPID },
            readElementSelection: { _, _, _, _ in
                // Simulates a terminal or JetBrains editor whose focused element omits AXSelectedText.
                SelectionReader.ElementRead(
                    text: nil,
                    timedOut: false,
                    via: .unknown,
                    supportsSelectionAttributes: false
                )
            }
        )
        let monitor = SelectionMonitor(
            defaults: UserDefaults(suiteName: "ClipboardFallbackTests.jetbrains.\(UUID().uuidString)")!,
            environment: .fixed()
        )
        let muteStore = AppMuteStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("clipboard-fallback-jetbrains-\(UUID().uuidString).json")
        )
        var copyRan = false
        let delivered = expectation(description: "JetBrains read delivered")
        var outcome: SelectionReader.Outcome?

        SelectionReader.readExplicitAIAction(
            checker: checker,
            muteStore: muteStore,
            monitor: monitor,
            now: Date(),
            diagnostics: nil,
            clipboardCapture: {
                copyRan = true
                return .captured("selected in IDE")
            },
            platform: platform,
            completion: {
                outcome = $0
                delivered.fulfill()
            }
        )
        wait(for: [delivered], timeout: SelectionReader.readBudgetSeconds + 5)

        XCTAssertTrue(copyRan)
        XCTAssertEqual(outcome?.result?.text, "selected in IDE")
        XCTAssertEqual(outcome?.result?.source, .clipboard)
        XCTAssertEqual(outcome?.result?.via, .clipboardCopy)
    }
}
