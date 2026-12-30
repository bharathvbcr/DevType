import Carbon.HIToolbox
import XCTest
@testable import ExpanderEngine

/// Deterministic end-to-end tests for delivery-budgeted type-ahead deadlines and atomic replay
/// handoff across `TypeAheadBuffer`, `EventTapEngine`, `TextInjectionPipeline`,
/// `PasteboardBroker.decidePasteHold`, and `PostPasteActionCoordinator`.
final class TypeAheadDeliveryBudgetTests: TapEventTestCase {

    private var clock = Date(timeIntervalSinceReferenceDate: 900_000_000)
    private var claimed: (operation: InjectCompletionGuard, revision: UInt64)!

    override func setUp() {
        super.setUp()
        engine.now = { [weak self] in self?.clock ?? Date() }
        setFrontmost(pid: 735, bundleID: "com.google.Chrome")
        XCTAssertTrue(engine.tryBeginExpansion())
        claimed = pipeline.claimOperationForTesting()
    }

    override func tearDown() {
        abandonExpansion()
        pipeline.cancelCurrentInjection()
        claimed = nil
        super.tearDown()
    }

    private var stillCurrent: Bool {
        pipeline.operationIsCurrentForTesting(claimed.operation, revision: claimed.revision)
    }

    /// Continuous typing at 50 ms intervals across a simulated 0.413 s AX-opaque unverified paste
    /// hold completes without bumping `inputRevision`, charging `deliveryInputUnits`, or entering
    /// `finishAbandonedPaste`.
    func testContinuousTypingAcrossDefaultUnverifiedPasteHoldDoesNotBumpRevision() {
        var replayed: [String] = []
        engine.typeAheadReplayPoster = { replayed.append($0) }

        // Delivery commits after a short pre-dispatch AX gate (10 ms) for a 4-char trigger.
        clock = clock.addingTimeInterval(0.010)
        let budget = TextInjectionPipeline.expectedPasteDeliveryBudget(
            backspaceCount: 4,
            holdTimeout: InjectTiming.pasteDeliveryHoldTimeout,
            postPasteSettleDelay: InjectTiming.PostPasteHostClass.chromium.defaultSettleDelay
        )
        engine.extendTypeAheadDeadline(forDeliveryBudget: budget)

        // Simulate the 0.413 s unverified paste path:
        // eraseSettle (0.018) + prePasteSettleDelay (0.015) + 2 * cmdVModifierGap (0.030) = 0.063 s
        // followed by PasteboardBroker's 0.05 s hold-loop ticks up to 0.35 s.
        let preHoldDelay = 4.0 * InjectTiming.backspacePerKeyDelay
            + InjectTiming.backspaceTrailingDelay
            + InjectTiming.prePasteSettleDelay
            + 2 * InjectTiming.cmdVModifierGap
        let holdStart = clock.addingTimeInterval(preHoldDelay)

        let typed = Array("abcdefgh") // 8 keys * 50 ms = 0.400 s across the 0.413 s hold
        var typedIndex = 0
        var elapsed: TimeInterval = 0

        // Drive continuous 50 ms typing alongside PasteboardBroker's hold-loop decisions.
        while true {
            clock = clock.addingTimeInterval(InjectTiming.pasteDeliverySettleDelay)
            if typedIndex < typed.count {
                XCTAssertNil(
                    key(String(typed[typedIndex])),
                    "key \(typedIndex) at +\(String(format: "%.3f", clock.timeIntervalSince(holdStart) + preHoldDelay))s must stay swallowed"
                )
                typedIndex += 1
            }
            if clock >= holdStart {
                elapsed = clock.timeIntervalSince(holdStart)
                let decision = PasteboardBroker.decidePasteHold(
                    delivery: .unavailable,
                    elapsed: elapsed,
                    holdTimeout: InjectTiming.pasteDeliveryHoldTimeout
                )
                if decision == .giveUpUnverified {
                    break
                }
            }
        }

        XCTAssertTrue(stillCurrent, "continuous typing across a 0.413 s paste hold must not bump inputRevision")
        XCTAssertEqual(pipeline.deliveryInputUnitsForTesting, 0)
        XCTAssertTrue(replayed.isEmpty, "held keys must wait until endExpansion()")

        engine.endExpansion()
        XCTAssertEqual(replayed.joined(), String(typed.prefix(typedIndex)))
        XCTAssertEqual(ring, String(typed.prefix(typedIndex)))
    }

