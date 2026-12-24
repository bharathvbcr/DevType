import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AccessibleReorderControlsTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        SnippetManagerViewController.libraryOverride = nil
        DevTypeAccessibility.announcementObserverForTesting = nil
        #if DEBUG
        DevTypeAlert.presenterOverride = nil
        #endif
        GroupEditorSheet.dismiss()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeManager(groups: [SnippetGroup]) throws -> (SnippetManagerViewController, NSWindow, SnippetStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccessibleReorderControlsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "AccessibleReorderControlsTests.\(UUID().uuidString)"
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
        let outcome = store.saveGroups(groups)
        XCTAssertTrue(outcome.didSave)

        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController(restorationState: nil)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_180, height: 740),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 1_180, height: 740))
        window.layoutIfNeeded()
        controller.attachFocusManager(to: window)
        controller.reloadGroups()
        return (controller, window, store)
    }

    private func makeKeyEvent(
        character: String,
        keyCode: Int,
        modifiers: NSEvent.ModifierFlags,
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: windowNumber,
                context: nil,
                characters: character,
                charactersIgnoringModifiers: character,
                isARepeat: false,
                keyCode: UInt16(keyCode)
            )
        )
    }

    /// Waits for `condition`, then for the change behind it to finish.
    ///
    /// The store's listener shows the new order before the manager records the undo step, selects
    /// the moved rows and announces the move. An undo in between reverts the step before, which
    /// the store refuses as stale. The marker follows the change through the same two queues.
    private func waitUntil(
        timeout: TimeInterval = 5,
        condition: () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        let finished = expectation(description: "change finished")
        (SnippetManagerViewController.libraryOverride ?? .shared).mutationQueue.async {
            DispatchQueue.main.async { finished.fulfill() }
        }
        wait(for: [finished], timeout: timeout)
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    // MARK: - Keyboard Shortcut Matchers

    func testKeyboardNavigationMoveUpAndDownShortcutsMatchWithArrowFlags() throws {
        let upChar = UnicodeScalar(NSUpArrowFunctionKey).map(String.init) ?? ""
        let downChar = UnicodeScalar(NSDownArrowFunctionKey).map(String.init) ?? ""

        let optCmdUp = try makeKeyEvent(
            character: upChar,
            keyCode: kVK_UpArrow,
            modifiers: [.option, .command, .numericPad, .function, .capsLock]
        )
        let optCmdDown = try makeKeyEvent(
            character: downChar,
            keyCode: kVK_DownArrow,
            modifiers: [.option, .command, .numericPad, .function]
        )
        XCTAssertTrue(KeyboardNavigation.isMoveUpShortcut(optCmdUp))
        XCTAssertFalse(KeyboardNavigation.isMoveDownShortcut(optCmdUp))
        XCTAssertTrue(KeyboardNavigation.isMoveDownShortcut(optCmdDown))
        XCTAssertFalse(KeyboardNavigation.isMoveUpShortcut(optCmdDown))

        let cmdOnlyUp = try makeKeyEvent(character: upChar, keyCode: kVK_UpArrow, modifiers: [.command])
        let shiftOptCmdUp = try makeKeyEvent(character: upChar, keyCode: kVK_UpArrow, modifiers: [.shift, .option, .command])
        let ctrlOptUp = try makeKeyEvent(character: upChar, keyCode: kVK_UpArrow, modifiers: [.control, .option])
        XCTAssertFalse(KeyboardNavigation.isMoveUpShortcut(cmdOnlyUp))
        XCTAssertFalse(KeyboardNavigation.isMoveUpShortcut(shiftOptCmdUp))
        XCTAssertFalse(KeyboardNavigation.isMoveUpShortcut(ctrlOptUp))
    }

    // MARK: - Snippet Reorder & Undo/Redo

    func testSnippetReorderKeyboardShortcutsPreserveSelectionFocusAndSupportUndoRedo() throws {
        let sA = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "A")
        let sB = SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "B")
        let sC = SnippetModel(title: "Gamma", triggerKeyword: ";c", replacementText: "C")
        let group = SnippetGroup(name: "General", snippets: [sA, sB, sC])

        let (controller, window, _) = try makeManager(groups: [group])
        defer { window.close() }

        controller.sortMode = .manual
        controller.selectSidebarRow(for: .group(group.id))
        controller.applyFilterAndReloadTable()
        XCTAssertTrue(controller.canReorderSnippets)

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announced.append((message, priority))
        }

        // Move Beta (row 1) up to row 0 with Option-Command-Up.
        controller.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        window.makeFirstResponder(controller.tableView)

        let upEvent = try makeKeyEvent(
            character: "",
            keyCode: kVK_UpArrow,
            modifiers: [.option, .command, .numericPad, .function],
            windowNumber: window.windowNumber
        )
        XCTAssertTrue(controller.handleSnippetKeyDown(upEvent))
        waitUntil { controller.snippets.map(\.id) == [sB.id, sA.id, sC.id] }

        XCTAssertEqual(controller.snippets.map(\.id), [sB.id, sA.id, sC.id])
        XCTAssertEqual(controller.tableView.selectedRowIndexes, IndexSet(integer: 0))
        XCTAssertTrue(window.firstResponder === controller.tableView)
        XCTAssertTrue(announced.contains { $0.0.contains("Beta") && $0.0.contains("1") && $0.0.contains("3") })

        // Boundary guard: moving row 0 up must fail cleanly.
        XCTAssertFalse(controller.handleSnippetKeyDown(upEvent))

        // Move contiguous block [Beta, Alpha] (rows 0, 1) down with Option-Command-Down.
        controller.tableView.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        let downEvent = try makeKeyEvent(
            character: "",
            keyCode: kVK_DownArrow,
            modifiers: [.option, .command, .numericPad, .function],
            windowNumber: window.windowNumber
        )
        XCTAssertTrue(controller.handleSnippetKeyDown(downEvent))
        waitUntil { controller.snippets.map(\.id) == [sC.id, sB.id, sA.id] }

        XCTAssertEqual(controller.snippets.map(\.id), [sC.id, sB.id, sA.id])
        XCTAssertEqual(controller.tableView.selectedRowIndexes, IndexSet([1, 2]))

        // Undo & Redo round trip via manager.undo.reorder.
        XCTAssertTrue(controller.snippetUndoManager.canUndo)
        XCTAssertEqual(
            controller.snippetUndoManager.undoActionName,
            LocalizationManager.shared.s("manager.undo.reorder")
        )
        controller.snippetUndoManager.undo()
        waitUntil { controller.snippets.map(\.id) == [sB.id, sA.id, sC.id] }
        XCTAssertEqual(controller.snippets.map(\.id), [sB.id, sA.id, sC.id])

        XCTAssertTrue(controller.snippetUndoManager.canRedo)
        controller.snippetUndoManager.redo()
        waitUntil { controller.snippets.map(\.id) == [sC.id, sB.id, sA.id] }
        XCTAssertEqual(controller.snippets.map(\.id), [sC.id, sB.id, sA.id])
    }

    func testSnippetReorderEligibilityBlocksNonManualFilteredAndNonLeafViews() throws {
        let sA = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "A")
        let sB = SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "B")
        let parent = SnippetGroup(name: "Work", snippets: [sA, sB])
        let child = SnippetGroup(name: "SQL", snippets: [SnippetModel(title: "Select", triggerKeyword: ";s", replacementText: "SELECT")], parentID: parent.id)
        let leaf = SnippetGroup(name: "Personal", snippets: [sA, sB])

        let (controller, window, _) = try makeManager(groups: [parent, child, leaf])
        defer { window.close() }

        let downEvent = try makeKeyEvent(
            character: "",
            keyCode: kVK_DownArrow,
            modifiers: [.option, .command],
            windowNumber: window.windowNumber
        )

        // Parent group with children is not a leaf group -> disallowed.
        controller.sortMode = .manual
        controller.sidebarSelection = .group(parent.id)
        controller.selectSidebarRow(for: .group(parent.id))
        controller.applyFilterAndReloadTable()
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertFalse(controller.canReorderSnippets)
        XCTAssertFalse(controller.handleSnippetKeyDown(downEvent))

        // Switch to leaf group -> allowed, then verify non-manual sort and filters block it.
        controller.sidebarSelection = .group(leaf.id)
        controller.selectSidebarRow(for: .group(leaf.id))
        controller.applyFilterAndReloadTable()
        XCTAssertTrue(controller.canReorderSnippets)

        controller.sortMode = .title
        controller.applyFilterAndReloadTable()
        XCTAssertFalse(controller.canReorderSnippets)
        controller.menuNeedsUpdate(controller.snippetContextMenu)
        XCTAssertNil(controller.snippetContextMenu.items.first { $0.title == LocalizationManager.shared.s("manager.moveUp") })

        controller.sortMode = .manual
        controller.filterField.stringValue = "Alpha"
        controller.applyFilterAndReloadTable()
        XCTAssertFalse(controller.canReorderSnippets)

        controller.filterField.stringValue = ""
        controller.activeFilter = .enabled
        controller.applyFilterAndReloadTable()
        XCTAssertFalse(controller.canReorderSnippets)
    }

    func testSnippetContextMenuShowsBoundaryAwareReorderItems() throws {
        let sA = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "A")
        let sB = SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "B")
        let sC = SnippetModel(title: "Gamma", triggerKeyword: ";c", replacementText: "C")
        let group = SnippetGroup(name: "General", snippets: [sA, sB, sC])

        let (controller, window, _) = try makeManager(groups: [group])
        defer { window.close() }

        controller.sortMode = .manual
        controller.sidebarSelection = .group(group.id)
        controller.selectSidebarRow(for: .group(group.id))
        controller.applyFilterAndReloadTable()

        let moveUpTitle = LocalizationManager.shared.s("manager.moveUp")
        let moveDownTitle = LocalizationManager.shared.s("manager.moveDown")

        // Row 0: Move Up disabled, Move Down enabled.
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.menuNeedsUpdate(controller.snippetContextMenu)
        XCTAssertEqual(controller.snippetContextMenu.items.first { $0.title == moveUpTitle }?.isEnabled, false)
        XCTAssertEqual(controller.snippetContextMenu.items.first { $0.title == moveDownTitle }?.isEnabled, true)

        // Row 1: Both enabled.
        controller.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        controller.menuNeedsUpdate(controller.snippetContextMenu)
        XCTAssertEqual(controller.snippetContextMenu.items.first { $0.title == moveUpTitle }?.isEnabled, true)
        XCTAssertEqual(controller.snippetContextMenu.items.first { $0.title == moveDownTitle }?.isEnabled, true)

        // Row 2: Move Up enabled, Move Down disabled.
        controller.tableView.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        controller.menuNeedsUpdate(controller.snippetContextMenu)
        XCTAssertEqual(controller.snippetContextMenu.items.first { $0.title == moveUpTitle }?.isEnabled, true)
        XCTAssertEqual(controller.snippetContextMenu.items.first { $0.title == moveDownTitle }?.isEnabled, false)
    }

    // MARK: - Group Reorder, Reparent & Validation

    func testGroupSiblingReorderKeyboardShortcutsMenuAndUndoRedo() throws {
        let gA = SnippetGroup(name: "Alpha")
        let gB = SnippetGroup(name: "Beta")
        let gC = SnippetGroup(name: "Gamma")

        let (controller, window, _) = try makeManager(groups: [gA, gB, gC])
        defer { window.close() }

        controller.selectSidebarRow(for: .group(gB.id))
        window.makeFirstResponder(controller.groupOutline)

        let upEvent = try makeKeyEvent(
            character: "",
            keyCode: kVK_UpArrow,
            modifiers: [.option, .command, .numericPad, .function],
            windowNumber: window.windowNumber
        )

        var announced: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announced.append(message)
        }

        XCTAssertTrue(controller.handleGroupKeyDown(upEvent))
        waitUntil { controller.groupTree.rootGroups().map(\.id) == [gB.id, gA.id, gC.id] }

        XCTAssertEqual(controller.groupTree.rootGroups().map(\.id), [gB.id, gA.id, gC.id])
        XCTAssertEqual(controller.selectedGroupID, gB.id)
        XCTAssertTrue(window.firstResponder === controller.groupOutline)
        XCTAssertTrue(announced.contains { $0.contains("Beta") && $0.contains("1") && $0.contains("3") })

        // Boundary guard at index 0.
        XCTAssertFalse(controller.handleGroupKeyDown(upEvent))

        // Context menu boundary states & Move to Parent submenu.
        controller.menuNeedsUpdate(controller.groupContextMenu)
        XCTAssertEqual(
            controller.groupContextMenu.items.first { $0.title == LocalizationManager.shared.s("manager.moveUp") }?.isEnabled,
            false
        )
        XCTAssertEqual(
            controller.groupContextMenu.items.first { $0.title == LocalizationManager.shared.s("manager.moveDown") }?.isEnabled,
            true
        )
        let moveToParentItem = controller.groupContextMenu.items.first {
            $0.title == LocalizationManager.shared.s("manager.group.moveToParent")
        }
        XCTAssertNotNil(moveToParentItem?.submenu)
        XCTAssertEqual(moveToParentItem?.submenu?.items.map(\.title), ["Alpha", "Gamma"])

        // Undo & Redo round trip.
        XCTAssertEqual(
            controller.snippetUndoManager.undoActionName,
            LocalizationManager.shared.s("manager.undo.reorderGroups")
        )
        controller.snippetUndoManager.undo()
        waitUntil { controller.groupTree.rootGroups().map(\.id) == [gA.id, gB.id, gC.id] }
        XCTAssertEqual(controller.groupTree.rootGroups().map(\.id), [gA.id, gB.id, gC.id])

        controller.snippetUndoManager.redo()
        waitUntil { controller.groupTree.rootGroups().map(\.id) == [gB.id, gA.id, gC.id] }
        XCTAssertEqual(controller.groupTree.rootGroups().map(\.id), [gB.id, gA.id, gC.id])
    }

    func testGroupReparentMenuShortcutValidationAndOversizedTriggerWarning() throws {
        let longPrefix = String(repeating: "p", count: 55)
        let rootA = SnippetGroup(name: "RootA", triggerPrefix: longPrefix)
        let rootB = SnippetGroup(name: "RootB")
        let childB = SnippetGroup(name: "ChildB", parentID: rootB.id)
        let grandChildB = SnippetGroup(name: "GrandChildB", parentID: childB.id)
        let leafWithTrigger = SnippetGroup(
            name: "Leaf",
            snippets: [SnippetModel(title: "Long", triggerKeyword: "1234567890", replacementText: "Body")],
            parentID: rootB.id
        )

        let (controller, window, _) = try makeManager(groups: [rootA, rootB, childB, grandChildB, leafWithTrigger])
        defer { window.close() }

        // Control-Command-M on a nested group opens Move to Parent menu containing Top Level.
        controller.selectSidebarRow(for: .group(leafWithTrigger.id))
        var presentedMenu: NSMenu?
        var presentedHost: NSView?
        controller.presentMoveGroupToParentMenuOverrideForTesting = { menu, _, host in
            presentedMenu = menu
            presentedHost = host
        }

        let moveEvent = try makeKeyEvent(
            character: "m",
            keyCode: kVK_ANSI_M,
            modifiers: [.control, .command],
            windowNumber: window.windowNumber
        )
        XCTAssertTrue(controller.handleGroupKeyDown(moveEvent))
        XCTAssertTrue(presentedHost === controller.groupOutline)
        XCTAssertEqual(presentedMenu?.items.first?.title, LocalizationManager.shared.s("manager.group.topLevel"))

        // Reparenting Leaf under RootA exceeds 64-char trigger limit (55 + 10 = 65) -> accessible warning.
        var warnedTitles: [String] = []
        #if DEBUG
        DevTypeAlert.presenterOverride = { title, _, _, _, _, _ in
            warnedTitles.append(title)
        }
        #endif
        var announcedErrors: [(String, NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announcedErrors.append((message, priority))
        }

        XCTAssertFalse(controller.moveGroup(leafWithTrigger.id, toParent: rootA.id, preserveOutlineFocus: true))
        XCTAssertEqual(warnedTitles, [LocalizationManager.shared.s("manager.group.reparent.tooLong.title")])
        XCTAssertTrue(announcedErrors.contains { $0.1 == .high })

        // Reparenting Leaf under GrandChildB exceeds maxNestingDepth (3) -> accessible warning.
        warnedTitles.removeAll()
        announcedErrors.removeAll()
        XCTAssertFalse(controller.moveGroup(leafWithTrigger.id, toParent: grandChildB.id, preserveOutlineFocus: true))
        XCTAssertEqual(warnedTitles, [LocalizationManager.shared.s("manager.group.reparent.invalidDepth.title")])
        XCTAssertTrue(announcedErrors.contains { $0.1 == .high })

        // Promoting Leaf to Top Level succeeds and supports Undo/Redo.
        XCTAssertTrue(controller.moveGroup(leafWithTrigger.id, toParent: nil, preserveOutlineFocus: true))
        waitUntil { controller.groupTree.effectiveParentID(for: leafWithTrigger.id) == nil }
        XCTAssertNil(controller.groupTree.effectiveParentID(for: leafWithTrigger.id))

        // The store's change notice can refresh the tree a run loop turn before the move's
        // completion registers its undo.
        waitUntil { controller.snippetUndoManager.canUndo }
        controller.snippetUndoManager.undo()
        waitUntil { controller.groupTree.effectiveParentID(for: leafWithTrigger.id) == rootB.id }
        XCTAssertEqual(controller.groupTree.effectiveParentID(for: leafWithTrigger.id), rootB.id)
    }

    // MARK: - GroupEditorSheet Parent Picker

    func testGroupEditorSheetParentPickerUpdatesAffixPreviewValidatesAndSavesParentID() throws {
        let workID = UUID()
        let longID = UUID()
        let existing = SnippetGroup(name: "SQL", triggerPrefix: "sql.", triggerSuffix: ";")
        let options = [
            GroupParentOption(id: nil, title: "Top Level", inheritedAffixes: ("", "")),
            GroupParentOption(id: workID, title: "Work", inheritedAffixes: (":w.", "")),
            GroupParentOption(id: longID, title: "Long", inheritedAffixes: (String(repeating: "x", count: 60), ""))
        ]

        var savedDraft: GroupDraft?
        GroupEditorSheet.present(
            from: nil,
            existing: existing,
            inheritedAffixes: ("", ""),
            parentOptions: options,
            initialParentID: nil,
            validate: { _ in nil },
            validateDraft: { draft in
                draft.parentID == longID ? "Too long" : nil
            },
            completion: { savedDraft = $0 }
        )

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)) == "GroupEditorKeyablePanel"
            }
        )
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let parentPopup = try XCTUnwrap(
            views.compactMap { $0 as? NSPopUpButton }.first {
                $0.identifier?.rawValue == "groupeditor.parentPopup"
            }
        )
        let previewLabel = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first {
                $0.identifier?.rawValue == "groupeditor.inheritedAffixesLabel"
            }
        )
        let saveButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("saveTapped")
            }
        )

        XCTAssertEqual(parentPopup.numberOfItems, 3)
        XCTAssertEqual(parentPopup.indexOfSelectedItem, 0)

        // Selecting Long parent triggers validateDraft error on Save and keeps sheet open.
        parentPopup.selectItem(at: 2)
        parentPopup.sendAction(parentPopup.action, to: parentPopup.target)
        saveButton.performClick(nil)
        XCTAssertNil(savedDraft)

        // Selecting Work updates inherited affix preview live and saves parentID.
        parentPopup.selectItem(at: 1)
        parentPopup.sendAction(parentPopup.action, to: parentPopup.target)
        XCTAssertFalse(previewLabel.isHidden)
        XCTAssertTrue(previewLabel.stringValue.contains(":w."))
        XCTAssertTrue(previewLabel.stringValue.contains(":w.sql.<trigger>;"))

        saveButton.performClick(nil)
        let draft = try XCTUnwrap(savedDraft)
        XCTAssertEqual(draft.parentID, workID)
    }

    // MARK: - VoiceOver Custom Actions

    func testSnippetRowViewAndGroupRowViewAccessibilityCustomActionsReflectEligibilityAndBoundaries() throws {
        let sA = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "A")
        let sB = SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "B")
        let sC = SnippetModel(title: "Gamma", triggerKeyword: ";c", replacementText: "C")
        let groupA = SnippetGroup(name: "GroupA", snippets: [sA, sB, sC])
        let groupB = SnippetGroup(name: "GroupB")
        let childB = SnippetGroup(name: "ChildB", parentID: groupB.id)

        let (controller, window, _) = try makeManager(groups: [groupA, groupB, childB])
        defer { window.close() }

        let loc = LocalizationManager.shared
        controller.sortMode = .manual
        controller.sidebarSelection = .group(groupA.id)
        controller.selectSidebarRow(for: .group(groupA.id))
        controller.applyFilterAndReloadTable()

        // Snippet rows: boundary-accurate custom actions.
        let row0 = try XCTUnwrap(controller.tableView(controller.tableView, viewFor: nil, row: 0) as? SnippetRowView)
        let row1 = try XCTUnwrap(controller.tableView(controller.tableView, viewFor: nil, row: 1) as? SnippetRowView)
        let row2 = try XCTUnwrap(controller.tableView(controller.tableView, viewFor: nil, row: 2) as? SnippetRowView)

        XCTAssertEqual(row0.accessibilityCustomActions()?.map(\.name), [loc.s("ax.action.moveDown")])
        XCTAssertEqual(
            row1.accessibilityCustomActions()?.map(\.name),
            [loc.s("ax.action.moveUp"), loc.s("ax.action.moveDown")]
        )
        XCTAssertEqual(row2.accessibilityCustomActions()?.map(\.name), [loc.s("ax.action.moveUp")])

        // Group rows: sibling boundaries, Promote to Top Level on nested group, nil on smart views.
        let allNode = controller.sidebarNode(for: .allSnippets)
        let allRow = try XCTUnwrap(controller.outlineView(controller.groupOutline, viewFor: nil, item: allNode) as? GroupRowView)
        XCTAssertNil(allRow.accessibilityCustomActions())

        let groupANode = controller.sidebarNode(for: .group(groupA.id))
        let groupARow = try XCTUnwrap(controller.outlineView(controller.groupOutline, viewFor: nil, item: groupANode) as? GroupRowView)
        XCTAssertEqual(groupARow.accessibilityCustomActions()?.map(\.name), [loc.s("ax.action.moveDown")])

        let groupBNode = controller.sidebarNode(for: .group(groupB.id))
        let groupBRow = try XCTUnwrap(controller.outlineView(controller.groupOutline, viewFor: nil, item: groupBNode) as? GroupRowView)
        XCTAssertEqual(groupBRow.accessibilityCustomActions()?.map(\.name), [loc.s("ax.action.moveUp")])

        let childBNode = controller.sidebarNode(for: .group(childB.id))
        let childBRow = try XCTUnwrap(controller.outlineView(controller.groupOutline, viewFor: nil, item: childBNode) as? GroupRowView)
        XCTAssertEqual(childBRow.accessibilityCustomActions()?.map(\.name), [loc.s("ax.action.promoteToTopLevel")])
    }
}
