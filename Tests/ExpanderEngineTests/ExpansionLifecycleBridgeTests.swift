import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

final class ExpansionLifecycleBridgeTests: XCTestCase {

    // MARK: - ExpansionRefusalReason mapping and dispatch

    func testMatchDropReasonMapsEveryUserFacingRefusalAndSkipsExpansionInFlight() {
        XCTAssertEqual(EventTapEngine.MatchDropReason.secureInputLive.refusalReason, .secureInputLive)
        XCTAssertEqual(EventTapEngine.MatchDropReason.gateRefused.refusalReason, .gateRefused)
        XCTAssertEqual(EventTapEngine.MatchDropReason.focusMoved.refusalReason, .focusMoved)
        XCTAssertEqual(EventTapEngine.MatchDropReason.renderFailed.refusalReason, .renderFailed)
        XCTAssertEqual(EventTapEngine.MatchDropReason.plannerRefused.refusalReason, .plannerRefused)
        XCTAssertEqual(EventTapEngine.MatchDropReason.aiTransformRefused.refusalReason, .aiTransformRefused)
        XCTAssertEqual(EventTapEngine.MatchDropReason.inlineKeyRefused.refusalReason, .inlineKeyRefused)
        XCTAssertEqual(EventTapEngine.MatchDropReason.userInputAfterArm.refusalReason, .userInputAfterArm)
        XCTAssertEqual(EventTapEngine.MatchDropReason.fillInAborted.refusalReason, .fillInAborted)
        XCTAssertEqual(
            EventTapEngine.MatchDropReason.conflictPickerCancelled.refusalReason,
            .conflictPickerCancelled
        )
        XCTAssertNil(EventTapEngine.MatchDropReason.expansionInFlight.refusalReason)
    }

    func testOnExpansionRefusedDispatchesAsynchronouslyOnMainQueue() {
        let engine = EventTapEngine()
        let received = expectation(description: "onExpansionRefused invoked on main queue")
        var observedReason: ExpansionRefusalReason?
        var wasMainThread = false
        var ranSynchronously = false

        engine.onExpansionRefused = { reason in
            observedReason = reason
            wasMainThread = Thread.isMainThread
            ranSynchronously = false
            received.fulfill()
        }

        ranSynchronously = true
        DispatchQueue.global(qos: .userInitiated).async {
            engine.notifyExpansionRefused(.secureInputLive)
        }

        wait(for: [received], timeout: 2.0)
        XCTAssertEqual(observedReason, .secureInputLive)
        XCTAssertTrue(wasMainThread)
        XCTAssertFalse(ranSynchronously)
    }

    func testInjectOutcomeMapsPipelineFailuresAndSkipsPostedUnverified() {
        XCTAssertEqual(
            PermissionCoordinator.InjectOutcome.refused("target mismatch").expansionRefusalReason,
            .pipelineRefused
        )
        XCTAssertEqual(
            PermissionCoordinator.InjectOutcome.failedSilent.expansionRefusalReason,
            .pipelineFailedSilent
        )
        XCTAssertNil(PermissionCoordinator.InjectOutcome.succeeded.expansionRefusalReason)
        XCTAssertNil(PermissionCoordinator.InjectOutcome.degradedAXOnly.expansionRefusalReason)
        XCTAssertNil(PermissionCoordinator.InjectOutcome.postedUnverified.expansionRefusalReason)
    }

    func testHandlePipelineInjectOutcomeRoutesSuccessAndFailuresAndIgnoresPostedUnverified() {
        let engine = EventTapEngine()
        let snippet = SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello")

        var succeededCount = 0
        var refusedReasons: [ExpansionRefusalReason] = []
        let allReceived = expectation(description: "pipeline outcomes dispatched on main")
        allReceived.expectedFulfillmentCount = 4

        engine.onExpansionSucceeded = { delivered in
            XCTAssertEqual(delivered.id, snippet.id)
            succeededCount += 1
            allReceived.fulfill()
        }
        engine.onExpansionRefused = { reason in
            refusedReasons.append(reason)
            allReceived.fulfill()
        }

        engine.handlePipelineInjectOutcome(.succeeded, snippet: snippet)
        engine.handlePipelineInjectOutcome(.degradedAXOnly, snippet: snippet)
        engine.handlePipelineInjectOutcome(.postedUnverified, snippet: snippet)
        engine.handlePipelineInjectOutcome(.refused("target changed"), snippet: snippet)
        engine.handlePipelineInjectOutcome(.failedSilent, snippet: snippet)

        wait(for: [allReceived], timeout: 2.0)
        XCTAssertEqual(succeededCount, 2)
        XCTAssertEqual(refusedReasons, [.pipelineRefused, .pipelineFailedSilent])
    }

    // MARK: - Edge-triggered muted context transitions

