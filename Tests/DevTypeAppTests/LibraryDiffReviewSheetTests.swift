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
        // Selective-restore toolbar controls (Select All / Clear) sit between the chips and the table;
        // like footer buttons, only enabled ones join the loop.
        let enabledToolbarControls: () -> [NSView] = {
            [sheet.selectAllButton, sheet.clearSelectionButton].compactMap { $0 }.filter(\.isEnabled)
        }
        // Before any snippet is selected, Restore Selected is disabled so eligible footer buttons exclude it.
        let initialExpected: [NSView] = sheet.filterChipBar.chipButtons
            + enabledToolbarControls()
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
        let allExpected: [NSView] = sheet.filterChipBar.chipButtons
            + enabledToolbarControls()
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
}
