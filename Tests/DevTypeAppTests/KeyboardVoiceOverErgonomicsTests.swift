import AppKit
import Carbon.HIToolbox
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class KeyboardVoiceOverErgonomicsTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
    }

    // MARK: - Helpers

    private func makeStore(
        snippets: [SnippetModel] = [],
        secrets: [SecretModel] = []
    ) throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeyboardVoiceOverErgonomicsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "KeyboardVoiceOverErgonomicsTests.\(UUID().uuidString)"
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
        let groups = snippets.isEmpty ? [] : [SnippetGroup(name: "General", snippets: snippets)]
        let document = SnippetDocument(groups: groups, secrets: secrets)
        let outcome = store.saveGroups(document.transactionGroups)
        XCTAssertTrue(outcome.didSave)
        return store
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func walkKeyViewLoop(startingAt start: NSView, limit: Int = 32) -> [NSView] {
        var visited: [NSView] = [start]
        var current = start.nextKeyView
        while let next = current, next !== start, visited.count < limit {
            visited.append(next)
            current = next.nextKeyView
        }
        return visited
    }

    private func makeCommandKeyEvent(
        character: String,
        keyCode: Int,
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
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

    // MARK: - TableSelectionRestoration

    func testSelectionRestorationPreservesSurvivingIDsFirst() {
        let a = UUID()
        let b = UUID()
        let c = UUID()

        let restored = TableSelectionRestoration.restoredSelection(
            previousIDs: [a, c],
            anchorRow: 0,
            newIDs: [b, c, a],
            clampWhenRemoved: true
        )
        XCTAssertEqual(restored, IndexSet([1, 2]))
    }

    func testSelectionRestorationClampsToAdjacentRowAfterMutation() {
        let a = UUID()
        let b = UUID()
        let c = UUID()

        // Removing middle row (index 1) selects the new row at index 1.
        let middleRemoved = TableSelectionRestoration.restoredSelection(
            previousIDs: [b],
            anchorRow: 1,
            newIDs: [a, c],
            clampWhenRemoved: true
        )
        XCTAssertEqual(middleRemoved, IndexSet(integer: 1))

        // Removing last row (index 2) clamps to new last row (index 1).
        let lastRemoved = TableSelectionRestoration.restoredSelection(
            previousIDs: [c],
            anchorRow: 2,
            newIDs: [a, b],
            clampWhenRemoved: true
        )
        XCTAssertEqual(lastRemoved, IndexSet(integer: 1))

        // Removing all rows leaves selection empty.
        let allRemoved = TableSelectionRestoration.restoredSelection(
            previousIDs: [a],
            anchorRow: 0,
            newIDs: [],
            clampWhenRemoved: true
        )
        XCTAssertTrue(allRemoved.isEmpty)
    }

    func testSelectionRestorationLeavesSelectionEmptyWhenFilteringRemovesRow() {
        let a = UUID()
        let b = UUID()

        let filteredOut = TableSelectionRestoration.restoredSelection(
            previousIDs: [a],
            anchorRow: 0,
            newIDs: [b],
            clampWhenRemoved: false
        )
        XCTAssertTrue(filteredOut.isEmpty)

        // Empty previous selection never invents a selection even when clamping is enabled.
        let noPriorSelection = TableSelectionRestoration.restoredSelection(
            previousIDs: Set<UUID>(),
            anchorRow: nil,
            newIDs: [a, b],
            clampWhenRemoved: true
        )
        XCTAssertTrue(noPriorSelection.isEmpty)
    }

    // MARK: - VoiceOverAnnouncementCoordinator

    func testAnnouncementCoordinatorCoalescesBurstsAndDeduplicates() {
        var posted: [(String, NSAccessibilityPriorityLevel)] = []
        var scheduled: [(id: Int, cancelled: Bool, block: () -> Void)] = []
        var nextID = 0

        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                posted.append((message, priority))
            },
            schedule: { _, block in
                let id = nextID
                nextID += 1
                scheduled.append((id: id, cancelled: false, block: block))
                return {
                    if let idx = scheduled.firstIndex(where: { $0.id == id }) {
                        scheduled[idx].cancelled = true
                    }
                }
            }
        )

        coordinator.announceCoalesced("10 results")
        coordinator.announceCoalesced("4 results")
        coordinator.announceCoalesced("2 results")

        XCTAssertEqual(scheduled.count, 3)
        XCTAssertTrue(scheduled[0].cancelled)
        XCTAssertTrue(scheduled[1].cancelled)
        XCTAssertFalse(scheduled[2].cancelled)

        // Running only the active scheduled block posts the latest message once.
        for item in scheduled where !item.cancelled {
            item.block()
        }
        XCTAssertEqual(posted.map(\.0), ["2 results"])

        // Repeating the same message is deduplicated.
        coordinator.announceCoalesced("2 results")
        scheduled.last?.block()
        XCTAssertEqual(posted.map(\.0), ["2 results"])

        // Blank announcements are ignored.
        coordinator.announceImmediate("   ")
        XCTAssertEqual(posted.map(\.0), ["2 results"])

        // Immediate announcement cancels pending coalesced announcement and posts right away.
        coordinator.announceCoalesced("5 results")
        let pendingIndex = scheduled.count - 1
        coordinator.announceImmediate("Actions menu opened, 3 options. Run Snippet")
        XCTAssertTrue(scheduled[pendingIndex].cancelled)
        XCTAssertEqual(
            posted.map(\.0),
            ["2 results", "Actions menu opened, 3 options. Run Snippet"]
        )

        // Resetting with clearHistory allows the same announcement again.
        coordinator.reset(clearHistory: true)
        coordinator.announceImmediate("Actions menu opened, 3 options. Run Snippet")
        XCTAssertEqual(posted.count, 3)
    }

    // MARK: - KeyboardNavigation

    private func keyDown(
        _ character: String,
        keyCode: Int,
        modifiers: NSEvent.ModifierFlags
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: character,
            charactersIgnoringModifiers: character,
            isARepeat: false,
            keyCode: UInt16(keyCode)
        ))
    }

    /// Caps Lock is not a chord modifier: ⌘F / ⌘N / ⌘C must still match with it on, while a
    /// real extra modifier (⌥, ⇧, ⌃) still rejects the shortcut.
    func testCommandShortcutsMatchWithCapsLockOn() throws {
        let capsCommand: NSEvent.ModifierFlags = [.command, .capsLock]
        XCTAssertTrue(KeyboardNavigation.matchesCommandKey(
            try keyDown("f", keyCode: kVK_ANSI_F, modifiers: capsCommand),
            character: "f",
            keyCode: kVK_ANSI_F
        ))
        XCTAssertTrue(KeyboardNavigation.isNewItemShortcut(
            try keyDown("n", keyCode: kVK_ANSI_N, modifiers: capsCommand)
        ))
        XCTAssertTrue(KeyboardNavigation.isCopyShortcut(
            try keyDown("c", keyCode: kVK_ANSI_C, modifiers: capsCommand)
        ))
        XCTAssertTrue(KeyboardNavigation.isCopyShortcut(
            try keyDown("c", keyCode: kVK_ANSI_C, modifiers: [.command, .numericPad, .function])
        ))
        for extra: NSEvent.ModifierFlags in [.option, .shift, .control] {
            XCTAssertFalse(KeyboardNavigation.isCopyShortcut(
                try keyDown("c", keyCode: kVK_ANSI_C, modifiers: [.command, .capsLock, extra])
            ))
        }
        XCTAssertFalse(KeyboardNavigation.isCopyShortcut(
            try keyDown("c", keyCode: kVK_ANSI_C, modifiers: [.capsLock])
        ))
    }

    // MARK: - Result-count announcements

    func testResultsCountAnnouncementIsPluralAware() {
        let loc = LocalizationManager.shared
        loc.language = .en
        XCTAssertEqual(VoiceOverAnnouncementCoordinator.resultsCountMessage(1), "1 result")
        XCTAssertEqual(VoiceOverAnnouncementCoordinator.resultsCountMessage(2), "2 results")
        XCTAssertEqual(VoiceOverAnnouncementCoordinator.resultsCountMessage(0), "0 results")
        for language: AppLanguage in [.ja, .ko] {
            loc.language = language
            defer { loc.language = .en }
            let one = VoiceOverAnnouncementCoordinator.resultsCountMessage(1)
            XCTAssertTrue(one.contains("1"), "\(language.rawValue): \(one)")
            XCTAssertFalse(one.contains("ax.announce"), "\(language.rawValue) rendered the raw key: \(one)")
        }
    }

    // MARK: - KeyViewLoop & SecretEditorController

    func testKeyViewLoopConnectsVisibleViewsCircularly() {
        let first = NSButton()
        let hidden = NSButton()
        hidden.isHidden = true
        let second = NSButton()
        let third = NSButton()

        KeyViewLoop.connect([first, hidden, second, third])

        XCTAssertTrue(first.nextKeyView === second)
        XCTAssertTrue(second.nextKeyView === third)
        XCTAssertTrue(third.nextKeyView === first)
        XCTAssertNil(hidden.nextKeyView)
    }

    func testKeyViewLoopSkipsHiddenAncestorsDisabledControlsAndClearsStaleLinks() {
        let first = NSButton()
        let disabled = NSButton()
        disabled.isEnabled = false
        disabled.nextKeyView = first

        let hiddenContainer = NSView()
        hiddenContainer.isHidden = true
        let childInHiddenAncestor = NSButton()
        hiddenContainer.addSubview(childInHiddenAncestor)
        childInHiddenAncestor.nextKeyView = first

        let nonFocusable = NSView()
        nonFocusable.nextKeyView = first

        let second = NSButton()

        let active = KeyViewLoop.connect([first, disabled, childInHiddenAncestor, nonFocusable, second])

        XCTAssertEqual(active.count, 2)
        XCTAssertTrue(active[0] === first)
        XCTAssertTrue(active[1] === second)
        XCTAssertTrue(first.nextKeyView === second)
        XCTAssertTrue(second.nextKeyView === first)
        XCTAssertNil(disabled.nextKeyView)
        XCTAssertNil(childInHiddenAncestor.nextKeyView)
        XCTAssertNil(nonFocusable.nextKeyView)
    }

    func testManagerListErgonomicsUpdateSelectionActionControlsReportsStateChanges() {
        let ergonomics = ManagerListErgonomics()
        let edit = NSButton()
        let delete = NSButton()

        XCTAssertTrue(ergonomics.updateSelectionActionControls([edit, delete], isEnabled: false))
        XCTAssertFalse(edit.isEnabled)
        XCTAssertFalse(delete.isEnabled)

        // Calling again with the same state reports no change.
        XCTAssertFalse(ergonomics.updateSelectionActionControls([edit, delete], isEnabled: false))

        XCTAssertTrue(ergonomics.updateSelectionActionControls([edit, delete], isEnabled: true))
        XCTAssertTrue(edit.isEnabled)
        XCTAssertTrue(delete.isEnabled)
        XCTAssertFalse(ergonomics.updateSelectionActionControls([edit, delete], isEnabled: true))
    }

    func testSecretEditorKeyViewLoopSurvivesSwapValueTwins() throws {
        let store = try makeStore()
        let editor = SecretEditorController(existing: nil, store: store, onDismiss: {})
        _ = editor.view

        let initialLoop = walkKeyViewLoop(startingAt: editor.nameField)
        XCTAssertEqual(initialLoop.count, 7)
        XCTAssertTrue(initialLoop.last?.nextKeyView === editor.nameField)
        XCTAssertTrue(initialLoop[1] === editor.valueField)
        XCTAssertFalse(initialLoop.contains(where: { $0 === editor.revealedField }))
        XCTAssertNotNil(editor.valueField.superview)
        XCTAssertNil(editor.revealedField.superview)

        let revealButton = try XCTUnwrap(
            descendants(of: editor.view)
                .compactMap { $0 as? NSButton }
                .first { $0.title == LocalizationManager.shared.s("secrets.value.show") }
        )

        // Toggle Show -> revealedField replaces valueField in the closed loop.
        revealButton.performClick(nil)

        let revealedLoop = walkKeyViewLoop(startingAt: editor.nameField)
        XCTAssertEqual(revealedLoop.count, 7)
        XCTAssertTrue(revealedLoop.last?.nextKeyView === editor.nameField)
        XCTAssertTrue(revealedLoop[1] === editor.revealedField)
        XCTAssertFalse(revealedLoop.contains(where: { $0 === editor.valueField }))
        XCTAssertNotNil(editor.revealedField.superview)
        XCTAssertNil(editor.valueField.superview)
        XCTAssertNil(editor.valueField.nextKeyView)

        // Toggle Hide -> valueField returns to the closed loop and revealedField is detached.
        revealButton.performClick(nil)

        let concealedLoop = walkKeyViewLoop(startingAt: editor.nameField)
        XCTAssertEqual(concealedLoop.count, 7)
        XCTAssertTrue(concealedLoop.last?.nextKeyView === editor.nameField)
        XCTAssertTrue(concealedLoop[1] === editor.valueField)
        XCTAssertFalse(concealedLoop.contains(where: { $0 === editor.revealedField }))
        XCTAssertNotNil(editor.valueField.superview)
        XCTAssertNil(editor.revealedField.superview)
        XCTAssertNil(editor.revealedField.nextKeyView)
    }

    // MARK: - SnippetManagerViewController

    func testSnippetManagerFilterChipsExposeAccessibleSelectionState() throws {
        let store = try makeStore(snippets: [
            SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "alpha")
        ])
        SnippetManagerViewController.libraryOverride = store
        defer { SnippetManagerViewController.libraryOverride = nil }

        let controller = SnippetManagerViewController()
        _ = controller.view

        let loc = LocalizationManager.shared
        let allButton = try XCTUnwrap(controller.filterChipButtons[.all])
        let enabledButton = try XCTUnwrap(controller.filterChipButtons[.enabled])

        // Mutually exclusive filter chips: never checkboxes reading "Enabled"/"Disabled"
        // (which collides with the "Enabled" filter's own name), but a selection state.
        for button in controller.filterChipButtons.values {
            XCTAssertNotEqual(button.accessibilityRole(), .checkBox)
        }
        XCTAssertTrue(allButton.isAccessibilitySelected())
        XCTAssertEqual(allButton.accessibilityValue() as? String, loc.s("ax.selected"))
        XCTAssertFalse(enabledButton.isAccessibilitySelected())
        XCTAssertEqual(enabledButton.accessibilityValue() as? String, loc.s("ax.notSelected"))

        controller.filterChipTapped(enabledButton)

        XCTAssertFalse(allButton.isAccessibilitySelected())
        XCTAssertEqual(allButton.accessibilityValue() as? String, loc.s("ax.notSelected"))
        XCTAssertTrue(enabledButton.isAccessibilitySelected())
        XCTAssertEqual(enabledButton.accessibilityValue() as? String, loc.s("ax.selected"))
        XCTAssertEqual(
            controller.filterChipButtons.values.filter { $0.isAccessibilitySelected() }.count,
            1,
            "exactly one filter chip is selected at a time"
        )
    }

    func testSnippetManagerCommandFFocusesSearchAndHandoffMovesToTable() throws {
        let store = try makeStore(snippets: [
            SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "alpha"),
            SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "beta")
        ])
        SnippetManagerViewController.libraryOverride = store
        defer { SnippetManagerViewController.libraryOverride = nil }

        let controller = SnippetManagerViewController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        _ = controller.view

        // Command-F focuses the filter search field.
        let cmdF = try makeCommandKeyEvent(
            character: "f",
            keyCode: kVK_ANSI_F,
            windowNumber: window.windowNumber
        )
        XCTAssertTrue(controller.view.performKeyEquivalent(with: cmdF))
        XCTAssertTrue(
            window.firstResponder === controller.filterField ||
                window.firstResponder === controller.filterField.currentEditor()
        )

        // Typing a debounced query and pressing Down/Return flushes the filter and selects row 0.
        controller.filterField.stringValue = "Beta"
        controller.filterChanged()
        let handoff = try XCTUnwrap(controller.searchFieldHandoff)
        XCTAssertTrue(handoff.handoffToTable())
        XCTAssertEqual(controller.snippets.map(\.title), ["Beta"])
        XCTAssertEqual(controller.tableView.selectedRow, 0)
        XCTAssertTrue(window.firstResponder === controller.tableView)

        // Escape clears a non-empty query; a second Escape returns focus to the table.
        XCTAssertTrue(KeyboardNavigation.focusSearchField(controller.filterField))
        XCTAssertTrue(handoff.handleEscape())
        XCTAssertTrue(controller.filterField.stringValue.isEmpty)
        XCTAssertEqual(controller.snippets.count, 2)

        XCTAssertTrue(handoff.handleEscape())
        XCTAssertTrue(window.firstResponder === controller.tableView)
    }

    func testSnippetManagerClampsSelectionOnDeleteButNotOnSearchFilter() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "alpha")
        let second = SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "beta")
        let third = SnippetModel(title: "Gamma", triggerKeyword: ";g", replacementText: "gamma")
        let store = try makeStore(snippets: [first, second, third])
        SnippetManagerViewController.libraryOverride = store
        defer { SnippetManagerViewController.libraryOverride = nil }

        let controller = SnippetManagerViewController()
        _ = controller.view

        // Filtering out the selected row leaves selection empty.
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.filterField.stringValue = "Beta"
        controller.applyFilterAndReloadTable()
        XCTAssertEqual(controller.tableView.selectedRow, -1)

        // Clear filter, select last row (Gamma), and delete it via mutate -> clamps to row 1 (Beta).
        controller.clearFilter()
        controller.tableView.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        let deleted = expectation(description: "delete mutation completed")
        controller.mutate("Delete", completion: { _ in deleted.fulfill() }, { groups in
            groups[0].snippets.removeAll { $0.id == third.id }
        })
        wait(for: [deleted], timeout: 5)
        XCTAssertEqual(controller.snippets.count, 2)
        XCTAssertEqual(controller.tableView.selectedRow, 1)
        XCTAssertEqual(controller.snippets[1].id, second.id)
    }

    func testSnippetManagerDisablesEditAndDeleteWhenSelectionCountIsNotOne() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "alpha")
        let second = SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "beta")
        let store = try makeStore(snippets: [first, second])
        SnippetManagerViewController.libraryOverride = store
        defer { SnippetManagerViewController.libraryOverride = nil }

        let controller = SnippetManagerViewController()
        _ = controller.view

        let editButton = try XCTUnwrap(controller.keyLoopEditSnippetButton)
        let deleteButton = try XCTUnwrap(controller.keyLoopDeleteSnippetButton)

        // Initial load with zero rows selected: Edit and Delete are disabled and excluded from Tab traversal.
        XCTAssertEqual(controller.tableView.selectedRowIndexes.count, 0)
        XCTAssertFalse(editButton.isEnabled)
        XCTAssertFalse(deleteButton.isEnabled)
        let initialLoop = walkKeyViewLoop(startingAt: controller.tableView)
        XCTAssertFalse(initialLoop.contains(where: { $0 === editButton }))
        XCTAssertFalse(initialLoop.contains(where: { $0 === deleteButton }))
        XCTAssertNil(editButton.nextKeyView)
        XCTAssertNil(deleteButton.nextKeyView)

        // Selecting a single row enables Edit and Delete and includes them in the key-view loop.
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: controller.tableView))
        XCTAssertTrue(editButton.isEnabled)
        XCTAssertTrue(deleteButton.isEnabled)
        let singleSelectionLoop = walkKeyViewLoop(startingAt: controller.tableView)
        XCTAssertTrue(singleSelectionLoop.contains(where: { $0 === editButton }))
        XCTAssertTrue(singleSelectionLoop.contains(where: { $0 === deleteButton }))

        // Selecting multiple rows (bulk mode) disables Edit and Delete and excludes them from Tab traversal.
        controller.tableView.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        controller.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: controller.tableView))
        XCTAssertFalse(editButton.isEnabled)
        XCTAssertFalse(deleteButton.isEnabled)
        let multiSelectionLoop = walkKeyViewLoop(startingAt: controller.tableView)
        XCTAssertFalse(multiSelectionLoop.contains(where: { $0 === editButton }))
        XCTAssertFalse(multiSelectionLoop.contains(where: { $0 === deleteButton }))
        XCTAssertNil(editButton.nextKeyView)
        XCTAssertNil(deleteButton.nextKeyView)

        // Filtering out the selected row on reload clears selection and disables Edit and Delete again.
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: controller.tableView))
        XCTAssertTrue(editButton.isEnabled)
        controller.filterField.stringValue = "Beta"
        controller.applyFilterAndReloadTable()
        XCTAssertEqual(controller.tableView.selectedRowIndexes.count, 0)
        XCTAssertFalse(editButton.isEnabled)
        XCTAssertFalse(deleteButton.isEnabled)
        let filteredLoop = walkKeyViewLoop(startingAt: controller.tableView)
        XCTAssertFalse(filteredLoop.contains(where: { $0 === editButton }))
        XCTAssertFalse(filteredLoop.contains(where: { $0 === deleteButton }))
        XCTAssertNil(editButton.nextKeyView)
        XCTAssertNil(deleteButton.nextKeyView)
    }

    // MARK: - SecretManagerViewController

    func testSecretManagerCommandFAndResponderCopyRespectFirstResponder() throws {
        let enabledSecret = SecretModel(title: "Alpha", enabled: true)
        let disabledSecret = SecretModel(title: "Beta", enabled: false)
        let store = try makeStore(secrets: [enabledSecret, disabledSecret])
        var copied: [UUID] = []
        let manager = SecretManagerViewController(
            store: store,
            onCopy: { copied.append($0.id) },
            onRepair: {}
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = manager
        _ = manager.view

        let views = descendants(of: manager.view)
        let search = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)

        // Verify closed nextKeyView loop includes search and table.
        let loop = walkKeyViewLoop(startingAt: search)
        XCTAssertTrue(loop.contains(where: { $0 === table }))
        XCTAssertTrue(loop.last?.nextKeyView === search)

        // Command-F focuses search.
        let cmdF = try makeCommandKeyEvent(
            character: "f",
            keyCode: kVK_ANSI_F,
            windowNumber: window.windowNumber
        )
        XCTAssertTrue(manager.view.performKeyEquivalent(with: cmdF))
        XCTAssertTrue(
            window.firstResponder === search ||
                window.firstResponder === search.currentEditor()
        )

        // Select enabled secret, but keep search focused: responder copy(_:) must not copy secret.
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let copyMenuItem = NSMenuItem(
            title: "Copy",
            action: #selector(NSText.copy(_:)),
            keyEquivalent: "c"
        )
        XCTAssertFalse(manager.validateMenuItem(copyMenuItem))
        manager.copy(nil)
        XCTAssertTrue(copied.isEmpty)

        // Focus table: responder copy(_:) copies the enabled secret.
        window.makeFirstResponder(table)
        XCTAssertTrue(manager.validateMenuItem(copyMenuItem))
        manager.copy(nil)
        XCTAssertEqual(copied, [enabledSecret.id])

        // Disabled secret cannot be copied via responder copy(_:).
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertFalse(manager.validateMenuItem(copyMenuItem))
        manager.copy(nil)
        XCTAssertEqual(copied, [enabledSecret.id])
    }

    // MARK: - Extended KeyboardNavigation & Snippet Manager Ergonomics

    func testKeyboardNavigationSelectAllDuplicateAndUnmodifiedActionKeys() throws {
        // Non-QWERTY layout: AZERTY sends "a" from physical Q keyCode.
        let azertyCmdA = try keyDown("a", keyCode: kVK_ANSI_Q, modifiers: [.command, .capsLock])
        XCTAssertTrue(KeyboardNavigation.isSelectAllShortcut(azertyCmdA))
        XCTAssertFalse(KeyboardNavigation.isDuplicateShortcut(azertyCmdA))

        // ANSI fallback when charactersIgnoringModifiers is empty.
        let fallbackCmdD = try keyDown("", keyCode: kVK_ANSI_D, modifiers: [.command, .capsLock])
        XCTAssertTrue(KeyboardNavigation.isDuplicateShortcut(fallbackCmdD))
        XCTAssertFalse(KeyboardNavigation.isSelectAllShortcut(fallbackCmdD))

        // Extra chord modifiers reject Command+A / Command+D.
        for extra: NSEvent.ModifierFlags in [.option, .shift, .control] {
            XCTAssertFalse(KeyboardNavigation.isSelectAllShortcut(
                try keyDown("a", keyCode: kVK_ANSI_A, modifiers: [.command, extra])
            ))
            XCTAssertFalse(KeyboardNavigation.isDuplicateShortcut(
                try keyDown("d", keyCode: kVK_ANSI_D, modifiers: [.command, extra])
            ))
        }

        // Unmodified action keys succeed with Caps Lock, numericPad, and function flags.
        XCTAssertTrue(KeyboardNavigation.isDeleteKey(
            try keyDown("\u{8}", keyCode: kVK_Delete, modifiers: [.capsLock])
        ))
        XCTAssertTrue(KeyboardNavigation.isDeleteKey(
            try keyDown("\u{7F}", keyCode: kVK_ForwardDelete, modifiers: [.capsLock, .function])
        ))
        XCTAssertTrue(KeyboardNavigation.isConfirmKey(
            try keyDown("\r", keyCode: kVK_Return, modifiers: [.capsLock])
        ))
        XCTAssertTrue(KeyboardNavigation.isConfirmKey(
            try keyDown("\r", keyCode: kVK_ANSI_KeypadEnter, modifiers: [.capsLock, .numericPad])
        ))
        XCTAssertTrue(KeyboardNavigation.isSpaceKey(
            try keyDown(" ", keyCode: kVK_Space, modifiers: [.capsLock])
        ))

        // Chord modifiers reject unmodified action keys.
        for mod: NSEvent.ModifierFlags in [.command, .option, .control, .shift] {
            XCTAssertFalse(KeyboardNavigation.isDeleteKey(
                try keyDown("\u{8}", keyCode: kVK_Delete, modifiers: [mod])
            ))
            XCTAssertFalse(KeyboardNavigation.isConfirmKey(
                try keyDown("\r", keyCode: kVK_Return, modifiers: [mod])
            ))
            XCTAssertFalse(KeyboardNavigation.isSpaceKey(
                try keyDown(" ", keyCode: kVK_Space, modifiers: [mod])
            ))
        }
    }

    // MARK: - Preferences Sidebar Accessibility, Arrow Navigation & Key-View Loop

    func testPreferencesSidebarRadioRoleArrowNavigationAndKeyViewLoop() throws {
        let controller = PreferencesViewController(hotkeyManager: nil)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 680),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        _ = controller.view

        let rows = controller.navRows
        XCTAssertGreaterThanOrEqual(rows.count, 3)

        for row in rows {
            XCTAssertEqual(row.accessibilityRole(), .radioButton)
            XCTAssertEqual(row.isAccessibilitySelected(), row.tab == controller.selectedTab)
        }

        // Down Arrow moves selection to the next tab and updates focus + accessibility selection.
        let downEvent = try keyDown("", keyCode: kVK_DownArrow, modifiers: [.numericPad, .function])
        rows[0].keyDown(with: downEvent)
        XCTAssertEqual(controller.selectedTab, rows[1].tab)
        XCTAssertFalse(rows[0].isAccessibilitySelected())
        XCTAssertTrue(rows[1].isAccessibilitySelected())
        XCTAssertTrue(window.firstResponder === rows[1])

        // Up Arrow moves back to the first tab.
        let upEvent = try keyDown("", keyCode: kVK_UpArrow, modifiers: [.numericPad, .function])
        rows[1].keyDown(with: upEvent)
        XCTAssertEqual(controller.selectedTab, rows[0].tab)
        XCTAssertTrue(rows[0].isAccessibilitySelected())

        // End jumps to last tab; Home jumps back to first tab.
        let endEvent = try keyDown("", keyCode: kVK_End, modifiers: [.function])
        rows[0].keyDown(with: endEvent)
        XCTAssertEqual(controller.selectedTab, rows.last?.tab)

        let homeEvent = try keyDown("", keyCode: kVK_Home, modifiers: [.function])
        rows.last?.keyDown(with: homeEvent)
        XCTAssertEqual(controller.selectedTab, rows[0].tab)

        // Switching to Snippets connects sidebar rows and active pane controls into a closed loop.
        controller.select(.snippets)
        let loop = walkKeyViewLoop(startingAt: rows[0], limit: 128)
        XCTAssertTrue(loop.last?.nextKeyView === rows[0], "Preferences key-view loop must close back to the first sidebar row.")
        for row in rows {
            XCTAssertTrue(loop.contains(where: { $0 === row }))
        }
        XCTAssertGreaterThan(loop.count, rows.count, "Closed key-view loop must include active pane controls.")
    }

    // MARK: - Shortcut Reference Ergonomics & Row Accessibility

    private final class CloseSpyWindow: NSWindow {
        var didClose = false
        override func close() {
            didClose = true
            super.close()
        }
    }

    func testShortcutReferenceInitialFocusCommandFHandoffEscapeAndRowLabels() throws {
        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        var scheduled: [() -> Void] = []
        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                announced.append((message, priority))
            },
            schedule: { _, block in
                scheduled.append(block)
                return {}
            }
        )
        let controller = ShortcutReferenceViewController(
            localization: .shared,
            announcementCoordinator: coordinator
        )
        let window = CloseSpyWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        // The second Escape closes this window; a window the test owns must not also be
        // released by AppKit on close, or the autorelease pool over-releases it after the test.
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        _ = controller.view
        controller.viewWillAppear()
        controller.viewDidAppear()
        defer { controller.viewWillDisappear() }

        // Initial appearance and localization refresh must not emit unsolicited search announcements.
        XCTAssertTrue(scheduled.isEmpty)
        XCTAssertTrue(announced.isEmpty)
        XCTAssertTrue(controller.focusManager.isAttached)
        XCTAssertTrue(window.initialFirstResponder === controller.searchField)

        // Table uses regular selection highlight with RoundedSelectionRowView dequeuing.
        XCTAssertEqual(controller.tableView.selectionHighlightStyle, .regular)
        let rowView = try XCTUnwrap(controller.tableView(controller.tableView, rowViewForRow: 0))
        XCTAssertTrue(rowView is RoundedSelectionRowView)
        XCTAssertEqual(rowView.identifier, RoundedSelectionRowView.reuseIdentifier)

        // Shared window controller configures initialFirstResponder on searchField.
        if let sharedWindow = ShortcutReferenceWindowController.shared.window,
           let sharedVC = sharedWindow.contentViewController as? ShortcutReferenceViewController {
            XCTAssertTrue(sharedWindow.initialFirstResponder === sharedVC.searchField)
        }

        // Closed key-view loop connects searchField -> tableView -> openHotkeysButton -> searchField.
        let loop = walkKeyViewLoop(startingAt: controller.searchField)
        XCTAssertEqual(loop.count, 3)
        XCTAssertTrue(loop[0] === controller.searchField)
        XCTAssertTrue(loop[1] === controller.tableView)
        XCTAssertTrue(loop.last?.nextKeyView === controller.searchField)

        // Command+F focuses searchField.
        let cmdF = try makeCommandKeyEvent(
            character: "f",
            keyCode: kVK_ANSI_F,
            windowNumber: window.windowNumber
        )
        XCTAssertTrue(controller.view.performKeyEquivalent(with: cmdF))
        XCTAssertTrue(
            window.firstResponder === controller.searchField ||
                window.firstResponder === controller.searchField.currentEditor()
        )

        // Handoff moves focus from searchField to tableView and selects row 0.
        let handoff = try XCTUnwrap(controller.searchFieldHandoff)
        XCTAssertTrue(handoff.handoffToTable())
        XCTAssertTrue(window.firstResponder === controller.tableView)
        XCTAssertEqual(controller.tableView.selectedRow, 0)

        // Live search announces coalesced result count, and refreshLocalization stays silent.
        controller.searchField.stringValue = "Duplicate"
        _ = controller.searchField.sendAction(controller.searchField.action, to: controller.searchField.target)
        let matchedCount = controller.numberOfRows(in: controller.tableView)
        XCTAssertGreaterThan(matchedCount, 0)
        XCTAssertEqual(scheduled.count, 1)
        scheduled.last?()
        XCTAssertEqual(
            announced.last?.0,
            VoiceOverAnnouncementCoordinator.resultsCountMessage(matchedCount, localization: .shared)
        )

        let scheduledBeforeRefresh = scheduled.count
        controller.refreshLocalization()
        XCTAssertEqual(scheduled.count, scheduledBeforeRefresh)

        // Unmatched query excludes empty tableView from Tab loop and announces empty-state title + hint.
        controller.searchField.stringValue = "no-such-shortcut-xyz-9876"
        _ = controller.searchField.sendAction(controller.searchField.action, to: controller.searchField.target)
        XCTAssertEqual(controller.numberOfRows(in: controller.tableView), 0)
        let emptyLoop = walkKeyViewLoop(startingAt: controller.searchField)
        XCTAssertEqual(emptyLoop.count, 2)
        XCTAssertTrue(emptyLoop[0] === controller.searchField)
        XCTAssertFalse(emptyLoop.contains(where: { $0 === controller.tableView }))
        XCTAssertTrue(emptyLoop.last?.nextKeyView === controller.searchField)
        XCTAssertNil(controller.tableView.nextKeyView)

        scheduled.last?()
        let expectedEmptyAnnouncement =
            "\(LocalizationManager.shared.s("shortcuts.empty")). \(LocalizationManager.shared.s("shortcuts.emptyHint"))"
        XCTAssertEqual(announced.last?.0, expectedEmptyAnnouncement)

        // First Escape clears non-empty search text without closing the window, re-inserts tableView
        // into the Tab loop, and announces the restored result count.
        XCTAssertTrue(handoff.handleEscape())
        XCTAssertTrue(controller.searchField.stringValue.isEmpty)
        XCTAssertFalse(window.didClose)
        let restoredLoop = walkKeyViewLoop(startingAt: controller.searchField)
        XCTAssertEqual(restoredLoop.count, 3)
        XCTAssertTrue(restoredLoop[0] === controller.searchField)
        XCTAssertTrue(restoredLoop[1] === controller.tableView)
        XCTAssertTrue(restoredLoop.last?.nextKeyView === controller.searchField)

        let fullCount = controller.numberOfRows(in: controller.tableView)
        XCTAssertGreaterThan(fullCount, 0)
        scheduled.last?()
        XCTAssertEqual(
            announced.last?.0,
            VoiceOverAnnouncementCoordinator.resultsCountMessage(fullCount, localization: .shared)
        )

        // Disappearing clears announcement history so reopening does not suppress repeated counts.
        let announcedCountBeforeDisappear = announced.count
        controller.viewWillDisappear()
        _ = controller.searchField.sendAction(controller.searchField.action, to: controller.searchField.target)
        scheduled.last?()
        XCTAssertEqual(announced.count, announcedCountBeforeDisappear + 1)
        XCTAssertEqual(
            announced.last?.0,
            VoiceOverAnnouncementCoordinator.resultsCountMessage(fullCount, localization: .shared)
        )

        // Second Escape with empty search text closes the window.
        XCTAssertTrue(handoff.handleEscape())
        XCTAssertTrue(window.didClose)

        // Every table cell collapses its subviews into a single VoiceOver accessibility label.
        let rowCount = controller.numberOfRows(in: controller.tableView)
        XCTAssertGreaterThan(rowCount, 0)
        for row in 0..<rowCount {
            let cell = try XCTUnwrap(
                controller.tableView(controller.tableView, viewFor: nil, row: row)
            )
            XCTAssertTrue(cell.isAccessibilityElement())
            let label = try XCTUnwrap(cell.accessibilityLabel())
            XCTAssertFalse(label.isEmpty)
            for subview in cell.subviews {
                XCTAssertFalse(subview.isAccessibilityElement())
            }
        }
    }

    func testHasNoChordModifiersAllowsPlainAndNonChordFlagsAndRejectsChords() throws {
        for allowed: NSEvent.ModifierFlags in [[], [.capsLock], [.numericPad], [.function], [.capsLock, .numericPad]] {
            let event = try keyDown("\r", keyCode: kVK_Return, modifiers: allowed)
            XCTAssertTrue(KeyboardNavigation.hasNoChordModifiers(event))
            XCTAssertTrue(ManagerListErgonomics.isUnmodifiedKeyCommand(event))
        }
        for rejected: NSEvent.ModifierFlags in [.command, .option, .control, .shift] {
            let event = try keyDown("\r", keyCode: kVK_Return, modifiers: rejected)
            XCTAssertFalse(KeyboardNavigation.hasNoChordModifiers(event))
            XCTAssertFalse(ManagerListErgonomics.isUnmodifiedKeyCommand(event))
        }
    }

    func testSecretTableIgnoresModifiedReturnAndDeleteChords() throws {
        let secret = SecretModel(title: "Alpha", enabled: true)
        let store = try makeStore(secrets: [secret])
        var copied: [UUID] = []
        let manager = SecretManagerViewController(
            store: store,
            onCopy: { copied.append($0.id) },
            onRepair: {}
        )
        _ = manager.view
        let table = try XCTUnwrap(descendants(of: manager.view).compactMap { $0 as? NSTableView }.first)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        for modifier: NSEvent.ModifierFlags in [.command, .option, .control, .shift] {
            table.keyDown(with: try keyDown("\r", keyCode: kVK_Return, modifiers: modifier))
            table.keyDown(with: try keyDown("\u{8}", keyCode: kVK_Delete, modifiers: modifier))
        }
        XCTAssertTrue(copied.isEmpty, "Modified Return/Delete chords must not trigger copy or delete")

        table.keyDown(with: try keyDown("\r", keyCode: kVK_Return, modifiers: [.capsLock]))
        table.keyDown(with: try keyDown("\r", keyCode: kVK_ANSI_KeypadEnter, modifiers: [.numericPad]))
        XCTAssertEqual(copied, [secret.id, secret.id])
    }

    func testSecretManagerUsesManagerListErgonomicsForFocusAnnouncementsAndDeleteClamp() throws {
        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        var scheduled: [() -> Void] = []
        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                announced.append((message, priority))
            },
            schedule: { _, block in
                scheduled.append(block)
                return {}
            }
        )
        let ergonomics = ManagerListErgonomics(announcementCoordinator: coordinator)

        // Empty secret library includes EmptyStateView CTA in the closed key-view loop.
        let emptyManager = SecretManagerViewController(
            store: try makeStore(),
            listErgonomics: ergonomics,
            onCopy: { _ in },
            onRepair: {}
        )
        _ = emptyManager.view
        let emptySearch = try XCTUnwrap(descendants(of: emptyManager.view).compactMap { $0 as? NSSearchField }.first)
        let emptyCTA = try XCTUnwrap(descendants(of: emptyManager.view).compactMap { $0 as? NSButton }
            .first { $0.identifier?.rawValue == "secrets.empty.cta" })
        let emptyLoop = walkKeyViewLoop(startingAt: emptySearch)
        XCTAssertTrue(emptyLoop.contains(where: { $0 === emptyCTA }))
        XCTAssertTrue(emptyLoop.last?.nextKeyView === emptySearch)

        // Populated secret library excludes CTA from the key-view loop, announces search counts &
        // empty states, and clamps selection after deletion.
        let alpha = SecretModel(title: "Alpha")
        let beta = SecretModel(title: "Beta")
        let gamma = SecretModel(title: "Gamma")
        let store = try makeStore(secrets: [alpha, beta, gamma])
        let manager = SecretManagerViewController(
            store: store,
            listErgonomics: ergonomics,
            onCopy: { _ in },
            onRepair: {}
        )
        _ = manager.view
        let search = try XCTUnwrap(descendants(of: manager.view).compactMap { $0 as? NSSearchField }.first)
        let table = try XCTUnwrap(descendants(of: manager.view).compactMap { $0 as? NSTableView }.first)
        let cta = try XCTUnwrap(descendants(of: manager.view).compactMap { $0 as? NSButton }
            .first { $0.identifier?.rawValue == "secrets.empty.cta" })
        XCTAssertFalse(walkKeyViewLoop(startingAt: search).contains(where: { $0 === cta }))

        // Search announces result count.
        search.stringValue = "Beta"
        search.sendAction(search.action, to: search.target)
        scheduled.last?()
        XCTAssertEqual(announced.last?.0, "1 result")

        // Unmatched search announces empty state and keeps CTA out of the Tab loop.
        search.stringValue = "no-such-secret"
        search.sendAction(search.action, to: search.target)
        scheduled.last?()
        XCTAssertTrue(announced.last?.0.contains(LocalizationManager.shared.s("secrets.empty.noMatch.title")) == true)
        XCTAssertFalse(walkKeyViewLoop(startingAt: search).contains(where: { $0 === cta }))

        // Clear search, select last row (Gamma), and delete -> clamps selection to Beta & announces.
        search.stringValue = ""
        search.sendAction(search.action, to: search.target)
        XCTAssertEqual(table.numberOfRows, 3)
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        let deleted = expectation(description: "secret delete completed")
        manager.performDelete(of: gamma) { _ in deleted.fulfill() }
        wait(for: [deleted], timeout: 5)

        XCTAssertEqual(table.numberOfRows, 2)
        XCTAssertEqual(table.selectedRow, 1, "Deleting the last secret must clamp selection to the new last row")
        XCTAssertTrue(announced.contains { $0.0.contains("Gamma") })
    }

    /// A reload that runs after the delete was requested but before the store saved it (a
    /// queued store-listener or search reload) must not consume the selection clamp; the reload
    /// that actually drops the deleted row clamps to the nearest surviving row.
    func testSecretDeleteClampSurvivesAReloadThatRunsBeforeTheDeleteLands() throws {
        let alpha = SecretModel(title: "Alpha")
        let beta = SecretModel(title: "Beta")
        let gamma = SecretModel(title: "Gamma")
        let store = try makeStore(secrets: [alpha, beta, gamma])
        let manager = SecretManagerViewController(store: store, onCopy: { _ in }, onRepair: {})
        _ = manager.view
        let search = try XCTUnwrap(descendants(of: manager.view).compactMap { $0 as? NSSearchField }.first)
        let table = try XCTUnwrap(descendants(of: manager.view).compactMap { $0 as? NSTableView }.first)
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)

        let deleted = expectation(description: "secret delete completed")
        // Hold the store's mutation queue so the delete cannot land before the early reload.
        let gate = DispatchSemaphore(value: 0)
        store.mutationQueue.async { gate.wait() }
        manager.performDelete(of: gamma) { _ in deleted.fulfill() }
        // Search's action is `reload`: an early reload while the delete is still queued.
        search.sendAction(search.action, to: search.target)
        XCTAssertEqual(table.selectedRow, 2, "The early reload still sees Gamma and keeps it selected")
        gate.signal()
        wait(for: [deleted], timeout: 5)

        XCTAssertEqual(table.numberOfRows, 2)
        XCTAssertEqual(table.selectedRow, 1, "The reload that drops Gamma must still clamp to the new last row")
    }

    func testSnippetManagerIncludesEmptyStateCTAInKeyViewLoopWhenEmpty() throws {
        let store = try makeStore(snippets: [])
        SnippetManagerViewController.libraryOverride = store
        defer { SnippetManagerViewController.libraryOverride = nil }

        let controller = SnippetManagerViewController()
        _ = controller.view

        XCTAssertTrue(controller.listErgonomics.announcementCoordinator === controller.announcementCoordinator)
        let cta = try XCTUnwrap(controller.emptyState.focusableCTAButton)
        let loop = walkKeyViewLoop(startingAt: controller.filterField, limit: 64)
        XCTAssertTrue(loop.contains(where: { $0 === cta }), "Visible empty-state CTA must be reachable by Tab")
        XCTAssertTrue(loop.last?.nextKeyView === controller.filterField)
    }

    // MARK: - Declarative Accessibility Contract & Automated Tree Audit Harness

    /// Walks `root` and any materialized table/outline row views to enforce DevType's declarative
    /// VoiceOver accessibility contract:
    /// 1. Interactive controls expose a non-empty accessibility label (or button title).
    /// 2. Controls with `.radioButton` role report native numeric `0` / `1` values.
    /// 3. Row elements (`.row` role) expose a non-empty label and hide decorative subviews,
    ///    leaving only explicitly permitted interactive children exposed.
    private func assertAccessibilityTreeAudit(
        in root: NSView,
        extraRows: [NSView] = [],
        allowedInteractiveChildrenInRows: Set<ObjectIdentifier> = [],
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let allViews = descendants(of: root) + extraRows.flatMap { descendants(of: $0) }
        var seen = Set<ObjectIdentifier>()

        for view in allViews {
            let id = ObjectIdentifier(view)
            guard seen.insert(id).inserted else { continue }

            // 1. Radio buttons must report numeric 0/1 values, never localized strings.
            if view.accessibilityRole() == .radioButton {
                let numericValue = view.accessibilityValue() as? Int
                XCTAssertTrue(
                    numericValue == 0 || numericValue == 1,
                    "[\(context)] Radio control \(type(of: view)) must report numeric 0/1 accessibilityValue, got \(String(describing: view.accessibilityValue()))",
                    file: file,
                    line: line
                )
            }

            // 2. Interactive controls that participate in accessibility must carry a spoken name.
            if view.isAccessibilityElement() {
                let isInteractive: Bool
                let fallbackTitle: String
                switch view {
                case let button as NSButton:
                    isInteractive = true
                    fallbackTitle = button.title
                case is NSSegmentedControl, is NSSwitch, is NSPopUpButton, is NSColorWell:
                    isInteractive = true
                    fallbackTitle = ""
                case let textField as NSTextField:
                    isInteractive = textField.isEditable
                    fallbackTitle = ""
                case let textView as NSTextView:
                    isInteractive = textView.isEditable
                    fallbackTitle = ""
                default:
                    isInteractive = false
                    fallbackTitle = ""
                }

                if isInteractive {
                    let label = (view.accessibilityLabel() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let title = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    XCTAssertFalse(
                        label.isEmpty && title.isEmpty,
                        "[\(context)] Interactive control \(type(of: view)) is missing an accessibilityLabel",
                        file: file,
                        line: line
                    )
                }
            }

            // 3. Row elements must carry a non-empty label and hide decorative subviews.
            if view.accessibilityRole() == .row {
                XCTAssertTrue(
                    view.isAccessibilityElement(),
                    "[\(context)] Row \(type(of: view)) must be an accessibility element",
                    file: file,
                    line: line
                )
                let label = (view.accessibilityLabel() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                XCTAssertFalse(
                    label.isEmpty,
                    "[\(context)] Row \(type(of: view)) must have a non-empty accessibilityLabel",
                    file: file,
                    line: line
                )
                for subview in descendants(of: view).dropFirst() {
                    if isInsideAllowedInteractiveChild(subview, allowed: allowedInteractiveChildrenInRows, stopAt: view) {
                        continue
                    }
                    XCTAssertFalse(
                        subview.isAccessibilityElement(),
                        "[\(context)] Decorative subview \(type(of: subview)) inside row \(type(of: view)) must be hidden from accessibility",
                        file: file,
                        line: line
                    )
                }
            }
        }
    }

    private func isInsideAllowedInteractiveChild(
        _ view: NSView,
        allowed: Set<ObjectIdentifier>,
        stopAt ancestor: NSView
    ) -> Bool {
        var current: NSView? = view
        while let candidate = current, candidate !== ancestor {
            if allowed.contains(ObjectIdentifier(candidate)) {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    private func makeAnnouncementRecorder() -> (
        coordinator: VoiceOverAnnouncementCoordinator,
        announced: () -> [(String, NSAccessibilityPriorityLevel)],
        flushCoalesced: () -> Void
    ) {
        var recorded: [(String, NSAccessibilityPriorityLevel)] = []
        var scheduled: [() -> Void] = []
        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                recorded.append((message, priority))
            },
            schedule: { _, block in
                scheduled.append(block)
                return {}
            }
        )
        return (
            coordinator,
            { recorded },
            { scheduled.last?() }
        )
    }

    func testSharedAccessibilityContractPrimitives() {
        // RowAccessibilityDescriptor collapses decorative subviews and optionally preserves interactive children.
        let container = NSView()
        let titleLabel = NSTextField(labelWithString: "Alpha")
        let toggle = NSSwitch()
        toggle.setAccessibilityLabel("Enable Alpha")
        container.addSubview(titleLabel)
        container.addSubview(toggle)

        container.dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: "Alpha, ;a",
                value: "alpha",
                help: "Double-click to edit",
                isEnabled: false,
                interactiveChildren: [toggle]
            )
        )

        XCTAssertTrue(container.isAccessibilityElement())
        XCTAssertEqual(container.accessibilityRole(), .row)
        XCTAssertEqual(container.accessibilityLabel(), "Alpha, ;a")
        XCTAssertEqual(container.accessibilityValue() as? String, "alpha")
        XCTAssertEqual(container.accessibilityHelp(), "Double-click to edit")
        XCTAssertFalse(container.isAccessibilityEnabled())
        XCTAssertFalse(titleLabel.isAccessibilityElement())
        XCTAssertTrue(toggle.isAccessibilityElement())
        XCTAssertEqual(container.accessibilityChildren() as? [NSView], [toggle])

        // InlineValidationFeedback updates visible label and posts VoiceOver announcements.
        let recorder = makeAnnouncementRecorder()
        let feedbackLabel = NSTextField(labelWithString: "")
        let feedback = InlineValidationFeedback(label: feedbackLabel, coordinator: recorder.coordinator)

        feedback.showError("Trigger is required")
        XCTAssertEqual(feedbackLabel.stringValue, "Trigger is required")
        XCTAssertFalse(feedbackLabel.isHidden)
        XCTAssertEqual(recorder.announced().count, 1)
        XCTAssertEqual(recorder.announced().last?.0, "Trigger is required")
        XCTAssertEqual(recorder.announced().last?.1, .high)

        // Deduplicated repeat does not spam VoiceOver; an explicit submit (deduplicate: false)
        // re-announces.
        feedback.showError("Trigger is required", deduplicate: true)
        XCTAssertEqual(recorder.announced().count, 1)
        feedback.showError("Trigger is required", deduplicate: false)
        XCTAssertEqual(recorder.announced().count, 2)

        feedback.clear()
        XCTAssertTrue(feedbackLabel.stringValue.isEmpty)
        XCTAssertTrue(feedbackLabel.isHidden)

        feedback.showStatus("✓ Available", spokenText: "Available", textColor: .systemGreen, announce: true)
        XCTAssertEqual(feedbackLabel.stringValue, "✓ Available")
        XCTAssertEqual(recorder.announced().last?.0, "Available")
    }

    func testAccessibilityTreeAuditAcrossSnippetManagerInlineSearchAndAuthoringSheets() throws {
        let loc = LocalizationManager.shared
        let alpha = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "alpha")
        let beta = SnippetModel(title: "Beta", triggerKeyword: ";a", replacementText: "beta")
        let triggerless = SnippetModel(title: "Notes", triggerKeyword: "", replacementText: "notes")
        let store = try makeStore(snippets: [alpha, beta, triggerless])

        // 1. SnippetManagerViewController (density control, snippet rows preserving enableSwitch, group rows)
        SnippetManagerViewController.libraryOverride = store
        defer { SnippetManagerViewController.libraryOverride = nil }
        let manager = SnippetManagerViewController()
        _ = manager.view
        XCTAssertEqual(manager.densityControl.accessibilityLabel(), loc.s("ax.manager.density"))

        var snippetRows: [NSView] = []
        var allowedSwitches = Set<ObjectIdentifier>()
        for row in 0..<manager.numberOfRows(in: manager.tableView) {
            if let cell = manager.tableView(manager.tableView, viewFor: nil, row: row) {
                snippetRows.append(cell)
                let switches = descendants(of: cell).compactMap { $0 as? NSSwitch }
                XCTAssertEqual(switches.count, 1)
                let toggle = try XCTUnwrap(switches.first)
                allowedSwitches.insert(ObjectIdentifier(toggle))
                // The row re-exposes its enable switch and, since #279, its pin toggle.
                let children = try XCTUnwrap(cell.accessibilityChildren() as? [NSView])
                XCTAssertEqual(children.count, 2)
                XCTAssertTrue(children.first === toggle)
                let pins = children.dropFirst().compactMap { $0 as? NSButton }
                XCTAssertEqual(pins.count, 1)
                for pin in pins {
                    XCTAssertTrue(pin.isDescendant(of: cell))
                    allowedSwitches.insert(ObjectIdentifier(pin))
                }
            }
        }
        var groupRows: [NSView] = []
        let groupCount = manager.outlineView(manager.groupOutline, numberOfChildrenOfItem: nil)
        for idx in 0..<groupCount {
            let item = manager.outlineView(manager.groupOutline, child: idx, ofItem: nil)
            if let cell = manager.outlineView(manager.groupOutline, viewFor: nil, item: item) {
                groupRows.append(cell)
            }
        }
        assertAccessibilityTreeAudit(
            in: manager.view,
            extraRows: snippetRows + groupRows,
            allowedInteractiveChildrenInRows: allowedSwitches,
            context: "SnippetManagerViewController"
        )

        // 2. InlineSearchController (search field label, snippet rows, disabled command row state)
        let searchController = InlineSearchController(
            store: store,
            loc: loc,
            mode: .insert,
            context: .none,
            onPick: { _ in },
            onCancel: {}
        )
        _ = searchController.view
        XCTAssertEqual(searchController.searchField.accessibilityLabel(), loc.s(InlineSearchPanel.Mode.insert.placeholderKey))
        var searchRows: [NSView] = []
        for row in 0..<searchController.numberOfRows(in: searchController.tableView) {
            if let cell = searchController.tableView(searchController.tableView, viewFor: nil, row: row) {
                searchRows.append(cell)
            }
        }
        let disabledCommand = PaletteCommand(
            id: "test.disabled",
            section: .commands,
            trigger: "cmd",
            titleKey: "palette.cmd.date.title",
            subtitleKey: "palette.cmd.date.detail",
            aliases: [],
            action: .insert
        )
        let disabledHit = PaletteCommandHit(
            command: disabledCommand,
            score: 100,
            insertText: "",
            preview: "",
            disabledReason: "Requires selection"
        )
        let disabledCell = SearchHitCellView()
        disabledCell.configureCommand(disabledHit, jumpNumber: nil, loc: loc)
        XCTAssertFalse(disabledCell.isAccessibilityEnabled())
        XCTAssertEqual(disabledCell.accessibilityValue() as? String, "Requires selection")
        searchRows.append(disabledCell)
        assertAccessibilityTreeAudit(
            in: searchController.view,
            extraRows: searchRows,
            context: "InlineSearchController"
        )

        // 3. GroupEditorController (radio icon & color swatches, scope button value & help)
        let groupEditor = GroupEditorController(
            existing: nil,
            loc: loc,
            validate: { _ in nil },
            onFinish: { _ in }
        )
        _ = groupEditor.view
        let iconButtons = descendants(of: groupEditor.view).compactMap { $0 as? IconChoiceButton }
        let swatchButtons = descendants(of: groupEditor.view).compactMap { $0 as? ColorSwatchButton }
        XCTAssertFalse(iconButtons.isEmpty)
        XCTAssertFalse(swatchButtons.isEmpty)
        XCTAssertEqual(iconButtons.filter { ($0.accessibilityValue() as? Int) == 1 }.count, 1)
        XCTAssertEqual(swatchButtons.filter { ($0.accessibilityValue() as? Int) == 1 }.count, 1)
        assertAccessibilityTreeAudit(in: groupEditor.view, context: "GroupEditorController")

        // 4. MacroPaletteController (header & macro rows)
        let macroController = MacroPaletteController(loc: loc, onPick: { _ in }, onCancel: {})
        _ = macroController.view
        // Rows are built when the palette appears; build them as viewDidAppear would.
        macroController.rebuild()
        var macroRows: [NSView] = []
        for row in 0..<macroController.numberOfRows(in: macroController.tableView) {
            if let cell = macroController.tableView(macroController.tableView, viewFor: nil, row: row) {
                macroRows.append(cell)
            }
        }
        XCTAssertFalse(macroRows.isEmpty)
        assertAccessibilityTreeAudit(in: macroController.view, extraRows: macroRows, context: "MacroPaletteController")

        // 5. FillInBuilderController
        let fillInBuilder = FillInBuilderController(loc: loc, onSave: { _ in }, onCancel: {})
        _ = fillInBuilder.view
        assertAccessibilityTreeAudit(in: fillInBuilder.view, context: "FillInBuilderController")

        // 6. FillInFormController
        let fillFields = [
            FillField(id: 0, name: "Customer", kind: .text, defaultValue: "Alice"),
            FillField(id: 1, name: "Notes", kind: .area, defaultValue: ""),
            FillField(id: 2, name: "Tone", kind: .popup(options: ["Casual", "Formal"]), defaultValue: "Casual"),
            FillField(id: 3, name: "Include footer", kind: .part, defaultValue: "1")
        ]
        let fillInForm = FillInFormController(
            title: "Reply",
            fields: fillFields,
            restoredDraft: [0: "Bob"],
            loc: loc,
            preview: { _ in FillInPreview(text: "Hello Bob") },
            onSubmit: { _ in },
            onCancel: {},
            onClearDraft: {}
        )
        _ = fillInForm.view
        assertAccessibilityTreeAudit(in: fillInForm.view, context: "FillInFormController")

        // 7. SnippetConflictResolverSheet (conflict rows with winner value + empty state row)
        // Duplicates only have a winner while the runtime picker is off.
        let previousPicker = EventTapEngine.isTriggerConflictPickerEnabled
        EventTapEngine.isTriggerConflictPickerEnabled = false
        defer { EventTapEngine.isTriggerConflictPickerEnabled = previousPicker }
        let conflictSheet = SnippetConflictResolverSheet(store: store)
        _ = conflictSheet.view
        var conflictRows: [NSView] = []
        for row in 0..<conflictSheet.numberOfRows(in: conflictSheet.tableView) {
            if let cell = conflictSheet.tableView(conflictSheet.tableView, viewFor: nil, row: row) {
                conflictRows.append(cell)
            }
        }
        XCTAssertFalse(conflictRows.isEmpty)
        let winnerSummaries = conflictRows.flatMap { descendants(of: $0) }
            .filter { ($0.accessibilityValue() as? String) == loc.s("conflict.resolver.ax.winner") }
        XCTAssertFalse(winnerSummaries.isEmpty, "Winning snippet summary must report winner accessibilityValue")
        assertAccessibilityTreeAudit(
            in: conflictSheet.view,
            extraRows: conflictRows,
            context: "SnippetConflictResolverSheet"
        )

        // 8. BulkTriggerEditController
        let bulkController = BulkTriggerEditController(
            snippets: [alpha, triggerless],
            loc: loc,
            onFinish: { _ in }
        )
        _ = bulkController.view
        var bulkRows: [NSView] = []
        for row in 0..<bulkController.numberOfRows(in: bulkController.previewTableView) {
            if let cell = bulkController.tableView(bulkController.previewTableView, viewFor: nil, row: row) {
                bulkRows.append(cell)
            }
        }
        assertAccessibilityTreeAudit(in: bulkController.view, extraRows: bulkRows, context: "BulkTriggerEditController")

        // 9. SnippetImportPreviewSheet (mode cards, importable rows, diagnostic rows)
        let importDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccessibilityAuditImport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: importDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: importDir) }
        let yaml = """
        matches:
          - trigger: ":hello"
            replace: "Hello world"
        """
        let yamlURL = importDir.appendingPathComponent("General.yml")
        try yaml.write(to: yamlURL, atomically: true, encoding: .utf8)
        let plan = try SnippetImporter.prepareImport(from: yamlURL)
        let previewSet = SnippetStore.previewImportAllModes(plan, against: store.loadGroups())
        let importSheet = SnippetImportPreviewSheet(previewSet: previewSet, onConfirm: { _ in }, onCancel: nil)
        _ = importSheet.view
        var importRows: [NSView] = []
        var allowedImportInteractiveChildren = Set<ObjectIdentifier>()
        for row in 0..<importSheet.numberOfRows(in: importSheet.tableView) {
            if let cell = importSheet.tableView(importSheet.tableView, viewFor: nil, row: row) {
                importRows.append(cell)
                if let children = cell.accessibilityChildren() as? [NSView] {
                    for child in children {
                        allowedImportInteractiveChildren.insert(ObjectIdentifier(child))
                    }
                }
            }
        }
        assertAccessibilityTreeAudit(
            in: importSheet.view,
            extraRows: importRows,
            allowedInteractiveChildrenInRows: allowedImportInteractiveChildren,
            context: "SnippetImportPreviewSheet"
        )

        // 10. SnippetTemplateController (section headers & template rows)
        let templateController = SnippetTemplateController(loc: loc, onFinish: { _ in })
        _ = templateController.view
        var templateRows: [NSView] = []
        for row in 0..<templateController.numberOfRows(in: templateController.tableView) {
            if let cell = templateController.tableView(templateController.tableView, viewFor: nil, row: row) {
                templateRows.append(cell)
            }
        }
        XCTAssertFalse(templateRows.isEmpty)
        assertAccessibilityTreeAudit(
            in: templateController.view,
            extraRows: templateRows,
            context: "SnippetTemplateController"
        )
    }

    func testVoiceOverAnnouncementsForValidationSearchSelectionAndConflictOutcomes() throws {
        let loc = LocalizationManager.shared

        // 1. GroupEditorController announces validation error at .high priority.
        let groupRecorder = makeAnnouncementRecorder()
        let groupEditor = GroupEditorController(
            existing: nil,
            loc: loc,
            announcementCoordinator: groupRecorder.coordinator,
            validate: { _ in nil },
            onFinish: { _ in }
        )
        _ = groupEditor.view
        groupEditor.submitFromKeyboard()
        XCTAssertEqual(groupRecorder.announced().last?.0, loc.s("groupeditor.error.emptyName"))
        XCTAssertEqual(groupRecorder.announced().last?.1, .high)

        // 2. MacroPaletteController announces coalesced search count and immediate arrow selection.
        let macroRecorder = makeAnnouncementRecorder()
        let macroController = MacroPaletteController(
            loc: loc,
            announcementCoordinator: macroRecorder.coordinator,
            onPick: { _ in },
            onCancel: {}
        )
        _ = macroController.view
        // Rows are built when the palette appears; build them as viewDidAppear would.
        macroController.rebuild()
        macroController.moveSelection(by: 1)
        XCTAssertFalse(macroRecorder.announced().isEmpty, "Arrow navigation in MacroPalette must announce selected macro")

        macroController.searchField.stringValue = "zzzz-no-macro-match"
        macroController.rebuild(announce: true)
        macroRecorder.flushCoalesced()
        XCTAssertEqual(
            macroRecorder.announced().last?.0,
            "\(loc.s("macro.palette.empty")). \(loc.s("macro.palette.emptyHint"))"
        )

        // 3. FillInBuilderController announces invalid part marker warning.
        let builderRecorder = makeAnnouncementRecorder()
        let builder = FillInBuilderController(
            initial: FillInSpec(kind: .part, name: "Optional", content: "nested %fillpartend%"),
            loc: loc,
            announcementCoordinator: builderRecorder.coordinator,
            onSave: { _ in },
            onCancel: {}
        )
        _ = builder.view
        XCTAssertTrue(
            builderRecorder.announced().contains { $0.1 == .high && !$0.0.isEmpty },
            "Invalid fillpart content must announce a high-priority warning"
        )

        // 4. FillInFormController announces preview failure and draft clear.
        let fillInRecorder = makeAnnouncementRecorder()
        let fillInForm = FillInFormController(
            title: "Reply",
            fields: [FillField(id: 0, name: "Name", kind: .text, defaultValue: "Alice")],
            restoredDraft: [0: "Bob"],
            loc: loc,
            announcementCoordinator: fillInRecorder.coordinator,
            preview: { _ in FillInPreview(text: "", failure: .invalidStructure) },
            onSubmit: { _ in },
            onCancel: {},
            onClearDraft: {}
        )
        _ = fillInForm.view
        XCTAssertTrue(
            fillInRecorder.announced().contains { $0.0 == MacroRenderFailure.invalidStructure.message && $0.1 == .high },
            "FillInPanel preview failure must announce the failure message at high priority"
        )
        fillInForm.clearDraftTapped()
        XCTAssertEqual(fillInRecorder.announced().last?.0, loc.s("ax.announce.fillin.draftCleared"))

        // 5. SnippetEditorController announces tag rejection.
        var editorAnnouncements: [String] = []
        let editor = SnippetEditorController(
            existing: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: loc,
            announcement: { editorAnnouncements.append($0) },
            persist: { _, _ in
                SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
            },
            onDismiss: {}
        )
        _ = editor.view
        XCTAssertFalse(editor.addTag("   "))
        XCTAssertEqual(editorAnnouncements.last, loc.s("editor.error.tag.empty"))

        // 6. InlineSearchController announces arrow selection.
        let store = try makeStore(snippets: [
            SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "alpha"),
            SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "beta")
        ])
        let searchRecorder = makeAnnouncementRecorder()
        let searchController = InlineSearchController(
            store: store,
            loc: loc,
            mode: .insert,
            context: .none,
            announcementCoordinator: searchRecorder.coordinator,
            onPick: { _ in },
            onCancel: {}
        )
        _ = searchController.view
        // Hits are loaded when the palette appears.
        searchController.viewDidAppear()
        searchController.moveSelection(by: 1)
        XCTAssertFalse(searchRecorder.announced().isEmpty, "Arrow navigation in InlineSearch must announce newly selected row")

        // 7. SnippetConflictResolverSheet announces resolution outcome when disabling a conflicting snippet.
        let conflictStore = try makeStore(snippets: [
            SnippetModel(title: "First", triggerKeyword: ";dup", replacementText: "one"),
            SnippetModel(title: "Second", triggerKeyword: ";dup", replacementText: "two")
        ])
        let conflictResolved = expectation(description: "conflict resolution outcome announced")
        var conflictAnnouncements: [(String, NSAccessibilityPriorityLevel)] = []
        let conflictCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                conflictAnnouncements.append((message, priority))
                if message == loc.s("library.health.conflictsNone") {
                    conflictResolved.fulfill()
                }
            },
            schedule: { _, block in
                block()
                return {}
            }
        )
        let conflictSheet = SnippetConflictResolverSheet(
            store: conflictStore,
            announcementCoordinator: conflictCoordinator
        )
        _ = conflictSheet.view
        let firstRow = try XCTUnwrap(conflictSheet.tableView(conflictSheet.tableView, viewFor: nil, row: 0))
        let disableButton = try XCTUnwrap(
            descendants(of: firstRow)
                .compactMap { $0 as? NSButton }
                .first { $0.accessibilityLabel() == loc.s("conflict.resolver.ax.disable", "First") }
        )
        disableButton.sendAction(disableButton.action, to: disableButton.target)
        wait(for: [conflictResolved], timeout: 5)
        XCTAssertEqual(conflictAnnouncements.last?.0, loc.s("library.health.conflictsNone"))
    }

    @MainActor
    func testSecretEditorKeyViewLoopExcludesDisabledControlsDuringAuthAndSaveAndMovesFocus() throws {
        let secret = SecretModel(title: "Prod API")
        let store = try makeStore(secrets: [secret])
        var pendingReveal: ((Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void)?
        let saveGate = DispatchSemaphore(value: 0)
        defer { saveGate.signal() }

        let resources = SnippetEditResourceAccess(
            importImage: { _ in .failure(.unavailable) },
            deleteImage: { _ in .failure(.unavailable) },
            readSecret: { _ in .missing },
            storeSecret: { _, _ in
                _ = saveGate.wait(timeout: .now() + 5)
                return .failure(.unavailable)
            },
            removeSecret: { _ in .success(()) },
            protectSecretFromOrphanPurge: { _ in nil }
        )
        let editor = SecretEditorController(
            existing: secret,
            store: store,
            resources: resources,
            revealStoredValue: { _, completion in
                pendingReveal = completion
            },
            announce: { _, _ in },
            onDismiss: {}
        )
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: SecretEditorSheet.panelSize),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = editor
        _ = editor.view
        editor.viewDidAppear()

        XCTAssertEqual(editor.keyViewLoopCoordinator.activeViews.count, 7)

        // Focus revealButton, then start auth -> revealButton disables, leaves the loop, and
        // focus moves to the next eligible control (tagsField).
        _ = window.makeFirstResponder(editor.revealButtonForTesting)
        editor.revealButtonForTesting.performClick(nil)

        XCTAssertFalse(editor.revealButtonForTesting.isEnabled)
        let authLoop = walkKeyViewLoop(startingAt: editor.nameField)
        XCTAssertEqual(authLoop.count, 6)
        XCTAssertFalse(authLoop.contains(where: { $0 === editor.revealButtonForTesting }))
        XCTAssertNil(editor.revealButtonForTesting.nextKeyView)
        XCTAssertTrue(
            window.firstResponder === editor.tagsField ||
                window.firstResponder === editor.tagsField.currentEditor(),
            "Disabling focused revealButton must move focus to the next eligible view"
        )

        // Cancelling auth restores revealButton to the 7-control closed loop.
        pendingReveal?(.failure(.authenticationCancelled))
        let restoredAfterAuth = walkKeyViewLoop(startingAt: editor.nameField)
        XCTAssertEqual(restoredAfterAuth.count, 7)
        XCTAssertTrue(restoredAfterAuth.contains(where: { $0 === editor.revealButtonForTesting }))

        // Starting an async save disables all controls and clears the active key-view loop.
        editor.valueField.stringValue = "synthetic-replacement"
        editor.saveTapped()
        XCTAssertTrue(editor.isSaving)
        XCTAssertTrue(editor.keyViewLoopCoordinator.activeViews.isEmpty)

        // Releasing the save failure restores all 7 controls into the closed loop.
        saveGate.signal()
        let deadline = Date().addingTimeInterval(5)
        while editor.isSaving && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        XCTAssertFalse(editor.isSaving)
        let restoredAfterSave = walkKeyViewLoop(startingAt: editor.nameField)
        XCTAssertEqual(restoredAfterSave.count, 7)
        XCTAssertTrue(restoredAfterSave.last?.nextKeyView === editor.nameField)
    }

    @MainActor
    func testSecretEditorScrollContainerClampsAndKeepsFooterVisibleAtEnlargedTextScale() throws {
        let store = try makeStore()
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_280, height: 420)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        defer {
            SecretEditorSheet.dismiss()
            WindowContentSizeLock.visibleFrameOverride = nil
            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        }

        SecretEditorSheet.present(from: nil, existing: nil, store: store)
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? SecretEditorKeyablePanel }.first
        )
        let root = try XCTUnwrap(panel.contentView)
        root.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()

        XCTAssertLessThanOrEqual(
            panel.contentRect(forFrameRect: panel.frame).height,
            420 - 32 + 0.5
        )
        let scrollContainer = try XCTUnwrap(
            descendants(of: root).compactMap { $0 as? ThemedSheetScrollContainer }.first
        )
        XCTAssertTrue(scrollContainer.isClamped)
        XCTAssertTrue(scrollContainer.scrollView.hasVerticalScroller)
        let footerFrame = scrollContainer.footerView.convert(scrollContainer.footerView.bounds, to: root)
        XCTAssertTrue(
            root.bounds.contains(footerFrame),
            "SecretEditorSheet footer must stay pinned inside the panel bounds when clamped"
        )
    }

    // MARK: - Snippet Manager Accessibility Coordinator & Keyboard Commands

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

    @MainActor
    private func makeManagerWithTwoGroups() throws -> (
        SnippetManagerViewController,
        NSWindow,
        SnippetGroup,
        SnippetGroup
    ) {
        let firstSnippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "Hello there",
            tags: ["work"]
        )
        let secondSnippet = SnippetModel(
            title: "Signoff",
            triggerKeyword: ";bye",
            replacementText: "Best regards",
            isPinned: true
        )
        let groupA = SnippetGroup(name: "Work", snippets: [firstSnippet])
        let groupB = SnippetGroup(name: "Personal", snippets: [secondSnippet])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ManagerAccessibilityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "ManagerAccessibilityTests.\(UUID().uuidString)"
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
        let saveOutcome = store.saveGroups([groupA, groupB])
        XCTAssertTrue(saveOutcome.didSave)

        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController(restorationState: nil)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_180, height: 740),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        // The callers close this window in a defer; a Swift-owned NSWindow must not also be
        // released by AppKit on close, or the test's autorelease pool over-releases it.
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        // Assigning contentViewController sizes the window to the controller's fitting
        // size; restore the 1180pt this helper asks for so the inspector stays docked
        // (below 940pt it moves into the compact popover).
        window.setContentSize(NSSize(width: 1_180, height: 740))
        window.layoutIfNeeded()
        controller.attachFocusManager(to: window)
        controller.reloadGroups()
        return (controller, window, groupA, groupB)
    }

    @MainActor
    func testLibraryHealthBannerConformsToAccessibleAlertBannerAndJoinsKeyViewLoop() throws {
        defer {
            SnippetManagerViewController.libraryOverride = nil
            DevTypeAccessibility.announcementObserverForTesting = nil
        }

        let (controller, window, _, _) = try makeManagerWithTwoGroups()
        defer { window.close() }

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announced.append((message, priority))
        }

        XCTAssertTrue(controller.healthBanner.focusableBannerControls.isEmpty)
        XCTAssertNil(controller.healthBanner.bannerAnnouncementText)

        controller.applyHealth(.readBlocked(reason: "disk unreadable"))
        let bannerControls = controller.healthBanner.focusableBannerControls
        XCTAssertEqual(bannerControls.count, 2)
        for control in bannerControls {
            XCTAssertTrue(
                controller.focusManager.activeViews.contains(where: { $0 === control }),
                "Visible LibraryHealthBannerView controls must join WindowFocusManager.activeViews"
            )
        }
        let expectedText = try XCTUnwrap(controller.healthBanner.bannerAnnouncementText)
        XCTAssertEqual(announced.count, 1)
        XCTAssertEqual(announced[0].0, expectedText)
        XCTAssertEqual(announced[0].1, .high)

        // Repeating the same banner text must not double-announce.
        controller.applyHealth(.readBlocked(reason: "disk unreadable"))
        XCTAssertEqual(announced.count, 1)

        // Hiding removes banner controls from the key-view loop and resets deduplication.
        controller.applyHealth(nil)
        XCTAssertTrue(controller.healthBanner.focusableBannerControls.isEmpty)
        for control in bannerControls {
            XCTAssertFalse(
                controller.focusManager.activeViews.contains(where: { $0 === control }),
                "Hidden LibraryHealthBannerView controls must leave WindowFocusManager.activeViews"
            )
        }

        controller.applyHealth(.readBlocked(reason: "disk unreadable"))
        XCTAssertEqual(announced.count, 2)
    }

    @MainActor
    func testInspectorExternalConflictBannerConformsToAccessibleAlertBannerAndJoinsKeyViewLoop() {
        defer { DevTypeAccessibility.announcementObserverForTesting = nil }

        let coordinator = SnippetManagerAccessibilityCoordinator()
        let inspector = SnippetInspectorPaneController(
            loc: LocalizationManager.shared,
            accessibilityCoordinator: coordinator
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 640),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = inspector
        window.layoutIfNeeded()
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let snippet = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "Original")
        let groupID = UUID()
        inspector.display(.single(.init(snippet: snippet, groupName: "General", groupID: groupID)))
        XCTAssertTrue(inspector.externalConflictBanner.focusableBannerControls.isEmpty)

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announced.append((message, priority))
        }

        // Edit the inline draft so an external update surfaces the conflict banner.
        inspector.bodyTextView.string = "Local edit"
        inspector.textDidChange(Notification(name: NSText.didChangeNotification, object: inspector.bodyTextView))

        var external = snippet
        external.replacementText = "Remote edit"
        inspector.reconcileExternalUpdate(.init(snippet: external, groupName: "General", groupID: groupID))

        let bannerControls = inspector.externalConflictBanner.focusableBannerControls
        XCTAssertEqual(bannerControls.count, 1)
        XCTAssertTrue(bannerControls[0] === inspector.externalConflictBanner.reloadButton)
        XCTAssertTrue(inspector.keyLoopControls.contains(where: { $0 === inspector.externalConflictBanner.reloadButton }))
        XCTAssertEqual(announced.count, 1)
        XCTAssertEqual(announced[0].0, LocalizationManager.shared.s("inspector.externalConflict"))
        XCTAssertEqual(announced[0].1, .high)
    }

    @MainActor
    func testContextMenusFallbackToSelectedRowWhenClickedRowIsNegative() throws {
        defer { SnippetManagerViewController.libraryOverride = nil }

        let (controller, window, groupA, _) = try makeManagerWithTwoGroups()
        defer { window.close() }

        // Select groupA in the sidebar outline without a right-click (`clickedRow == -1`).
        controller.selectSidebarRow(for: .group(groupA.id))
        XCTAssertEqual(controller.groupOutline.clickedRow, -1)
        XCTAssertGreaterThanOrEqual(controller.groupOutline.selectedRow, 0)

        controller.menuNeedsUpdate(controller.groupContextMenu)
        XCTAssertFalse(
            controller.groupContextMenu.items.isEmpty,
            "Group context menu must populate for selectedRow when clickedRow is -1"
        )
        let addSubItem = controller.groupContextMenu.items.first {
            $0.title == LocalizationManager.shared.s("manager.group.addSubgroup")
        }
        XCTAssertNotNil(addSubItem)
        XCTAssertEqual(addSubItem?.keyEquivalent, "n")
        XCTAssertEqual(addSubItem?.keyEquivalentModifierMask, [.shift, .command])

        // Select a snippet row in the table without a right-click (`clickedRow == -1`).
        controller.selectSidebarRow(for: .allSnippets)
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertEqual(controller.tableView.clickedRow, -1)
        XCTAssertEqual(controller.tableView.selectedRow, 0)

        controller.menuNeedsUpdate(controller.snippetContextMenu)
        XCTAssertFalse(
            controller.snippetContextMenu.items.isEmpty,
            "Snippet context menu must populate for selectedRow when clickedRow is -1"
        )
        let moveItem = controller.snippetContextMenu.items.first {
            $0.title == LocalizationManager.shared.s("manager.moveToGroup")
        }
        XCTAssertNotNil(moveItem?.submenu)
        XCTAssertEqual(moveItem?.submenu?.items.count, 1)
    }

    @MainActor
    func testSnippetContextMenuRoutesMultiRowSelectionToBulkHandlers() throws {
        defer { SnippetManagerViewController.libraryOverride = nil }

        let (controller, window, groupA, groupB) = try makeManagerWithTwoGroups()
        defer { window.close() }

        let loc = LocalizationManager.shared
        controller.selectSidebarRow(for: .allSnippets)
        XCTAssertEqual(controller.snippets.count, 2)

        // Single-row selection keeps single-row actions and excludes the snippet's current group.
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let singleSnippet = controller.snippets[0]
        controller.menuNeedsUpdate(controller.snippetContextMenu)

        let singleItems = controller.snippetContextMenu.items
        XCTAssertEqual(
            singleItems.first { $0.title == loc.s("manager.edit") }?.action,
            #selector(SnippetManagerViewController.editSelectedSnippet)
        )
        let expectedSinglePinTitle = loc.s(singleSnippet.isPinned ? "manager.snippet.unpin" : "manager.snippet.pin")
        let singlePinItem = singleItems.first { $0.title == expectedSinglePinTitle }
        XCTAssertNotNil(singlePinItem)
        XCTAssertNotEqual(singlePinItem?.action, #selector(SnippetManagerViewController.bulkPinSelected))
        XCTAssertNotEqual(singlePinItem?.action, #selector(SnippetManagerViewController.bulkUnpinSelected))
        XCTAssertEqual(
            singleItems.first { $0.title == loc.s("manager.duplicate") }?.action,
            #selector(SnippetManagerViewController.duplicateSelectedSnippet)
        )
        XCTAssertEqual(
            singleItems.first { $0.title == loc.s("manager.delete") }?.action,
            #selector(SnippetManagerViewController.deleteSnippet)
        )
        let singleMoveSubmenu = singleItems.first { $0.title == loc.s("manager.moveToGroup") }?.submenu
        XCTAssertEqual(singleMoveSubmenu?.items.count, 1)
        XCTAssertEqual(
            singleMoveSubmenu?.items.first?.action,
            #selector(SnippetManagerViewController.moveSelectedSnippetToGroup(_:))
        )

        // Multi-row selection with mixed pin states (one unpinned, one pinned).
        controller.tableView.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        controller.menuNeedsUpdate(controller.snippetContextMenu)

        let mixedItems = controller.snippetContextMenu.items
        XCTAssertNil(mixedItems.first { $0.title == loc.s("manager.edit") })
        XCTAssertNil(mixedItems.first { $0.action == #selector(SnippetManagerViewController.editSelectedSnippet) })
        XCTAssertNil(mixedItems.first { $0.title == loc.s("manager.snippet.listen") })
        XCTAssertNil(mixedItems.first { $0.action == #selector(SnippetManagerViewController.listenToSelectedSnippet) })

        let mixedPinItem = mixedItems.first { $0.title == loc.s("manager.bulk.pin") }
        XCTAssertEqual(mixedPinItem?.action, #selector(SnippetManagerViewController.bulkPinSelected))
        let mixedUnpinItem = mixedItems.first { $0.title == loc.s("manager.bulk.unpin") }
        XCTAssertEqual(mixedUnpinItem?.action, #selector(SnippetManagerViewController.bulkUnpinSelected))

        let bulkDuplicateItem = mixedItems.first { $0.title == loc.s("manager.bulk.duplicate") }
        XCTAssertEqual(bulkDuplicateItem?.action, #selector(SnippetManagerViewController.bulkDuplicateSelected))
        XCTAssertEqual(bulkDuplicateItem?.keyEquivalent, "d")
        XCTAssertEqual(bulkDuplicateItem?.keyEquivalentModifierMask, [.command])

        let bulkDeleteItem = mixedItems.first { $0.title == loc.s("manager.bulk.delete") }
        XCTAssertEqual(bulkDeleteItem?.action, #selector(SnippetManagerViewController.bulkDeleteSelected))
        XCTAssertEqual(bulkDeleteItem?.keyEquivalent, "\u{8}")
        XCTAssertEqual(bulkDeleteItem?.keyEquivalentModifierMask, [])

        let bulkMoveSubmenu = mixedItems.first { $0.title == loc.s("manager.moveToGroup") }?.submenu
        XCTAssertEqual(bulkMoveSubmenu?.items.count, 2)
        XCTAssertEqual(
            Set(bulkMoveSubmenu?.items.compactMap { $0.representedObject as? UUID } ?? []),
            Set([groupA.id, groupB.id])
        )
        for item in bulkMoveSubmenu?.items ?? [] {
            XCTAssertEqual(item.action, #selector(SnippetManagerViewController.confirmBulkMove(_:)))
        }

        // Uniform pinned selection shows only Unpin (no Pin).
        controller.bulkPinSelected()
        // Bulk edits commit on the store's mutation queue (8f79ce39d); wait for the reload.
        let pinnedDeadline = Date().addingTimeInterval(5)
        while !(controller.snippets.allSatisfy(\.isPinned)), Date() < pinnedDeadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        controller.tableView.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        XCTAssertTrue(controller.snippets.allSatisfy(\.isPinned))
        controller.menuNeedsUpdate(controller.snippetContextMenu)

        let allPinnedItems = controller.snippetContextMenu.items
        XCTAssertNil(allPinnedItems.first { $0.title == loc.s("manager.bulk.pin") })
        XCTAssertEqual(
            allPinnedItems.first { $0.title == loc.s("manager.bulk.unpin") }?.action,
            #selector(SnippetManagerViewController.bulkUnpinSelected)
        )

        // Uniform unpinned selection shows only Pin (no Unpin).
        controller.bulkUnpinSelected()
        // Bulk edits commit on the store's mutation queue (8f79ce39d); wait for the reload.
        let unpinnedDeadline = Date().addingTimeInterval(5)
        while !(controller.snippets.allSatisfy { !$0.isPinned }), Date() < unpinnedDeadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        controller.tableView.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        XCTAssertTrue(controller.snippets.allSatisfy { !$0.isPinned })
        controller.menuNeedsUpdate(controller.snippetContextMenu)

        let allUnpinnedItems = controller.snippetContextMenu.items
        XCTAssertEqual(
            allUnpinnedItems.first { $0.title == loc.s("manager.bulk.pin") }?.action,
            #selector(SnippetManagerViewController.bulkPinSelected)
        )
        XCTAssertNil(allUnpinnedItems.first { $0.title == loc.s("manager.bulk.unpin") })
    }

    @MainActor
    func testDirectKeyboardCommandsForAddSubgroupAndMoveToGroup() throws {
        defer { SnippetManagerViewController.libraryOverride = nil }

        let (controller, window, groupA, groupB) = try makeManagerWithTwoGroups()
        defer { window.close() }

        // Shift+Cmd+N triggers Add Subgroup for the selected group.
        controller.selectSidebarRow(for: .group(groupA.id))
        var capturedParentID: UUID?
        controller.presentAddSubgroupOverrideForTesting = { parentID in
            capturedParentID = parentID
        }

        let addSubEvent = try makeKeyEvent(
            character: "n",
            keyCode: kVK_ANSI_N,
            modifiers: [.shift, .command],
            windowNumber: window.windowNumber
        )
        XCTAssertTrue(controller.handleGroupKeyDown(addSubEvent))
        XCTAssertEqual(capturedParentID, groupA.id)

        // Ctrl+Cmd+M pops up Move to Group menu anchored to the selected table row.
        controller.selectSidebarRow(for: .group(groupA.id))
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        var presentedMenu: NSMenu?
        var presentedHost: NSView?
        controller.presentMoveToGroupMenuOverrideForTesting = { menu, _, host in
            presentedMenu = menu
            presentedHost = host
        }

        let moveEvent = try makeKeyEvent(
            character: "m",
            keyCode: kVK_ANSI_M,
            modifiers: [.control, .command],
            windowNumber: window.windowNumber
        )
        XCTAssertTrue(controller.handleSnippetKeyDown(moveEvent))
        XCTAssertTrue(presentedHost === controller.tableView)
        XCTAssertEqual(presentedMenu?.items.count, 1)
        XCTAssertEqual(presentedMenu?.items.first?.title, groupB.name)
    }

    @MainActor
    func testInspectorInvalidCmdSAnnouncesErrorAndFocusesFirstInvalidField() {
        defer { DevTypeAccessibility.announcementObserverForTesting = nil }

        let coordinator = SnippetManagerAccessibilityCoordinator()
        let inspector = SnippetInspectorPaneController(
            loc: LocalizationManager.shared,
            accessibilityCoordinator: coordinator
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 640),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = inspector
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let snippetA = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "Body A")
        let snippetB = SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "Body B")
        let group = SnippetGroup(name: "General", snippets: [snippetA, snippetB])
        inspector.groupsProvider = { [group] }
        inspector.display(.single(.init(snippet: snippetA, groupName: group.name, groupID: group.id)))

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announced.append((message, priority))
        }

        // Duplicate trigger should announce the trigger error and focus triggerField.
        inspector.triggerField.stringValue = ";b"
        inspector.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: inspector.triggerField)
        )
        inspector.saveTapped()

        XCTAssertFalse(inspector.triggerErrorLabel.isHidden)
        XCTAssertEqual(announced.count, 1)
        XCTAssertEqual(announced[0].0, inspector.triggerErrorLabel.stringValue)
        XCTAssertEqual(announced[0].1, .high)
        if let responder = window.firstResponder as? NSView {
            XCTAssertTrue(
                responder === inspector.triggerField || responder.isDescendant(of: inspector.triggerField),
                "Invalid trigger save must focus triggerField"
            )
        } else {
            XCTFail("Expected triggerField to become first responder on invalid trigger save")
        }

        // Fix trigger, empty body -> should announce body error and focus bodyTextView.
        announced.removeAll()
        inspector.triggerField.stringValue = ";a"
        inspector.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: inspector.triggerField)
        )
        inspector.bodyTextView.string = ""
        inspector.textDidChange(Notification(name: NSText.didChangeNotification, object: inspector.bodyTextView))
        inspector.saveTapped()

        XCTAssertFalse(inspector.bodyErrorLabel.isHidden)
        XCTAssertEqual(announced.count, 1)
        XCTAssertEqual(announced[0].0, inspector.bodyErrorLabel.stringValue)
        XCTAssertEqual(announced[0].1, .high)
        XCTAssertTrue(window.firstResponder === inspector.bodyTextView)
    }

    @MainActor
    func testSidebarRowSemanticsOmitEditHelpForSmartViewsAndTags() {
        let loc = LocalizationManager.shared

        let allDescriptor = SnippetManagerAccessibilityCoordinator.SidebarRowSemantics.descriptor(
            for: .allSnippets(name: loc.s("manager.group.all"), count: 12),
            localization: loc
        )
        XCTAssertNil(allDescriptor.help)
        XCTAssertEqual(allDescriptor.label, loc.s("ax.sidebar.smartView", loc.s("manager.group.all")))
        XCTAssertEqual(allDescriptor.value, loc.s("ax.groupRow.count", 12))

        let pinnedDescriptor = SnippetManagerAccessibilityCoordinator.SidebarRowSemantics.descriptor(
            for: .pinned(name: loc.s("manager.sidebar.pinned"), count: 3),
            localization: loc
        )
        XCTAssertNil(pinnedDescriptor.help)
        XCTAssertEqual(pinnedDescriptor.label, loc.s("ax.sidebar.smartView", loc.s("manager.sidebar.pinned")))
        XCTAssertEqual(pinnedDescriptor.value, loc.s("ax.groupRow.count", 3))

        let tagDescriptor = SnippetManagerAccessibilityCoordinator.SidebarRowSemantics.descriptor(
            for: .tag(name: "work", count: 4),
            localization: loc
        )
        XCTAssertNil(tagDescriptor.help)
        XCTAssertEqual(tagDescriptor.label, loc.s("ax.sidebar.tag", "work"))
        XCTAssertEqual(tagDescriptor.value, loc.s("ax.groupRow.count", 4))

        let groupDescriptor = SnippetManagerAccessibilityCoordinator.SidebarRowSemantics.descriptor(
            for: .group(name: "Work", count: 5, enabled: true),
            localization: loc
        )
        XCTAssertEqual(groupDescriptor.help, loc.s("ax.groupRow.help"))
        XCTAssertEqual(groupDescriptor.label, loc.s("ax.groupRow", "Work"))
        XCTAssertTrue(groupDescriptor.value?.contains(loc.s("ax.enabled")) == true)
    }

    @MainActor
    func testManagerAccessibilityCoordinatorAnnouncesMutationsUndoRedoAndInspectorToggle() throws {
        defer {
            SnippetManagerViewController.libraryOverride = nil
            DevTypeAccessibility.announcementObserverForTesting = nil
        }

        let (controller, window, _, _) = try makeManagerWithTwoGroups()
        defer { window.close() }

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announced.append((message, priority))
        }

        let loc = LocalizationManager.shared
        controller.accessibilityCoordinator.announceMutation(.committed(actionName: "Delete Snippet"))
        controller.accessibilityCoordinator.announceMutation(.undone(actionName: "Delete Snippet"))
        controller.accessibilityCoordinator.announceMutation(.redone(actionName: "Delete Snippet"))

        XCTAssertEqual(announced.count, 3)
        XCTAssertEqual(announced[0].0, loc.s("ax.announce.manager.mutationCommitted", "Delete Snippet"))
        XCTAssertEqual(announced[0].1, .medium)
        XCTAssertEqual(announced[1].0, loc.s("ax.announce.manager.undone", "Delete Snippet"))
        XCTAssertEqual(announced[1].1, .medium)
        XCTAssertEqual(announced[2].0, loc.s("ax.announce.manager.redone", "Delete Snippet"))
        XCTAssertEqual(announced[2].1, .medium)

        announced.removeAll()
        // The toggle saves the user's preference; leaving it off hides the inspector from later tests.
        let savedPreference = UserDefaults.standard.object(forKey: SnippetInspectorLayoutPolicy.defaultsKey)
        defer { UserDefaults.standard.set(savedPreference, forKey: SnippetInspectorLayoutPolicy.defaultsKey) }
        let wasVisible = controller.isInspectorCurrentlyVisible
        controller.toggleInspector()
        XCTAssertEqual(controller.isInspectorCurrentlyVisible, !wasVisible)
        XCTAssertEqual(announced.count, 1)
        let toggleAnnouncement = try XCTUnwrap(announced.first)
        XCTAssertEqual(
            toggleAnnouncement.0,
            loc.s(controller.isInspectorCurrentlyVisible ? "ax.announce.inspector.shown" : "ax.announce.inspector.hidden")
        )
        XCTAssertEqual(toggleAnnouncement.1, .medium)
    }

    @MainActor
    func testInspectorLiveValidationAnnouncesCoalescedWithoutDuplicatingCmdS() {
        var pendingBlocks: [() -> Void] = []
        var cancelledIndices: Set<Int> = []
        var announced: [(String, NSAccessibilityPriorityLevel)] = []

        let announcementCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                announced.append((message, priority))
            },
            schedule: { _, block in
                let index = pendingBlocks.count
                pendingBlocks.append(block)
                return {
                    cancelledIndices.insert(index)
                }
            }
        )
        let coordinator = SnippetManagerAccessibilityCoordinator(
            announcementCoordinator: announcementCoordinator
        )
        let inspector = SnippetInspectorPaneController(
            loc: LocalizationManager.shared,
            accessibilityCoordinator: coordinator
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 640),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = inspector
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let snippetA = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "Body A")
        let snippetB = SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "Body B")
        let group = SnippetGroup(name: "General", snippets: [snippetA, snippetB])
        inspector.groupsProvider = { [group] }
        inspector.display(.single(.init(snippet: snippetA, groupName: group.name, groupID: group.id)))

        func flushPendingAnnouncements() {
            let snapshotCount = pendingBlocks.count
            for index in 0..<snapshotCount where !cancelledIndices.contains(index) {
                cancelledIndices.insert(index)
                pendingBlocks[index]()
            }
        }

        // Duplicate trigger schedules a coalesced .high announcement.
        inspector.triggerField.stringValue = ";b"
        inspector.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: inspector.triggerField)
        )
        XCTAssertTrue(announced.isEmpty)
        flushPendingAnnouncements()
        XCTAssertEqual(announced.count, 1)
        XCTAssertEqual(announced[0].0, inspector.triggerErrorLabel.stringValue)
        XCTAssertEqual(announced[0].1, .high)

        // Rapid edits while the same error persists are deduplicated.
        inspector.titleField.stringValue = "Alpha Edited"
        inspector.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: inspector.titleField)
        )
        flushPendingAnnouncements()
        XCTAssertEqual(announced.count, 1)

        // Fixing both fields resets history so a subsequent repeat announces again.
        inspector.triggerField.stringValue = ";a"
        inspector.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: inspector.triggerField)
        )
        flushPendingAnnouncements()
        XCTAssertEqual(announced.count, 1)

        inspector.triggerField.stringValue = ";b"
        inspector.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: inspector.triggerField)
        )
        flushPendingAnnouncements()
        XCTAssertEqual(announced.count, 2)
        XCTAssertEqual(announced[1].0, inspector.triggerErrorLabel.stringValue)
        XCTAssertEqual(announced[1].1, .high)

        // Invoking Cmd+S (saveTapped) before the coalesced timer fires announces once and cancels pending speech.
        announced.removeAll()
        inspector.triggerField.stringValue = ";a"
        inspector.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: inspector.triggerField)
        )
        inspector.bodyTextView.string = ""
        inspector.textDidChange(Notification(name: NSText.didChangeNotification, object: inspector.bodyTextView))
        inspector.saveTapped()
        flushPendingAnnouncements()

        XCTAssertEqual(announced.count, 1)
        XCTAssertEqual(announced[0].0, inspector.bodyErrorLabel.stringValue)
        XCTAssertEqual(announced[0].1, .high)
    }

    @MainActor
    func testInspectorRTFDLoadFailureShowsReadOnlyBannerAnnouncesAndRecovers() throws {
        defer { DevTypeAccessibility.announcementObserverForTesting = nil }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeyboardVoiceOverRTFDTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let rtfdStore = RichTextDocumentStore(directory: tempDir)
        let rtfdPath = try rtfdStore.save(
            attributedString: NSAttributedString(
                string: "Materialized Rich Body",
                attributes: [.font: NSFont.boldSystemFont(ofSize: 13)]
            )
        )
        let packageURL = try XCTUnwrap(rtfdStore.containedURL(forRTFDPath: rtfdPath))
        let stashedURL = packageURL.deletingLastPathComponent().appendingPathComponent("stashed-\(rtfdPath)")
        try FileManager.default.moveItem(at: packageURL, to: stashedURL)

        let editableRTFD = SnippetModel(
            title: "Rich Snippet",
            triggerKeyword: ";rich",
            replacementText: "Fallback",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: rtfdPath
        )
        let group = SnippetGroup(name: "General", snippets: [editableRTFD])

        let loc = LocalizationManager.shared
        let inspector = SnippetInspectorPaneController(loc: loc)
        inspector.richTextStore = rtfdStore
        inspector.groupsProvider = { [group] }
        _ = inspector.view

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announced.append((message, priority))
        }

        inspector.display(.single(.init(snippet: editableRTFD, groupName: group.name, groupID: group.id)))

        let expectedFailureMessage = loc.s("inspector.readonly.rtfdLoadFailed")
        XCTAssertTrue(inspector.rtfdLoadFailed)
        XCTAssertFalse(inspector.bodyTextView.isEditable)
        XCTAssertFalse(inspector.readOnlyBanner.isHidden)
        XCTAssertEqual(inspector.readOnlyBannerLabel.stringValue, expectedFailureMessage)
        XCTAssertEqual(announced.count, 1)
        XCTAssertEqual(announced[0].0, expectedFailureMessage)
        XCTAssertEqual(announced[0].1, .high)

        // Materializing the package restores editability and hides the read-only banner for editable snippets.
        try FileManager.default.moveItem(at: stashedURL, to: packageURL)
        NotificationCenter.default.post(
            name: RichTextDocumentStore.didMaterializePackageNotification,
            object: rtfdStore,
            userInfo: ["path": rtfdPath, "url": packageURL]
        )
        let editableDeadline = Date().addingTimeInterval(1.0)
        while inspector.rtfdLoadFailed && Date() < editableDeadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }

        XCTAssertFalse(inspector.rtfdLoadFailed)
        XCTAssertTrue(inspector.bodyTextView.isEditable)
        XCTAssertTrue(inspector.readOnlyBanner.isHidden)

        // When a snippet already has a readOnlyReason, recovery preserves that banner text.
        try FileManager.default.moveItem(at: packageURL, to: stashedURL)
        let regexRTFD = SnippetModel(
            title: "Regex Rich Snippet",
            triggerKeyword: "^;rich$",
            replacementText: "Fallback",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: rtfdPath,
            isRegexTrigger: true
        )
        let regexGroup = SnippetGroup(name: "General", snippets: [regexRTFD])
        inspector.groupsProvider = { [regexGroup] }
        inspector.display(.single(.init(snippet: regexRTFD, groupName: regexGroup.name, groupID: regexGroup.id)))

        XCTAssertTrue(inspector.rtfdLoadFailed)
        XCTAssertFalse(inspector.readOnlyBanner.isHidden)
        XCTAssertEqual(inspector.readOnlyBannerLabel.stringValue, expectedFailureMessage)

        try FileManager.default.moveItem(at: stashedURL, to: packageURL)
        NotificationCenter.default.post(
            name: RichTextDocumentStore.didMaterializePackageNotification,
            object: rtfdStore,
            userInfo: ["path": rtfdPath, "url": packageURL]
        )
        let regexDeadline = Date().addingTimeInterval(1.0)
        while inspector.rtfdLoadFailed && Date() < regexDeadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }

        XCTAssertFalse(inspector.rtfdLoadFailed)
        XCTAssertFalse(inspector.readOnlyBanner.isHidden)
        XCTAssertEqual(inspector.readOnlyBannerLabel.stringValue, loc.s("inspector.readonly.regexTrigger"))
    }

    @MainActor
    func testInspectorActionRowWrapsWithoutClippingAt310ptAnd15xTextScale() {
        defer {
            DevTypeAccessibility.textScaleOverride = nil
            ThemeEngine.shared.resetSimulation()
        }

        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let inspector = SnippetInspectorPaneController(loc: LocalizationManager.shared)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 310, height: 640),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = inspector
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let snippet = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "Body A")
        let group = SnippetGroup(name: "General", snippets: [snippet])
        inspector.groupsProvider = { [group] }
        inspector.display(.single(.init(snippet: snippet, groupName: group.name, groupID: group.id)))

        // Make the draft dirty so Save, Revert, and Advanced Editor are all visible.
        inspector.titleField.stringValue = "Alpha Edited"
        inspector.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: inspector.titleField)
        )

        window.layoutIfNeeded()
        inspector.view.layoutSubtreeIfNeeded()
        inspector.actionRow.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()

        let buttons: [NSView] = [inspector.saveButton, inspector.revertButton, inspector.advancedEditorButton]
        for button in buttons {
            XCTAssertFalse(button.isHidden)
        }
        XCTAssertTrue(inspector.actionRow.isWrapped)
        XCTAssertGreaterThanOrEqual(inspector.actionRow.rowCountForTesting, 2)
        XCTAssertEqual(inspector.actionRow.subviews, buttons)

        var framesInRow: [NSRect] = []
        for button in buttons {
            let rectInRow = button.convert(button.bounds, to: inspector.actionRow)
            XCTAssertGreaterThanOrEqual(rectInRow.minX, -0.5)
            XCTAssertLessThanOrEqual(rectInRow.maxX, inspector.actionRow.bounds.width + 0.5)

            let rectInInspector = button.convert(button.bounds, to: inspector.view)
            XCTAssertGreaterThanOrEqual(rectInInspector.minX, -0.5)
            XCTAssertLessThanOrEqual(rectInInspector.maxX, inspector.view.bounds.width + 0.5)

            framesInRow.append(rectInRow)
        }

        for i in 0..<framesInRow.count {
            for j in (i + 1)..<framesInRow.count {
                XCTAssertFalse(
                    framesInRow[i].insetBy(dx: 0.5, dy: 0.5).intersects(framesInRow[j].insetBy(dx: 0.5, dy: 0.5)),
                    "Action row buttons must not overlap (\(framesInRow[i]) vs \(framesInRow[j]))"
                )
            }
        }
    }
}