    func testOnMutedContextChangedIsEdgeTriggeredAcrossAppSwitchesAndMuteListEdits() {
        let engine = EventTapEngine()
        let mutedBundle = "com.example.muted.\(UUID().uuidString)"
        let otherMutedBundle = "com.example.muted2.\(UUID().uuidString)"
        let activeBundle = "com.example.active.\(UUID().uuidString)"

        AppMuteStore.shared.mute(mutedBundle)
        AppMuteStore.shared.mute(otherMutedBundle)
        defer {
            AppMuteStore.shared.unmute(mutedBundle)
            AppMuteStore.shared.unmute(otherMutedBundle)
            AppMuteStore.shared.unmute(activeBundle)
        }

        // Start from a known unmuted context before attaching the observer.
        engine.updateFrontmostContext(bundleID: activeBundle, processID: 100)

        var transitions: [Bool] = []
        var allOnMain = true
        let switchedToMuted = expectation(description: "transition to muted")
        let switchedToActive = expectation(description: "transition to unmuted")
        let mutedInPlace = expectation(description: "muted via refreshMuteFlag")
        let unmutedInPlace = expectation(description: "unmuted via refreshMuteFlag")

        engine.onMutedContextChanged = { isMuted in
            allOnMain = allOnMain && Thread.isMainThread
            transitions.append(isMuted)
            switch transitions.count {
            case 1: switchedToMuted.fulfill()
            case 2: switchedToActive.fulfill()
            case 3: mutedInPlace.fulfill()
            case 4: unmutedInPlace.fulfill()
            default: break
            }
        }

        // Unmuted → unmuted: no transition.
        engine.updateFrontmostContext(bundleID: activeBundle, processID: 100)
        // Unmuted → muted: emits `true`.
        engine.updateFrontmostContext(bundleID: mutedBundle, processID: 101)
        // Muted → another muted app: effective state unchanged, must not re-emit.
        engine.updateFrontmostContext(bundleID: otherMutedBundle, processID: 102)
        // Muted → unmuted: emits `false`.
        engine.updateFrontmostContext(bundleID: activeBundle, processID: 100)

        wait(for: [switchedToMuted, switchedToActive], timeout: 2.0)

        // Mute the current app in place and refresh: emits `true`.
        AppMuteStore.shared.mute(activeBundle)
        engine.refreshMuteFlag()
        // Redundant refresh with unchanged state must not re-emit.
        engine.refreshMuteFlag()
        // Unmute the current app in place and refresh: emits `false`.
        AppMuteStore.shared.unmute(activeBundle)
        engine.refreshMuteFlag()

        wait(for: [mutedInPlace, unmutedInPlace], timeout: 2.0)
        XCTAssertTrue(allOnMain)
        XCTAssertEqual(transitions, [true, false, true, false])
    }

    // MARK: - TextInjectionPipeline.onUndoCompleted

    func testOnUndoCompletedReportsFalseWhenUndoIsRefused() throws {
        let harness = try InjectionHarness()
        harness.pipeline.recordUndoExpansion(
            .init(
                erasePlan: ErasePlan(text: "ab"),
                injectedText: "expanded",
                triggerText: "abc",
                bundleID: harness.frontmostBundleID
            ),
            target: .init(pid: InjectionHarness.hostPID, element: harness.field, range: nil)
        )
        let claimed = try XCTUnwrap(
            harness.pipeline.takeUndoAttempt(now: Date(), frontmostPID: InjectionHarness.hostPID)
        )
        let stale = TextInjectionPipeline.LastExpansion(
            erasePlan: claimed.record.erasePlan,
            injectedText: claimed.record.injectedText,
            triggerText: claimed.record.triggerText,
            bundleID: claimed.record.bundleID,
            timestamp: Date().addingTimeInterval(-(InjectTiming.undoWindowCeiling + 1))
        )
        let attempt = TextInjectionPipeline.UndoAttempt(
            record: stale,
            target: claimed.target,
            inputEvents: claimed.inputEvents,
            inputRevision: claimed.inputRevision,
            generation: claimed.generation
        )

        let refused = expectation(description: "onUndoCompleted(false) on refused undo")
        var observed: Bool?
        var wasMain = false
        harness.pipeline.onUndoCompleted = { succeeded in
            observed = succeeded
            wasMain = Thread.isMainThread
            refused.fulfill()
        }

        harness.pipeline.performUndo(attempt, heldBackspace: nil)

        wait(for: [refused], timeout: 2.0)
        XCTAssertEqual(observed, false)
        XCTAssertTrue(wasMain)
    }

    func testOnUndoCompletedReportsTrueWhenUndoSucceeds() throws {
        let harness = try InjectionHarness()
        let run = harness.typeExpansion(in: self, trigger: "`sig", lead: "", result: "Best regards")
        XCTAssertTrue(run.outcome?.isConfirmedSuccess == true, harness.timeline)

        let attempt = try XCTUnwrap(
            harness.pipeline.takeUndoAttempt(now: Date(), frontmostPID: InjectionHarness.hostPID)
        )
        let completed = expectation(description: "onUndoCompleted(true) on successful undo")
        var observed: Bool?
        var wasMain = false
        harness.pipeline.onUndoCompleted = { succeeded in
            observed = succeeded
            wasMain = Thread.isMainThread
            completed.fulfill()
        }

        harness.pipeline.performUndo(attempt, heldBackspace: nil)

        wait(for: [completed], timeout: 5.0)
        XCTAssertEqual(observed, true)
        XCTAssertTrue(wasMain)
    }
}
