import XCTest
import AppKit
@testable import ExpanderEngine

/// The undo stash holds a copy of the user's selection text, so it stays scoped to the
/// replacement session without dying on source-app reactivation:
/// - Resigning DevType to reactivate the source app preserves the stash.
/// - Switching to a third app clears the stash when `sourcePID` is known.
/// - Screen sleep, session resign, or a 120-second TTL clears the stash.
///
/// The store installs its observers lazily on first `stash`, so every test drives
/// the real public API — no notification-centre surgery.
final class AIUndoStoreLifecycleTests: XCTestCase {

    override func setUp() {
        super.setUp()
        AIUndoStore.nowProvider = Date.init
        AIUndoStore.clear()
        CommandPaletteCatalog.invalidateCache()
    }

    override func tearDown() {
        AIUndoStore.clear()
        AIUndoStore.nowProvider = Date.init
        CommandPaletteCatalog.invalidateCache()
        super.tearDown()
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 10)
    }

    /// Reactivating the source app resigns DevType; both that resign-active event
    /// and subsequent activation of the source app or DevType itself must preserve the stash.
    func testSourceAppReactivationAndResignActivePreserveStash() {
        let sourcePID: pid_t = ProcessInfo.processInfo.processIdentifier + 1_000
        AIUndoStore.stash("selected text", sourcePID: sourcePID)

        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        drainMainQueue()

        XCTAssertTrue(AIUndoStore.hasUndo, "stashed selection should survive resign-active")
        XCTAssertEqual(AIUndoStore.stashedOriginal(), "selected text")
        XCTAssertEqual(AIUndoStore.preview, "selected text")

        AIUndoStore.handleActivatedApplication(pid: sourcePID)
        XCTAssertTrue(AIUndoStore.hasUndo, "stashed selection should survive source-app reactivation")

        // DevType reactivating itself. Drive the PID seam directly: under `swift test` the
        // runner is not an application, so NSRunningApplication.current reports pid -1 and a
        // posted workspace notification would look like a third app.
        AIUndoStore.handleActivatedApplication(pid: ProcessInfo.processInfo.processIdentifier)

        XCTAssertTrue(AIUndoStore.hasUndo, "stashed selection should survive DevType activation")
        XCTAssertEqual(AIUndoStore.stashedOriginal(), "selected text")
    }

    /// Switching to a third app (neither the source app nor DevType) clears the stash.
    func testThirdAppSwitchClearsStash() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let sourcePID: pid_t = ownPID + 1_000
        let thirdAppPID: pid_t = ownPID + 2_000

        AIUndoStore.stash("selected text", sourcePID: sourcePID)
        AIUndoStore.handleActivatedApplication(pid: thirdAppPID)

        XCTAssertFalse(AIUndoStore.hasUndo, "switching to a third app must clear the stash")
        XCTAssertNil(AIUndoStore.preview)
        XCTAssertNil(AIUndoStore.stashedOriginal())
        XCTAssertNil(AIUndoStore.consume())
    }

    /// Callers that stash without a `sourcePID` skip third-app clearing and rely on TTL / sleep hooks.
    func testNilSourcePIDSkipsThirdAppClearing() {
        let thirdAppPID: pid_t = ProcessInfo.processInfo.processIdentifier + 2_000

        AIUndoStore.stash("without pid")
        AIUndoStore.handleActivatedApplication(pid: thirdAppPID)

        XCTAssertTrue(AIUndoStore.hasUndo)
        XCTAssertEqual(AIUndoStore.stashedOriginal(), "without pid")
    }

    /// Screen sleep clears the stash.
    func testScreenSleepClearsStash() {
        AIUndoStore.stash("selected text", sourcePID: ProcessInfo.processInfo.processIdentifier + 1_000)

        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        drainMainQueue()

        XCTAssertFalse(AIUndoStore.hasUndo, "screen sleep must clear the stash")
        XCTAssertNil(AIUndoStore.preview)
        XCTAssertNil(AIUndoStore.stashedOriginal())
    }

    /// Session resign (fast user switch / lock) clears the stash.
    func testSessionResignActiveClearsStash() {
        AIUndoStore.stash("selected text", sourcePID: ProcessInfo.processInfo.processIdentifier + 1_000)

        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.sessionDidResignActiveNotification,
            object: nil
        )
        drainMainQueue()

        XCTAssertFalse(AIUndoStore.hasUndo, "session resign must clear the stash")
        XCTAssertNil(AIUndoStore.stashedOriginal())
    }

    /// All accessors enforce the 120-second TTL deterministically via the injectable clock.
    func testTTLExpiryClearsStashAcrossAllAccessors() {
        var now = Date(timeIntervalSince1970: 1_000_000)
        AIUndoStore.nowProvider = { now }

        AIUndoStore.stash("before ttl")
        now = now.addingTimeInterval(AIUndoStore.ttl - 1)
        XCTAssertTrue(AIUndoStore.hasUndo)
        XCTAssertEqual(AIUndoStore.preview, "before ttl")
        XCTAssertEqual(AIUndoStore.stashedOriginal(), "before ttl")

        now = now.addingTimeInterval(1)
        XCTAssertFalse(AIUndoStore.hasUndo, "hasUndo must expire at TTL")
        XCTAssertNil(AIUndoStore.preview)
        XCTAssertNil(AIUndoStore.stashedOriginal())
        XCTAssertNil(AIUndoStore.consume())

        // Verify `preview` expires independently when called first after TTL.
        AIUndoStore.stash("preview ttl")
        now = now.addingTimeInterval(AIUndoStore.ttl)
        XCTAssertNil(AIUndoStore.preview, "preview must expire at TTL")
        XCTAssertFalse(AIUndoStore.hasUndo)

        // Verify `stashedOriginal()` expires independently when called first after TTL.
        AIUndoStore.stash("original ttl")
        now = now.addingTimeInterval(AIUndoStore.ttl)
        XCTAssertNil(AIUndoStore.stashedOriginal(), "stashedOriginal must expire at TTL")
        XCTAssertFalse(AIUndoStore.hasUndo)

        // Verify `consume()` expires independently when called first after TTL.
        AIUndoStore.stash("consume ttl")
        now = now.addingTimeInterval(AIUndoStore.ttl)
        XCTAssertNil(AIUndoStore.consume(), "consume must expire at TTL")
        XCTAssertFalse(AIUndoStore.hasUndo)
    }

    /// `CommandPaletteCatalog` must continue returning `ai.undo` after DevType resigns
    /// and the source app reactivates, and hide it once cleared.
    func testCommandPaletteCatalogReturnsUndoAfterSourceAppReactivation() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let sourcePID: pid_t = ownPID + 1_000
        let thirdAppPID: pid_t = ownPID + 2_000

        AIUndoStore.stash("original paragraph", sourcePID: sourcePID)

        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        drainMainQueue()
        AIUndoStore.handleActivatedApplication(pid: sourcePID)

        let emptyQueryHits = CommandPaletteCatalog.matchCommands(query: "")
        XCTAssertTrue(
            emptyQueryHits.contains(where: { $0.command.id == "ai.undo" }),
            "ai.undo should be suggested after source-app reactivation"
        )

        let undoQueryHits = CommandPaletteCatalog.matchCommands(query: "undo")
        XCTAssertTrue(
            undoQueryHits.contains(where: { $0.command.id == "ai.undo" }),
            "ai.undo should match 'undo' query after source-app reactivation"
        )

        AIUndoStore.handleActivatedApplication(pid: thirdAppPID)
        let afterSwitchHits = CommandPaletteCatalog.matchCommands(query: "")
        XCTAssertFalse(
            afterSwitchHits.contains(where: { $0.command.id == "ai.undo" }),
            "ai.undo should hide after switching to a third app"
        )
    }

    /// Without an intervening clear event, stash/consume semantics remain unchanged.
    func testStashSemanticsUnchangedWithoutResign() {
        XCTAssertFalse(AIUndoStore.hasUndo)
        AIUndoStore.stash("keep me")
        XCTAssertTrue(AIUndoStore.hasUndo)
        XCTAssertEqual(AIUndoStore.stashedOriginal(), "keep me")
        XCTAssertEqual(AIUndoStore.consume(), "keep me")
        XCTAssertFalse(AIUndoStore.hasUndo)
    }

    /// Empty stashes never install state (and the observer forced-install in
    /// `stash` must not change that).
    func testEmptyStashIsIgnored() {
        AIUndoStore.stash("")
        XCTAssertFalse(AIUndoStore.hasUndo)

        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        drainMainQueue()

        XCTAssertFalse(AIUndoStore.hasUndo)
    }

    func testInAppEditorUndoStashConsumeAndSelectiveClear() {
        var undoCallCount = 0
        AIUndoStore.stashInAppEditor("sandbox text") {
            undoCallCount += 1
        }
        XCTAssertTrue(AIUndoStore.hasUndo)
        XCTAssertEqual(AIUndoStore.stashedOriginal(), "sandbox text")

        guard let entry = AIUndoStore.consumeEntry() else {
            return XCTFail("Expected in-app undo entry")
        }
        switch entry {
        case .inAppEditor(let originalText, let undoAction):
            XCTAssertEqual(originalText, "sandbox text")
            undoAction()
        case .externalApp:
            XCTFail("Expected .inAppEditor entry, got .externalApp")
        }
        XCTAssertEqual(undoCallCount, 1)
        XCTAssertFalse(AIUndoStore.hasUndo)

        // clearInAppEditorUndo clears .inAppEditor entries...
        AIUndoStore.stashInAppEditor("sandbox text") {}
        XCTAssertTrue(AIUndoStore.hasUndo)
        AIUndoStore.clearInAppEditorUndo()
        XCTAssertFalse(AIUndoStore.hasUndo)

        // ...but leaves .externalApp entries untouched.
        AIUndoStore.stash(
            "external text",
            transformedText: "rewritten external text",
            sourcePID: ProcessInfo.processInfo.processIdentifier + 1_000
        )
        AIUndoStore.clearInAppEditorUndo()
        XCTAssertTrue(AIUndoStore.hasUndo)
        if case .externalApp(let original, let transformed, _) = AIUndoStore.consumeEntry() {
            XCTAssertEqual(original, "external text")
            XCTAssertEqual(transformed, "rewritten external text")
        } else {
            XCTFail("Expected .externalApp entry to survive clearInAppEditorUndo")
        }
    }

    func testPeekEntryPreservesStashAndConsumeIfMatchingChecksGeneration() throws {
        let sourcePID: pid_t = ProcessInfo.processInfo.processIdentifier + 1_500
        AIUndoStore.stash("first original", transformedText: "first output", sourcePID: sourcePID)

        let firstSnapshot = try XCTUnwrap(AIUndoStore.peekEntry())
        XCTAssertTrue(AIUndoStore.hasUndo, "peekEntry must not consume the stash")
        if case .externalApp(let original, let transformed, let pid) = firstSnapshot.entry {
            XCTAssertEqual(original, "first original")
            XCTAssertEqual(transformed, "first output")
            XCTAssertEqual(pid, sourcePID)
        } else {
            XCTFail("Expected .externalApp entry from peekEntry")
        }

        // A newer stash invalidates the older generation so a late undo completion cannot clear it.
        AIUndoStore.stash("second original", transformedText: "second output", sourcePID: sourcePID)
        let secondSnapshot = try XCTUnwrap(AIUndoStore.peekEntry())
        XCTAssertNotEqual(firstSnapshot.generation, secondSnapshot.generation)

        XCTAssertFalse(AIUndoStore.consumeIfMatching(generation: firstSnapshot.generation))
        XCTAssertTrue(AIUndoStore.hasUndo)
        XCTAssertEqual(AIUndoStore.stashedOriginal(), "second original")

        XCTAssertTrue(AIUndoStore.consumeIfMatching(generation: secondSnapshot.generation))
        XCTAssertFalse(AIUndoStore.hasUndo)
        XCTAssertNil(AIUndoStore.peekEntry())
    }

    func testPeekEntryInspectsWithoutConsumingAndHonorsTTL() {
        var now = Date(timeIntervalSince1970: 2_000_000)
        AIUndoStore.nowProvider = { now }

        XCTAssertNil(AIUndoStore.peekEntry())

        let expectedPID: pid_t = ProcessInfo.processInfo.processIdentifier + 1_000
        AIUndoStore.stash("external selection", sourcePID: expectedPID)
        if case .externalApp(let original, _, let sourcePID) = AIUndoStore.peekEntry()?.entry {
            XCTAssertEqual(original, "external selection")
            XCTAssertEqual(sourcePID, expectedPID)
        } else {
            XCTFail("Expected .externalApp entry from peekEntry()")
        }
        XCTAssertTrue(AIUndoStore.hasUndo, "peekEntry() must not consume the stashed entry")

        var inAppCalled = false
        AIUndoStore.stashInAppEditor("sandbox selection") {
            inAppCalled = true
        }
        if case .inAppEditor(let original, _) = AIUndoStore.peekEntry()?.entry {
            XCTAssertEqual(original, "sandbox selection")
        } else {
            XCTFail("Expected .inAppEditor entry from peekEntry()")
        }
        XCTAssertFalse(inAppCalled)
        XCTAssertTrue(AIUndoStore.hasUndo, "peekEntry() must not consume in-app editor undo")

        now = now.addingTimeInterval(AIUndoStore.ttl)
        XCTAssertNil(AIUndoStore.peekEntry(), "peekEntry() must expire at TTL")
        XCTAssertFalse(AIUndoStore.hasUndo)
    }
}
