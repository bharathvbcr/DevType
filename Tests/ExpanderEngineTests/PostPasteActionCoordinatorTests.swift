import BenchmarkTestSupport
import XCTest
@testable import ExpanderEngine

final class PostPasteActionCoordinatorTests: XCTestCase {

    // MARK: - PasteboardBroker.classifyUnverifiedReason

    func testClassifyUnverifiedReasonDistinguishesAXUnreadableFromReadableMiss() {
        XCTAssertEqual(
            PasteboardBroker.classifyUnverifiedReason(lastDelivery: .unavailable, observedReadableMiss: false),
            .axUnreadable
        )
        XCTAssertEqual(
            PasteboardBroker.classifyUnverifiedReason(lastDelivery: .failed, observedReadableMiss: false),
            .axReadableMiss
        )
        XCTAssertEqual(
            PasteboardBroker.classifyUnverifiedReason(lastDelivery: .unavailable, observedReadableMiss: true),
            .axReadableMiss
        )
    }

    // MARK: - Helpers

    private final class ScheduledWorkQueue {
        struct Item {
            let delay: TimeInterval
            let work: () -> Void
        }

        private(set) var items: [Item] = []

        func schedule(_ delay: TimeInterval, _ work: @escaping () -> Void) {
            items.append(Item(delay: delay, work: work))
        }

        func runNext() {
            guard !items.isEmpty else { return }
            let next = items.removeFirst()
            next.work()
        }
    }

    private func makeReading(
        _ verification: DeliveryVerifier.TextDeliveryVerification,
        reason: DeliveryVerifier.UnavailableReason? = nil
    ) -> DeliveryVerifier.FocusedDeliveryReading {
        DeliveryVerifier.FocusedDeliveryReading(
            verification: verification,
            unavailableReason: reason,
            replacementElement: nil
        )
    }

    // MARK: - Confirmed delivery

    func testConfirmedDeliveryDispatchesCursorAndTrailingKeysImmediately() {
        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            schedule: queue.schedule
        )

