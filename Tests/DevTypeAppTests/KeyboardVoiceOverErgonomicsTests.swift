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
        let first = NSView()
        let hidden = NSView()
        hidden.isHidden = true
        let second = NSView()
        let third = NSView()

        KeyViewLoop.connect([first, hidden, second, third])

        XCTAssertTrue(first.nextKeyView === second)
        XCTAssertTrue(second.nextKeyView === third)
        XCTAssertTrue(third.nextKeyView === first)
        XCTAssertNil(hidden.nextKeyView)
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
        controller.mutate("Delete", completion: { _ in deleted.fulfill() }) { groups in
            groups[0].snippets.removeAll { $0.id == third.id }
        }
        wait(for: [deleted], timeout: 5)
        XCTAssertEqual(controller.snippets.count, 2)
        XCTAssertEqual(controller.tableView.selectedRow, 1)
        XCTAssertEqual(controller.snippets[1].id, second.id)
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
        let controller = ShortcutReferenceViewController(localization: .shared)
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
        window.initialFirstResponder = controller.searchField
        _ = controller.view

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

        // First Escape clears non-empty search text without closing the window.
        controller.searchField.stringValue = "Duplicate"
        _ = controller.searchField.sendAction(controller.searchField.action, to: controller.searchField.target)
        XCTAssertTrue(handoff.handleEscape())
        XCTAssertTrue(controller.searchField.stringValue.isEmpty)
        XCTAssertFalse(window.didClose)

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
}
