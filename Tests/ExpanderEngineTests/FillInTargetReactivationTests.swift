import XCTest
import SourceTreeTestSupport
@testable import ExpanderEngine

final class FillInTargetReactivationTests: XCTestCase {

    func testReactivateFillInTargetActivatesAndPollsUntilOriginalAppReturns() {
        var frontmost: pid_t? = 30 // Third app (e.g. browser user copied text from)
        var activations = 0
        var scheduled: [() -> Void] = []
        var outcome: EventTapEngine.FillInFocusRestoreOutcome?

        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { frontmost },
            isTerminated: { false },
            activate: { activations += 1 },
            schedule: { _, action in scheduled.append(action) },
            axFocus: { .notObserved },
            maxPolls: 5,
            pollInterval: 0.025,
            completion: { outcome = $0 }
        )

        XCTAssertEqual(activations, 1)
        XCTAssertNil(outcome)
        XCTAssertEqual(scheduled.count, 1)

        // First poll: still on third app.
        scheduled.removeFirst()()
        XCTAssertNil(outcome)
        XCTAssertEqual(scheduled.count, 1)

        // Original target app comes back to the front.
        frontmost = 20
        scheduled.removeFirst()()
        XCTAssertEqual(outcome, .restored)
        XCTAssertTrue(scheduled.isEmpty)
        XCTAssertEqual(activations, 1)
    }

    func testReactivateFillInTargetCompletesImmediatelyWhenAlreadyFrontmost() {
        var activations = 0
        var outcome: EventTapEngine.FillInFocusRestoreOutcome?

        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { 20 },
            isTerminated: { false },
            activate: { activations += 1 },
            schedule: { _, _ in XCTFail("Must not poll when target is already frontmost") },
            axFocus: { .notObserved },
            completion: { outcome = $0 }
        )

        XCTAssertEqual(activations, 0)
        XCTAssertEqual(outcome, .restored)
    }

    func testReactivateFillInTargetFailsClosedWhenTargetTerminatedOrBudgetExhausted() {
        var activations = 0
        var scheduled: [() -> Void] = []
        var outcome: EventTapEngine.FillInFocusRestoreOutcome?

        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { 30 },
            isTerminated: { false },
            activate: { activations += 1 },
            schedule: { _, action in scheduled.append(action) },
            axFocus: { .notObserved },
            maxPolls: 2,
            pollInterval: 0.025,
            completion: { outcome = $0 }
        )

        var steps = 0
        while !scheduled.isEmpty, steps < 10 {
            steps += 1
            scheduled.removeFirst()()
        }
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(steps, 2)
        XCTAssertEqual(outcome, .unavailable(.focusNeverReturned))

        var terminatedOutcome: EventTapEngine.FillInFocusRestoreOutcome?
        var terminatedActivations = 0
        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { 30 },
            isTerminated: { true },
            activate: { terminatedActivations += 1 },
            schedule: { _, _ in XCTFail("Must not poll a terminated app") },
            axFocus: { .notObserved },
            completion: { terminatedOutcome = $0 }
        )
        XCTAssertEqual(terminatedActivations, 0)
        XCTAssertEqual(terminatedOutcome, .unavailable(.sourceTerminated))
    }

    func testReactivateFillInTargetWaitsForTwoPollAXSettlementAndUses1000msBudget() {
        var frontmost: pid_t? = 10
        var scheduled: [(TimeInterval, () -> Void)] = []
        let axSequence: [SelectionReader.AXFocusObservation] = [
            .ownProcess,
            .external(element: 11),
            .external(element: 12),
            .external(element: 12)
        ]
        var axIndex = 0
        var outcome: EventTapEngine.FillInFocusRestoreOutcome?

        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { frontmost },
            isTerminated: { false },
            activate: {},
            schedule: { delay, action in scheduled.append((delay, action)) },
            axFocus: {
                defer { axIndex += 1 }
                return axSequence[min(axIndex, axSequence.count - 1)]
            },
            completion: { outcome = $0 }
        )

        XCTAssertNil(outcome)
        frontmost = 20

        // Poll 1: AX focus is still in DevType (.ownProcess).
        scheduled.removeFirst().1()
        XCTAssertNil(outcome)

        // Poll 2: first external element observed (arriving, not yet settled).
        scheduled.removeFirst().1()
        XCTAssertNil(outcome)

        // Poll 3: focus moved to a new element (still changing).
        scheduled.removeFirst().1()
        XCTAssertNil(outcome)

        // Poll 4: same element twice running -> settled.
        scheduled.removeFirst().1()
        XCTAssertEqual(outcome, .restored)
        XCTAssertTrue(scheduled.isEmpty)

        // Verify full 1000 ms (50 x 0.02s) budget enforcement on timeout.
        var timeoutScheduled: [(TimeInterval, () -> Void)] = []
        var timeoutOutcome: EventTapEngine.FillInFocusRestoreOutcome?
        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { 10 },
            isTerminated: { false },
            activate: {},
            schedule: { delay, action in timeoutScheduled.append((delay, action)) },
            axFocus: { .unfocused },
            completion: { timeoutOutcome = $0 }
        )

        var polls = 0
        var elapsed: TimeInterval = 0
        while !timeoutScheduled.isEmpty, polls < 60 {
            let (delay, action) = timeoutScheduled.removeFirst()
            elapsed += delay
            polls += 1
            action()
        }
        XCTAssertEqual(polls, 50)
        XCTAssertEqual(elapsed, 1.0, accuracy: 0.001)
        XCTAssertEqual(timeoutOutcome, .unavailable(.focusNeverReturned))
    }

    func testExpansionFillInCancelAndSubmitBothRouteThroughReactivateFillInTarget() throws {
        let expansion = try SourceTree.text("Sources/ExpanderEngine/Engine/EventTapEngine+Expansion.swift")
        let reactivateCalls = expansion.components(separatedBy: "Self.reactivateFillInTarget(").count - 1
        XCTAssertGreaterThanOrEqual(
            reactivateCalls,
            4,
            "Both fill-in sites must call Self.reactivateFillInTarget on cancel and submit"
        )
        XCTAssertTrue(
            expansion.contains("reinjectKey = .notSwallowed"),
            "Cancelled fill-in must suppress swallowed-key reinjection when target focus is unavailable"
        )
        XCTAssertTrue(
            expansion.contains("Fill-in target focus did not return:"),
            "Timed-out fill-in submit must fail closed instead of injecting"
        )
    }
}
