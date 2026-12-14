import AppKit
import XCTest
@testable import ExpanderEngine
@testable import DevTypeAppCore

final class LibraryDiffReviewSheetTests: XCTestCase {

    private func makeSampleDiff() -> LibraryDiff {
        let added = SnippetModel(title: "Added", triggerKeyword: ":add", replacementText: "new body")
        let modifiedBefore = SnippetModel(title: "Modified", triggerKeyword: ":mod", replacementText: "old body")
        var modifiedAfter = modifiedBefore
        modifiedAfter.replacementText = "updated body"
        let removed = SnippetModel(title: "Removed", triggerKeyword: ":rem", replacementText: "gone body")
        let secret = SnippetModel(
            title: "API Token",
            triggerKeyword: "",
            replacementText: "",
            isSecret: true
        )

        let baseline = [
            SnippetGroup(name: "General", snippets: [modifiedBefore, removed]),
            SnippetGroup(name: "Secrets", snippets: [])
        ]
        let candidate = [
            SnippetGroup(name: "General", snippets: [modifiedAfter, added]),
            SnippetGroup(name: "Secrets", snippets: [secret])
        ]
        return LibraryDiff.compute(from: baseline, to: candidate)
    }

    func testConflictResolutionModeFiltersAndCountsChanges() {
        let diff = makeSampleDiff()
        let conflict = SnippetStore.ConflictVersion(
            url: URL(fileURLWithPath: "/tmp/General (conflicted copy).json"),
            modificationDate: Date(),
            deviceName: "Dropbox",
            source: .dropbox,
            groupName: "General"
        )
        var capturedAction: LibraryDiffReviewSheet.Action?
        let sheet = LibraryDiffReviewSheet(
            mode: .conflictResolution(versions: [conflict]),
            diff: diff,
            onAction: { action in
                capturedAction = action
            }
        )
        _ = sheet.view

        XCTAssertEqual(sheet.activeFilter, .all)
        XCTAssertEqual(sheet.visibleChangeCount, 4)

        sheet.selectFilter(.added)
        XCTAssertEqual(sheet.visibleChangeCount, 2)

        sheet.selectFilter(.modified)
        XCTAssertEqual(sheet.visibleChangeCount, 1)

        sheet.selectFilter(.removed)
        XCTAssertEqual(sheet.visibleChangeCount, 1)

        sheet.selectFilter(.all)
        XCTAssertEqual(sheet.visibleChangeCount, 4)

        sheet.mergeTapped()
        XCTAssertEqual(capturedAction, .merge)
    }

    func testBackupRestoreModeTriggersRestoreAction() {
        let diff = makeSampleDiff()
        let backup = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/2026-01-01-save.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 3
        )
        var capturedAction: LibraryDiffReviewSheet.Action?
        let sheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: backup),
            diff: diff,
            onAction: { action in
                capturedAction = action
            }
        )
        _ = sheet.view

        XCTAssertEqual(sheet.visibleChangeCount, 4)
        sheet.restoreTapped()
        XCTAssertEqual(capturedAction, .restore)
    }
}
