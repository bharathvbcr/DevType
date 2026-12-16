import AppKit
import Foundation
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class SnippetEditorRTFDTests: XCTestCase {
    private final class RTFDResources {
        var events: [String] = []
        var rtfdPackages: Set<String> = []
        var stagedPath = "staged-rich.rtfd"
        var failRTFDStage = false
        var rtfdDeleteFailuresRemaining = 0
        var failImageDelete = false

        func access() -> SnippetEditResourceAccess {
            SnippetEditResourceAccess(
                importImage: { _ in .failure(.unavailable) },
                deleteImage: { [self] path in
                    events.append("image.delete:\(path)")
                    return failImageDelete ? .failure(.unavailable) : .success(())
                },
                readSecret: { _ in .missing },
                storeSecret: { _, _ in .success(()) },
                removeSecret: { _ in .success(()) },
                protectSecretFromOrphanPurge: { _ in nil },
                saveRTFD: { [self] _ in
                    events.append("rtfd.save")
                    guard !failRTFDStage else { return .failure(.unavailable) }
                    rtfdPackages.insert(stagedPath)
                    return .success(stagedPath)
                },
                deleteRTFD: { [self] path in
                    events.append("rtfd.delete:\(path)")
                    if rtfdDeleteFailuresRemaining > 0 {
                        rtfdDeleteFailuresRemaining -= 1
                        return .failure(.unavailable)
                    }
                    rtfdPackages.remove(path)
                    return .success(())
                }
            )
        }
    }

    private func makeRTFDSnippet(
        id: UUID = UUID(),
        rtfdPath: String = "",
        replacement: String = "Rich body"
    ) -> SnippetModel {
        SnippetModel(
            id: id,
            title: "Rich Example",
            triggerKeyword: ";rich",
            replacementText: replacement,
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: rtfdPath
        )
    }

    private func receipt(
        _ resources: RTFDResources,
        outcome: SnippetStore.SaveOutcome = .saved,
        rollbackOutcome: SnippetStore.SaveOutcome = .saved,
        captured: ((SnippetModel) -> Void)? = nil
    ) -> (SnippetModel, UUID?) -> SnippetEditorPersistenceReceipt {
        { candidate, _ in
            resources.events.append("library.persist")
            captured?(candidate)
            return SnippetEditorPersistenceReceipt(
                outcome: outcome,
                rollback: {
                    resources.events.append("library.rollback")
                    return rollbackOutcome
                },
                finalize: { resources.events.append("library.finalize") }
            )
        }
    }

    func testNewRTFDStagesBeforePersistenceAndCommits() {
        let resources = RTFDResources()
        let transaction = SnippetEditTransaction(resources: resources.access())
        var persisted: SnippetModel?
        let doc = NSAttributedString(string: "Styled text")

        let outcome = transaction.save(
            snippet: makeRTFDSnippet(),
            existing: nil,
            pickedImageURL: nil,
            pendingRTFDDocument: doc,
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources, captured: { persisted = $0 })
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(persisted?.rtfdPath, "staged-rich.rtfd")
        XCTAssertEqual(resources.rtfdPackages, ["staged-rich.rtfd"])
        XCTAssertEqual(resources.events, ["rtfd.save", "library.persist", "library.finalize"])
    }

    /// Contract change (integration of #415): the superseded package is kept. Rolling backups
    /// still name it, so deleting it on save made restoring a backup lose its rich text; the
    /// backup-aware orphan collector removes it once nothing references it.
    func testRTFDUpdateKeepsSupersededPackageForBackupAwareOrphanCleanup() {
        let resources = RTFDResources()
        resources.rtfdPackages = ["old-rich.rtfd"]
        resources.stagedPath = "new-rich.rtfd"
        let old = makeRTFDSnippet(rtfdPath: "old-rich.rtfd")
        let updated = makeRTFDSnippet(id: old.id, rtfdPath: "old-rich.rtfd")
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: updated,
            existing: old,
            pickedImageURL: nil,
            pendingRTFDDocument: NSAttributedString(string: "Updated"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(resources.rtfdPackages, ["old-rich.rtfd", "new-rich.rtfd"])
        XCTAssertEqual(resources.events, ["rtfd.save", "library.persist", "library.finalize"])
    }

    func testPersistenceFailureRollsBackNewlyStagedRTFDPackage() {
        let resources = RTFDResources()
        resources.rtfdPackages = ["old-rich.rtfd"]
        resources.stagedPath = "new-rich.rtfd"
        let old = makeRTFDSnippet(rtfdPath: "old-rich.rtfd")
        let updated = makeRTFDSnippet(id: old.id, rtfdPath: "old-rich.rtfd")
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: updated,
            existing: old,
            pickedImageURL: nil,
            pendingRTFDDocument: NSAttributedString(string: "Will fail persist"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources, outcome: .failed("disk refused"))
        )

        XCTAssertEqual(outcome, .failed(.persistence(.failed("disk refused"))))
        XCTAssertEqual(resources.rtfdPackages, ["old-rich.rtfd"])
        XCTAssertEqual(
            resources.events,
            ["rtfd.save", "library.persist", "rtfd.delete:new-rich.rtfd"]
        )
    }

    /// Cleanup now fails only on the resources the transaction still deletes (an old image); the
    /// rollback must still remove the newly staged package. (Before #415's integration this was
    /// driven by a failed delete of the superseded RTFD package, which is no longer deleted.)
    func testCleanupFailureRollsBackLibraryAndRemovesNewRTFDPackage() {
        let resources = RTFDResources()
        resources.rtfdPackages = []
        resources.stagedPath = "new-rich.rtfd"
        resources.failImageDelete = true
        var old = makeRTFDSnippet()
        old.contentFormat = .plainText
        old.imagePath = "old-image.png"
        let updated = makeRTFDSnippet(id: old.id)
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: updated,
            existing: old,
            pickedImageURL: nil,
            pendingRTFDDocument: NSAttributedString(string: "Will fail cleanup"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .failed(.commitCleanup))
        XCTAssertEqual(resources.rtfdPackages, [])
        XCTAssertEqual(
            resources.events,
            [
                "rtfd.save",
                "library.persist",
                "image.delete:old-image.png",
                "library.rollback",
                "rtfd.delete:new-rich.rtfd"
            ]
        )
    }

    func testRTFDStagingFailureAbortsBeforeLibraryPersistence() {
        let resources = RTFDResources()
        resources.failRTFDStage = true
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: makeRTFDSnippet(),
            existing: nil,
            pickedImageURL: nil,
            pendingRTFDDocument: NSAttributedString(string: "Blocked"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .failed(.rtfdStaging))
        XCTAssertEqual(resources.events, ["rtfd.save"])
    }

    /// Contract change (integration of #415): the old package outlives the switch so a rolling
    /// backup that names it can still restore the rich text; orphan collection removes it later.
    func testSwitchingFromRTFDToPlainTextLeavesOldPackageForOrphanCleanup() {
        let resources = RTFDResources()
        resources.rtfdPackages = ["old-rich.rtfd"]
        let old = makeRTFDSnippet(rtfdPath: "old-rich.rtfd")
        let plain = SnippetModel(
            id: old.id,
            title: old.title,
            triggerKeyword: old.triggerKeyword,
            replacementText: "Plain now",
            isPlainText: true,
            contentFormat: .plainText,
            rtfdPath: ""
        )
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: plain,
            existing: old,
            pickedImageURL: nil,
            pendingRTFDDocument: nil,
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(resources.rtfdPackages, ["old-rich.rtfd"])
        XCTAssertEqual(resources.events, ["library.persist", "library.finalize"])
    }

    func testSupportsModelOnlyUndoReturnsFalseForRTFDChanges() {
        let old = makeRTFDSnippet(rtfdPath: "a.rtfd")
        let updated = makeRTFDSnippet(id: old.id, rtfdPath: "b.rtfd")
        XCTAssertFalse(SnippetLibraryEdit.supportsModelOnlyUndo(existing: old, candidate: updated))
        XCTAssertFalse(SnippetLibraryEdit.supportsModelOnlyUndo(existing: nil, candidate: old))
    }

    func testEditorReusesAnUnchangedOrUnloadedRTFDPackageInsteadOfStagingACopy() {
        let bytes = Data("same".utf8)
        XCTAssertEqual(
            SnippetEditorController.rtfdSavePlan(
                existingRTFDPath: "a.rtfd", loadFailed: false, loadedData: bytes, currentData: bytes
            ),
            .reuseExisting(path: "a.rtfd")
        )
        // A package that failed to load is never replaced by the editor's stand-in text.
        XCTAssertEqual(
            SnippetEditorController.rtfdSavePlan(
                existingRTFDPath: "a.rtfd", loadFailed: true, loadedData: nil, currentData: Data("x".utf8)
            ),
            .reuseExisting(path: "a.rtfd")
        )
        XCTAssertEqual(
            SnippetEditorController.rtfdSavePlan(
                existingRTFDPath: "a.rtfd", loadFailed: false, loadedData: bytes, currentData: Data("edited".utf8)
            ),
            .stageNew
        )
        XCTAssertEqual(
            SnippetEditorController.rtfdSavePlan(
                existingRTFDPath: "", loadFailed: false, loadedData: nil, currentData: bytes
            ),
            .stageNew
        )
    }
}

