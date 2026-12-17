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

    func testBackupRestoreModeSupportsSnippetAndGroupSelection() throws {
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

        let restoreSelectedBtn = try XCTUnwrap(sheet.restoreSelectedButton)
        XCTAssertTrue(sheet.selectedSnippetIDs.isEmpty)
        XCTAssertFalse(restoreSelectedBtn.isEnabled)

        let generalGroup = try XCTUnwrap(diff.groups.first(where: { $0.groupName == "General" }))
        let firstChange = try XCTUnwrap(generalGroup.changes.first)

        // Single snippet selection enables Restore Selected and sets group header to mixed state.
        sheet.toggleSnippetSelection(firstChange.snippetID)
        XCTAssertEqual(sheet.selectedSnippetIDs, [firstChange.snippetID])
        XCTAssertTrue(restoreSelectedBtn.isEnabled)

        let mixedHeaderRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 0))
        let mixedCheckbox = try XCTUnwrap(mixedHeaderRow.subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertEqual(mixedCheckbox.state, .mixed)

        // Group header toggle selects all changes in the group; toggling again clears them.
        sheet.toggleGroupSelection(named: "General")
        let allGeneralIDs = Set(generalGroup.changes.map(\.snippetID))
        XCTAssertEqual(sheet.selectedSnippetIDs, allGeneralIDs)

        let checkedHeaderRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 0))
        let checkedCheckbox = try XCTUnwrap(checkedHeaderRow.subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertEqual(checkedCheckbox.state, .on)

        let loop = sheet.rebuildKeyViewLoop()
        XCTAssertTrue(loop.contains(where: { $0 === restoreSelectedBtn }))
        XCTAssertTrue(loop.contains(where: { $0 === checkedCheckbox }))

        sheet.restoreSelectedTapped()
        XCTAssertEqual(capturedAction, .restoreSelected(allGeneralIDs))
    }

    func testRebuildingARowReplacesItsCheckboxInsteadOfAddingAnother() throws {
        let diff = makeSampleDiff()
        let backup = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/2026-01-01-save.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 3
        )
        let sheet = LibraryDiffReviewSheet(mode: .backupRestore(backup: backup), diff: diff, onAction: { _ in })
        _ = sheet.view

        // A row-only reload asks for the same rows again; the key-view loop must hold one
        // checkbox per row, not one per time the row was built.
        _ = sheet.tableView(sheet.tableView, viewFor: nil, row: 0)
        _ = sheet.tableView(sheet.tableView, viewFor: nil, row: 1)
        let once = sheet.rebuildKeyViewLoop()
        let rebuiltHeader = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 0))
        _ = sheet.tableView(sheet.tableView, viewFor: nil, row: 1)
        let twice = sheet.rebuildKeyViewLoop()
        XCTAssertEqual(once.count, twice.count)
        let headerBox = try XCTUnwrap(rebuiltHeader.subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertTrue(twice.contains { $0 === headerBox })

        // The header toggles the IDs it was built from.
        let general = try XCTUnwrap(diff.groups.first { $0.groupName == "General" })
        sheet.toggleGroupSelection(snippetIDs: general.changes.map(\.snippetID))
        XCTAssertEqual(sheet.selectedSnippetIDs, Set(general.changes.map(\.snippetID)))
    }

    func testConflictResolutionModeOmitsSelectionControls() throws {
        let diff = makeSampleDiff()
        let conflict = SnippetStore.ConflictVersion(
            url: URL(fileURLWithPath: "/tmp/General (conflicted copy).json"),
            modificationDate: Date(),
            deviceName: "Dropbox",
            source: .dropbox,
            groupName: "General"
        )
        let sheet = LibraryDiffReviewSheet(
            mode: .conflictResolution(versions: [conflict]),
            diff: diff,
            onAction: { _ in }
        )
        _ = sheet.view

        XCTAssertNil(sheet.restoreSelectedButton)
        let headerRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 0))
        XCTAssertTrue(headerRow.subviews.compactMap { $0 as? NSButton }.isEmpty)
        let changeRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 1))
        XCTAssertTrue(changeRow.subviews.compactMap { $0 as? NSButton }.isEmpty)
    }

    func testThreeWayConflictModeFiltersBadgesAndEmitsSelectiveChoices() throws {
        let groupID = UUID()
        let conflictBase = SnippetModel(title: "Shared", triggerKeyword: ";sh", replacementText: "base")
        var conflictLocal = conflictBase
        conflictLocal.replacementText = "local change"
        var conflictRemote = conflictBase
        conflictRemote.replacementText = "remote change"
        let autoAdded = SnippetModel(title: "AutoAdded", triggerKeyword: ";aa", replacementText: "from remote")

        let base = SnippetDocument(groups: [SnippetGroup(id: groupID, name: "General", snippets: [conflictBase])])
        let local = SnippetDocument(groups: [SnippetGroup(id: groupID, name: "General", snippets: [conflictLocal])])
        let remote = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "General", snippets: [conflictRemote, autoAdded])
        ])

        let mergeResult = LibraryDiff.mergeThreeWay(base: base, local: local, remote: remote)
        let conflictVersion = SnippetStore.ConflictVersion(
            url: URL(fileURLWithPath: "/tmp/snippets (conflicted copy).json"),
            modificationDate: Date(),
            deviceName: "Dropbox",
            source: .dropbox,
            groupName: nil
        )

        var capturedAction: LibraryDiffReviewSheet.Action?
        let sheet = LibraryDiffReviewSheet(
            mode: .conflictResolution(versions: [conflictVersion], mergeResult: mergeResult),
            diff: mergeResult.asLibraryDiff(),
            onAction: { action in
                capturedAction = action
            }
        )
        _ = sheet.view

        // Filter chips: All (2 items), Conflicts (1), Auto-Merged (1).
        XCTAssertEqual(sheet.activeFilter, .all)
        XCTAssertEqual(sheet.visibleChangeCount, 2)

        sheet.selectFilter(.conflicts)
        XCTAssertEqual(sheet.visibleChangeCount, 1)

        sheet.selectFilter(.autoMerged)
        XCTAssertEqual(sheet.visibleChangeCount, 1)

        sheet.selectFilter(.all)
        XCTAssertEqual(sheet.visibleChangeCount, 2)

        // Conflict row contains the Local / Remote / Keep Both segmented control and is included in key-view loop.
        let conflictRowView = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 1))
        let segmented = try XCTUnwrap(conflictRowView.subviews.compactMap { $0 as? NSSegmentedControl }.first)
        XCTAssertEqual(segmented.segmentCount, 3)

        let applyButton = try XCTUnwrap(sheet.applyResolutionButton)
        let loop = sheet.rebuildKeyViewLoop()
        XCTAssertTrue(loop.contains(where: { $0 === segmented }))
        XCTAssertTrue(loop.contains(where: { $0 === applyButton }))

        // Default choice with base snapshot is .local; update to .keepBoth and apply.
        XCTAssertEqual(sheet.conflictChoices[conflictBase.id], .local)
        sheet.setConflictChoice(.keepBoth, for: conflictBase.id)
        XCTAssertEqual(sheet.conflictChoices[conflictBase.id], .keepBoth)

        sheet.applyResolutionTapped()
        XCTAssertEqual(capturedAction, .resolveSelective([conflictBase.id: .keepBoth]))
    }

    func testTwoWayMissingBaseConflictModeDefaultsToKeepBothAndShowsNotice() {
        let groupID = UUID()
        let localSnippet = SnippetModel(title: "Snippet", triggerKeyword: ";sn", replacementText: "local")
        var remoteSnippet = localSnippet
        remoteSnippet.replacementText = "remote"

        let mergeResult = LibraryDiff.twoWayConflictReview(
            local: SnippetDocument(groups: [SnippetGroup(id: groupID, name: "General", snippets: [localSnippet])]),
            remote: SnippetDocument(groups: [SnippetGroup(id: groupID, name: "General", snippets: [remoteSnippet])])
        )
        let conflictVersion = SnippetStore.ConflictVersion(
            url: URL(fileURLWithPath: "/tmp/snippets (conflicted copy).json"),
            modificationDate: Date(),
            deviceName: "iCloud",
            source: .iCloud,
            groupName: nil
        )

        var capturedAction: LibraryDiffReviewSheet.Action?
        let sheet = LibraryDiffReviewSheet(
            mode: .conflictResolution(versions: [conflictVersion], mergeResult: mergeResult),
            diff: mergeResult.asLibraryDiff(),
            onAction: { action in
                capturedAction = action
            }
        )
        _ = sheet.view

        XCTAssertFalse(mergeResult.hasBaseSnapshot)
        XCTAssertEqual(sheet.conflictChoices[localSnippet.id], .keepBoth)
        XCTAssertTrue(sheet.sheetSubtitle.contains(LocalizationManager.shared.s("library.diff.conflict.twoWayNotice")))

        sheet.setConflictChoice(.remote, for: localSnippet.id)
        sheet.applyResolutionTapped()
        XCTAssertEqual(capturedAction, .resolveSelective([localSnippet.id: .remote]))
    }
}
