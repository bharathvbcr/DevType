import AppKit
import Foundation
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class RichTextEditTransactionTests: XCTestCase {

    private final class Resources {
        var events: [String] = []
        var bundles: Set<String> = []
        var stagedPath = "staged.rtfd"
        var failRichTextStage = false

        func access() -> SnippetEditResourceAccess {
            SnippetEditResourceAccess(
                importImage: { _ in .failure(.unavailable) },
                deleteImage: { _ in .success(()) },
                saveRichText: { [self] _ in
                    events.append("rtfd.save")
                    guard !failRichTextStage else { return .failure(.unavailable) }
                    bundles.insert(stagedPath)
                    return .success(stagedPath)
                },
                deleteRichText: { [self] path in
                    events.append("rtfd.delete:\(path)")
                    bundles.remove(path)
                    return .success(())
                },
                readSecret: { _ in .missing },
                storeSecret: { _, _ in .success(()) },
                removeSecret: { _ in .success(()) },
                protectSecretFromOrphanPurge: { _ in nil }
            )
        }
    }

    func testCommitReplacesOldRichTextBundleAndCleansUpPrevious() {
        let resources = Resources()
        resources.bundles = ["old.rtfd"]
        let original = SnippetModel(
            title: "Rich",
            triggerKeyword: ":rich",
            replacementText: "Old",
            isPlainText: false,
            richTextBundlePath: "old.rtfd"
        )
        var candidate = original
        candidate.replacementText = "New"

        let tx = SnippetEditTransaction(resources: resources.access())
        let result = tx.save(
            original: original,
            candidate: candidate,
            pendingImageSource: nil,
            richTextAttributedString: NSAttributedString(string: "New"),
            secretPlaintext: nil
        ) { _ in
            SnippetEditorPersistenceReceipt(
                outcome: .saved,
                rollback: { .saved },
                cleanupImage: { _ in },
                cleanupRichText: { path in _ = resources.access().deleteRichText(path) }
            )
        }

        guard case .success(let saved) = result else {
            return XCTFail("Expected commit success, got \(result)")
        }
        XCTAssertEqual(saved.richTextBundlePath, "staged.rtfd")
        XCTAssertEqual(resources.bundles, ["staged.rtfd"])
        XCTAssertEqual(resources.events, ["rtfd.save", "rtfd.delete:old.rtfd"])
    }

    func testPersistFailureRollsBackStagedRichTextBundle() {
        let resources = Resources()
        resources.bundles = ["old.rtfd"]
        let original = SnippetModel(
            title: "Rich",
            triggerKeyword: ":rich",
            replacementText: "Old",
            isPlainText: false,
            richTextBundlePath: "old.rtfd"
        )
        let tx = SnippetEditTransaction(resources: resources.access())
        let result = tx.save(
            original: original,
            candidate: original,
            pendingImageSource: nil,
            richTextAttributedString: NSAttributedString(string: "Updated"),
            secretPlaintext: nil
        ) { _ in
            SnippetEditorPersistenceReceipt(
                outcome: .writeFailed,
                rollback: { .saved },
                cleanupImage: { _ in },
                cleanupRichText: { _ in }
            )
        }

        guard case .failure(.libraryPersist(.writeFailed)) = result else {
            return XCTFail("Expected libraryPersist(.writeFailed), got \(result)")
        }
        // Staged bundle must be removed; original bundle must remain untouched.
        XCTAssertEqual(resources.bundles, ["old.rtfd"])
        XCTAssertEqual(resources.events, ["rtfd.save", "rtfd.delete:staged.rtfd"])
    }

    func testRichTextStagingFailurePreventsLibraryWrite() {
        let resources = Resources()
        resources.failRichTextStage = true
        var persisted = false

        let candidate = SnippetModel(
            title: "Rich",
            triggerKeyword: ":rich",
            replacementText: "Body",
            isPlainText: false
        )
        let tx = SnippetEditTransaction(resources: resources.access())
        let result = tx.save(
            original: nil,
            candidate: candidate,
            pendingImageSource: nil,
            richTextAttributedString: NSAttributedString(string: "Body"),
            secretPlaintext: nil
        ) { _ in
            persisted = true
            return SnippetEditorPersistenceReceipt(
                outcome: .saved,
                rollback: { .saved },
                cleanupImage: { _ in }
            )
        }

        guard case .failure(.richTextStaging) = result else {
            return XCTFail("Expected richTextStaging failure, got \(result)")
        }
        XCTAssertFalse(persisted)
    }

    func testSwitchingToPlainTextDeletesOldRichTextBundle() {
        let resources = Resources()
        resources.bundles = ["old.rtfd"]
        let original = SnippetModel(
            title: "Rich",
            triggerKeyword: ":rich",
            replacementText: "Body",
            isPlainText: false,
            richTextBundlePath: "old.rtfd"
        )
        var candidate = original
        candidate.isPlainText = true
        candidate.richTextBundlePath = ""

        let tx = SnippetEditTransaction(resources: resources.access())
        let result = tx.save(
            original: original,
            candidate: candidate,
            pendingImageSource: nil,
            richTextAttributedString: nil,
            secretPlaintext: nil
        ) { _ in
            SnippetEditorPersistenceReceipt(
                outcome: .saved,
                rollback: { .saved },
                cleanupImage: { _ in },
                cleanupRichText: { path in _ = resources.access().deleteRichText(path) }
            )
        }

        guard case .success(let saved) = result else {
            return XCTFail("Expected success, got \(result)")
        }
        XCTAssertEqual(saved.richTextBundlePath, "")
        XCTAssertTrue(resources.bundles.isEmpty)
    }

    func testMutationCommitterDeletesUnreferencedRichTextBundleOnSnippetDeletion() {
        var deletedBundles: [String] = []
        let richSnippet = SnippetModel(
            title: "Rich",
            triggerKeyword: ":rich",
            replacementText: "Body",
            isPlainText: false,
            richTextBundlePath: "to-delete.rtfd"
        )
        let before = [SnippetGroup(name: "General", snippets: [richSnippet])]
        let after = [SnippetGroup(name: "General", snippets: [])]

        let result = SnippetManagerMutationCommitter.finish(
            saveOutcome: .saved,
            beforeGroups: before,
            afterGroups: after,
            deleteImage: { _ in },
            deleteRichText: { deletedBundles.append($0) },
            removeSecret: { _ in true }
        )

        XCTAssertEqual(result, .committed)
        XCTAssertEqual(deletedBundles, ["to-delete.rtfd"])
    }
}