        var events: [String] = []
        var terminalOutcome: PermissionCoordinator.InjectOutcome?

        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.apple.TextEdit",
            cursorOffset: 5,
            totalUTF16Length: 10,
            trailingKeys: ["enter"]
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { true },
            operationIsCurrent: { true },
            readDeferredDelivery: { self.makeReading(.unavailable, reason: .fieldUnreadable) },
            positionCursor: { shouldContinue, done in
                XCTAssertTrue(shouldContinue())
                events.append("cursor")
                done()
            },
            postTrailingKeys: { keys, shouldContinue in
                XCTAssertTrue(shouldContinue())
                events.append("keys:\(keys.joined(separator: ","))")
            },
            recordDeferredConfirmation: { _ in events.append("deferredConfirm") },
            logDeferredUnconfirmed: { _ in events.append("deferredUnconfirmed") },
            finish: { outcome in
                terminalOutcome = outcome
                events.append("finish")
            }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .delivered),
            request: request,
            hooks: hooks
        )

        XCTAssertTrue(queue.items.isEmpty, "Confirmed delivery must not wait for a settle timer")
        XCTAssertEqual(events, ["cursor", "keys:enter", "finish"])
        XCTAssertEqual(terminalOutcome, .succeeded)
    }

    // MARK: - AX-unreadable pastes (Chrome, Electron, Terminal)

    func testAXUnreadablePasteWaitsHostSettleDelayThenDispatchesCursorAndTrailingKeys() {
        let suiteName = "PostPasteCoordinatorTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let timing = InjectTimingStore(fileURL: nil, userDefaults: defaults)
        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: timing,
            schedule: queue.schedule,
            allowsActionsAfterUnverifiedPaste: { true }
        )

        var events: [String] = []
        var terminalOutcome: PermissionCoordinator.InjectOutcome?

        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.tinyspeck.slackmacgap",
            cursorOffset: 4,
            totalUTF16Length: 12,
            trailingKeys: ["tab", "enter"]
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { true },
            operationIsCurrent: { true },
            readDeferredDelivery: { self.makeReading(.unavailable, reason: .fieldUnreadable) },
            positionCursor: { _, done in
                events.append("cursor")
                done()
            },
            postTrailingKeys: { keys, _ in
                events.append("keys:\(keys.joined(separator: ","))")
            },
            recordDeferredConfirmation: { _ in events.append("deferredConfirm") },
            logDeferredUnconfirmed: { _ in events.append("deferredUnconfirmed") },
            finish: { outcome in
                terminalOutcome = outcome
                events.append("finish")
            }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axUnreadable),
            request: request,
            hooks: hooks
        )

        // Nothing fired yet; waiting on the Electron host settle delay.
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(
            queue.items[0].delay,
            InjectTiming.PostPasteHostClass.electron.defaultSettleDelay,
            accuracy: 1e-9
        )

        queue.runNext()

        XCTAssertEqual(events, ["cursor", "keys:tab,enter", "finish"])
        XCTAssertEqual(terminalOutcome, .postedUnverified)
        // Observation-only deferred re-verify is scheduled afterwards.
        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.items[0].delay, InjectTiming.pasteReverifyDelay, accuracy: 1e-9)
    }

    func testAXUnreadablePasteCancelsImmediatelyOnFocusChangeOrUserInputDuringSettle() {
        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            schedule: queue.schedule,
            allowsActionsAfterUnverifiedPaste: { true }
        )

        var canContinue = true
        var cursorDispatched = false
        var keysDispatched = false
        var terminalOutcome: PermissionCoordinator.InjectOutcome?

        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.google.Chrome",
            cursorOffset: 3,
            totalUTF16Length: 9,
            trailingKeys: ["enter"]
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { canContinue },
            operationIsCurrent: { canContinue },
            readDeferredDelivery: { self.makeReading(.unavailable, reason: .fieldUnreadable) },
            positionCursor: { _, done in
                cursorDispatched = true
                done()
            },
            postTrailingKeys: { _, _ in
                keysDispatched = true
            },
            recordDeferredConfirmation: { _ in },
            logDeferredUnconfirmed: { _ in },
            finish: { outcome in
                terminalOutcome = outcome
            }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axUnreadable),
            request: request,
            hooks: hooks
        )

        XCTAssertEqual(queue.items.count, 1)
        // Focus changed / user typed before settle elapsed.
        canContinue = false
        queue.runNext()

        XCTAssertFalse(cursorDispatched, "Cursor placement must cancel when canContinue drops")
        XCTAssertFalse(keysDispatched, "Trailing keys must never fire after focus change or user input")
        XCTAssertEqual(terminalOutcome, .postedUnverified)
    }

    func testAXUnreadablePasteSkipsTrailingKeysWhenFocusDropsDuringCursorPlacement() {
        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            schedule: queue.schedule,
            allowsActionsAfterUnverifiedPaste: { true }
        )

        var canContinue = true
        var cursorDispatched = false
        var keysDispatched = false

        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.apple.Terminal",
            cursorOffset: 2,
            totalUTF16Length: 8,
            trailingKeys: ["enter"]
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { canContinue },
            operationIsCurrent: { true },
            readDeferredDelivery: { self.makeReading(.unavailable, reason: .fieldUnreadable) },
            positionCursor: { _, done in
                cursorDispatched = true
                // Focus switches mid-arrow burst before trailing keys run.
                canContinue = false
                done()
            },
            postTrailingKeys: { _, _ in
                keysDispatched = true
            },
            recordDeferredConfirmation: { _ in },
            logDeferredUnconfirmed: { _ in },
            finish: { _ in }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axUnreadable),
            request: request,
            hooks: hooks
        )

        queue.runNext()

        XCTAssertTrue(cursorDispatched)
        XCTAssertFalse(keysDispatched, "Trailing keys must not fire if canContinue fails after cursor arrows")
    }

    // MARK: - AX-readable misses

    func testAXReadableMissDefersActionsAndExecutesOnlyWhenLateAXConfirmsDelivery() {
        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            schedule: queue.schedule
        )

        var events: [String] = []
        var terminalOutcome: PermissionCoordinator.InjectOutcome?

        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.apple.TextEdit",
            cursorOffset: 6,
            totalUTF16Length: 12,
            trailingKeys: ["enter"]
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { true },
            operationIsCurrent: { true },
            readDeferredDelivery: { self.makeReading(.delivered) },
            positionCursor: { _, done in
                events.append("cursor")
                done()
            },
            postTrailingKeys: { keys, _ in
                events.append("keys:\(keys.joined(separator: ","))")
            },
            recordDeferredConfirmation: { _ in events.append("deferredConfirm") },
            logDeferredUnconfirmed: { _ in events.append("deferredUnconfirmed") },
            finish: { outcome in
                terminalOutcome = outcome
                events.append("finish")
            }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axReadableMiss),
            request: request,
            hooks: hooks
        )

        // Held until pasteReverifyDelay — nothing fired prematurely.
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.items[0].delay, InjectTiming.pasteReverifyDelay, accuracy: 1e-9)

        queue.runNext()

        XCTAssertEqual(events, ["deferredConfirm", "cursor", "keys:enter", "finish"])
        XCTAssertEqual(terminalOutcome, .succeeded)
    }

    func testAXReadableMissSkipsCursorAndTrailingKeysWhenLateAXConfirmationFails() {
        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            schedule: queue.schedule
        )

        var cursorDispatched = false
        var keysDispatched = false
        var unconfirmedLogged = false
        var terminalOutcome: PermissionCoordinator.InjectOutcome?

        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.apple.Notes",
            cursorOffset: 3,
            totalUTF16Length: 10,
            trailingKeys: ["enter"]
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { true },
            operationIsCurrent: { true },
            readDeferredDelivery: { self.makeReading(.failed) },
            positionCursor: { _, done in
                cursorDispatched = true
                done()
            },
            postTrailingKeys: { _, _ in
                keysDispatched = true
            },
            recordDeferredConfirmation: { _ in XCTFail("Must not confirm failed delivery") },
            logDeferredUnconfirmed: { _ in unconfirmedLogged = true },
            finish: { outcome in
                terminalOutcome = outcome
            }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axReadableMiss),
            request: request,
            hooks: hooks
        )

        XCTAssertEqual(queue.items.count, 1)
        queue.runNext()

        XCTAssertFalse(cursorDispatched, "Must not move cursor when late AX confirmation fails")
        XCTAssertFalse(keysDispatched, "Must not fire Enter/Tab when late AX confirmation fails")
        XCTAssertTrue(unconfirmedLogged)
        XCTAssertEqual(terminalOutcome, .postedUnverified)
    }

    func testAXReadableMissSkipsActionsWhenCanContinueDropsBeforeLateAXConfirmation() {
        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            schedule: queue.schedule
        )

        var cursorDispatched = false
        var keysDispatched = false
        var confirmedRecorded = false
        var terminalOutcome: PermissionCoordinator.InjectOutcome?

        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.apple.TextEdit",
            cursorOffset: 2,
            totalUTF16Length: 8,
            trailingKeys: ["tab"]
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { false },
            operationIsCurrent: { true },
            readDeferredDelivery: { self.makeReading(.delivered) },
            positionCursor: { _, done in
                cursorDispatched = true
                done()
            },
            postTrailingKeys: { _, _ in
                keysDispatched = true
            },
            recordDeferredConfirmation: { _ in confirmedRecorded = true },
            logDeferredUnconfirmed: { _ in },
            finish: { outcome in
                terminalOutcome = outcome
            }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axReadableMiss),
            request: request,
            hooks: hooks
        )

        queue.runNext()

        XCTAssertTrue(confirmedRecorded, "Observation-only confirmation still records when operation is current")
        XCTAssertFalse(cursorDispatched)
        XCTAssertFalse(keysDispatched)
        XCTAssertEqual(terminalOutcome, .postedUnverified)
    }

    func testUnverifiedPasteWithoutActionsCompletesImmediatelyAndSchedulesObservationReverify() {
        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            schedule: queue.schedule
        )

        var terminalOutcome: PermissionCoordinator.InjectOutcome?
        var deferredConfirmed = false

        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.google.Chrome",
            cursorOffset: nil,
            totalUTF16Length: 10,
            trailingKeys: []
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { true },
            operationIsCurrent: { true },
            readDeferredDelivery: { self.makeReading(.delivered) },
            positionCursor: { _, done in XCTFail("No cursor requested"); done() },
            postTrailingKeys: { _, _ in XCTFail("No trailing keys requested") },
            recordDeferredConfirmation: { _ in deferredConfirmed = true },
            logDeferredUnconfirmed: { _ in },
            finish: { outcome in terminalOutcome = outcome }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axUnreadable),
            request: request,
            hooks: hooks
        )

        XCTAssertEqual(terminalOutcome, .postedUnverified)
        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.items[0].delay, InjectTiming.pasteReverifyDelay, accuracy: 1e-9)

        queue.runNext()
        XCTAssertTrue(deferredConfirmed)
    }

    func testAXUnreadablePastePostsNoCursorOrTrailingKeysUnlessOptedIn() {
        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            schedule: queue.schedule,
            allowsActionsAfterUnverifiedPaste: { false }
        )

        var terminalOutcome: PermissionCoordinator.InjectOutcome?
        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.google.Chrome",
            cursorOffset: 2,
            totalUTF16Length: 10,
            trailingKeys: ["enter"]
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { true },
            operationIsCurrent: { true },
            readDeferredDelivery: { self.makeReading(.unavailable, reason: .fieldUnreadable) },
            positionCursor: { _, done in XCTFail("no caret move after an unverifiable paste"); done() },
            postTrailingKeys: { _, _ in XCTFail("no Enter after an unverifiable paste") },
            recordDeferredConfirmation: { _ in },
            logDeferredUnconfirmed: { _ in },
            finish: { outcome in terminalOutcome = outcome }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axUnreadable),
            request: request,
            hooks: hooks
        )

        XCTAssertEqual(terminalOutcome, .postedUnverified)
        // Only the observation-only re-verify is scheduled; it posts nothing.
        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.items[0].delay, InjectTiming.pasteReverifyDelay, accuracy: 1e-9)
        queue.runNext()
    }

    // MARK: - PostPasteActionMode policy resolution & branching

    private func makeTempPolicyStore() throws -> (dir: URL, store: AppInjectionPolicyStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeCoordinatorPolicy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, AppInjectionPolicyStore(fileURL: dir.appendingPathComponent("injection-policies.json")))
    }

    func testDefaultModeIsDisabledAndPostsNothingAfterAnAXUnreadablePaste() throws {
        let (dir, policyStore) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            policyStore: policyStore,
            schedule: queue.schedule,
            legacyActionsAfterUnverifiedPasteOverride: { nil }
        )
        XCTAssertEqual(coordinator.effectivePostPasteActionMode(for: "com.google.Chrome"), .disabled)

        var terminalOutcome: PermissionCoordinator.InjectOutcome?
        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.google.Chrome",
            cursorOffset: 4,
            totalUTF16Length: 10,
            trailingKeys: ["enter"]
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { true },
            operationIsCurrent: { true },
            readDeferredDelivery: { self.makeReading(.unavailable, reason: .fieldUnreadable) },
            positionCursor: { _, done in XCTFail("No cursor placement without an opt-in"); done() },
            postTrailingKeys: { _, _ in XCTFail("No trailing keys without an opt-in") },
            recordDeferredConfirmation: { _ in },
            logDeferredUnconfirmed: { _ in },
            finish: { outcome in terminalOutcome = outcome }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axUnreadable),
            request: request,
            hooks: hooks
        )

        XCTAssertEqual(terminalOutcome, .postedUnverified)
        // Only the observation-only re-verify is scheduled; no settle wait precedes it.
        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.items[0].delay, InjectTiming.pasteReverifyDelay, accuracy: 1e-9)
        queue.runNext()
    }

    func testCursorOnlyRunsCursorPlacementAndBlocksTrailingKeysOnAXUnreadable() throws {
        let (dir, policyStore) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        policyStore.setGlobalPolicy(AppInjectionPolicy(backend: .auto, postPasteActions: .cursorOnly))

        let suiteName = "PostPasteCoordinatorDefaultCursorOnly.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let timing = InjectTimingStore(fileURL: nil, userDefaults: defaults)
        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: timing,
            policyStore: policyStore,
            schedule: queue.schedule,
            legacyActionsAfterUnverifiedPasteOverride: { nil }
        )

        var events: [String] = []
        var terminalOutcome: PermissionCoordinator.InjectOutcome?

        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.google.Chrome",
            cursorOffset: 4,
            totalUTF16Length: 10,
            trailingKeys: ["enter"]
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { true },
            operationIsCurrent: { true },
            readDeferredDelivery: { self.makeReading(.unavailable, reason: .fieldUnreadable) },
            positionCursor: { _, done in
                events.append("cursor")
                done()
            },
            postTrailingKeys: { _, _ in
                XCTFail("Trailing keys must remain blocked under .cursorOnly mode")
            },
            recordDeferredConfirmation: { _ in },
            logDeferredUnconfirmed: { _ in },
            finish: { outcome in
                terminalOutcome = outcome
                events.append("finish")
            }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axUnreadable),
            request: request,
            hooks: hooks
        )

        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(
            queue.items[0].delay,
            InjectTiming.PostPasteHostClass.chromium.defaultSettleDelay,
            accuracy: 1e-9
        )

        queue.runNext()

        XCTAssertEqual(events, ["cursor", "finish"])
        XCTAssertEqual(terminalOutcome, .postedUnverified)
        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.items[0].delay, InjectTiming.pasteReverifyDelay, accuracy: 1e-9)
    }

    func testCursorOnlySkipsSettleWaitWhenRequestHasOnlyTrailingKeys() throws {
        let (dir, policyStore) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        policyStore.setGlobalPolicy(AppInjectionPolicy(backend: .auto, postPasteActions: .cursorOnly))

        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            policyStore: policyStore,
            schedule: queue.schedule,
            legacyActionsAfterUnverifiedPasteOverride: { nil }
        )

        var terminalOutcome: PermissionCoordinator.InjectOutcome?
        let request = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.tinyspeck.slackmacgap",
            cursorOffset: nil,
            totalUTF16Length: 10,
            trailingKeys: ["enter"]
        )
        let hooks = PostPasteActionCoordinator.Hooks(
            canContinue: { true },
            operationIsCurrent: { true },
            readDeferredDelivery: { self.makeReading(.unavailable, reason: .fieldUnreadable) },
            positionCursor: { _, done in XCTFail("No cursor placement requested"); done() },
            postTrailingKeys: { _, _ in XCTFail("Trailing keys must not run under .cursorOnly") },
            recordDeferredConfirmation: { _ in },
            logDeferredUnconfirmed: { _ in },
            finish: { outcome in terminalOutcome = outcome }
        )

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axUnreadable),
            request: request,
            hooks: hooks
        )

        XCTAssertEqual(terminalOutcome, .postedUnverified)
        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.items[0].delay, InjectTiming.pasteReverifyDelay, accuracy: 1e-9)
    }

    func testPerAppCursorAndTrailingKeysAndDisabledModesWithCustomSettleDelay() throws {
        let (dir, policyStore) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        policyStore.setPolicy(
            AppInjectionPolicy(backend: .auto, postPasteActions: .cursorAndTrailingKeys),
            for: "com.microsoft.VSCode"
        )
        policyStore.setPolicy(
            AppInjectionPolicy(backend: .auto, postPasteActions: .disabled),
            for: "com.example.TradingApp"
        )

        let suiteName = "PostPasteCoordinatorPerAppModes.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let timing = InjectTimingStore(fileURL: nil, userDefaults: defaults)
        timing.setPostPasteSettleProfile(0.24, forBundleID: "com.microsoft.VSCode")

        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: timing,
            policyStore: policyStore,
            schedule: queue.schedule,
            legacyActionsAfterUnverifiedPasteOverride: { nil }
        )

        // 1. VS Code (.cursorAndTrailingKeys + 240 ms custom settle): runs both after 0.24 s.
        var vscodeEvents: [String] = []
        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axUnreadable),
            request: PostPasteActionCoordinator.ActionRequest(
                bundleID: "com.microsoft.VSCode",
                cursorOffset: 3,
                totalUTF16Length: 9,
                trailingKeys: ["tab", "enter"]
            ),
            hooks: PostPasteActionCoordinator.Hooks(
                canContinue: { true },
                operationIsCurrent: { true },
                readDeferredDelivery: { self.makeReading(.unavailable, reason: .fieldUnreadable) },
                positionCursor: { _, done in
                    vscodeEvents.append("cursor")
                    done()
                },
                postTrailingKeys: { keys, _ in
                    vscodeEvents.append("keys:\(keys.joined(separator: ","))")
                },
                recordDeferredConfirmation: { _ in },
                logDeferredUnconfirmed: { _ in },
                finish: { _ in vscodeEvents.append("finish") }
            )
        )

        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.items[0].delay, 0.24, accuracy: 1e-9)
        queue.runNext()
        XCTAssertEqual(vscodeEvents, ["cursor", "keys:tab,enter", "finish"])
        // Drain observation re-verify.
        queue.runNext()

        // 2. TradingApp (.disabled): suppresses both cursor and trailing keys immediately.
        var tradingOutcome: PermissionCoordinator.InjectOutcome?
        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axUnreadable),
            request: PostPasteActionCoordinator.ActionRequest(
                bundleID: "com.example.TradingApp",
                cursorOffset: 2,
                totalUTF16Length: 8,
                trailingKeys: ["enter"]
            ),
            hooks: PostPasteActionCoordinator.Hooks(
                canContinue: { true },
                operationIsCurrent: { true },
                readDeferredDelivery: { self.makeReading(.unavailable, reason: .fieldUnreadable) },
                positionCursor: { _, done in XCTFail("Disabled mode must not move cursor"); done() },
                postTrailingKeys: { _, _ in XCTFail("Disabled mode must not send trailing keys") },
                recordDeferredConfirmation: { _ in },
                logDeferredUnconfirmed: { _ in },
                finish: { outcome in tradingOutcome = outcome }
            )
        )

        XCTAssertEqual(tradingOutcome, .postedUnverified)
        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.items[0].delay, InjectTiming.pasteReverifyDelay, accuracy: 1e-9)
    }

    func testLegacyDefaultsOverrideTakesPrecedenceOverPolicyStore() throws {
        let (dir, policyStore) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        policyStore.setPolicy(
            AppInjectionPolicy(backend: .auto, postPasteActions: .disabled),
            for: "com.google.Chrome"
        )

        let forcedOn = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            policyStore: policyStore,
            schedule: { _, work in work() },
            legacyActionsAfterUnverifiedPasteOverride: { true }
        )
        XCTAssertEqual(forcedOn.effectivePostPasteActionMode(for: "com.google.Chrome"), .cursorAndTrailingKeys)

        policyStore.setPolicy(
            AppInjectionPolicy(backend: .auto, postPasteActions: .cursorAndTrailingKeys),
            for: "com.apple.Terminal"
        )
        let forcedOff = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            policyStore: policyStore,
            schedule: { _, work in work() },
            legacyActionsAfterUnverifiedPasteOverride: { false }
        )
        XCTAssertEqual(forcedOff.effectivePostPasteActionMode(for: "com.apple.Terminal"), .disabled)
    }

    func testAXReadableMissRemainsGatedOnDeferredConfirmationRegardlessOfPolicyMode() throws {
        let (dir, policyStore) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        policyStore.setPolicy(
            AppInjectionPolicy(backend: .auto, postPasteActions: .cursorAndTrailingKeys),
            for: "com.apple.Notes"
        )

        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: InjectTimingStore(),
            policyStore: policyStore,
            schedule: queue.schedule,
            legacyActionsAfterUnverifiedPasteOverride: { nil }
        )

        var cursorDispatched = false
        var keysDispatched = false
        var terminalOutcome: PermissionCoordinator.InjectOutcome?

        coordinator.handlePostedPaste(
            report: PasteboardBroker.PasteDeliveryReport(result: .unavailable, unverifiedReason: .axReadableMiss),
            request: PostPasteActionCoordinator.ActionRequest(
                bundleID: "com.apple.Notes",
                cursorOffset: 2,
                totalUTF16Length: 10,
                trailingKeys: ["enter"]
            ),
            hooks: PostPasteActionCoordinator.Hooks(
                canContinue: { true },
                operationIsCurrent: { true },
                readDeferredDelivery: { self.makeReading(.failed) },
                positionCursor: { _, done in
                    cursorDispatched = true
                    done()
                },
                postTrailingKeys: { _, _ in
                    keysDispatched = true
                },
                recordDeferredConfirmation: { _ in XCTFail("Must not confirm failed delivery") },
                logDeferredUnconfirmed: { _ in },
                finish: { outcome in terminalOutcome = outcome }
            )
        )

        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.items[0].delay, InjectTiming.pasteReverifyDelay, accuracy: 1e-9)
        queue.runNext()

        XCTAssertFalse(cursorDispatched)
        XCTAssertFalse(keysDispatched)
        XCTAssertEqual(terminalOutcome, .postedUnverified)
    }

    // MARK: - Release benchmark

    func testCoordinatorDispatch1000Benchmark() throws {
        try BenchmarkGate.requireBenchMode()
        let (dir, policyStore) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        policyStore.setGlobalPolicy(AppInjectionPolicy(backend: .auto, postPasteActions: .cursorAndTrailingKeys))

        let suiteName = "PostPasteCoordinatorBench.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let timing = InjectTimingStore(fileURL: nil, userDefaults: defaults)
        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: timing,
            policyStore: policyStore,
            schedule: queue.schedule,
            legacyActionsAfterUnverifiedPasteOverride: { nil }
        )

        let deliveredReport = PasteboardBroker.PasteDeliveryReport(result: .delivered)
        let unreadableReport = PasteboardBroker.PasteDeliveryReport(
            result: .unavailable,
            unverifiedReason: .axUnreadable
        )
        let readableMissReport = PasteboardBroker.PasteDeliveryReport(
            result: .unavailable,
            unverifiedReason: .axReadableMiss
        )

        let deliveredRequest = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.apple.TextEdit",
            cursorOffset: 5,
            totalUTF16Length: 10,
            trailingKeys: ["enter"]
        )
        let unreadableRequest = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.tinyspeck.slackmacgap",
            cursorOffset: 4,
            totalUTF16Length: 12,
            trailingKeys: ["tab", "enter"]
        )
        let readableMissRequest = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.apple.Notes",
            cursorOffset: 3,
            totalUTF16Length: 10,
            trailingKeys: ["enter"]
        )

        BenchmarkGate.assertWithin(
            "PostPasteActionCoordinator dispatch x1000",
            metricID: "post_paste.coordinator_dispatch_1000",
            suite: "PostPasteActionCoordinatorTests",
            ceilingMs: 50,
            warmup: 1,
            runs: 5
        ) {
            var completed = 0
            let deliveredHooks = PostPasteActionCoordinator.Hooks(
                canContinue: { true },
                operationIsCurrent: { true },
                readDeferredDelivery: { self.makeReading(.unavailable, reason: .fieldUnreadable) },
                positionCursor: { _, done in done() },
                postTrailingKeys: { _, _ in },
                recordDeferredConfirmation: { _ in },
                logDeferredUnconfirmed: { _ in },
                finish: { _ in completed += 1 }
            )
            let lateConfirmHooks = PostPasteActionCoordinator.Hooks(
                canContinue: { true },
                operationIsCurrent: { true },
                readDeferredDelivery: { self.makeReading(.delivered) },
                positionCursor: { _, done in done() },
                postTrailingKeys: { _, _ in },
                recordDeferredConfirmation: { _ in },
                logDeferredUnconfirmed: { _ in },
                finish: { _ in completed += 1 }
            )

            for index in 0..<1_000 {
                switch index % 3 {
                case 0:
                    coordinator.handlePostedPaste(
                        report: deliveredReport,
                        request: deliveredRequest,
                        hooks: deliveredHooks
                    )
                case 1:
                    coordinator.handlePostedPaste(
                        report: unreadableReport,
                        request: unreadableRequest,
                        hooks: deliveredHooks
                    )
                default:
                    coordinator.handlePostedPaste(
                        report: readableMissReport,
                        request: readableMissRequest,
                        hooks: lateConfirmHooks
                    )
                }
                while !queue.items.isEmpty {
                    queue.runNext()
                }
            }
            XCTAssertEqual(completed, 1_000)
            XCTAssertTrue(queue.items.isEmpty)
        }
    }
}
