import AppKit
import Carbon.HIToolbox
import XCTest
@testable import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class LibraryDiffReviewSheetTests: XCTestCase {
    private var savedLanguage: AppLanguage = .en
    private var savedTextScaleOverride: CGFloat?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedLanguage = LocalizationManager.shared.language
        savedTextScaleOverride = DevTypeAccessibility.textScaleOverride
        LocalizationManager.shared.language = .en
        DevTypeAccessibility.textScaleOverride = nil
        DevTypeAccessibility.announcementObserverForTesting = nil
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        LibraryDiffReviewSheet.dismiss()
        DevTypeAccessibility.announcementObserverForTesting = nil
        DevTypeAccessibility.textScaleOverride = savedTextScaleOverride
        LocalizationManager.shared.language = savedLanguage
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot())
        super.tearDown()
    }

    private func keyDown(
        _ chars: String,
        keyCode: Int,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: UInt16(keyCode)
            )
        )
    }

    private func makeLargeDiff(snippetsPerGroup: Int = 15) -> LibraryDiff {
        let groupASnippets = (0..<snippetsPerGroup).map { index in
            SnippetModel(
                title: "Alpha Snippet \(index)",
                triggerKeyword: ":a\(index)",
                replacementText: "alpha body \(index)"
            )
        }
        let groupBSnippets = (0..<snippetsPerGroup).map { index in
            SnippetModel(
                title: "Beta Snippet \(index)",
                triggerKeyword: ":b\(index)",
                replacementText: "beta body \(index)"
            )
        }
        let baseline = [
            SnippetGroup(name: "Alpha", snippets: []),
            SnippetGroup(name: "Beta", snippets: [])
        ]
        let candidate = [
            SnippetGroup(name: "Alpha", snippets: groupASnippets),
            SnippetGroup(name: "Beta", snippets: groupBSnippets)
        ]
        return LibraryDiff.compute(from: baseline, to: candidate)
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
        XCTAssertFalse(loop.contains(where: { $0 === checkedCheckbox }))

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

        // Rebuilding rows does not grow the key-view loop or duplicate row checkboxes, and the
        // replacement checkbox remains wired to toggle its group's snippet IDs.
        _ = sheet.tableView(sheet.tableView, viewFor: nil, row: 0)
        _ = sheet.tableView(sheet.tableView, viewFor: nil, row: 1)
        let once = sheet.rebuildKeyViewLoop()
        let rebuiltHeader = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 0))
        _ = sheet.tableView(sheet.tableView, viewFor: nil, row: 1)
        let twice = sheet.rebuildKeyViewLoop()
        XCTAssertEqual(once.count, twice.count)
        let headerBoxes = rebuiltHeader.subviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(headerBoxes.count, 1)
        let headerBox = try XCTUnwrap(headerBoxes.first)
        XCTAssertFalse(twice.contains { $0 === headerBox })

        // Clicking the replacement header checkbox toggles the IDs it was built from.
        let general = try XCTUnwrap(diff.groups.first { $0.groupName == "General" })
        headerBox.performClick(nil)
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

    // #444's promote/demote test, adapted to #450's single primary restore button: Restore
    // Selected is the default (Return) button and is enabled only while something is checked;
    // the full-library restore is a scope, not a second footer button.
    func testSelectionPromotesRestoreSelectedAndDemotesRestoreFullLibrary() throws {
        let diff = makeSampleDiff()
        let sheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: makeBackup()),
            diff: diff,
            onAction: { _ in }
        )
        _ = sheet.view

        let restoreSelectedBtn = try XCTUnwrap(sheet.restoreSelectedButton)
        let loc = LocalizationManager.shared

        XCTAssertEqual(
            sheet.footerActionButtonsForTesting.map(\.title),
            [loc.s("common.cancel"), loc.s("library.diff.restore.selected")]
        )
        XCTAssertFalse(restoreSelectedBtn.isEnabled)
        XCTAssertEqual(restoreSelectedBtn.style, .primary)
        XCTAssertEqual(restoreSelectedBtn.keyEquivalent, "\r")

        let firstID = try XCTUnwrap(diff.groups.first?.changes.first?.snippetID)
        sheet.toggleSnippetSelection(firstID)

        XCTAssertTrue(restoreSelectedBtn.isEnabled)
        XCTAssertEqual(restoreSelectedBtn.style, .primary)
        XCTAssertEqual(restoreSelectedBtn.keyEquivalent, "\r")
        XCTAssertEqual(restoreSelectedBtn.title, loc.s("library.diff.restore.selected.count", 1))
        XCTAssertEqual(restoreSelectedBtn.accessibilityLabel(), restoreSelectedBtn.title)

        // Unchecking the last selected snippet disables Restore Selected again.
        sheet.toggleSnippetSelection(firstID)

        XCTAssertTrue(sheet.selectedSnippetIDs.isEmpty)
        XCTAssertFalse(restoreSelectedBtn.isEnabled)
        XCTAssertEqual(restoreSelectedBtn.title, loc.s("library.diff.restore.selected"))
    }

    // #444's Return / Command+Return dispatch test, adapted to #450: with a snippet checked both
    // dispatch .restoreSelected; with none checked they do nothing in the selective scope, and the
    // full-library restore is reached only through the Full Library scope and its confirmation.
    func testReturnAndCommandReturnDispatchRespectSelectionState() throws {
        let diff = makeSampleDiff()
        let firstID = try XCTUnwrap(diff.groups.first?.changes.first?.snippetID)
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            handler?(0)
        }

        for modifiers: NSEvent.ModifierFlags in [[], .command] {
            // Zero snippets checked: nothing is dispatched until the scope is Full Library.
            do {
                var capturedActions: [LibraryDiffReviewSheet.Action] = []
                let sheet = LibraryDiffReviewSheet(
                    mode: .backupRestore(backup: makeBackup()),
                    diff: diff,
                    onAction: { capturedActions.append($0) }
                )
                let window = ModalSheetWindow(contentViewController: sheet)
                window.isReleasedWhenClosed = false
                sheet.configureSheetWindow(window)
                window.makeFirstResponder(sheet.tableView)

                _ = window.performKeyEquivalent(with: try makeReturnKeyEvent(modifiers: modifiers))
                XCTAssertTrue(capturedActions.isEmpty)

                sheet.selectRestoreScope(.fullLibrary)
                window.makeFirstResponder(sheet.tableView)
                XCTAssertTrue(window.performKeyEquivalent(with: try makeReturnKeyEvent(modifiers: modifiers)))
                XCTAssertEqual(capturedActions, [.restore])
            }

            // A snippet checked: Return dispatches .restoreSelected.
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
                XCTAssertTrue(window.performKeyEquivalent(with: try makeReturnKeyEvent(modifiers: modifiers)))
                XCTAssertEqual(capturedAction, .restoreSelected([firstID]))
            }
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
        let loc = LocalizationManager.shared

        XCTAssertTrue(selectAllBtn.isEnabled)
        XCTAssertFalse(clearBtn.isEnabled)
        XCTAssertTrue(hiddenLabel.isHidden)
        XCTAssertEqual(sheet.hiddenSelectedCount, 0)

        let initialLoop = sheet.rebuildKeyViewLoop()
        XCTAssertTrue(initialLoop.contains(where: { $0 === selectAllBtn }))
        XCTAssertFalse(initialLoop.contains(where: { $0 === clearBtn }))

        // Select All under .added selects the 2 added snippets.
        sheet.selectFilter(.added)
        let addedIDs = sheet.visibleSnippetIDs
        XCTAssertEqual(addedIDs.count, 2)

        sheet.selectAllTapped()
        XCTAssertEqual(sheet.selectedSnippetIDs, addedIDs)
        XCTAssertFalse(selectAllBtn.isEnabled)
        XCTAssertTrue(clearBtn.isEnabled)
        XCTAssertTrue(hiddenLabel.isHidden)
        XCTAssertEqual(sheet.hiddenSelectedCount, 0)

        // Switching to .modified hides the 2 selected .added snippets, shows the hidden indicator,
        // and keeps Restore Selected enabled as the default button.
        sheet.selectFilter(.modified)
        XCTAssertEqual(sheet.visibleChangeCount, 1)
        XCTAssertEqual(sheet.hiddenSelectedCount, 2)
        XCTAssertFalse(hiddenLabel.isHidden)
        XCTAssertFalse(hiddenLabel.stringValue.isEmpty)
        XCTAssertFalse((hiddenLabel.accessibilityLabel() ?? "").isEmpty)
        XCTAssertTrue(selectAllBtn.isEnabled)
        XCTAssertTrue(clearBtn.isEnabled)
        XCTAssertTrue(restoreSelectedBtn.isEnabled)
        XCTAssertEqual(restoreSelectedBtn.title, loc.s("library.diff.restore.selected.count", 2))
        XCTAssertEqual(restoreSelectedBtn.keyEquivalent, "\r")

        let loopWithSelection = sheet.rebuildKeyViewLoop()
        XCTAssertTrue(loopWithSelection.contains(where: { $0 === selectAllBtn }))
        XCTAssertTrue(loopWithSelection.contains(where: { $0 === clearBtn }))

        // Clear Selection empties selections across all filters, hides the indicator, and
        // disables Restore Selected.
        sheet.clearSelectionTapped()
        XCTAssertTrue(sheet.selectedSnippetIDs.isEmpty)
        XCTAssertEqual(sheet.hiddenSelectedCount, 0)
        XCTAssertTrue(hiddenLabel.isHidden)
        XCTAssertFalse(clearBtn.isEnabled)
        XCTAssertTrue(selectAllBtn.isEnabled)
        XCTAssertFalse(restoreSelectedBtn.isEnabled)
        XCTAssertEqual(restoreSelectedBtn.title, loc.s("library.diff.restore.selected"))
    }

    func testKeyboardSpaceAndReturnToggleGroupHeadersAndOffScreenSnippetsInBackupRestoreMode() throws {
        let diff = makeLargeDiff(snippetsPerGroup: 15)
        let backup = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/2026-01-01-save.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 30
        )
        let sheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: backup),
            diff: diff,
            onAction: { _ in }
        )
        let window = NSWindow(contentViewController: sheet)
        window.setContentSize(NSSize(width: 560, height: 420))
        window.contentView?.layoutSubtreeIfNeeded()

        XCTAssertEqual(sheet.tableView.selectionHighlightStyle, .regular)

        let alphaGroup = try XCTUnwrap(diff.groups.first(where: { $0.groupName == "Alpha" }))
        let alphaIDs = Set(alphaGroup.changes.map(\.snippetID))
        let betaGroup = try XCTUnwrap(diff.groups.first(where: { $0.groupName == "Beta" }))
        let lastBetaChange = try XCTUnwrap(betaGroup.changes.last)

        let spaceEvent = try keyDown(" ", keyCode: kVK_Space)
        let returnEvent = try keyDown("\r", keyCode: kVK_Return)

        // Row 0 is the Alpha group header: Space selects the group, Return deselects it.
        sheet.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        sheet.tableView.keyDown(with: spaceEvent)
        XCTAssertEqual(sheet.selectedSnippetIDs, alphaIDs)

        sheet.tableView.keyDown(with: returnEvent)
        XCTAssertTrue(sheet.selectedSnippetIDs.isEmpty)

        // Navigate to the final off-screen snippet row beyond the initial 420pt viewport.
        let lastRow = sheet.numberOfRows(in: sheet.tableView) - 1
        XCTAssertGreaterThan(lastRow, 20)
        sheet.tableView.selectRowIndexes(IndexSet(integer: lastRow), byExtendingSelection: false)
        sheet.tableView.scrollRowToVisible(lastRow)

        sheet.tableView.keyDown(with: spaceEvent)
        XCTAssertEqual(sheet.selectedSnippetIDs, [lastBetaChange.snippetID])

        sheet.tableView.keyDown(with: returnEvent)
        XCTAssertTrue(sheet.selectedSnippetIDs.isEmpty)

        // Conflict resolution mode preserves .none selection highlight style and ignores Space/Return.
        let conflict = SnippetStore.ConflictVersion(
            url: URL(fileURLWithPath: "/tmp/Alpha (conflicted copy).json"),
            modificationDate: Date(),
            deviceName: "Dropbox",
            source: .dropbox,
            groupName: "Alpha"
        )
        let conflictSheet = LibraryDiffReviewSheet(
            mode: .conflictResolution(versions: [conflict]),
            diff: diff,
            onAction: { _ in }
        )
        _ = conflictSheet.view
        XCTAssertEqual(conflictSheet.tableView.selectionHighlightStyle, .none)
        conflictSheet.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        conflictSheet.tableView.keyDown(with: spaceEvent)
        conflictSheet.tableView.keyDown(with: returnEvent)
        XCTAssertTrue(conflictSheet.selectedSnippetIDs.isEmpty)
    }

    func testRebuildKeyViewLoopUsesDeterministicOrderWithoutRowCheckboxes() throws {
        let diff = makeLargeDiff(snippetsPerGroup: 12)
        let backup = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/2026-01-01-save.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 24
        )
        let sheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: backup),
            diff: diff,
            onAction: { _ in }
        )
        let window = NSWindow(contentViewController: sheet)
        window.setContentSize(NSSize(width: 560, height: 420))
        window.contentView?.layoutSubtreeIfNeeded()

        let footerBar = try XCTUnwrap(sheet.footerButtonBar)
        // The backup-restore scope row (scope control, then the enabled Select All / Clear controls)
        // comes before the filter chips; like footer buttons, only enabled bulk controls join the loop.
        let scopeRowControls: () -> [NSView] = {
            [sheet.restoreScopeControl].compactMap { $0 }
                + [sheet.selectAllButton, sheet.clearSelectionButton].compactMap { $0 }.filter(\.isEnabled)
        }
        // Before any snippet is selected, Restore Selected is disabled so eligible footer buttons exclude it.
        let initialExpected: [NSView] = scopeRowControls()
            + sheet.filterChipBar.chipButtons
            + [sheet.tableView]
            + footerBar.arrangedButtons.filter { ($0 as? NSControl)?.isEnabled ?? true }
        let loopBeforeMaterializing = sheet.rebuildKeyViewLoop(in: window)
        XCTAssertEqual(loopBeforeMaterializing.map(ObjectIdentifier.init), initialExpected.map(ObjectIdentifier.init))

        // Materializing row views must not inject checkboxes into the sheet key-view loop.
        _ = sheet.tableView(sheet.tableView, viewFor: nil, row: 0)
        _ = sheet.tableView(sheet.tableView, viewFor: nil, row: 1)
        let loopAfterMaterializing = sheet.rebuildKeyViewLoop(in: window)
        XCTAssertEqual(loopAfterMaterializing.map(ObjectIdentifier.init), initialExpected.map(ObjectIdentifier.init))

        // Selecting a snippet enables Restore Selected so all AdaptiveButtonBar buttons appear in reading order.
        let firstChange = try XCTUnwrap(diff.groups.first?.changes.first)
        sheet.toggleSnippetSelection(firstChange.snippetID)
        let allExpected: [NSView] = scopeRowControls()
            + sheet.filterChipBar.chipButtons
            + [sheet.tableView]
            + footerBar.arrangedButtons
        let loopWithSelection = sheet.rebuildKeyViewLoop(in: window)
        XCTAssertEqual(loopWithSelection.map(ObjectIdentifier.init), allExpected.map(ObjectIdentifier.init))
    }

    func testGroupHeaderAccessibilityRoleMatchesInteractiveChildrenInBothModes() throws {
        let diff = makeSampleDiff()
        let backup = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/2026-01-01-save.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 3
        )
        let restoreSheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: backup),
            diff: diff,
            onAction: { _ in }
        )
        _ = restoreSheet.view

        let restoreHeader = try XCTUnwrap(restoreSheet.tableView(restoreSheet.tableView, viewFor: nil, row: 0))
        XCTAssertTrue(restoreHeader.isAccessibilityElement())
        XCTAssertEqual(restoreHeader.accessibilityRole(), .row)
        let restoreChildren = try XCTUnwrap(restoreHeader.accessibilityChildren() as? [NSView])
        XCTAssertEqual(restoreChildren.count, 1)
        XCTAssertTrue(restoreChildren[0] is NSButton)

        let conflict = SnippetStore.ConflictVersion(
            url: URL(fileURLWithPath: "/tmp/General (conflicted copy).json"),
            modificationDate: Date(),
            deviceName: "Dropbox",
            source: .dropbox,
            groupName: "General"
        )
        let conflictSheet = LibraryDiffReviewSheet(
            mode: .conflictResolution(versions: [conflict]),
            diff: diff,
            onAction: { _ in }
        )
        _ = conflictSheet.view

        let conflictHeader = try XCTUnwrap(conflictSheet.tableView(conflictSheet.tableView, viewFor: nil, row: 0))
        XCTAssertTrue(conflictHeader.isAccessibilityElement())
        XCTAssertEqual(conflictHeader.accessibilityRole(), .staticText)
        let conflictInteractiveChildren = (conflictHeader.accessibilityChildren() as? [NSView]) ?? []
        XCTAssertTrue(conflictInteractiveChildren.isEmpty)
    }

    func testSelectionTogglesEmitLocalizedVoiceOverAnnouncements() throws {
        let diff = makeSampleDiff()
        let backup = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/2026-01-01-save.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 3
        )
        let sheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: backup),
            diff: diff,
            onAction: { _ in }
        )
        _ = sheet.view

        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }

        let generalGroup = try XCTUnwrap(diff.groups.first(where: { $0.groupName == "General" }))
        let firstChange = try XCTUnwrap(generalGroup.changes.first)
        let loc = LocalizationManager.shared

        sheet.toggleSnippetSelection(firstChange.snippetID)
        XCTAssertEqual(announcements.last, loc.p("library.diff.selection.announcement", count: 1, 1))

        sheet.toggleGroupSelection(named: "General")
        let groupCount = generalGroup.changes.count
        XCTAssertEqual(announcements.last, loc.p("library.diff.selection.announcement", count: groupCount, groupCount))

        sheet.toggleGroupSelection(named: "General")
        XCTAssertEqual(announcements.last, loc.p("library.diff.selection.announcement", count: 0, 0))
        XCTAssertEqual(announcements.count, 3)
    }

    func testAdaptiveFooterAndFilterScrollStayBoundedAt560ptAnd15xTextScale() throws {
        let diff = makeSampleDiff()
        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        // Conflict resolution mode has 4 footer buttons and must wrap cleanly into 2 rows at 560pt / 1.5x.
        let conflict = SnippetStore.ConflictVersion(
            url: URL(fileURLWithPath: "/tmp/General (conflicted copy).json"),
            modificationDate: Date(),
            deviceName: "Dropbox",
            source: .dropbox,
            groupName: "General"
        )
        let conflictSheet = LibraryDiffReviewSheet(
            mode: .conflictResolution(versions: [conflict]),
            diff: diff,
            onAction: { _ in }
        )
        let conflictWindow = NSWindow(contentViewController: conflictSheet)
        conflictWindow.setContentSize(NSSize(width: 560, height: 420))
        let conflictContent = try XCTUnwrap(conflictWindow.contentView)
        conflictContent.layoutSubtreeIfNeeded()
        conflictSheet.footerButtonBar?.layoutSubtreeIfNeeded()
        conflictContent.layoutSubtreeIfNeeded()

        let conflictFooterBar = try XCTUnwrap(conflictSheet.footerButtonBar)
        XCTAssertTrue(conflictFooterBar.isWrapped)
        XCTAssertEqual(conflictFooterBar.rowCountForTesting, 2)
        for button in conflictFooterBar.arrangedButtons where !button.isHidden {
            let rectInWindow = button.convert(button.bounds, to: conflictContent)
            XCTAssertGreaterThanOrEqual(rectInWindow.minX, 0)
            XCTAssertLessThanOrEqual(rectInWindow.maxX, conflictContent.bounds.width + 0.5)
            XCTAssertGreaterThanOrEqual(rectInWindow.minY, 0)
            XCTAssertLessThanOrEqual(rectInWindow.maxY, conflictContent.bounds.height + 0.5)
        }

        let conflictFilterRect = conflictSheet.filterScrollView.convert(
            conflictSheet.filterScrollView.bounds,
            to: conflictSheet.toolbarBar
        )
        XCTAssertTrue(conflictSheet.filterScrollView.hasHorizontalScroller)
        XCTAssertGreaterThanOrEqual(conflictFilterRect.minX, 0)
        XCTAssertLessThanOrEqual(conflictFilterRect.maxX, conflictSheet.toolbarBar.bounds.width + 0.5)
        XCTAssertGreaterThanOrEqual(conflictFilterRect.minY, 0)
        XCTAssertLessThanOrEqual(conflictFilterRect.maxY, conflictSheet.toolbarBar.bounds.height + 0.5)

        // Backup restore mode also stays unclipped at 560pt / 1.5x after updating Restore Selected title.
        let backup = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/2026-01-01-save.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 4
        )
        let restoreSheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: backup),
            diff: diff,
            onAction: { _ in }
        )
        let restoreWindow = NSWindow(contentViewController: restoreSheet)
        restoreWindow.setContentSize(NSSize(width: 560, height: 420))
        let restoreContent = try XCTUnwrap(restoreWindow.contentView)
        restoreSheet.toggleGroupSelection(named: "General")
        restoreContent.layoutSubtreeIfNeeded()
        restoreSheet.footerButtonBar?.layoutSubtreeIfNeeded()
        restoreContent.layoutSubtreeIfNeeded()

        let restoreFooterBar = try XCTUnwrap(restoreSheet.footerButtonBar)
        for button in restoreFooterBar.arrangedButtons where !button.isHidden {
            let rectInWindow = button.convert(button.bounds, to: restoreContent)
            XCTAssertGreaterThanOrEqual(rectInWindow.minX, 0)
            XCTAssertLessThanOrEqual(rectInWindow.maxX, restoreContent.bounds.width + 0.5)
            XCTAssertGreaterThanOrEqual(rectInWindow.minY, 0)
            XCTAssertLessThanOrEqual(rectInWindow.maxY, restoreContent.bounds.height + 0.5)
        }

        let restoreFilterRect = restoreSheet.filterScrollView.convert(
            restoreSheet.filterScrollView.bounds,
            to: restoreSheet.toolbarBar
        )
        XCTAssertGreaterThanOrEqual(restoreFilterRect.minX, 0)
        XCTAssertLessThanOrEqual(restoreFilterRect.maxX, restoreSheet.toolbarBar.bounds.width + 0.5)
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
        // Row checkboxes are never tab stops (#423): the table toggles its selected row with Space.
        XCTAssertFalse(selectiveLoop.contains { $0 === selectiveCheckbox })
        XCTAssertTrue(selectiveLoop.contains { $0 === sheet.tableView })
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

            // The previous iteration's dismissed sheet window can still be listed in NSApp.windows,
            // so pick the one that is on screen.
            let window = try XCTUnwrap(
                NSApp.windows.compactMap { $0 as? ModalSheetWindow }
                    .first { $0.contentViewController is LibraryDiffReviewSheet && $0.isVisible }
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

    func testReturnInThreeWayConflictModeAppliesPerItemResolution() throws {
        let groupID = UUID()
        let conflictBase = SnippetModel(title: "Shared", triggerKeyword: ";sh", replacementText: "base")
        var conflictLocal = conflictBase
        conflictLocal.replacementText = "local change"
        var conflictRemote = conflictBase
        conflictRemote.replacementText = "remote change"
        let base = SnippetDocument(groups: [SnippetGroup(id: groupID, name: "General", snippets: [conflictBase])])
        let local = SnippetDocument(groups: [SnippetGroup(id: groupID, name: "General", snippets: [conflictLocal])])
        let remote = SnippetDocument(groups: [SnippetGroup(id: groupID, name: "General", snippets: [conflictRemote])])
        let mergeResult = LibraryDiff.mergeThreeWay(base: base, local: local, remote: remote)
        let conflictVersion = SnippetStore.ConflictVersion(
            url: URL(fileURLWithPath: "/tmp/snippets (conflicted copy).json"),
            modificationDate: Date(),
            deviceName: "Dropbox",
            source: .dropbox,
            groupName: nil
        )

        for modifiers: NSEvent.ModifierFlags in [[], .command] {
            var capturedAction: LibraryDiffReviewSheet.Action?
            LibraryDiffReviewSheet.present(
                from: nil,
                mode: .conflictResolution(versions: [conflictVersion], mergeResult: mergeResult),
                diff: mergeResult.asLibraryDiff(),
                onAction: { capturedAction = $0 }
            )
            let window = try XCTUnwrap(
                NSApp.windows.compactMap { $0 as? ModalSheetWindow }
                    .first { $0.contentViewController is LibraryDiffReviewSheet && $0.isVisible }
            )
            let sheet = try XCTUnwrap(window.contentViewController as? LibraryDiffReviewSheet)
            sheet.setConflictChoice(.remote, for: conflictBase.id)

            // Return follows the visible primary button (Apply Resolution), not the legacy Merge.
            let event = try makeKeyEvent(keyCode: 36, characters: "\r", modifiers: modifiers)
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            XCTAssertEqual(capturedAction, .resolveSelective([conflictBase.id: .remote]))
            LibraryDiffReviewSheet.dismiss()
        }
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
