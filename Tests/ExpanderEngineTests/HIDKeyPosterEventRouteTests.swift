import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

/// Every key the poster emits — backspaces, arrows, unicode, inserts, trailing keys and the ⌘V
/// chord — goes through the one `CommandEventIO`. That is what lets a test drive the destructive
/// half of the pipeline (erase, then paste) against a recorder without a keystroke ever reaching
/// the machine it runs on, and what makes "Post Events revoked" a single switch.
final class HIDKeyPosterEventRouteTests: XCTestCase {
    private final class Recorder {
        var canPost = true
        var events: [CGEvent] = []
        var keyCodes: [Int] {
            events.map { Int($0.getIntegerValueField(.keyboardEventKeycode)) }
        }
    }

    private func poster(_ recorder: Recorder) -> HIDKeyPoster {
        HIDKeyPoster(
            commandEventIO: .init(
                canPost: { recorder.canPost }, post: { recorder.events.append($0) }, pause: {}
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )
    }

    func testBackspacesArePostedThroughTheInjectedIO() {
        let recorder = Recorder()
        XCTAssertEqual(poster(recorder).sendBackspaces(count: 3), 3)
        XCTAssertEqual(recorder.keyCodes, Array(repeating: kVK_Delete, count: 6), "a down and an up per pair")
    }

    func testArrowsAreSentThroughTheInjectedIO() {
        let recorder = Recorder()
        poster(recorder).sendLeftArrows(count: 2)
        XCTAssertEqual(recorder.keyCodes, Array(repeating: kVK_LeftArrow, count: 4))
    }

    /// The async arrow burst reports how many pairs actually went out, so cursor placement can
    /// tell a caret that moved the whole way from one stopped partway.
    func testLeftArrowsAsyncReportsThePairsPosted() {
        let recorder = Recorder()
        let hid = poster(recorder)

        let full = expectation(description: "full burst")
        var fullPosted = -1
        hid.sendLeftArrowsAsync(count: 3) { posted in
            fullPosted = posted
            full.fulfill()
        }
        wait(for: [full], timeout: 5)
        XCTAssertEqual(fullPosted, 3)

        recorder.events.removeAll()
        var allowed = 2
        let partial = expectation(description: "stopped burst")
        var partialPosted = -1
        hid.sendLeftArrowsAsync(
            count: 5,
            shouldContinue: {
                defer { allowed -= 1 }
                return allowed > 0
            },
            completion: { posted in
                partialPosted = posted
                partial.fulfill()
            }
        )
        wait(for: [partial], timeout: 5)
        XCTAssertEqual(partialPosted, 2)
        XCTAssertEqual(recorder.keyCodes, Array(repeating: kVK_LeftArrow, count: 4))
    }

    func testAUnicodeKeyEventIsPostedThroughTheInjectedIO() {
        let recorder = Recorder()
        XCTAssertTrue(poster(recorder).postUnicodeKeyEvent(unicode: "x", keyCode: 0, flags: []))
        XCTAssertEqual(recorder.events.count, 2)
    }

    func testAnInsertIsPostedThroughTheInjectedIO() {
        let recorder = Recorder()
        let posted = poster(recorder).postUnicodeInsert([.text("a"), .key(CGKeyCode(kVK_Return))])
        XCTAssertEqual(posted, 2)
        XCTAssertEqual(recorder.keyCodes, [0, 0, kVK_Return, kVK_Return])
    }

    func testTrailingKeysArePostedThroughTheInjectedIO() {
        let recorder = Recorder()
        poster(recorder).postTrailingKeys(["enter", "tab"])
        XCTAssertEqual(recorder.keyCodes, [kVK_Return, kVK_Return, kVK_Tab, kVK_Tab])
    }

    /// With the IO refusing, nothing is posted by any route and each reports it — the poster never
    /// falls back to the live Post Events check or the live event tap.
    func testNothingIsPostedWhenTheIORefuses() {
        let recorder = Recorder()
        recorder.canPost = false
        let hid = poster(recorder)
        XCTAssertEqual(hid.sendBackspaces(count: 3), 0)
        hid.sendLeftArrows(count: 2)
        XCTAssertFalse(hid.postUnicodeKeyEvent(unicode: "x", keyCode: 0, flags: []))
        XCTAssertEqual(hid.postUnicodeInsert([.text("a")]), 0)
        hid.postTrailingKeys(["enter"])
        XCTAssertTrue(recorder.events.isEmpty)
    }

    /// Revoked mid-burst: the pairs already posted stay counted and the rest are not posted.
    func testARevocationMidBurstStopsThePostingAndCountsWhatWentOut() {
        let recorder = Recorder()
        var pairs = 0
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { pairs < 2 },
                post: { event in
                    recorder.events.append(event)
                    if event.type == .keyUp { pairs += 1 }
                },
                pause: {}
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )
        XCTAssertEqual(hid.sendBackspaces(count: 5), 2)
        XCTAssertEqual(recorder.events.count, 4)
    }

