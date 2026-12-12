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
            }
        ) { groups in
            mutationRanOffMain = !Thread.isMainThread
            groups[0].snippets[0].enabled = false
        }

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
        XCTAssertTrue(store.loadGroups()[0].snippets[0].enabled)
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

        controller.duplicateImageOverride = { sourcePath in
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
            }
        ) { outcome in
            XCTAssertTrue(Thread.isMainThread, "completion must run on the main thread")
            XCTAssertEqual(outcome, .committed)
            events.append("completion")
            done.fulfill()
        }

        wait(for: [done], timeout: 5)
        XCTAssertTrue(persistRanOffMain, "persist must run off the main thread")
        XCTAssertEqual(events, ["finalize", "completion"])
        XCTAssertEqual(store.loadGroups()[0].snippets[0].replacementText, "beta")
    }

    func testSnippetEditorPreventsDuplicateInFlightSaveSubmissions() throws {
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
