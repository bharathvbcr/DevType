import XCTest
@testable import ExpanderEngine

final class FillInTargetReactivationTests: XCTestCase {

    func testReactivateFillInTargetActivatesAndPollsUntilOriginalAppReturns() {
        var frontmost: pid_t? = 30 // Third app (e.g. browser user copied text from)
        var activations = 0
        var scheduled: [() -> Void] = []
        var completed = false

        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            frontmostPID: { frontmost },
            isTerminated: { false },
            activate: { activations += 1 },
            schedule: { _, action in scheduled.append(action) },
            maxPolls: 5,
            pollInterval: 0.025,
            completion: { completed = true }
        )

        XCTAssertEqual(activations, 1)
        XCTAssertFalse(completed)
        XCTAssertEqual(scheduled.count, 1)

        // First poll: still on third app.
        scheduled.removeFirst()()
        XCTAssertFalse(completed)
        XCTAssertEqual(scheduled.count, 1)

        // Original target app comes back to the front.
        frontmost = 20
        scheduled.removeFirst()()
        XCTAssertTrue(completed)
        XCTAssertTrue(scheduled.isEmpty)
        XCTAssertEqual(activations, 1)
    }

    func testReactivateFillInTargetCompletesImmediatelyWhenAlreadyFrontmost() {
        var activations = 0
        var completed = false

        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            frontmostPID: { 20 },
            isTerminated: { false },
            activate: { activations += 1 },
            schedule: { _, _ in XCTFail("Must not poll when target is already frontmost") },
            completion: { completed = true }
        )

        XCTAssertEqual(activations, 0)
        XCTAssertTrue(completed)
    }

    func testReactivateFillInTargetStopsWhenTargetTerminatedOrBudgetExhausted() {
        var activations = 0
        var scheduled: [() -> Void] = []
        var completed = false

        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            frontmostPID: { 30 },
            isTerminated: { false },
            activate: { activations += 1 },
            schedule: { _, action in scheduled.append(action) },
            maxPolls: 2,
            pollInterval: 0.025,
            completion: { completed = true }
        )

        var steps = 0
        while !scheduled.isEmpty, steps < 10 {
            steps += 1
            scheduled.removeFirst()()
        }
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(steps, 2)
        XCTAssertTrue(completed)

        var terminatedCompleted = false
        var terminatedActivations = 0
        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            frontmostPID: { 30 },
            isTerminated: { true },
            activate: { terminatedActivations += 1 },
            schedule: { _, _ in XCTFail("Must not poll a terminated app") },
            completion: { terminatedCompleted = true }
        )
        XCTAssertEqual(terminatedActivations, 0)
        XCTAssertTrue(terminatedCompleted)
    }
}