    /// In an AX-opaque app, a snippet with `{{cursor}}` and trailing `%key:` runs
    /// `PostPasteActionCoordinator` actions and records `LastExpansion` for Backspace Undo while
    /// the user types continuously past 0.35 s.
    func testAXOpaquePostPasteActionsAndUndoSucceedDuringContinuousTyping() {
        var replayed: [String] = []
        engine.typeAheadReplayPoster = { replayed.append($0) }

        let timing = InjectTimingStore()
        let postPasteSettle = timing.postPasteSettleDelay(bundleID: "com.google.Chrome")
        let budget = TextInjectionPipeline.expectedPasteDeliveryBudget(
            backspaceCount: 4,
            holdTimeout: InjectTiming.pasteDeliveryHoldTimeout,
            postPasteSettleDelay: postPasteSettle,
            cursorArrowCount: 5
        )
        engine.extendTypeAheadDeadline(forDeliveryBudget: budget)

        // Advance past the old 0.35 s fixed deadline while typing continuously.
        for (idx, char) in "hello".enumerated() {
            clock = clock.addingTimeInterval(0.085) // 5 * 0.085 = 0.425 s > 0.35 s
            XCTAssertNil(key(String(char)), "key \(idx) must remain swallowed past 0.35 s")
        }
        XCTAssertTrue(stillCurrent, "stillOurs() must remain true when finishPasteDelivery runs")

        var scheduledWork: [(TimeInterval, () -> Void)] = []
        let coordinator = PostPasteActionCoordinator(
            timing: timing,
            schedule: { delay, work in scheduledWork.append((delay, work)) },
            allowsActionsAfterUnverifiedPaste: { true }
        )

        var cursorPositioned = false
        var postedTrailingKeys: [String] = []
        var finishedOutcome: PermissionCoordinator.InjectOutcome?

        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.google.Chrome",
            cursorOffset: 3,
            totalUTF16Length: 8,
            trailingKeys: ["tab"]
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { [weak self] in self?.stillCurrent ?? false },
            operationIsCurrent: { [weak self] in self?.stillCurrent ?? false },
            readDeferredDelivery: {
                .init(
                    verification: .unavailable,
                    unavailableReason: .fieldUnreadable,
                    replacementElement: nil
                )
            },
            positionCursor: { shouldContinue, done in
                XCTAssertTrue(shouldContinue())
                cursorPositioned = true
                done()
            },
            postTrailingKeys: { keys, shouldContinue in
                XCTAssertTrue(shouldContinue())
                postedTrailingKeys = keys
            },
            recordDeferredConfirmation: { _ in },
            logDeferredUnconfirmed: { _ in },
            finish: { [weak self] outcome in
                finishedOutcome = outcome
                guard let self else { return }
                // Record LastExpansion for Backspace Undo (plain/cursor-only undo record).
                let record = TextInjectionPipeline.LastExpansion(
                    erasePlan: ErasePlan(text: "`sig"),
                    injectedText: "Sincerely",
                    triggerText: "`sig",
                    bundleID: "com.google.Chrome",
                    timestamp: self.clock,
                    cursorOffset: 3
                )
                let target = PasteboardBroker.PasteTarget(
                    pid: 735,
                    element: nil,
                    range: nil
                )
                self.pipeline.recordUndoExpansion(record, target: target)
            }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axUnreadable),
            request: request,
            hooks: hooks
        )
        XCTAssertEqual(scheduledWork.count, 1)
        clock = clock.addingTimeInterval(scheduledWork[0].0)
        // One more keystroke during the post-paste settle must also stay swallowed.
        XCTAssertNil(key("!"))
        scheduledWork[0].1()

        XCTAssertTrue(cursorPositioned, "PostPasteActionCoordinator must place the cursor")
        XCTAssertEqual(postedTrailingKeys, ["tab"], "PostPasteActionCoordinator must post trailing %key: macros")
        XCTAssertEqual(finishedOutcome, .postedUnverified)
        XCTAssertEqual(pipeline.lastExpansion?.injectedText, "Sincerely")

        engine.endExpansion()
        XCTAssertEqual(replayed.joined(), "hello!")
    }

    /// A learned per-app `holdTimeout` up to `InjectTiming.pasteDeliveryHoldTimeoutCeiling` (1.20 s)
    /// extends the type-ahead deadline within `maxExtendedHoldWindow` (1.60 s) and still surrenders
    /// if delivery stalls past the ceiling.
    func testLearnedHoldTimeoutExtendsWithinCeilingAndSurrendersIfStalledPastCeiling() {
        var replayed: [String] = []
        engine.typeAheadReplayPoster = { replayed.append($0) }

        let timing = InjectTimingStore()
        for _ in 0..<5 {
            timing.recordDeliveryLatency(0.60, bundleID: "com.slow.ElectronApp")
        }
        let learnedHold = timing.holdTimeout(bundleID: "com.slow.ElectronApp")
        XCTAssertEqual(learnedHold, InjectTiming.pasteDeliveryHoldTimeoutCeiling, accuracy: 0.0_001)

        let budget = TextInjectionPipeline.expectedPasteDeliveryBudget(
            backspaceCount: 4,
            holdTimeout: learnedHold,
            postPasteSettleDelay: timing.postPasteSettleDelay(bundleID: "com.slow.ElectronApp")
        )
        engine.extendTypeAheadDeadline(forDeliveryBudget: budget)

        // At 1.25 s (well past 0.35 s, inside the learned hold), typing is still swallowed.
        clock = clock.addingTimeInterval(1.25)
        XCTAssertNil(key("a"))
        XCTAssertTrue(stillCurrent)

        // If delivery stalls past the hard 1.60 s ceiling, typing flushes and surrenders.
        clock = clock.addingTimeInterval(0.40) // total 1.65 s > 1.60 s
        let passedThrough = key("b") != nil
        XCTAssertTrue(passedThrough, "stalled delivery past maxExtendedHoldWindow must surrender")
        XCTAssertEqual(replayed, ["a"])
        XCTAssertFalse(stillCurrent)
    }

    /// A real printable keystroke arriving while `replayTypeAhead` is posting buffered characters
    /// is queued and replayed in strict FIFO order after the initial batch, seeding `ringBuffer`
    /// cleanly for back-to-back triggers without hitting `discardStateForBypassedInput`.
    func testPrintableKeystrokeDuringReplayIsQueuedAndReplayedInStrictFIFOOrder() {
        var posted: [String] = []
        var injectedMidReplay = false
        type("`s")

        engine.typeAheadReplayPoster = { [weak self] character in
            posted.append(character)
            if !injectedMidReplay {
                injectedMidReplay = true
                // Real keystroke arrives while "`" is being posted.
                XCTAssertNil(self?.key("l"), "key arriving during atomic replay must be swallowed, not overtake")
            }
        }

        engine.endExpansion()

        XCTAssertEqual(posted, ["`", "s", "l"], "concurrent keystroke must land strictly after initial batch")
        XCTAssertEqual(ring, "`sl", "ringBuffer must reflect the full drained FIFO replay text")

        // Typing "m" now completes the back-to-back "`slm" trigger.
        key("m")
        XCTAssertTrue(hasHold, "back-to-back trigger after atomic replay must still match")
    }

    /// Focus change, mouse click, Escape, Backspace, Return, Tab, and capacity overflow during an
    /// extended hold still flush and surrender immediately.
    func testNonDeadlineSurrenderRulesFlushImmediatelyDuringExtendedHold() {
        let cases: [(String, () -> Void)] = [
            ("focusChange", {
                self.setFrontmost(pid: 999, bundleID: "com.apple.Notes")
                _ = self.key("y")
            }),
            ("mouseClick", { self.click() }),
            ("escape", { _ = self.key("", keyCode: Int64(kVK_Escape)) }),
            ("backspace", { _ = self.key("\u{7F}", keyCode: Int64(kVK_Delete)) }),
            ("return", { _ = self.key("\r", keyCode: Int64(kVK_Return)) }),
            ("tab", { _ = self.key("\t", keyCode: Int64(kVK_Tab)) })
        ]

        for (label, cause) in cases {
            abandonExpansion()
            setFrontmost(pid: 735, bundleID: "com.google.Chrome")
            XCTAssertTrue(engine.tryBeginExpansion(), label)
            claimed = pipeline.claimOperationForTesting()
            engine.extendTypeAheadDeadline(forDeliveryBudget: 1.0)

            clock = clock.addingTimeInterval(0.45) // inside extended window, past 0.35 s default
            XCTAssertNil(key("x"), label)
            XCTAssertTrue(stillCurrent, label)

            cause()
            XCTAssertFalse(stillCurrent, "\(label) must surrender immediately during extended hold")
        }

        // Capacity overflow during extended hold also flushes immediately.
        abandonExpansion()
        setFrontmost(pid: 735, bundleID: "com.google.Chrome")
        XCTAssertTrue(engine.tryBeginExpansion())
        engine.lock.lock()
        engine._typeAhead = TypeAheadBuffer(capacity: 2, holdWindow: TypeAheadBuffer.defaultDeadline)
        engine._typeAhead.beginExpansion(focusPID: 735, now: clock)
        engine.lock.unlock()
        claimed = pipeline.claimOperationForTesting()
        engine.extendTypeAheadDeadline(forDeliveryBudget: 1.0)

        clock = clock.addingTimeInterval(0.45)
        XCTAssertNil(key("a"))
        XCTAssertNil(key("b"))
        let overflowPassedThrough = key("c") != nil
        XCTAssertTrue(overflowPassedThrough)
        XCTAssertFalse(stillCurrent)
    }

    /// Pure delivery budget formula accounts for erase pacing, keystroke pacing, hold timeout,
    /// post-paste settle, and cursor arrows.
    func testDeliveryBudgetFormulaCoversAllDeliveryComponents() {
        let defaultBudget = TextInjectionPipeline.expectedPasteDeliveryBudget(
            backspaceCount: 4,
            holdTimeout: InjectTiming.pasteDeliveryHoldTimeout,
            postPasteSettleDelay: 0.05
        )
        // 0.018 (erase) + 0.015 (prePaste) + 0.030 (2*cmdV) + 0.350 (hold) + 0.050 (poll) + 0.050 (postPaste) = 0.513
        XCTAssertEqual(defaultBudget, 0.513, accuracy: 0.0_001)

        let pacedBudget = TextInjectionPipeline.expectedPasteDeliveryBudget(
            backspaceCount: 4,
            backspaceDelayMs: 25,
            holdTimeout: InjectTiming.pasteDeliveryHoldTimeout,
            postPasteSettleDelay: 0.05,
            cursorArrowCount: 10,
            pacedKeystrokeCount: 30,
            keystrokeDelayMs: 30
        )
        // erase: 4 * 0.025 + 0.010 = 0.110
        // paced: 30 * 0.030 = 0.900 (> paste 0.495)
        // arrows: 0.040 + 10 * 0.0015 + 0.005 = 0.060
        XCTAssertEqual(pacedBudget, 1.070, accuracy: 0.0_001)
    }
}
