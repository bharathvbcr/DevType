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
        XCTAssertNil(sheet.restoreFullLibraryButton)
        XCTAssertNil(sheet.selectAllButton)
        XCTAssertNil(sheet.clearSelectionButton)
        XCTAssertNil(sheet.hiddenSelectionLabel)
        let headerRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 0))
        XCTAssertTrue(headerRow.subviews.compactMap { $0 as? NSButton }.isEmpty)
        let changeRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 1))
        XCTAssertTrue(changeRow.subviews.compactMap { $0 as? NSButton }.isEmpty)
    }

    private func makeBackup() -> SnippetStore.LibraryBackup {
        SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/2026-01-01-save.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 3
        )
    }

    private func makeReturnKeyEvent(modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            )
        )
    }

    func testSelectionPromotesRestoreSelectedAndDemotesRestoreFullLibrary() throws {
        let diff = makeSampleDiff()
        let sheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: makeBackup()),
            diff: diff,
            onAction: { _ in }
        )
        _ = sheet.view

        let restoreSelectedBtn = try XCTUnwrap(sheet.restoreSelectedButton)
        let restoreFullBtn = try XCTUnwrap(sheet.restoreFullLibraryButton)
        let loc = LocalizationManager.shared

        XCTAssertEqual(restoreFullBtn.title, loc.s("library.diff.restore.fullLibrary"))
        XCTAssertEqual(restoreFullBtn.style, .primary)
        XCTAssertEqual(restoreFullBtn.keyEquivalent, "\r")
        XCTAssertFalse(restoreSelectedBtn.isEnabled)
        XCTAssertEqual(restoreSelectedBtn.style, .secondary)
        XCTAssertTrue(restoreSelectedBtn.keyEquivalent.isEmpty)

        let firstID = try XCTUnwrap(diff.groups.first?.changes.first?.snippetID)
        sheet.toggleSnippetSelection(firstID)

        XCTAssertTrue(restoreSelectedBtn.isEnabled)
        XCTAssertEqual(restoreSelectedBtn.style, .primary)
        XCTAssertEqual(restoreSelectedBtn.keyEquivalent, "\r")
        XCTAssertEqual(restoreSelectedBtn.title, loc.s("library.diff.restore.selected.count", 1))
        XCTAssertEqual(restoreSelectedBtn.accessibilityLabel(), restoreSelectedBtn.title)
        XCTAssertEqual(restoreFullBtn.style, .secondary)
        XCTAssertTrue(restoreFullBtn.keyEquivalent.isEmpty)

        // Unchecking the last selected snippet restores full-library default styling and shortcut.
        sheet.toggleSnippetSelection(firstID)

        XCTAssertTrue(sheet.selectedSnippetIDs.isEmpty)
        XCTAssertFalse(restoreSelectedBtn.isEnabled)
        XCTAssertEqual(restoreSelectedBtn.style, .secondary)
        XCTAssertTrue(restoreSelectedBtn.keyEquivalent.isEmpty)
        XCTAssertEqual(restoreSelectedBtn.title, loc.s("library.diff.restore.selected"))
        XCTAssertEqual(restoreFullBtn.style, .primary)
        XCTAssertEqual(restoreFullBtn.keyEquivalent, "\r")
    }

    func testReturnAndCommandReturnDispatchRespectSelectionState() throws {
        let diff = makeSampleDiff()
        let firstID = try XCTUnwrap(diff.groups.first?.changes.first?.snippetID)

        // 1. Plain Return with zero snippets checked dispatches .restore.
        do {
            var capturedAction: LibraryDiffReviewSheet.Action?
            let sheet = LibraryDiffReviewSheet(
                mode: .backupRestore(backup: makeBackup()),
                diff: diff,
                onAction: { capturedAction = $0 }
            )
            let window = ModalSheetWindow(contentViewController: sheet)
            window.isReleasedWhenClosed = false
            sheet.configureSheetWindow(window)
            window.makeFirstResponder(sheet.tableView)

            XCTAssertTrue(window.performKeyEquivalent(with: try makeReturnKeyEvent()))
            XCTAssertEqual(capturedAction, .restore)
        }

        // 2. Plain Return with a snippet checked dispatches .restoreSelected.
        do {
            var capturedAction: LibraryDiffReviewSheet.Action?
            let sheet = LibraryDiffReviewSheet(
                mode: .backupRestore(backup: makeBackup()),
                diff: diff,
                onAction: { capturedAction = $0 }
            )
            let window = ModalSheetWindow(contentViewController: sheet)
            window.isReleasedWhenClosed = false
            sheet.configureSheetWindow(window)
            window.makeFirstResponder(sheet.tableView)

            sheet.toggleSnippetSelection(firstID)
            XCTAssertTrue(window.performKeyEquivalent(with: try makeReturnKeyEvent()))
            XCTAssertEqual(capturedAction, .restoreSelected([firstID]))
        }

        // 3. Command+Return with zero snippets checked dispatches .restore.
        do {
            var capturedAction: LibraryDiffReviewSheet.Action?
            let sheet = LibraryDiffReviewSheet(
                mode: .backupRestore(backup: makeBackup()),
                diff: diff,
                onAction: { capturedAction = $0 }
            )
            let window = ModalSheetWindow(contentViewController: sheet)
            window.isReleasedWhenClosed = false
            sheet.configureSheetWindow(window)
            window.makeFirstResponder(sheet.tableView)

            XCTAssertTrue(window.performKeyEquivalent(with: try makeReturnKeyEvent(modifiers: .command)))
            XCTAssertEqual(capturedAction, .restore)
        }

        // 4. Command+Return with a snippet checked dispatches .restoreSelected.
        do {
            var capturedAction: LibraryDiffReviewSheet.Action?
            let sheet = LibraryDiffReviewSheet(
                mode: .backupRestore(backup: makeBackup()),
                diff: diff,
                onAction: { capturedAction = $0 }
            )
            let window = ModalSheetWindow(contentViewController: sheet)
            window.isReleasedWhenClosed = false
            sheet.configureSheetWindow(window)
            window.makeFirstResponder(sheet.tableView)

            sheet.toggleSnippetSelection(firstID)
            XCTAssertTrue(window.performKeyEquivalent(with: try makeReturnKeyEvent(modifiers: .command)))
            XCTAssertEqual(capturedAction, .restoreSelected([firstID]))
        }
    }

    func testBulkSelectionAndHiddenSelectionIndicatorAcrossFilterSwitches() throws {
        let diff = makeSampleDiff()
        let sheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: makeBackup()),
            diff: diff,
            onAction: { _ in }
        )
        _ = sheet.view

        let selectAllBtn = try XCTUnwrap(sheet.selectAllButton)
        let clearBtn = try XCTUnwrap(sheet.clearSelectionButton)
        let hiddenLabel = try XCTUnwrap(sheet.hiddenSelectionLabel)
        let restoreSelectedBtn = try XCTUnwrap(sheet.restoreSelectedButton)
        let restoreFullBtn = try XCTUnwrap(sheet.restoreFullLibraryButton)

        XCTAssertTrue(selectAllBtn.isEnabled)
        XCTAssertFalse(clearBtn.isEnabled)
        XCTAssertTrue(hiddenLabel.isHidden)
        XCTAssertEqual(sheet.hiddenSelectionCount, 0)

        let initialLoop = sheet.rebuildKeyViewLoop()
        XCTAssertTrue(initialLoop.contains(where: { $0 === selectAllBtn }))
        XCTAssertFalse(initialLoop.contains(where: { $0 === clearBtn }))

        // Select All under .added selects the 2 added snippets.
        sheet.selectFilter(.added)
        let addedIDs = sheet.visibleSnippetIDs
        XCTAssertEqual(addedIDs.count, 2)

        sheet.selectAllVisibleTapped()
        XCTAssertEqual(sheet.selectedSnippetIDs, addedIDs)
        XCTAssertFalse(selectAllBtn.isEnabled)
        XCTAssertTrue(clearBtn.isEnabled)
        XCTAssertTrue(hiddenLabel.isHidden)
        XCTAssertEqual(sheet.hiddenSelectionCount, 0)

        // Switching to .modified hides the 2 selected .added snippets, shows the hidden indicator,
        // and keeps Restore Selected as the primary default button.
        sheet.selectFilter(.modified)
        XCTAssertEqual(sheet.visibleChangeCount, 1)
        XCTAssertEqual(sheet.hiddenSelectionCount, 2)
        XCTAssertFalse(hiddenLabel.isHidden)
        XCTAssertFalse(hiddenLabel.stringValue.isEmpty)
        XCTAssertFalse((hiddenLabel.accessibilityLabel() ?? "").isEmpty)
        XCTAssertTrue(selectAllBtn.isEnabled)
        XCTAssertTrue(clearBtn.isEnabled)
        XCTAssertEqual(restoreSelectedBtn.style, .primary)
        XCTAssertEqual(restoreSelectedBtn.keyEquivalent, "\r")
        XCTAssertEqual(restoreFullBtn.style, .secondary)
        XCTAssertTrue(restoreFullBtn.keyEquivalent.isEmpty)

        let loopWithSelection = sheet.rebuildKeyViewLoop()
        XCTAssertTrue(loopWithSelection.contains(where: { $0 === selectAllBtn }))
        XCTAssertTrue(loopWithSelection.contains(where: { $0 === clearBtn }))

        // Clear Selection empties selections across all filters, hides the indicator, and restores
        // full-library default button state.
        sheet.clearSelectionTapped()
        XCTAssertTrue(sheet.selectedSnippetIDs.isEmpty)
        XCTAssertEqual(sheet.hiddenSelectionCount, 0)
        XCTAssertTrue(hiddenLabel.isHidden)
        XCTAssertFalse(clearBtn.isEnabled)
        XCTAssertTrue(selectAllBtn.isEnabled)
        XCTAssertFalse(restoreSelectedBtn.isEnabled)
        XCTAssertEqual(restoreSelectedBtn.style, .secondary)
        XCTAssertTrue(restoreSelectedBtn.keyEquivalent.isEmpty)
        XCTAssertEqual(restoreFullBtn.style, .primary)
        XCTAssertEqual(restoreFullBtn.keyEquivalent, "\r")
    }
}