    func testPostUnicodeInsertAsyncZeroDelayRunsSynchronouslyWithZeroScheduling() {
        let recorder = Recorder()
        var scheduledDelays: [TimeInterval] = []
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { recorder.canPost },
                post: { recorder.events.append($0) },
                pause: {},
                scheduleAfter: { delay, work in
                    scheduledDelays.append(delay)
                    work()
                }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        var completedPosted = -1
        hid.postUnicodeInsertAsync([.text("a"), .text("b"), .text("c")], keystrokeDelayMs: 0) { posted in
            completedPosted = posted
        }
        XCTAssertEqual(completedPosted, 3)
        XCTAssertTrue(scheduledDelays.isEmpty, "Zero-delay Unicode insert must stay synchronous with no scheduling")
        XCTAssertEqual(recorder.events.count, 6)
    }

    func testPostUnicodeInsertAsyncSpacesPairsAndStopsImmediatelyWhenContinuationFails() {
        let recorder = Recorder()
        var scheduledDelays: [TimeInterval] = []
        var pendingWork: [() -> Void] = []
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { recorder.canPost },
                post: { recorder.events.append($0) },
                pause: {},
                scheduleAfter: { delay, work in
                    scheduledDelays.append(delay)
                    pendingWork.append(work)
                }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        var completedPosted = -1
        hid.postUnicodeInsertAsync([.text("a"), .text("b"), .text("c")], keystrokeDelayMs: 12) { posted in
            completedPosted = posted
        }

        // First pair posts immediately, then schedules a 12 ms pause before the second pair.
        XCTAssertEqual(recorder.events.count, 2)
        XCTAssertEqual(completedPosted, -1)
        XCTAssertEqual(scheduledDelays.count, 1)
        XCTAssertEqual(scheduledDelays[0], 0.012, accuracy: 1e-9)

        pendingWork.removeFirst()()
        XCTAssertEqual(recorder.events.count, 4)
        XCTAssertEqual(scheduledDelays.count, 2)
        XCTAssertEqual(scheduledDelays[1], 0.012, accuracy: 1e-9)

        pendingWork.removeFirst()()
        XCTAssertEqual(recorder.events.count, 6)
        XCTAssertEqual(completedPosted, 3)
        XCTAssertEqual(scheduledDelays.count, 2, "No trailing delay after the final key pair")
        for event in recorder.events {
            XCTAssertEqual(
                event.getIntegerValueField(.eventSourceUserData),
                SyntheticEventMarker.magicUserData
            )
        }

        // Stopping mid-burst via shouldContinue halts immediately without posting remaining pairs.
        recorder.events.removeAll()
        scheduledDelays.removeAll()
        pendingWork.removeAll()
        var keepGoing = true
        var stoppedPosted = -1
        hid.postUnicodeInsertAsync(
            [.text("x"), .text("y"), .text("z")],
            keystrokeDelayMs: 10,
            shouldContinue: { keepGoing },
            completion: { posted in
                stoppedPosted = posted
            }
        )
        XCTAssertEqual(recorder.events.count, 2)
        keepGoing = false
        pendingWork.removeFirst()()
        XCTAssertEqual(stoppedPosted, 1)
        XCTAssertEqual(recorder.events.count, 2)
    }

