import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class AsyncUIMutationRegressionTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func makeStore(snippets: [SnippetModel]) throws -> (SnippetStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AsyncUIMutationRegressionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "AsyncUIMutationRegressionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = SnippetStore(
            location: SnippetStore.Location(fileURL: file, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: dir
        )
        let outcome = store.saveGroups([SnippetGroup(name: "General", snippets: snippets)])
        XCTAssertTrue(outcome.didSave)
        return (store, dir)
    }

    func testManagerMutateRunsOffMainAndDeliversOnCommitAndUndoOnMain() throws {
        let snippet = SnippetModel(title: "Hello", triggerKeyword: ":hi", replacementText: "Hello")
        let (store, _) = try makeStore(snippets: [snippet])
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        defer { SnippetManagerViewController.libraryOverride = nil }
        _ = controller.view

        var mutationRanOffMain = false
        var onCommitRanOnMain = false
        let committed = expectation(description: "mutate completed on main")

        controller.mutate(
            "Toggle",
            onCommit: {
                onCommitRanOnMain = Thread.isMainThread
            },
            completion: { result in
                XCTAssertTrue(Thread.isMainThread)
                if case .saved = result {
                    committed.fulfill()
                } else {
                    XCTFail("Expected .saved, got \(result)")
                }
            },
            { groups in
                mutationRanOffMain = !Thread.isMainThread
                groups[0].snippets[0].enabled = false
            }
        )

        wait(for: [committed], timeout: 5)
        XCTAssertTrue(mutationRanOffMain, "Manager mutation must run off the main thread")
        XCTAssertTrue(onCommitRanOnMain, "onCommit must run on the main thread")
        XCTAssertTrue(controller.snippetUndoManager.canUndo, "Undo must be registered on main after commit")
        XCTAssertFalse(store.loadGroups()[0].snippets[0].enabled)

        // Undo must also run off-main and restore the prior state.
        let undone = expectation(description: "undo restored library")
        var armed = false
        let token = store.addGroupListener { groups in
            guard armed else { return }
            if groups.first?.snippets.first?.enabled == true {
                XCTAssertTrue(Thread.isMainThread)
                undone.fulfill()
            }
        }
        armed = true
        defer { store.removeListener(token: token) }

        controller.snippetUndoManager.undo()
        wait(for: [undone], timeout: 5)
        waitForMutationQueueAndMain(store, description: "undo completion finished on main")
        XCTAssertTrue(store.loadGroups()[0].snippets[0].enabled)
        XCTAssertFalse(controller.snippetUndoManager.canUndo, "Undo completion must not push a duplicate undo entry")
        XCTAssertTrue(controller.snippetUndoManager.canRedo, "Undo must populate the redo stack")
        XCTAssertEqual(controller.snippetUndoManager.redoActionName, "Toggle")

        // Redo must reapply the undone change off-main and restore the undo stack.
        let redone = expectation(description: "redo reapplied library")
        var redoArmed = false
        let redoToken = store.addGroupListener { groups in
            guard redoArmed else { return }
            if groups.first?.snippets.first?.enabled == false {
                XCTAssertTrue(Thread.isMainThread)
                redone.fulfill()
            }
        }
        redoArmed = true
        defer { store.removeListener(token: redoToken) }

        controller.snippetUndoManager.redo()
        wait(for: [redone], timeout: 5)
        waitForMutationQueueAndMain(store, description: "redo completion finished on main")
        XCTAssertFalse(store.loadGroups()[0].snippets[0].enabled)
        XCTAssertTrue(controller.snippetUndoManager.canUndo, "Redo must repopulate the undo stack")
        XCTAssertFalse(controller.snippetUndoManager.canRedo, "Redo stack must be empty after redoing the only action")
        XCTAssertEqual(controller.snippetUndoManager.undoActionName, "Toggle")
    }

    private func waitForMutationQueueAndMain(
        _ store: SnippetStore,
        description: String = "mutation queue drained"
    ) {
        let drained = expectation(description: description)
        store.mutationQueue.async {
            DispatchQueue.main.async {
                drained.fulfill()
            }
        }
        wait(for: [drained], timeout: 5)
    }

    private func closePendingUndoGroup(_ undoManager: UndoManager) {
        let deadline = Date().addingTimeInterval(10)
        while undoManager.groupingLevel > 0 && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        if undoManager.groupingLevel > 0 {
            undoManager.endUndoGrouping()
        }
    }

    private func commitMutation(
        on controller: SnippetManagerViewController,
        actionName: String,
        _ body: @escaping (inout [SnippetGroup]) -> Void
    ) {
        let committed = expectation(description: "commit \(actionName)")
        controller.mutate(
            actionName,
            completion: { result in
                if case .saved = result {
                    committed.fulfill()
                } else {
                    XCTFail("Expected .saved for \(actionName), got \(result)")
                }
            },
            body
        )
        wait(for: [committed], timeout: 5)
        closePendingUndoGroup(controller.snippetUndoManager)
    }

    func testManagerSupportsConsecutiveMultiStepUndoAndRedo() throws {
        let snippet = SnippetModel(title: "Initial", triggerKeyword: ":hi", replacementText: "v0")
        let (store, _) = try makeStore(snippets: [snippet])
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        defer { SnippetManagerViewController.libraryOverride = nil }
        _ = controller.view

        commitMutation(on: controller, actionName: "Rename 1") { groups in
            groups[0].snippets[0].title = "First"
        }
        commitMutation(on: controller, actionName: "Rename 2") { groups in
            groups[0].snippets[0].title = "Second"
        }
        XCTAssertEqual(store.loadGroups()[0].snippets[0].title, "Second")
        XCTAssertTrue(controller.snippetUndoManager.canUndo)
        XCTAssertFalse(controller.snippetUndoManager.canRedo)

        controller.snippetUndoManager.undo()
        waitForMutationQueueAndMain(store, description: "first undo drained")
        XCTAssertEqual(store.loadGroups()[0].snippets[0].title, "First")
        XCTAssertTrue(controller.snippetUndoManager.canUndo)
        XCTAssertTrue(controller.snippetUndoManager.canRedo)
        XCTAssertEqual(controller.snippetUndoManager.undoActionName, "Rename 1")
        XCTAssertEqual(controller.snippetUndoManager.redoActionName, "Rename 2")

        controller.snippetUndoManager.undo()
        waitForMutationQueueAndMain(store, description: "second undo drained")
        XCTAssertEqual(store.loadGroups()[0].snippets[0].title, "Initial")
        XCTAssertFalse(controller.snippetUndoManager.canUndo)
        XCTAssertTrue(controller.snippetUndoManager.canRedo)
        XCTAssertEqual(controller.snippetUndoManager.redoActionName, "Rename 1")

        controller.snippetUndoManager.redo()
        waitForMutationQueueAndMain(store, description: "first redo drained")
        XCTAssertEqual(store.loadGroups()[0].snippets[0].title, "First")
        XCTAssertTrue(controller.snippetUndoManager.canUndo)
        XCTAssertTrue(controller.snippetUndoManager.canRedo)

        controller.snippetUndoManager.redo()
        waitForMutationQueueAndMain(store, description: "second redo drained")
        XCTAssertEqual(store.loadGroups()[0].snippets[0].title, "Second")
        XCTAssertTrue(controller.snippetUndoManager.canUndo)
        XCTAssertFalse(controller.snippetUndoManager.canRedo)
    }

    func testManagerHandlesRapidChainedUndoPressesInFIFOOrder() throws {
        let snippet = SnippetModel(title: "Initial", triggerKeyword: ":hi", replacementText: "v0")
        let (store, _) = try makeStore(snippets: [snippet])
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        defer { SnippetManagerViewController.libraryOverride = nil }
        _ = controller.view

        commitMutation(on: controller, actionName: "Step 1") { groups in
            groups[0].snippets[0].title = "Step 1"
        }
        commitMutation(on: controller, actionName: "Step 2") { groups in
            groups[0].snippets[0].title = "Step 2"
        }
        XCTAssertEqual(store.loadGroups()[0].snippets[0].title, "Step 2")

        // Trigger two back-to-back undos without waiting for the first async restore to finish.
        controller.snippetUndoManager.undo()
        controller.snippetUndoManager.undo()
        waitForMutationQueueAndMain(store, description: "rapid chained undos drained")

        XCTAssertEqual(store.loadGroups()[0].snippets[0].title, "Initial")
        XCTAssertFalse(controller.snippetUndoManager.canUndo)
        XCTAssertTrue(controller.snippetUndoManager.canRedo)

        // Rapid chained redos must also replay cleanly in FIFO order.
        controller.snippetUndoManager.redo()
        controller.snippetUndoManager.redo()
        waitForMutationQueueAndMain(store, description: "rapid chained redos drained")

        XCTAssertEqual(store.loadGroups()[0].snippets[0].title, "Step 2")
        XCTAssertTrue(controller.snippetUndoManager.canUndo)
        XCTAssertFalse(controller.snippetUndoManager.canRedo)
    }

    func testManagerClearsUndoAndRedoStacksWhenStaleRestoreIsRejected() throws {
        let snippet = SnippetModel(title: "Initial", triggerKeyword: ":hi", replacementText: "v0")
        let (store, _) = try makeStore(snippets: [snippet])
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        defer { SnippetManagerViewController.libraryOverride = nil }
        let window = NSWindow(contentViewController: controller)
        defer {
            window.attachedSheet.map { window.endSheet($0) }
            window.close()
        }

        commitMutation(on: controller, actionName: "Edit 1") { groups in
            groups[0].snippets[0].title = "First"
        }
        commitMutation(on: controller, actionName: "Edit 2") { groups in
            groups[0].snippets[0].title = "Second"
        }
        XCTAssertTrue(controller.snippetUndoManager.canUndo)

        // An external concurrent edit invalidates the conditional snapshot chain.
        let externalResult = store.mutateGroups { groups in
            groups[0].snippets[0].title = "External"
            return true
        }
        guard case .saved = externalResult else {
            return XCTFail("Expected external mutation to save, got \(externalResult)")
        }

        controller.snippetUndoManager.undo()
        waitForMutationQueueAndMain(store, description: "stale undo rejection drained")

        XCTAssertEqual(store.loadGroups()[0].snippets[0].title, "External")
        XCTAssertFalse(controller.snippetUndoManager.canUndo, "Rejected restore must clear stale undo actions")
        XCTAssertFalse(controller.snippetUndoManager.canRedo, "Rejected restore must clear optimistic redo actions")
    }

    /// A single committed edit, then an external edit, then undo: the conditional restore is
    /// rejected. The user sees the stale-action alert, and both stacks are empty, so neither
    /// undo nor redo can replay a snapshot chain the external edit invalidated.
    func testStaleUndoAfterExternalEditShowsStaleAlertAndEmptiesBothStacks() throws {
        let snippet = SnippetModel(title: "Initial", triggerKeyword: ":hi", replacementText: "v0")
        let (store, _) = try makeStore(snippets: [snippet])
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        defer { SnippetManagerViewController.libraryOverride = nil }
        _ = controller.view

        var alertMessages: [String] = []
        DevTypeAlert.presenterOverride = { _, message, _, _, _, handler in
            alertMessages.append(message)
            handler?(0)
        }
        defer { DevTypeAlert.presenterOverride = nil }

        commitMutation(on: controller, actionName: "Rename") { groups in
            groups[0].snippets[0].title = "Mine"
        }
        XCTAssertTrue(controller.snippetUndoManager.canUndo)
        XCTAssertTrue(alertMessages.isEmpty)

        let externalResult = store.mutateGroups { groups in
            groups[0].snippets[0].title = "External"
            return true
        }
        guard case .saved = externalResult else {
            return XCTFail("Expected external mutation to save, got \(externalResult)")
        }

        controller.snippetUndoManager.undo()
        waitForMutationQueueAndMain(store, description: "stale single undo drained")

        XCTAssertEqual(store.loadGroups()[0].snippets[0].title, "External", "A stale undo must not overwrite the external edit")
        XCTAssertEqual(alertMessages, [LocalizationManager.shared.s("manager.action.stale.message")])
        XCTAssertFalse(controller.snippetUndoManager.canUndo, "A stale undo must leave nothing to undo")
        XCTAssertFalse(controller.snippetUndoManager.canRedo, "A stale undo must not leave its inverse on the redo stack")
    }

    func testBulkImageDuplicationStagesImagesOutsideRmwLockAndCleansUpOnRejection() throws {
        let first = SnippetModel(title: "Img 1", triggerKeyword: ":img1", replacementText: "", imagePath: "src1.png")
        let second = SnippetModel(title: "Img 2", triggerKeyword: ":img2", replacementText: "", imagePath: "src2.png")
        let (store, dir) = try makeStore(snippets: [first, second])

        // Create real temp attachment files so deleteManagedImage can verify removal.
        let imagesDir = dir.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)

        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        defer { SnippetManagerViewController.libraryOverride = nil }
        // The rejection path surfaces a stale-action warning. Hosting the view in a window makes
        // that a document-modal sheet; without one `DevTypeAlert` falls back to `runModal`,
        // which blocks the main thread and the expectation below can never be fulfilled.
        let window = NSWindow(contentViewController: controller)
        defer {
            window.attachedSheet.map { window.endSheet($0) }
            window.close()
        }

        var stagedOffMain: [Bool] = []
        var rmwLockFreeDuringStaging: [Bool] = []
        var stagedFiles: [String] = []
        var mutatedDuringStaging = false

        controller.duplicateImageOverride = { _ in
            stagedOffMain.append(!Thread.isMainThread)
            // `loadCurrentSecrets()` acquires `rmwLock` via `try()`. Returning non-nil proves
            // `rmwLock` is NOT held during image staging.
            rmwLockFreeDuringStaging.append(store.loadCurrentSecrets() != nil)

            let stagedName = "staged-\(UUID().uuidString).png"
            let stagedURL = imagesDir.appendingPathComponent(stagedName)
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: stagedURL)
            stagedFiles.append(stagedName)

            // Mutate the library concurrently after staging the first image so Phase 2
            // re-validation rejects the stale duplication and triggers cleanup.
            if !mutatedDuringStaging {
                mutatedDuringStaging = true
                _ = store.mutateGroups { groups in
                    groups[0].snippets[0].title = "Edited concurrently"
                    return true
                }
            }
            return stagedName
        }
        controller.deleteStagedImageOverride = { stagedName in
            (try? FileManager.default.removeItem(at: imagesDir.appendingPathComponent(stagedName))) != nil
        }

        let finished = expectation(description: "bulk duplicate rejected and cleaned up")
        controller.duplicateSnippets([first, second], actionName: "Duplicate") { result in
            XCTAssertTrue(Thread.isMainThread)
            if case .rejected = result {
                finished.fulfill()
            } else {
                XCTFail("Expected .rejected after concurrent edit, got \(String(describing: result))")
            }
        }

        wait(for: [finished], timeout: 5)
        XCTAssertEqual(stagedOffMain, [true, true], "All image staging must run off the main thread")
        XCTAssertEqual(rmwLockFreeDuringStaging, [true, true], "rmwLock must not be held during image staging")
        XCTAssertEqual(stagedFiles.count, 2)
        for stagedName in stagedFiles {
            let stagedURL = imagesDir.appendingPathComponent(stagedName)
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: stagedURL.path),
                "Rejected duplication must clean up staged image \(stagedName)"
            )
        }
    }

    func testSnippetEditTransactionSaveAsyncRunsOffMainAndFinalizesOnMain() throws {
        let initial = SnippetModel(title: "Alpha", triggerKeyword: ":a", replacementText: "alpha")
        let (store, _) = try makeStore(snippets: [initial])
        let transaction = SnippetEditTransaction(resources: .using(secretStore: SecretStore(backing: InMemorySecretBackingStore())))

        var persistRanOffMain = false
        var events: [String] = []
        let done = expectation(description: "saveAsync completed")

        var updated = initial
        updated.replacementText = "beta"

        transaction.saveAsync(
            on: store.mutationQueue,
            snippet: updated,
            existing: initial,
            pickedImageURL: nil,
            secretIntent: .remove,
            groupID: nil,
            persist: { candidate, _ in
                persistRanOffMain = !Thread.isMainThread
                return .mutating(
                    store: store,
                    mutation: { groups in
                        groups[0].snippets[0] = candidate
                        return true
                    },
                    finalize: { _, _ in
                        XCTAssertTrue(Thread.isMainThread, "finalize must run on the main thread")
                        events.append("finalize")
                    }
                )
            },
            completion: { outcome in
                XCTAssertTrue(Thread.isMainThread, "completion must run on the main thread")
                XCTAssertEqual(outcome, .committed)
                events.append("completion")
                done.fulfill()
            }
        )

        wait(for: [done], timeout: 5)
        XCTAssertTrue(persistRanOffMain, "persist must run off the main thread")
        XCTAssertEqual(events, ["finalize", "completion"])
        XCTAssertEqual(store.loadGroups()[0].snippets[0].replacementText, "beta")
    }

    func testSnippetEditorPreventsDuplicateInFlightSaveSubmissions() {
        let enteredPersist = DispatchSemaphore(value: 0)
        let releasePersist = DispatchSemaphore(value: 0)
        let persistCountLock = NSLock()
        var persistCount = 0
        let dismissed = expectation(description: "editor dismissed after save")

        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General", snippets: [])],
            currentGroupID: nil,
            loc: .shared,
            persist: { _, _ in
                persistCountLock.lock()
                persistCount += 1
                persistCountLock.unlock()
                enteredPersist.signal()
                _ = releasePersist.wait(timeout: .now() + 5)
                return SnippetEditorPersistenceReceipt(
                    outcome: .saved,
                    rollback: { .saved },
                    finalize: {}
                )
            },
            onDismiss: {
                XCTAssertTrue(Thread.isMainThread)
                dismissed.fulfill()
            }
        )
        _ = controller.view
        controller.titleField.stringValue = "Async Snippet"
        controller.triggerField.stringValue = ":async"
        controller.replacementView.string = "body"
        controller.triggerDidChange()

        controller.saveTapped()
        XCTAssertTrue(controller.isSaving)
        XCTAssertEqual(controller.saveButton?.isEnabled, false)
        XCTAssertEqual(enteredPersist.wait(timeout: .now() + 5), .success)

        // A second save attempt while the first is still in flight must be ignored.
        controller.saveTapped()
        releasePersist.signal()

        wait(for: [dismissed], timeout: 5)
        persistCountLock.lock()
        let totalPersists = persistCount
        persistCountLock.unlock()
        XCTAssertEqual(totalPersists, 1, "Duplicate save submissions must be ignored while saving")
        XCTAssertFalse(controller.isSaving)
    }
}
