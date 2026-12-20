import AppKit
@testable import DevTypeAppCore
@testable import ExpanderEngine
import XCTest

@MainActor
final class AIUndoTransactionalTests: XCTestCase {
    private var priorOutcome: PermissionCoordinator.InjectOutcome?

    // `ToastPanel` is process-wide: a toast shown less than `minimumVisibleBeforeReplacement` ago
    // makes the next one queue, and a queued toast announces only when it is presented.
    override func setUp() {
        super.setUp()
        ToastPanel.dismiss()
        AIUndoStore.clear()
        priorOutcome = PermissionCoordinator.shared.lastRecordedInjectOutcome
    }

    override func tearDown() {
        ToastPanel.dismiss()
        DevTypeAccessibility.announcementObserverForTesting = nil
        AIUndoStore.clear()
        if priorOutcome == nil {
            PermissionCoordinator.shared.clearLastInjectOutcome()
        }
        super.tearDown()
    }

    func testUndoTargetUnavailabilityValidatesPIDAndLifecycle() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let sourcePID = ownPID + 1_000
        let otherPID = ownPID + 2_000

        XCTAssertEqual(
            AppDelegate.undoTargetUnavailability(
                expectedSourcePID: sourcePID,
                targetAppPID: nil,
                targetTerminated: true,
                ownPID: ownPID
            ),
            .noSourceApp
        )
        XCTAssertEqual(
            AppDelegate.undoTargetUnavailability(
                expectedSourcePID: sourcePID,
                targetAppPID: ownPID,
                targetTerminated: false,
                ownPID: ownPID
            ),
            .ownProcess
        )
        XCTAssertEqual(
            AppDelegate.undoTargetUnavailability(
                expectedSourcePID: sourcePID,
                targetAppPID: sourcePID,
                targetTerminated: true,
                ownPID: ownPID
            ),
            .sourceTerminated
        )
        XCTAssertEqual(
            AppDelegate.undoTargetUnavailability(
                expectedSourcePID: sourcePID,
                targetAppPID: otherPID,
                targetTerminated: false,
                ownPID: ownPID
            ),
            .replacedByAnotherApp
        )
        XCTAssertNil(
            AppDelegate.undoTargetUnavailability(
                expectedSourcePID: sourcePID,
                targetAppPID: sourcePID,
                targetTerminated: false,
                ownPID: ownPID
            )
        )
    }

    func testPerformUndoLastAIVerifiesPIDPassesNonZeroErasePlanAndConsumesAfterConfirmedSuccess() {
        let loc = LocalizationManager.shared
        let sourcePID = ProcessInfo.processInfo.processIdentifier + 1_000
        let original = "Original draft paragraph."
        let transformed = "Polished AI rewrite!"
        AIUndoStore.stash(original, transformedText: transformed, sourcePID: sourcePID)

        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }

        let appDelegate = AppDelegate()
        var capturedOriginal: String?
        var capturedErasePlan: ErasePlan?
        var pendingCompletion: ((PermissionCoordinator.InjectOutcome) -> Void)?

        appDelegate.aiUndoDeliverer = { text, erasePlan, _, _, completion in
            capturedOriginal = text
            capturedErasePlan = erasePlan
            pendingCompletion = completion
        }

        appDelegate.performUndoLastAI(sourceApp: nil, targetAppPID: sourcePID, targetTerminated: false)

        // Before delivery completes, AIUndoStore is still intact and no restored toast appeared.
        XCTAssertEqual(capturedOriginal, original)
        XCTAssertEqual(capturedErasePlan, ErasePlan(text: transformed))
        XCTAssertEqual(capturedErasePlan?.utf16Count, transformed.utf16.count)
        XCTAssertEqual(capturedErasePlan?.backspaceCount, transformed.count)
        XCTAssertGreaterThan(capturedErasePlan?.utf16Count ?? 0, 0)
        XCTAssertTrue(AIUndoStore.hasUndo, "AIUndoStore must remain intact until delivery confirms success")
        XCTAssertFalse(
            announcements.contains(loc.s("ai.undo.restored")),
            "Restored toast must not appear before delivery completes"
        )

        // Confirmed delivery consumes AIUndoStore and shows ai.undo.restored.
        pendingCompletion?(.succeeded)
        XCTAssertFalse(AIUndoStore.hasUndo, "AIUndoStore must be consumed after confirmed delivery")
        XCTAssertTrue(
            announcements.contains(loc.s("ai.undo.restored")),
            "Restored toast must appear after confirmed delivery"
        )
    }

    func testPerformUndoLastAIRefusesPIDMismatchAndPreservesUndoStore() {
        let loc = LocalizationManager.shared
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let sourcePID = ownPID + 1_000
        let wrongPID = ownPID + 2_000
        AIUndoStore.stash("Original text", transformedText: "AI text", sourcePID: sourcePID)

        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }

        let appDelegate = AppDelegate()
        var deliverCalled = false
        appDelegate.aiUndoDeliverer = { _, _, _, _, _ in
            deliverCalled = true
        }

        appDelegate.performUndoLastAI(sourceApp: nil, targetAppPID: wrongPID, targetTerminated: false)

        XCTAssertFalse(deliverCalled, "Mismatched sourcePID must never invoke delivery")
        XCTAssertTrue(AIUndoStore.hasUndo, "AIUndoStore must remain intact after PID mismatch")
        XCTAssertFalse(
            announcements.contains(loc.s("ai.undo.restored")),
            "No restored toast may appear when target PID does not match"
        )
        XCTAssertTrue(
            announcements.contains(loc.s("voice.error.targetChanged")),
            "A PID mismatch must say the target changed"
        )
    }

    /// The reachable counterpart of the native ⌘Z retry in `AIUndoExternalAppTests`: production
    /// stashes always carry the AI output, so a retried undo runs the transactional delivery. The
    /// first attempt's refusal toast is still on screen when the retry confirms, so the restored
    /// toast queues behind it and must speak when it is presented.
    func testRetryAfterARefusedUndoDeliveryAnnouncesRestoredWhenItsToastIsPresented() {
        let loc = LocalizationManager.shared
        let sourcePID = ProcessInfo.processInfo.processIdentifier + 1_000
        AIUndoStore.stash("Original text", transformedText: "AI text", sourcePID: sourcePID)

        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }

        let appDelegate = AppDelegate()
        var outcome = PermissionCoordinator.InjectOutcome.refused("Erase precondition failed — text changed")
        var deliveries = 0
        appDelegate.aiUndoDeliverer = { _, _, _, _, completion in
            deliveries += 1
            completion(outcome)
        }

        appDelegate.performUndoLastAI(sourceApp: nil, targetAppPID: sourcePID, targetTerminated: false)
        XCTAssertTrue(AIUndoStore.hasUndo, "A refused delivery must keep the undo")
        XCTAssertFalse(announcements.contains(loc.s("ai.undo.restored")))

        outcome = .succeeded
        appDelegate.performUndoLastAI(sourceApp: nil, targetAppPID: sourcePID, targetTerminated: false)
        XCTAssertEqual(deliveries, 2)
        XCTAssertFalse(AIUndoStore.hasUndo, "A confirmed retry must consume the undo")

        let deadline = Date().addingTimeInterval(3)
        while !announcements.contains(loc.s("ai.undo.restored")), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(
            announcements.contains(loc.s("ai.undo.restored")),
            "The confirmed retry must announce the restore once its toast is presented"
        )
    }

    func testPerformUndoLastAIPreservesUndoStoreAndOmitsRestoredToastOnDeliveryFailure() {
        let loc = LocalizationManager.shared
        let sourcePID = ProcessInfo.processInfo.processIdentifier + 1_000

        for failureOutcome in [
            PermissionCoordinator.InjectOutcome.refused("Erase precondition failed — text changed"),
            PermissionCoordinator.InjectOutcome.failedSilent,
            PermissionCoordinator.InjectOutcome.postedUnverified
        ] {
            AIUndoStore.clear()
            AIUndoStore.stash("Original text", transformedText: "AI text", sourcePID: sourcePID)

            var announcements: [String] = []
            DevTypeAccessibility.announcementObserverForTesting = { message, _ in
                announcements.append(message)
            }

            let appDelegate = AppDelegate()
            appDelegate.aiUndoDeliverer = { _, _, _, _, completion in
                completion(failureOutcome)
            }

            appDelegate.performUndoLastAI(sourceApp: nil, targetAppPID: sourcePID, targetTerminated: false)

            XCTAssertTrue(
                AIUndoStore.hasUndo,
                "AIUndoStore must remain intact when delivery ends in \(failureOutcome)"
            )
            XCTAssertFalse(
                announcements.contains(loc.s("ai.undo.restored")),
                "No restored toast may appear when delivery ends in \(failureOutcome)"
            )
        }

        // Also when SourceAppDelivery reports the target unavailable asynchronously.
        AIUndoStore.clear()
        AIUndoStore.stash("Original text", transformedText: "AI text", sourcePID: sourcePID)
        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }
        let appDelegate = AppDelegate()
        appDelegate.aiUndoDeliverer = { _, _, _, onUnavailable, _ in
            onUnavailable(.focusNeverReturned)
        }
        appDelegate.performUndoLastAI(sourceApp: nil, targetAppPID: sourcePID, targetTerminated: false)

        XCTAssertTrue(AIUndoStore.hasUndo, "AIUndoStore must remain intact when target becomes unavailable")
        XCTAssertFalse(
            announcements.contains(loc.s("ai.undo.restored")),
            "No restored toast may appear when target becomes unavailable"
        )
    }

    func testAITransformFlowDirectLocalStashesTransformedTextForUndo() throws {
        AIPreferences.setOutputMode(.direct, for: .removeMarkdown)
        defer { AIPreferences.resetOutputMode(for: .removeMarkdown) }

        let input = "**bold heading**"
        AITransformFlow.run(
            input: input,
            kind: .removeMarkdown,
            sourceApp: nil,
            customInstructions: nil,
            forcePreview: false,
            replacing: SelectionReplacement(original: input),
            onInject: { _, _, _ in }
        )

        let snapshot = try XCTUnwrap(AIUndoStore.peekEntry())
        if case .externalApp(let original, let transformed, _) = snapshot.entry {
            XCTAssertEqual(original, input)
            XCTAssertEqual(transformed, "bold heading")
        } else {
            XCTFail("Expected .externalApp entry with transformedText from AITransformFlow")
        }
    }
}