    func testSendBackspacesAsyncPacingUsesPerPairDelayAndTrailingSettleOnly() {
        let recorder = Recorder()
        var scheduledDelays: [TimeInterval] = []
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { recorder.canPost },
                post: { recorder.events.append($0) },
                pause: {},
                scheduleAfter: { delay, work in
                    scheduledDelays.append(delay)
                    work()
                }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        var unpacedOK = false
        hid.sendBackspacesAsync(
            count: 3,
            backspaceDelayMs: 0,
            shouldContinue: { true },
            completion: { erased in
                unpacedOK = erased
            }
        )
        XCTAssertTrue(unpacedOK)
        XCTAssertEqual(scheduledDelays.count, 1)
        XCTAssertEqual(
            scheduledDelays[0],
            3.0 * InjectTiming.backspacePerKeyDelay + InjectTiming.backspaceTrailingDelay,
            accuracy: 1e-9
        )

        recorder.events.removeAll()
        scheduledDelays.removeAll()
        var pacedOK = false
        hid.sendBackspacesAsync(
            count: 3,
            backspaceDelayMs: 15,
            shouldContinue: { true },
            completion: { erased in
                pacedOK = erased
            }
        )
        XCTAssertTrue(pacedOK)
        XCTAssertEqual(recorder.keyCodes, Array(repeating: kVK_Delete, count: 6))
        XCTAssertEqual(scheduledDelays.count, 3)
        XCTAssertEqual(scheduledDelays[0], 0.015, accuracy: 1e-9)
        XCTAssertEqual(scheduledDelays[1], 0.015, accuracy: 1e-9)
        XCTAssertEqual(scheduledDelays[2], InjectTiming.backspaceTrailingDelay, accuracy: 1e-9)

        // Revoking Post Events mid-burst stops immediately and reports incomplete erase.
        recorder.events.removeAll()
        scheduledDelays.removeAll()
        var postedPairs = 0
        var revokedResult: Bool?
        let revokingHID = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { postedPairs < 1 },
                post: { event in
                    recorder.events.append(event)
                    if event.type == .keyUp { postedPairs += 1 }
                },
                pause: {},
                scheduleAfter: { delay, work in
                    scheduledDelays.append(delay)
                    work()
                }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )
        revokingHID.sendBackspacesAsync(
            count: 3,
            backspaceDelayMs: 10,
            shouldContinue: { true },
            completion: { erased in
                revokedResult = erased
            }
        )
        XCTAssertEqual(revokedResult, false)
        XCTAssertEqual(recorder.events.count, 2)
    }

    func testPostCmdZKeyEventsAsyncPostsTaggedCommandZChordAndHonorsGates() {
        let recorder = Recorder()
        let hid = poster(recorder)

        let postedExpectation = expectation(description: "cmd+z posted")
        var postedResult = false
        hid.postCmdZKeyEventsAsync { posted in
            postedResult = posted
            postedExpectation.fulfill()
        }
        wait(for: [postedExpectation], timeout: 5)
        XCTAssertTrue(postedResult)
        XCTAssertEqual(recorder.keyCodes, [kVK_Command, kVK_ANSI_Z, kVK_ANSI_Z, kVK_Command])
        for event in recorder.events {
            XCTAssertEqual(
                event.getIntegerValueField(.eventSourceUserData),
                SyntheticEventMarker.magicUserData
            )
        }

        recorder.events.removeAll()
        recorder.canPost = false
        let deniedExpectation = expectation(description: "cmd+z refused when Post Events missing")
        var deniedResult = true
        hid.postCmdZKeyEventsAsync { posted in
            deniedResult = posted
            deniedExpectation.fulfill()
        }
        wait(for: [deniedExpectation], timeout: 5)
        XCTAssertFalse(deniedResult)
        XCTAssertTrue(recorder.events.isEmpty)

        recorder.canPost = true
        let cancelledExpectation = expectation(description: "cmd+z refused when shouldContinue is false")
        var cancelledResult = true
        hid.postCmdZKeyEventsAsync(shouldContinue: { false }, completion: { posted in
            cancelledResult = posted
            cancelledExpectation.fulfill()
        })
        wait(for: [cancelledExpectation], timeout: 5)
        XCTAssertFalse(cancelledResult)
        XCTAssertTrue(recorder.events.isEmpty)
    }

    // MARK: - Flag sanitization & held physical modifier isolation

    func testConflictingPhysicalModifiersClassifier() {
        XCTAssertEqual(HIDKeyPoster.conflictingPhysicalModifiers(held: []), [])
        XCTAssertEqual(
            HIDKeyPoster.conflictingPhysicalModifiers(held: [.maskAlphaShift, .maskNumericPad, .maskSecondaryFn]),
            [],
            "Non-tracked flags like Caps Lock or numeric pad must not block unmodified posting"
        )
        XCTAssertEqual(
            HIDKeyPoster.conflictingPhysicalModifiers(held: [.maskAlternate]),
            [.maskAlternate]
        )
        XCTAssertEqual(
            HIDKeyPoster.conflictingPhysicalModifiers(held: [.maskShift, .maskAlternate, .maskAlphaShift]),
            [.maskShift, .maskAlternate]
        )
        XCTAssertEqual(
            HIDKeyPoster.conflictingPhysicalModifiers(held: [.maskCommand], intendedFlags: [.maskCommand]),
            [],
            "Holding a chord's own required modifier is not a conflict"
        )
        XCTAssertEqual(
            HIDKeyPoster.conflictingPhysicalModifiers(
                held: [.maskCommand, .maskAlternate, .maskShift],
                intendedFlags: [.maskCommand]
            ),
            [.maskAlternate, .maskShift]
        )
        XCTAssertEqual(
            HIDKeyPoster.conflictingPhysicalModifiers(
                held: [.maskShift, .maskAlternate],
                intendedFlags: [.maskShift]
            ),
            [.maskAlternate]
        )
        XCTAssertEqual(
            HIDKeyPoster.conflictingPhysicalModifiers(
                held: [.maskControl, .maskShift],
                intendedFlags: [.maskControl, .maskShift]
            ),
            []
        )
    }

    func testUnmodifiedPostRoutesEmitEmptyEventFlags() {
        let recorder = Recorder()
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { recorder.canPost },
                post: { recorder.events.append($0) },
                pause: {},
                scheduleAfter: { _, work in work() },
                heldModifierFlags: { [] }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        func assertCleanUnmodifiedEvents(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertFalse(recorder.events.isEmpty, "Expected posted events", file: file, line: line)
            for event in recorder.events {
                XCTAssertEqual(event.flags, [], "Unmodified route must emit empty flags", file: file, line: line)
                XCTAssertEqual(
                    event.getIntegerValueField(.eventSourceUserData),
                    SyntheticEventMarker.magicUserData,
                    "Every synthetic event must carry magicUserData",
                    file: file,
                    line: line
                )
            }
            recorder.events.removeAll()
        }

        XCTAssertEqual(hid.sendBackspaces(count: 2), 2)
        assertCleanUnmodifiedEvents()

        var erased = false
        hid.sendBackspacesAsync(count: 2, backspaceDelayMs: 0, shouldContinue: { true }, completion: { erased = $0 })
        XCTAssertTrue(erased)
        assertCleanUnmodifiedEvents()

        erased = false
        hid.sendBackspacesAsync(count: 2, backspaceDelayMs: 5, shouldContinue: { true }, completion: { erased = $0 })
        XCTAssertTrue(erased)
        assertCleanUnmodifiedEvents()

        XCTAssertEqual(hid.sendLeftArrows(count: 2), 2)
        assertCleanUnmodifiedEvents()

        var leftPosted = 0
        hid.sendLeftArrowsAsync(count: 2) { leftPosted = $0 }
        XCTAssertEqual(leftPosted, 2)
        assertCleanUnmodifiedEvents()

        hid.sendRightArrows(count: 2)
        assertCleanUnmodifiedEvents()

        var rightCompleted = false
        hid.sendRightArrowsAsync(count: 2) { rightCompleted = true }
        XCTAssertTrue(rightCompleted)
        assertCleanUnmodifiedEvents()

        XCTAssertEqual(hid.postUnicodeInsert([.text("a"), .key(CGKeyCode(kVK_Return))]), 2)
        assertCleanUnmodifiedEvents()

        var insertPosted = 0
        hid.postUnicodeInsertAsync([.text("b"), .key(CGKeyCode(kVK_Tab))], keystrokeDelayMs: 0) { insertPosted = $0 }
        XCTAssertEqual(insertPosted, 2)
        assertCleanUnmodifiedEvents()

        insertPosted = 0
        hid.postUnicodeInsertAsync([.text("c")], keystrokeDelayMs: 5) { insertPosted = $0 }
        XCTAssertEqual(insertPosted, 1)
        assertCleanUnmodifiedEvents()

        XCTAssertTrue(hid.postKeySpec("enter"))
        assertCleanUnmodifiedEvents()

        var keySpecPosted = false
        hid.postKeySpecAsync("tab") { keySpecPosted = $0 }
        XCTAssertTrue(keySpecPosted)
        assertCleanUnmodifiedEvents()
    }

    func testChordRoutesEmitExactIntendedFlagsAndUnicodeKeyEventPreservesCallerFlags() {
        let recorder = Recorder()
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { recorder.canPost },
                post: { recorder.events.append($0) },
                pause: {},
                scheduleAfter: { _, work in work() },
                heldModifierFlags: { [] }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        XCTAssertTrue(hid.postCmdCKeyEvents())
        XCTAssertEqual(recorder.events.map(\.flags), [.maskCommand, .maskCommand, .maskCommand, []])
        recorder.events.removeAll()

        var cmdVPosted = false
        hid.postCmdVKeyEventsAsync { cmdVPosted = $0 }
        XCTAssertTrue(cmdVPosted)
        XCTAssertEqual(recorder.events.map(\.flags), [.maskCommand, .maskCommand, .maskCommand, []])
        recorder.events.removeAll()

        var customPastePosted = false
        let customShortcut = PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [.control, .shift])
        hid.postPasteChordAsync(shortcut: customShortcut) { customPastePosted = $0 }
        XCTAssertTrue(customPastePosted)
        XCTAssertEqual(
            recorder.events.map(\.flags),
            [
                .maskControl,
                [.maskControl, .maskShift],
                [.maskControl, .maskShift],
                [.maskControl, .maskShift],
                .maskControl,
                []
            ]
        )
        recorder.events.removeAll()

        var cmdZPosted = false
        hid.postCmdZKeyEventsAsync { cmdZPosted = $0 }
        XCTAssertTrue(cmdZPosted)
        XCTAssertEqual(recorder.events.map(\.flags), [.maskCommand, .maskCommand, .maskCommand, []])
        recorder.events.removeAll()

        XCTAssertTrue(hid.postKeySpec("shift-tab"))
        XCTAssertEqual(recorder.events.map(\.flags), [.maskShift, .maskShift, .maskShift, []])
        recorder.events.removeAll()

        var shiftTabAsyncPosted = false
        hid.postKeySpecAsync("shift-tab") { shiftTabAsyncPosted = $0 }
        XCTAssertTrue(shiftTabAsyncPosted)
        XCTAssertEqual(recorder.events.map(\.flags), [.maskShift, .maskShift, .maskShift, []])
        recorder.events.removeAll()

        // Swallowed-key reinjection / type-ahead replay must preserve caller-supplied flags.
        XCTAssertTrue(hid.postUnicodeKeyEvent(unicode: "@", keyCode: CGKeyCode(kVK_ANSI_L), flags: [.maskAlternate]))
        XCTAssertEqual(recorder.events.map(\.flags), [.maskAlternate, .maskAlternate])
    }

    func testAsyncRoutesFastPathIncursZeroModifierWaitTicksWhenNoConflictHeld() {
        let recorder = Recorder()
        var heldFlags: CGEventFlags = []
        var scheduledDelays: [TimeInterval] = []
        var pendingWork: [() -> Void] = []
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { recorder.canPost },
                post: { recorder.events.append($0) },
                pause: {},
                scheduleAfter: { delay, work in
                    scheduledDelays.append(delay)
                    pendingWork.append(work)
                },
                heldModifierFlags: { heldFlags }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        var keySpecDone = false
        hid.postKeySpecAsync("enter") { keySpecDone = $0 }
        XCTAssertTrue(keySpecDone)
        XCTAssertTrue(scheduledDelays.isEmpty, "Unmodified postKeySpecAsync must complete with zero scheduled delays")
        XCTAssertEqual(recorder.keyCodes, [kVK_Return, kVK_Return])

        recorder.events.removeAll()
        var insertCount = -1
        hid.postUnicodeInsertAsync([.text("a")], keystrokeDelayMs: 0) { insertCount = $0 }
        XCTAssertEqual(insertCount, 1)
        XCTAssertTrue(scheduledDelays.isEmpty, "Zero-delay postUnicodeInsertAsync must incur zero scheduled delays")

        // Backspaces post immediately and schedule only the settle delay (no modifier poll tick).
        recorder.events.removeAll()
        hid.sendBackspacesAsync(count: 1) { _ in }
        XCTAssertEqual(recorder.keyCodes, [kVK_Delete, kVK_Delete])
        XCTAssertEqual(scheduledDelays.count, 1)
        XCTAssertEqual(
            scheduledDelays[0],
            InjectTiming.backspacePerKeyDelay + InjectTiming.backspaceTrailingDelay,
            accuracy: 1e-9
        )
        pendingWork.removeAll()
        scheduledDelays.removeAll()

        // Holding only Command does not conflict with Command+V: Command-down posts immediately.
        recorder.events.removeAll()
        heldFlags = [.maskCommand]
        hid.postCmdVKeyEventsAsync { _ in }
        XCTAssertEqual(recorder.keyCodes, [kVK_Command])
        XCTAssertEqual(scheduledDelays.count, 1)
        XCTAssertEqual(scheduledDelays[0], InjectTiming.cmdVModifierGap, accuracy: 1e-9)
        pendingWork.removeAll()
        scheduledDelays.removeAll()

        // Holding only Shift does not conflict with shift-tab: Shift-down posts immediately.
        recorder.events.removeAll()
        heldFlags = [.maskShift]
        hid.postKeySpecAsync("shift-tab") { _ in }
        XCTAssertEqual(recorder.keyCodes, [kVK_Shift])
        XCTAssertEqual(scheduledDelays.count, 1)
        XCTAssertEqual(scheduledDelays[0], InjectTiming.cmdVModifierGap, accuracy: 1e-9)
    }

    func testAsyncRoutesPollUntilHeldModifierReleasesAndProceedWithoutNeutralization() {
        let recorder = Recorder()
        var heldFlags: CGEventFlags = [.maskAlternate]
        var scheduledDelays: [TimeInterval] = []
        var pendingWork: [() -> Void] = []
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { recorder.canPost },
                post: { recorder.events.append($0) },
                pause: {},
                scheduleAfter: { delay, work in
                    scheduledDelays.append(delay)
                    pendingWork.append(work)
                },
                heldModifierFlags: { heldFlags }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        var erased: Bool?
        hid.sendBackspacesAsync(count: 2) { erased = $0 }
        XCTAssertTrue(recorder.events.isEmpty, "Must wait while physical Option is held")
        XCTAssertEqual(scheduledDelays.count, 1)
        XCTAssertEqual(scheduledDelays[0], InjectTiming.modifierReleasePollInterval, accuracy: 1e-9)

        // Tick 1: Option is still held -> schedule another poll without posting.
        pendingWork.removeFirst()()
        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertEqual(scheduledDelays.count, 2)
        XCTAssertEqual(scheduledDelays[1], InjectTiming.modifierReleasePollInterval, accuracy: 1e-9)

        // Tick 2: user releases Option -> backspaces post cleanly with no neutralization events.
        heldFlags = []
        pendingWork.removeFirst()()
        XCTAssertEqual(recorder.keyCodes, Array(repeating: kVK_Delete, count: 4))
        XCTAssertTrue(recorder.events.allSatisfy { $0.flags == [] })
        XCTAssertNil(erased, "Completion waits for backspace settle delay")

        // Drain settle delay.
        pendingWork.removeFirst()()
        XCTAssertEqual(erased, true)

        // Command+V waits while Shift is held and proceeds without neutralization once Shift clears.
        recorder.events.removeAll()
        scheduledDelays.removeAll()
        pendingWork.removeAll()
        heldFlags = [.maskShift]
        var pastePosted: Bool?
        hid.postCmdVKeyEventsAsync { pastePosted = $0 }
        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertEqual(scheduledDelays.count, 1)
        XCTAssertEqual(scheduledDelays[0], InjectTiming.modifierReleasePollInterval, accuracy: 1e-9)

        heldFlags = []
        while !pendingWork.isEmpty {
            pendingWork.removeFirst()()
        }
        XCTAssertEqual(pastePosted, true)
        XCTAssertEqual(recorder.keyCodes, [kVK_Command, kVK_ANSI_V, kVK_ANSI_V, kVK_Command])
        XCTAssertEqual(recorder.events.map(\.flags), [.maskCommand, .maskCommand, .maskCommand, []])
    }

    func testAsyncRoutesNeutralizeHeldModifiersWithTaggedEventsOnTimeout() {
        let recorder = Recorder()
        var heldFlags: CGEventFlags = [.maskAlternate, .maskShift]
        var scheduledDelays: [TimeInterval] = []
        var pendingWork: [() -> Void] = []
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { recorder.canPost },
                post: { recorder.events.append($0) },
                pause: {},
                scheduleAfter: { delay, work in
                    scheduledDelays.append(delay)
                    pendingWork.append(work)
                },
                heldModifierFlags: { heldFlags }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        let expectedPolls = max(
            1,
            Int((InjectTiming.modifierReleaseTimeout / InjectTiming.modifierReleasePollInterval).rounded())
        )

        var erased: Bool?
        hid.sendBackspacesAsync(count: 1) { erased = $0 }
        for _ in 0..<(expectedPolls - 1) {
            pendingWork.removeFirst()()
            XCTAssertTrue(recorder.events.isEmpty, "Must not neutralize before bounded timeout expires")
        }
        // Final poll reaches timeout -> neutralizes Option and Shift, then posts backspace pair.
        pendingWork.removeFirst()()
        XCTAssertEqual(recorder.keyCodes, [kVK_Option, kVK_Shift, kVK_Delete, kVK_Delete])
        XCTAssertEqual(recorder.events[0].type, .flagsChanged)
        XCTAssertEqual(recorder.events[1].type, .flagsChanged)
        for event in recorder.events {
            XCTAssertEqual(event.flags, [])
            XCTAssertEqual(
                event.getIntegerValueField(.eventSourceUserData),
                SyntheticEventMarker.magicUserData
            )
        }
        // Drain settle delay.
        pendingWork.removeFirst()()
        XCTAssertEqual(erased, true)

        // Command+V with Option stuck held past timeout neutralizes Option before pressing Command.
        recorder.events.removeAll()
        scheduledDelays.removeAll()
        pendingWork.removeAll()
        heldFlags = [.maskAlternate]
        var pastePosted: Bool?
        hid.postCmdVKeyEventsAsync { pastePosted = $0 }
        while !pendingWork.isEmpty {
            pendingWork.removeFirst()()
        }
        XCTAssertEqual(pastePosted, true)
        XCTAssertEqual(recorder.keyCodes, [kVK_Option, kVK_Command, kVK_ANSI_V, kVK_ANSI_V, kVK_Command])
        XCTAssertEqual(recorder.events.map(\.flags), [[], .maskCommand, .maskCommand, .maskCommand, []])
        for event in recorder.events {
            XCTAssertEqual(
                event.getIntegerValueField(.eventSourceUserData),
                SyntheticEventMarker.magicUserData
            )
        }

        // Shift+Tab with Shift+Option held past timeout neutralizes only Option, never Shift.
        recorder.events.removeAll()
        scheduledDelays.removeAll()
        pendingWork.removeAll()
        heldFlags = [.maskShift, .maskAlternate]
        var shiftTabPosted: Bool?
        hid.postKeySpecAsync("shift-tab") { shiftTabPosted = $0 }
        while !pendingWork.isEmpty {
            pendingWork.removeFirst()()
        }
        XCTAssertEqual(shiftTabPosted, true)
        XCTAssertEqual(recorder.keyCodes, [kVK_Option, kVK_Shift, kVK_Tab, kVK_Tab, kVK_Shift])
        XCTAssertEqual(recorder.events.map(\.flags), [[], .maskShift, .maskShift, .maskShift, []])
    }

    /// Someone who keeps typing in capitals holds Shift through the whole delivery. The steps must
    /// share one wait, or ⌘V goes out after the type-ahead hold ends: the next key then cancels the
    /// paste and the already erased trigger is lost.
    func testOneDeliverySharesASingleModifierWaitAcrossErasePasteAndArrows() {
        let recorder = Recorder()
        var clock: TimeInterval = 1_000
        var pendingWork: [(delay: TimeInterval, work: () -> Void)] = []
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { recorder.canPost },
                post: { recorder.events.append($0) },
                pause: {},
                scheduleAfter: { delay, work in pendingWork.append((delay, work)) },
                heldModifierFlags: { [.maskShift] },
                uptime: { clock }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )
        func drain() {
            while !pendingWork.isEmpty {
                let next = pendingWork.removeFirst()
                clock += next.delay
                next.work()
            }
        }

        let started = clock
        var erased: Bool?
        hid.sendBackspacesAsync(count: 4) { erased = $0 }
        drain()
        XCTAssertEqual(erased, true)

        recorder.events.removeAll()
        clock += InjectTiming.prePasteSettleDelay
        var pastePosted: Bool?
        hid.postCmdVKeyEventsAsync { pastePosted = $0 }
        XCTAssertEqual(recorder.keyCodes, [kVK_Shift, kVK_Command], "The erase already used the wait")
        drain()
        XCTAssertEqual(pastePosted, true)
        XCTAssertEqual(recorder.keyCodes, [kVK_Shift, kVK_Command, kVK_ANSI_V, kVK_ANSI_V, kVK_Command])
        XCTAssertLessThan(clock - started, TypeAheadBuffer.defaultDeadline)

        // Cursor arrows after the longest paste hold are still part of the same delivery.
        recorder.events.removeAll()
        clock += InjectTiming.pasteDeliveryHoldTimeoutCeiling
        hid.sendLeftArrowsAsync(count: 1) { _ in }
        XCTAssertEqual(recorder.keyCodes, [kVK_Shift, kVK_LeftArrow, kVK_LeftArrow])
        drain()

        // A later delivery gets its own wait back.
        recorder.events.removeAll()
        clock += InjectTiming.modifierWaitRefillInterval
        hid.sendBackspacesAsync(count: 1) { _ in }
        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertEqual(pendingWork.map(\.delay), [InjectTiming.modifierReleasePollInterval])
    }

    func testAsyncRoutesAbortCleanlyWhenCancelledOrRevokedDuringModifierWait() {
        let recorder = Recorder()
        var pendingWork: [() -> Void] = []
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { recorder.canPost },
                post: { recorder.events.append($0) },
                pause: {},
                scheduleAfter: { _, work in pendingWork.append(work) },
                heldModifierFlags: { [.maskAlternate] }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        var keepGoing = true
        var erased: Bool?
        hid.sendBackspacesAsync(count: 2, shouldContinue: { keepGoing }, completion: { erased = $0 })
        XCTAssertEqual(pendingWork.count, 1)
        keepGoing = false
        pendingWork.removeFirst()()
        XCTAssertEqual(erased, false)
        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertTrue(pendingWork.isEmpty)

        keepGoing = true
        var pastePosted: Bool?
        hid.postCmdVKeyEventsAsync(shouldContinue: { keepGoing }, completion: { pastePosted = $0 })
        keepGoing = false
        pendingWork.removeFirst()()
        XCTAssertEqual(pastePosted, false)
        XCTAssertTrue(recorder.events.isEmpty)

        keepGoing = true
        var insertPosted: Int?
        hid.postUnicodeInsertAsync([.text("a")], shouldContinue: { keepGoing }, completion: { insertPosted = $0 })
        keepGoing = false
        pendingWork.removeFirst()()
        XCTAssertEqual(insertPosted, 0)
        XCTAssertTrue(recorder.events.isEmpty)

        keepGoing = true
        var keySpecPosted: Bool?
        hid.postKeySpecAsync("enter", shouldContinue: { keepGoing }, completion: { keySpecPosted = $0 })
        keepGoing = false
        pendingWork.removeFirst()()
        XCTAssertEqual(keySpecPosted, false)
        XCTAssertTrue(recorder.events.isEmpty)

        keepGoing = true
        var leftPosted: Int?
        hid.sendLeftArrowsAsync(count: 2, shouldContinue: { keepGoing }, completion: { leftPosted = $0 })
        keepGoing = false
        pendingWork.removeFirst()()
        XCTAssertEqual(leftPosted, 0)
        XCTAssertTrue(recorder.events.isEmpty)

        keepGoing = true
        var rightCompleted = false
        hid.sendRightArrowsAsync(count: 2, shouldContinue: { keepGoing }, completion: { rightCompleted = true })
        keepGoing = false
        pendingWork.removeFirst()()
        XCTAssertTrue(rightCompleted)
        XCTAssertTrue(recorder.events.isEmpty)

        // Revoking Post Events permission during the wait also aborts without posting.
        var cmdZPosted: Bool?
        hid.postCmdZKeyEventsAsync { cmdZPosted = $0 }
        recorder.canPost = false
        pendingWork.removeFirst()()
        XCTAssertEqual(cmdZPosted, false)
        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertTrue(pendingWork.isEmpty)
    }

    func testSynchronousRoutesNeutralizeHeldModifiersWithoutSleeping() {
        let recorder = Recorder()
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { recorder.canPost },
                post: { recorder.events.append($0) },
                pause: {},
                scheduleAfter: { _, _ in
                    XCTFail("Synchronous routes must never schedule async waits")
                },
                heldModifierFlags: { [.maskAlternate] }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        XCTAssertEqual(hid.sendBackspaces(count: 1), 1)
        XCTAssertEqual(recorder.keyCodes, [kVK_Option, kVK_Delete, kVK_Delete])
        XCTAssertTrue(recorder.events.allSatisfy { $0.flags == [] })
        XCTAssertTrue(recorder.events.allSatisfy {
            $0.getIntegerValueField(.eventSourceUserData) == SyntheticEventMarker.magicUserData
        })
        recorder.events.removeAll()

        XCTAssertEqual(hid.sendLeftArrows(count: 1), 1)
        XCTAssertEqual(recorder.keyCodes, [kVK_Option, kVK_LeftArrow, kVK_LeftArrow])
        XCTAssertTrue(recorder.events.allSatisfy { $0.flags == [] })
        recorder.events.removeAll()

        hid.sendRightArrows(count: 1)
        XCTAssertEqual(recorder.keyCodes, [kVK_Option, kVK_RightArrow, kVK_RightArrow])
        XCTAssertTrue(recorder.events.allSatisfy { $0.flags == [] })
        recorder.events.removeAll()

        XCTAssertEqual(hid.postUnicodeInsert([.text("a")]), 1)
        XCTAssertEqual(recorder.keyCodes, [kVK_Option, 0, 0])
        XCTAssertTrue(recorder.events.allSatisfy { $0.flags == [] })
        recorder.events.removeAll()

        XCTAssertTrue(hid.postKeySpec("enter"))
        XCTAssertEqual(recorder.keyCodes, [kVK_Option, kVK_Return, kVK_Return])
        XCTAssertTrue(recorder.events.allSatisfy { $0.flags == [] })
        recorder.events.removeAll()

        XCTAssertTrue(hid.postCmdCKeyEvents())
        XCTAssertEqual(recorder.keyCodes, [kVK_Option, kVK_Command, kVK_ANSI_C, kVK_ANSI_C, kVK_Command])
        XCTAssertEqual(recorder.events.map(\.flags), [[], .maskCommand, .maskCommand, .maskCommand, []])
        recorder.events.removeAll()

        // Cancelled synchronous call must not emit stray neutralization events.
        XCTAssertEqual(hid.sendBackspaces(count: 1, shouldContinue: { false }), 0)
        XCTAssertTrue(recorder.events.isEmpty)
    }
}
