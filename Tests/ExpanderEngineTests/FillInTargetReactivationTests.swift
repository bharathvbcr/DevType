import XCTest
@testable import ExpanderEngine

final class FillInTargetReactivationTests: XCTestCase {

    func testReactivateFillInTargetActivatesAndPollsUntilOriginalAppReturns() {
        var frontmost: pid_t? = 30 // Third app (e.g. browser user copied text from)
        var activations = 0
        var scheduled: [() -> Void] = []
        var result: EventTapEngine.FillInTargetReactivationResult?

        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { frontmost },
            isTerminated: { false },
            activate: { activations += 1 },
            axFocus: { .notObserved },
            schedule: { _, action in scheduled.append(action) },
            maxPolls: 5,
            pollInterval: 0.02,
            completion: { result = $0 }
        )

        XCTAssertEqual(activations, 1)
        XCTAssertNil(result)
        XCTAssertEqual(scheduled.count, 1)

        // First poll: still on third app.
        scheduled.removeFirst()()
        XCTAssertNil(result)
        XCTAssertEqual(scheduled.count, 1)

        // Original target app comes back to the front.
        frontmost = 20
        scheduled.removeFirst()()
        XCTAssertEqual(result, .ready)
        XCTAssertTrue(scheduled.isEmpty)
        XCTAssertEqual(activations, 1)
    }

    func testReactivateFillInTargetCompletesImmediatelyWhenAlreadyFrontmostAndUnobservedAX() {
        var activations = 0
        var result: EventTapEngine.FillInTargetReactivationResult?

        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { 20 },
            isTerminated: { false },
            activate: { activations += 1 },
            axFocus: { .notObserved },
            schedule: { _, _ in XCTFail("Must not poll when target is already frontmost and AX is unobserved") },
            completion: { result = $0 }
        )

        XCTAssertEqual(activations, 0)
        XCTAssertEqual(result, .ready)
    }

    func testReactivateFillInTargetWaitsForTwoConsecutiveMatchingExternalAXReadings() {
        var frontmost: pid_t? = 10
        var activations = 0
        var scheduled: [() -> Void] = []
        var result: EventTapEngine.FillInTargetReactivationResult?
        let observations: [SelectionReader.AXFocusObservation] = [
            .ownProcess,
            .unfocused,
            .external(element: 101),
            .external(element: 202),
            .external(element: 202)
        ]
        var obsIndex = 0
        var axProbes = 0

        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { frontmost },
            isTerminated: { false },
            activate: { activations += 1 },
            axFocus: {
                axProbes += 1
                defer { obsIndex += 1 }
                return observations[min(obsIndex, observations.count - 1)]
            },
            schedule: { _, action in scheduled.append(action) },
            completion: { result = $0 }
        )

        // While DevType is frontmost, AX is not probed.
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(axProbes, 0)
        XCTAssertNil(result)

        // Target app becomes frontmost; still waits for AX to leave DevType and settle.
        frontmost = 20
        scheduled.removeFirst()() // .ownProcess
        XCTAssertNil(result)
        scheduled.removeFirst()() // .unfocused
        XCTAssertNil(result)
        scheduled.removeFirst()() // .external(101)
        XCTAssertNil(result)
        scheduled.removeFirst()() // .external(202) - first reading
        XCTAssertNil(result)
        scheduled.removeFirst()() // .external(202) - second consecutive matching reading
        XCTAssertEqual(result, .ready)
        XCTAssertEqual(axProbes, 5)
        XCTAssertTrue(scheduled.isEmpty)
    }

    func testReactivateFillInTargetRespects1000msSpaceAwareRetryBudget() {
        XCTAssertEqual(SelectionReader.sourceFocusMaxPolls, 50)
        XCTAssertEqual(SelectionReader.sourceFocusPollInterval, 0.02, accuracy: 0.0001)
        XCTAssertEqual(
            Double(SelectionReader.sourceFocusMaxPolls) * SelectionReader.sourceFocusPollInterval,
            1.0,
            accuracy: 0.0001
        )

        // Survives a 35-poll (700 ms) full-screen Space transition that previously timed out at 500 ms.
        var frontmost: pid_t? = 10
        var scheduled: [() -> Void] = []
        var result: EventTapEngine.FillInTargetReactivationResult?

        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { frontmost },
            isTerminated: { false },
            activate: {},
            axFocus: { .external(element: 77) },
            schedule: { _, action in scheduled.append(action) },
            completion: { result = $0 }
        )

        for _ in 0..<35 {
            XCTAssertNil(result)
            scheduled.removeFirst()()
        }
        frontmost = 20
        scheduled.removeFirst()() // first .external(77)
        XCTAssertNil(result)
        scheduled.removeFirst()() // second .external(77)
        XCTAssertEqual(result, .ready)
    }

    func testReactivateFillInTargetFailsClosedOnTimeoutTerminationAndThirdAppTakeover() {
        // 1. Timeout fails with .focusNeverReturned instead of calling submit continuation.
        var activations = 0
        var scheduled: [() -> Void] = []
        var timeoutResult: EventTapEngine.FillInTargetReactivationResult?

        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { 30 },
            isTerminated: { false },
            activate: { activations += 1 },
            axFocus: { .notObserved },
            schedule: { _, action in scheduled.append(action) },
            maxPolls: 2,
            pollInterval: 0.02,
            completion: { timeoutResult = $0 }
        )

        var steps = 0
        while !scheduled.isEmpty, steps < 10 {
            steps += 1
            scheduled.removeFirst()()
        }
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(steps, 2)
        XCTAssertEqual(timeoutResult, .failed(.focusNeverReturned))

        // 2. Terminated target fails immediately with .sourceTerminated without activating or polling.
        var terminatedResult: EventTapEngine.FillInTargetReactivationResult?
        var terminatedActivations = 0
        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { 30 },
            isTerminated: { true },
            activate: { terminatedActivations += 1 },
            axFocus: { .notObserved },
            schedule: { _, _ in XCTFail("Must not poll a terminated app") },
            completion: { terminatedResult = $0 }
        )
        XCTAssertEqual(terminatedActivations, 0)
        XCTAssertEqual(terminatedResult, .failed(.sourceTerminated))

        // 3. Third-app takeover mid-activation fails immediately with .replacedByAnotherApp.
        var takeoverFrontmost: pid_t? = 10
        var takeoverScheduled: [() -> Void] = []
        var takeoverResult: EventTapEngine.FillInTargetReactivationResult?
        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { takeoverFrontmost },
            isTerminated: { false },
            activate: {},
            axFocus: { .notObserved },
            schedule: { _, action in takeoverScheduled.append(action) },
            completion: { takeoverResult = $0 }
        )
        XCTAssertNil(takeoverResult)
        takeoverFrontmost = 40
        takeoverScheduled.removeFirst()()
        XCTAssertEqual(takeoverResult, .failed(.replacedByAnotherApp))
        XCTAssertTrue(takeoverScheduled.isEmpty)
    }

    func testFillInCancelReactivatesTargetBeforeReinjectingAndSkipsReinjectionWhenFocusMoved() {
        let swallowed = SwallowedKey(didSwallow: true, unicode: " ", keyCode: 49)
        var events: [String] = []
        var frontmost: pid_t? = 10
        var scheduled: [() -> Void] = []

        // Success path: reactivates targetApp and waits for AX settlement before reinjecting.
        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { frontmost },
            isTerminated: { false },
            activate: { events.append("activate") },
            axFocus: { .external(element: 5) },
            schedule: { _, action in scheduled.append(action) },
            completion: { result in
                if EventTapEngine.shouldReinjectSwallowedKey(
                    afterFillInReactivation: result,
                    swallowed: swallowed
                ) {
                    events.append("reinject")
                }
            }
        )
        XCTAssertEqual(events, ["activate"])

        frontmost = 20
        scheduled.removeFirst()() // first .external(5)
        XCTAssertEqual(events, ["activate"])
        scheduled.removeFirst()() // second .external(5)
        XCTAssertEqual(events, ["activate", "reinject"])

        // Failure path: focus moved to another app -> must skip reinjection.
        var movedEvents: [String] = []
        var movedFrontmost: pid_t? = 10
        var movedScheduled: [() -> Void] = []
        EventTapEngine.reactivateFillInTarget(
            targetPID: 20,
            ownPID: 10,
            frontmostPID: { movedFrontmost },
            isTerminated: { false },
            activate: { movedEvents.append("activate") },
            axFocus: { .external(element: 5) },
            schedule: { _, action in movedScheduled.append(action) },
            completion: { result in
                if EventTapEngine.shouldReinjectSwallowedKey(
                    afterFillInReactivation: result,
                    swallowed: swallowed
                ) {
                    movedEvents.append("reinject")
                } else {
                    movedEvents.append("skipReinject")
                }
            }
        )
        movedFrontmost = 40
        movedScheduled.removeFirst()()
        XCTAssertEqual(movedEvents, ["activate", "skipReinject"])
        XCTAssertFalse(
            EventTapEngine.shouldReinjectSwallowedKey(
                afterFillInReactivation: .failed(.replacedByAnotherApp),
                swallowed: swallowed
            )
        )
        XCTAssertFalse(
            EventTapEngine.shouldReinjectSwallowedKey(
                afterFillInReactivation: .failed(.focusNeverReturned),
                swallowed: swallowed
            )
        )
    }
}
