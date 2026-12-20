import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AIUndoExternalAppTests: XCTestCase {
    private let ownPID: pid_t = 100
    private let sourcePID: pid_t = 4_242
    private let otherAppPID: pid_t = 9_999

    // A toast shown less than `ToastPanel.minimumVisibleBeforeReplacement` ago makes the next
    // one queue, and a queued toast announces only when it is presented. `ToastPanel` is
    // process-wide, so each test starts and ends with nothing on screen.
    override func setUp() {
        super.setUp()
        ToastPanel.dismiss()
        AIUndoStore.clear()
        PermissionCoordinator.shared.clearLastInjectOutcome()
    }

    override func tearDown() {
        ToastPanel.dismiss()
        AIUndoStore.clear()
        DevTypeAccessibility.announcementObserverForTesting = nil
        PermissionCoordinator.shared.clearLastInjectOutcome()
        super.tearDown()
    }

    /// Spins the main run loop until `condition` holds or `timeout` passes. A toast queued behind
    /// one still on screen is presented (and announced) from a main-queue timer.
    private func pumpMainRunLoop(timeout: TimeInterval = 3, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testPerformUndoLastAIRefusesWhenSourcePIDIsMissingAndPreservesStore() {
        let appDelegate = AppDelegate()
        var postCmdZCalls = 0
        appDelegate.externalAIUndoEnvironment = AppDelegate.ExternalAIUndoEnvironment(
            ownPID: { self.ownPID },
            resolveTarget: { _, pid, _ in
                (nil, AppDelegate.ResolvedExternalUndoTarget(pid: pid, isTerminated: false))
            },
            performSourceDelivery: { _, _, _, operation in
                operation { true }
            },
            canPostEvents: { true },
            isSecureInputActive: { false },
            postCmdZ: { _, completion in
                postCmdZCalls += 1
                completion(true)
            }
        )

        AIUndoStore.stash("Original text without pid", sourcePID: nil)
        appDelegate.performUndoLastAI(sourceApp: nil)

        XCTAssertEqual(postCmdZCalls, 0, "Missing sourcePID must never post Cmd+Z")
        XCTAssertTrue(AIUndoStore.hasUndo, "Refused undo must preserve AIUndoStore entry")
    }

    func testPerformUndoLastAIRefusesWhenTargetAppIsTerminatedAndPreservesStore() {
        let appDelegate = AppDelegate()
        var postCmdZCalls = 0
        appDelegate.externalAIUndoEnvironment = AppDelegate.ExternalAIUndoEnvironment(
            ownPID: { self.ownPID },
            resolveTarget: { _, _, _ in
                (nil, AppDelegate.ResolvedExternalUndoTarget(pid: self.sourcePID, isTerminated: true))
            },
            performSourceDelivery: { _, _, _, operation in
                operation { true }
            },
            canPostEvents: { true },
            isSecureInputActive: { false },
            postCmdZ: { _, completion in
                postCmdZCalls += 1
                completion(true)
            }
        )

        AIUndoStore.stash("Original text", sourcePID: sourcePID)
        appDelegate.performUndoLastAI(sourceApp: nil)

        XCTAssertEqual(postCmdZCalls, 0, "Terminated source app must never receive Cmd+Z")
        XCTAssertTrue(AIUndoStore.hasUndo, "Refused undo must preserve AIUndoStore entry")
    }

    func testPerformUndoLastAIRefusesWhenSourcePIDDoesNotMatchTargetAppAndPreservesStore() {
        let loc = LocalizationManager.shared
        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }

        let appDelegate = AppDelegate()
        var deliveryCalls = 0
        var postCmdZCalls = 0
        appDelegate.externalAIUndoEnvironment = AppDelegate.ExternalAIUndoEnvironment(
            ownPID: { self.ownPID },
            resolveTarget: { _, _, _ in
                (nil, AppDelegate.ResolvedExternalUndoTarget(pid: self.otherAppPID, isTerminated: false))
            },
            performSourceDelivery: { _, _, _, operation in
                deliveryCalls += 1
                operation { true }
            },
            canPostEvents: { true },
            isSecureInputActive: { false },
            postCmdZ: { _, completion in
                postCmdZCalls += 1
                completion(true)
            }
        )

        AIUndoStore.stash("Original text", sourcePID: sourcePID)
        appDelegate.performUndoLastAI(sourceApp: nil)

        XCTAssertEqual(deliveryCalls, 0, "Mismatched PID must refuse before activating target")
        XCTAssertEqual(postCmdZCalls, 0, "Mismatched PID must never post Cmd+Z")
        XCTAssertTrue(AIUndoStore.hasUndo, "Mismatched PID must keep AIUndoStore.hasUndo == true")
        XCTAssertFalse(announcements.contains(loc.s("ai.undo.restored")))
        XCTAssertTrue(announcements.contains(loc.s("voice.error.targetChanged")))
    }

    func testPerformUndoLastAIRefusesWhenSecureInputOrPostEventsBlocked() {
        let appDelegate = AppDelegate()
        var postCmdZCalls = 0
        var secureInput = true
        var canPost = true
        appDelegate.externalAIUndoEnvironment = AppDelegate.ExternalAIUndoEnvironment(
            ownPID: { self.ownPID },
            resolveTarget: { _, pid, _ in
                (nil, AppDelegate.ResolvedExternalUndoTarget(pid: pid, isTerminated: false))
            },
            performSourceDelivery: { _, _, _, operation in
                operation { true }
            },
            canPostEvents: { canPost },
            isSecureInputActive: { secureInput },
            postCmdZ: { _, completion in
                postCmdZCalls += 1
                completion(true)
            }
        )

        AIUndoStore.stash("Original text", sourcePID: sourcePID)
        appDelegate.performUndoLastAI(sourceApp: nil)
        XCTAssertEqual(postCmdZCalls, 0, "Secure Input must block Cmd+Z")
        XCTAssertTrue(AIUndoStore.hasUndo)

        secureInput = false
        canPost = false
        appDelegate.performUndoLastAI(sourceApp: nil)
        XCTAssertEqual(postCmdZCalls, 0, "Missing Post Events permission must block Cmd+Z")
        XCTAssertTrue(AIUndoStore.hasUndo)
    }

    func testPerformUndoLastAIPostsNativeCmdZAndConsumesStoreOnlyAfterPostSucceeds() {
        let loc = LocalizationManager.shared
        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }

        let appDelegate = AppDelegate()
        var deliveredExpectedPID: pid_t?
        var postCmdZCalls = 0
        var capturedCompletion: ((Bool) -> Void)?
        var shouldContinueValue = true
        var capturedShouldContinue: (() -> Bool)?

        appDelegate.externalAIUndoEnvironment = AppDelegate.ExternalAIUndoEnvironment(
            ownPID: { self.ownPID },
            resolveTarget: { _, pid, _ in
                (nil, AppDelegate.ResolvedExternalUndoTarget(pid: pid, isTerminated: false))
            },
            performSourceDelivery: { _, expectedPID, _, operation in
                deliveredExpectedPID = expectedPID
                operation { shouldContinueValue }
            },
            canPostEvents: { true },
            isSecureInputActive: { false },
            postCmdZ: { shouldContinue, completion in
                postCmdZCalls += 1
                capturedShouldContinue = shouldContinue
                capturedCompletion = completion
            }
        )

        AIUndoStore.stash("Original text", sourcePID: sourcePID)
        appDelegate.performUndoLastAI(sourceApp: nil)

        // While Cmd+Z is in flight, AIUndoStore is still intact and ai.undo.restored has not fired.
        XCTAssertEqual(deliveredExpectedPID, sourcePID)
        XCTAssertEqual(postCmdZCalls, 1)
        XCTAssertTrue(capturedShouldContinue?() == true)
        XCTAssertTrue(AIUndoStore.hasUndo, "AIUndoStore must not be consumed before Cmd+Z completes")
        XCTAssertFalse(announcements.contains(loc.s("ai.undo.restored")))

        // A failed post keeps AIUndoStore intact and does not announce restored.
        shouldContinueValue = false
        XCTAssertTrue(capturedShouldContinue?() == false)
        capturedCompletion?(false)
        XCTAssertTrue(AIUndoStore.hasUndo, "Failed Cmd+Z post must keep AIUndoStore.hasUndo == true")
        XCTAssertFalse(announcements.contains(loc.s("ai.undo.restored")))

        // A subsequent successful post consumes AIUndoStore and announces ai.undo.restored.
        shouldContinueValue = true
        capturedCompletion = nil
        appDelegate.performUndoLastAI(sourceApp: nil)
        XCTAssertEqual(postCmdZCalls, 2)
        XCTAssertTrue(AIUndoStore.hasUndo)
        capturedCompletion?(true)
        XCTAssertFalse(AIUndoStore.hasUndo, "Successful Cmd+Z post must consume AIUndoStore")
        // The failed post's "target changed" toast is still on screen, so the restored toast
        // queues behind it and speaks when it is presented.
        pumpMainRunLoop { announcements.contains(loc.s("ai.undo.restored")) }
        XCTAssertTrue(announcements.contains(loc.s("ai.undo.restored")))
    }
}
