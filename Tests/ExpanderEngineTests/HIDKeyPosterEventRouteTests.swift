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
}
