import AppKit
import XCTest
@testable import ExpanderEngine
@testable import DevTypeAppCore

final class LibraryDiffReviewSheetTests: XCTestCase {

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        LibraryDiffReviewSheet.dismiss()
        super.tearDown()
    }

    private func makeBackup() -> SnippetStore.LibraryBackup {
        SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/2026-01-01-save.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 3
        )
    }

    private func makeKeyEvent(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }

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
        XCTAssertNil(sheet.primaryRestoreButton)
        XCTAssertNil(sheet.restoreScopeControl)
        XCTAssertNil(sheet.selectAllButton)
        XCTAssertNil(sheet.clearSelectionButton)
        XCTAssertNil(sheet.hiddenSelectionLabel)
        let headerRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 0))
        XCTAssertTrue(headerRow.subviews.compactMap { $0 as? NSButton }.isEmpty)
        let changeRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 1))
        XCTAssertTrue(changeRow.subviews.compactMap { $0 as? NSButton }.isEmpty)
    }

    func testScopeSwitchingHidesCheckboxesUpdatesKeyViewLoopAndPreservesSelection() throws {
        let diff = makeSampleDiff()
        let loc = LocalizationManager.shared
        let sheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: makeBackup()),
            diff: diff,
            onAction: { _ in }
        )
        _ = sheet.view

        let scopeControl = try XCTUnwrap(sheet.restoreScopeControl)
        let primaryButton = try XCTUnwrap(sheet.primaryRestoreButton)
        let selectAllBtn = try XCTUnwrap(sheet.selectAllButton)
        let clearSelectionBtn = try XCTUnwrap(sheet.clearSelectionButton)

        XCTAssertEqual(sheet.restoreScope, .selectedSnippets)
        XCTAssertEqual(scopeControl.selectedSegment, LibraryDiffReviewSheet.RestoreScope.selectedSnippets.rawValue)
        XCTAssertEqual(
            sheet.footerActionButtonsForTesting.map(\.title),
            [loc.s("common.cancel"), loc.s("library.diff.restore.selected")]
        )
        XCTAssertEqual(primaryButton.title, loc.s("library.diff.restore.selected"))
        XCTAssertFalse(primaryButton.isEnabled)
        XCTAssertFalse(selectAllBtn.isHidden)
        XCTAssertFalse(clearSelectionBtn.isHidden)
        XCTAssertTrue(selectAllBtn.isEnabled)
        XCTAssertFalse(clearSelectionBtn.isEnabled)

        // Check one snippet in Selected Snippets mode.
        let general = try XCTUnwrap(diff.groups.first { $0.groupName == "General" })
        let firstChange = try XCTUnwrap(general.changes.first)
        sheet.toggleSnippetSelection(firstChange.snippetID)
        XCTAssertEqual(sheet.selectedSnippetIDs, [firstChange.snippetID])
        XCTAssertTrue(primaryButton.isEnabled)
        XCTAssertEqual(primaryButton.title, loc.s("library.diff.restore.selected.count", 1))

        let selectiveHeaderRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 0))
        let selectiveCheckbox = try XCTUnwrap(selectiveHeaderRow.subviews.compactMap { $0 as? NSButton }.first)
        let selectiveLoop = sheet.rebuildKeyViewLoop()
        XCTAssertTrue(selectiveLoop.contains { $0 === selectiveCheckbox })
        XCTAssertTrue(selectiveLoop.contains { $0 === scopeControl })
        XCTAssertTrue(selectiveLoop.contains { $0 === selectAllBtn })
        XCTAssertTrue(selectiveLoop.contains { $0 === clearSelectionBtn })

        // Switch to Full Library mode: checkboxes and bulk controls hide and leave the key-view loop.
        sheet.selectRestoreScope(.fullLibrary)
        XCTAssertEqual(sheet.restoreScope, .fullLibrary)
        XCTAssertEqual(scopeControl.selectedSegment, LibraryDiffReviewSheet.RestoreScope.fullLibrary.rawValue)
        XCTAssertEqual(primaryButton.title, loc.s("library.diff.restore.full"))
        XCTAssertTrue(primaryButton.isEnabled)
        XCTAssertTrue(selectAllBtn.isHidden)
        XCTAssertTrue(clearSelectionBtn.isHidden)
        XCTAssertEqual(sheet.selectedSnippetIDs, [firstChange.snippetID])

        let fullHeaderRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 0))
        XCTAssertTrue(fullHeaderRow.subviews.compactMap { $0 as? NSButton }.isEmpty)
        let fullChangeRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 1))
        XCTAssertTrue(fullChangeRow.subviews.compactMap { $0 as? NSButton }.isEmpty)

        let fullLoop = sheet.rebuildKeyViewLoop()
        XCTAssertFalse(fullLoop.contains { $0 === selectiveCheckbox })
        XCTAssertFalse(fullLoop.contains { $0 === selectAllBtn })
        XCTAssertFalse(fullLoop.contains { $0 === clearSelectionBtn })
        XCTAssertTrue(fullLoop.contains { $0 === scopeControl })
        XCTAssertTrue(fullLoop.contains { $0 === primaryButton })

        // Switch back to Selected Snippets: previous selection is preserved and controls return.
        sheet.selectRestoreScope(.selectedSnippets)
        XCTAssertEqual(sheet.selectedSnippetIDs, [firstChange.snippetID])
        XCTAssertFalse(selectAllBtn.isHidden)
        XCTAssertFalse(clearSelectionBtn.isHidden)
        XCTAssertTrue(primaryButton.isEnabled)
        XCTAssertEqual(primaryButton.title, loc.s("library.diff.restore.selected.count", 1))
    }

    func testBulkSelectionAndHiddenSelectionCountAcrossFilterSwitches() throws {
        let diff = makeSampleDiff()
        let loc = LocalizationManager.shared
        let sheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: makeBackup()),
            diff: diff,
            onAction: { _ in }
        )
        _ = sheet.view

        let hiddenLabel = try XCTUnwrap(sheet.hiddenSelectionLabel)
        let selectAllBtn = try XCTUnwrap(sheet.selectAllButton)
        let clearSelectionBtn = try XCTUnwrap(sheet.clearSelectionButton)

        XCTAssertTrue(hiddenLabel.isHidden)
        XCTAssertEqual(sheet.hiddenSelectedCount, 0)

        // Select All selects all 4 visible changes under .all.
        sheet.selectAllTapped()
        XCTAssertEqual(sheet.selectedSnippetIDs.count, 4)
        XCTAssertFalse(selectAllBtn.isEnabled)
        XCTAssertTrue(clearSelectionBtn.isEnabled)
        XCTAssertTrue(hiddenLabel.isHidden)

        // Switching to .modified leaves 1 visible and 3 hidden selected snippets.
        sheet.selectFilter(.modified)
        XCTAssertEqual(sheet.visibleChangeCount, 1)
        XCTAssertEqual(sheet.hiddenSelectedCount, 3)
        XCTAssertFalse(hiddenLabel.isHidden)
        XCTAssertEqual(
            hiddenLabel.stringValue,
            loc.p("library.diff.restore.hiddenSelection", count: 3, 3)
        )

        // Switching to Full Library hides the hidden-selection label.
        sheet.selectRestoreScope(.fullLibrary)
        XCTAssertTrue(hiddenLabel.isHidden)

        // Switching back restores the hidden-selection label.
        sheet.selectRestoreScope(.selectedSnippets)
        XCTAssertFalse(hiddenLabel.isHidden)
        XCTAssertEqual(sheet.hiddenSelectedCount, 3)

        // Clear Selection clears both visible and hidden selections.
        sheet.clearSelectionTapped()
        XCTAssertTrue(sheet.selectedSnippetIDs.isEmpty)
        XCTAssertEqual(sheet.hiddenSelectedCount, 0)
        XCTAssertTrue(hiddenLabel.isHidden)
        XCTAssertTrue(selectAllBtn.isEnabled)
        XCTAssertFalse(clearSelectionBtn.isEnabled)
    }

    func testReturnAndCommandReturnInEmptySelectiveModeDoNothing() throws {
        let diff = makeSampleDiff()
        var capturedActions: [LibraryDiffReviewSheet.Action] = []
        LibraryDiffReviewSheet.present(
            from: nil,
            mode: .backupRestore(backup: makeBackup()),
            diff: diff,
            onAction: { capturedActions.append($0) }
        )

        let window = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? ModalSheetWindow }
                .first { $0.contentViewController is LibraryDiffReviewSheet }
        )
        let sheet = try XCTUnwrap(window.contentViewController as? LibraryDiffReviewSheet)

        XCTAssertEqual(sheet.restoreScope, .selectedSnippets)
        XCTAssertTrue(sheet.selectedSnippetIDs.isEmpty)

        let plainReturn = try makeKeyEvent(keyCode: 36, characters: "\r")
        let commandReturn = try makeKeyEvent(keyCode: 36, characters: "\r", modifiers: .command)

        _ = window.performKeyEquivalent(with: plainReturn)
        _ = window.performKeyEquivalent(with: commandReturn)

        XCTAssertTrue(capturedActions.isEmpty, "Return and Cmd+Return must not restore when zero items are checked")
        XCTAssertTrue(LibraryDiffReviewSheet.isOpen, "Sheet must stay open when Return is pressed with empty selection")
    }

    func testReturnAndCommandReturnInSelectiveModeDispatchRestoreSelected() throws {
        let diff = makeSampleDiff()
        let firstID = try XCTUnwrap(diff.groups.first?.changes.first?.snippetID)

        for modifiers: NSEvent.ModifierFlags in [[], .command] {
            var capturedAction: LibraryDiffReviewSheet.Action?
            LibraryDiffReviewSheet.present(
                from: nil,
                mode: .backupRestore(backup: makeBackup()),
                diff: diff,
                onAction: { capturedAction = $0 }
            )

            let window = try XCTUnwrap(
                NSApp.windows.compactMap { $0 as? ModalSheetWindow }
                    .first { $0.contentViewController is LibraryDiffReviewSheet }
            )
            let sheet = try XCTUnwrap(window.contentViewController as? LibraryDiffReviewSheet)
            sheet.toggleSnippetSelection(firstID)

            let event = try makeKeyEvent(keyCode: 36, characters: "\r", modifiers: modifiers)
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            XCTAssertEqual(capturedAction, .restoreSelected([firstID]))
            LibraryDiffReviewSheet.dismiss()
        }
    }

    func testFullLibraryRestoreRequiresConfirmationAlert() throws {
        let diff = makeSampleDiff()
        let loc = LocalizationManager.shared
        var capturedActions: [LibraryDiffReviewSheet.Action] = []
        let sheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: makeBackup()),
            diff: diff,
            onAction: { capturedActions.append($0) }
        )
        _ = sheet.view
        sheet.selectRestoreScope(.fullLibrary)

        var shownTitles: [String] = []
        var shownButtons: [[String]] = []
        var alertResponse = 1 // Cancel first
        DevTypeAlert.presenterOverride = { title, _, _, buttons, _, handler in
            shownTitles.append(title)
            shownButtons.append(buttons)
            handler?(alertResponse)
        }

        // Cancelling the confirmation alert does not dispatch .restore.
        sheet.primaryRestoreTapped()
        XCTAssertEqual(shownTitles, [loc.s("library.diff.restore.full.confirm.title")])
        XCTAssertEqual(
            shownButtons,
            [[loc.s("library.diff.restore.full.confirm.action"), loc.s("common.cancel")]]
        )
        XCTAssertTrue(capturedActions.isEmpty)

        // Confirming the alert dispatches .restore.
        alertResponse = 0
        sheet.primaryRestoreTapped()
        XCTAssertEqual(capturedActions, [.restore])
    }
}
