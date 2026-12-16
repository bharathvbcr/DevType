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

        func access() -> SnippetEditResourceAccess {
            SnippetEditResourceAccess(
                importImage: { _ in .failure(.unavailable) },
                deleteImage: { _ in .success(()) },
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

    func testRTFDUpdateDeletesSupersededPackageOnlyAfterPersistence() {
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
        XCTAssertEqual(resources.rtfdPackages, ["new-rich.rtfd"])
        XCTAssertEqual(
            resources.events,
            ["rtfd.save", "library.persist", "rtfd.delete:old-rich.rtfd", "library.finalize"]
        )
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

    func testCleanupFailureRollsBackLibraryAndRemovesNewRTFDPackage() {
        let resources = RTFDResources()
        resources.rtfdPackages = ["old-rich.rtfd"]
        resources.stagedPath = "new-rich.rtfd"
        resources.rtfdDeleteFailuresRemaining = 1
        let old = makeRTFDSnippet(rtfdPath: "old-rich.rtfd")
        let updated = makeRTFDSnippet(id: old.id, rtfdPath: "old-rich.rtfd")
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
        XCTAssertEqual(resources.rtfdPackages, ["old-rich.rtfd"])
        XCTAssertEqual(
            resources.events,
            [
                "rtfd.save",
                "library.persist",
                "rtfd.delete:old-rich.rtfd",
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

    func testSwitchingFromRTFDToPlainTextCleansUpOldPackage() {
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
        XCTAssertTrue(resources.rtfdPackages.isEmpty)
        XCTAssertEqual(
            resources.events,
            ["library.persist", "rtfd.delete:old-rich.rtfd", "library.finalize"]
        )
    }

    func testSupportsModelOnlyUndoReturnsFalseForRTFDChanges() {
        let old = makeRTFDSnippet(rtfdPath: "a.rtfd")
        let updated = makeRTFDSnippet(id: old.id, rtfdPath: "b.rtfd")
        XCTAssertFalse(SnippetLibraryEdit.supportsModelOnlyUndo(existing: old, candidate: updated))
        XCTAssertFalse(SnippetLibraryEdit.supportsModelOnlyUndo(existing: nil, candidate: old))
    }
}
