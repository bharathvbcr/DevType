import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class ControllerKeyboardVoiceOverTests: XCTestCase {
    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        }
        SnippetManagerViewController.libraryOverride = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeStore(
        snippets: [SnippetModel] = [],
        secrets: [SecretModel] = []
    ) throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ControllerKeyboardVoiceOverTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "ControllerKeyboardVoiceOverTests.\(UUID().uuidString)"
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
        let groups = SnippetDocument(
            groups: [SnippetGroup(name: "General", snippets: snippets)],
            secrets: secrets
        ).transactionGroups
        let outcome = store.saveGroups(groups)
        XCTAssertTrue(outcome.didSave)
        return store
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func commandKeyEvent(
        _ characters: String,
        keyCode: Int,
        window: NSWindow
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: UInt16(keyCode)
            )
        )
    }

    private func isSearchFieldFocused(_ field: NSSearchField, in window: NSWindow) -> Bool {
        if window.firstResponder === field { return true }
        if let editor = window.firstResponder as? NSTextView, editor.delegate === field {
            return true
        }
        return false
    }

    // MARK: - SnippetManagerViewController

    func testSnippetManagerCommandFFocusesFilterAndCommandNOpensSheet() throws {
        let store = try makeStore(snippets: [
            SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "Alpha")
        ])
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        let window = NSWindow(contentViewController: controller)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }

        window.makeFirstResponder(controller.tableView)
        let cmdF = try commandKeyEvent("f", keyCode: kVK_ANSI_F, window: window)
        XCTAssertTrue(controller.view.performKeyEquivalent(with: cmdF))
        XCTAssertTrue(isSearchFieldFocused(controller.filterField, in: window))

        let cmdN = try commandKeyEvent("n", keyCode: kVK_ANSI_N, window: window)
        XCTAssertTrue(controller.view.performKeyEquivalent(with: cmdN))
        XCTAssertNotNil(window.attachedSheet)
    }

    func testSnippetManagerSearchHandoffFlushesFilterAndFocusesTable() throws {
        let store = try makeStore(snippets: [
            SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "Alpha"),
            SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "Beta")
        ])
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        let window = NSWindow(contentViewController: controller)
        defer { window.close() }

        controller.filterField.stringValue = "Beta"
        controller.filterChanged()
        XCTAssertNotNil(controller.filterDebounce)

        let handled = controller.control(
            controller.filterField,
            textView: NSTextView(),
            doCommandBy: #selector(NSResponder.moveDown(_:))
        )
        XCTAssertTrue(handled)
        XCTAssertNil(controller.filterDebounce)
        XCTAssertEqual(controller.snippets.map(\.title), ["Beta"])
        XCTAssertEqual(controller.tableView.selectedRow, 0)
        XCTAssertTrue(window.firstResponder === controller.tableView)

        controller.tableView.deselectAll(nil)
        window.makeFirstResponder(controller.filterField)
        let handledReturn = controller.control(
            controller.filterField,
            textView: NSTextView(),
            doCommandBy: #selector(NSResponder.insertNewline(_:))
        )
        XCTAssertTrue(handledReturn)
        XCTAssertEqual(controller.tableView.selectedRow, 0)
        XCTAssertTrue(window.firstResponder === controller.tableView)
    }

    func testSnippetManagerNextKeyViewLoopConnectsPrimaryControls() throws {
        let store = try makeStore()
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        _ = controller.view

        var visited: [ObjectIdentifier] = []
        var current: NSView? = controller.filterField
        for _ in 0..<40 {
            guard let view = current else { break }
            let id = ObjectIdentifier(view)
            if visited.contains(id) { break }
            visited.append(id)
            current = view.nextKeyView
        }

        XCTAssertTrue(visited.contains(ObjectIdentifier(controller.groupOutline)))
        XCTAssertTrue(visited.contains(ObjectIdentifier(controller.tableView)))
        if let allChip = controller.filterChipButtons[.all] {
            XCTAssertTrue(visited.contains(ObjectIdentifier(allChip)))
        }
        XCTAssertTrue(current === controller.filterField)
    }

    func testSnippetManagerFilterChipsExposeAccessibilityState() throws {
        let store = try makeStore()
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        _ = controller.view

        let loc = LocalizationManager.shared
        let allButton = try XCTUnwrap(controller.filterChipButtons[.all])
        let enabledButton = try XCTUnwrap(controller.filterChipButtons[.enabled])

        XCTAssertTrue(allButton.isAccessibilitySelected())
        XCTAssertEqual(allButton.accessibilityValue() as? String, loc.s("ax.selected"))
        XCTAssertFalse(enabledButton.isAccessibilitySelected())
        XCTAssertEqual(enabledButton.accessibilityValue() as? String, loc.s("ax.notSelected"))

        controller.filterChipTapped(enabledButton)

        XCTAssertFalse(allButton.isAccessibilitySelected())
        XCTAssertEqual(allButton.accessibilityValue() as? String, loc.s("ax.notSelected"))
        XCTAssertTrue(enabledButton.isAccessibilitySelected())
        XCTAssertEqual(enabledButton.accessibilityValue() as? String, loc.s("ax.selected"))
    }

    func testSnippetManagerSelectionClampsOnMutationFallbackButNotOnSearchFilter() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "Alpha")
        let second = SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "Beta")
        let store = try makeStore(snippets: [first, second])
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        _ = controller.view

        // Search filtering out a selected snippet must leave selection empty.
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.filterField.stringValue = "Beta"
        controller.applyFilterAndReloadTable()
        XCTAssertEqual(controller.snippets.map(\.id), [second.id])
        XCTAssertEqual(controller.tableView.selectedRow, -1)

        // Mutation fallback clamps to the nearest remaining row.
        controller.filterField.stringValue = ""
        controller.applyFilterAndReloadTable()
        controller.restoreSelection(ids: [UUID()], fallbackRow: 5)
        XCTAssertEqual(controller.tableView.selectedRow, 1)
    }

    func testSnippetManagerTracksEmptyStateAndBulkAnnouncementsWithoutDuplicates() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "Alpha")
        let second = SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "Beta")
        let store = try makeStore(snippets: [first, second])
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        _ = controller.view

        let loc = LocalizationManager.shared
        XCTAssertNil(controller.lastEmptyStateAnnouncement)
        XCTAssertFalse(controller.lastBulkBarVisible)

        controller.tableView.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        controller.updateBulkBar()
        XCTAssertTrue(controller.lastBulkBarVisible)
        XCTAssertEqual(controller.lastBulkModeAnnouncement, loc.s("manager.bulk.selected", 2))

        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.updateBulkBar()
        XCTAssertFalse(controller.lastBulkBarVisible)
        XCTAssertEqual(controller.lastBulkModeAnnouncement, loc.s("ax.manager.bulkExited"))

        controller.filterField.stringValue = "NoMatchingSnippetXYZ"
        controller.applyFilterAndReloadTable()
        XCTAssertNotNil(controller.lastEmptyStateAnnouncement)

        controller.filterField.stringValue = ""
        controller.applyFilterAndReloadTable()
        XCTAssertNil(controller.lastEmptyStateAnnouncement)
    }

    // MARK: - SecretManagerViewController

    func testSecretManagerCommandFHandoffCopyAndNextKeyView() throws {
        let first = SecretModel(title: "Alpha")
        let second = SecretModel(title: "Beta")
        let store = try makeStore(secrets: [first, second])
        var copied: [UUID] = []
        let manager = SecretManagerViewController(store: store, onCopy: { copied.append($0.id) }, onRepair: {})
        let window = NSWindow(contentViewController: manager)
        defer { window.close() }

        let views = descendants(of: manager.view)
        let search = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)

        // nextKeyView loop starts at search -> table and cycles back to search.
        XCTAssertTrue(search.nextKeyView === table)
        var cursor: NSView? = search.nextKeyView
        var steps = 0
        while let current = cursor, current !== search, steps < 20 {
            cursor = current.nextKeyView
            steps += 1
        }
        XCTAssertTrue(cursor === search)

        // Command-F focuses search.
        window.makeFirstResponder(table)
        let cmdF = try commandKeyEvent("f", keyCode: kVK_ANSI_F, window: window)
        XCTAssertTrue(manager.view.performKeyEquivalent(with: cmdF))
        XCTAssertTrue(isSearchFieldFocused(search, in: window))

        // While search is focused, copy(_:) must not copy a secret.
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let copyMenuItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        XCTAssertFalse(manager.validateMenuItem(copyMenuItem))
        manager.copy(nil)
        XCTAssertTrue(copied.isEmpty)

        // Down arrow in search transfers focus to the table.
        table.deselectAll(nil)
        XCTAssertTrue(
            manager.control(search, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveDown(_:)))
        )
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertEqual(table.selectedRow, 0)

        // With table focused, copy(_:) routes to copySecret().
        XCTAssertTrue(manager.validateMenuItem(copyMenuItem))
        manager.copy(nil)
        XCTAssertEqual(copied, [first.id])
    }

    // MARK: - SecretEditorController

    func testSecretEditorRewiresNextKeyViewAcrossSwapValueTwins() throws {
        let store = try makeStore()
        let editor = SecretEditorController(existing: nil, store: store, onDismiss: {})
        _ = editor.view

        let reveal = try XCTUnwrap(
            descendants(of: editor.view).compactMap { $0 as? NSButton }.first {
                $0.title == LocalizationManager.shared.s("secrets.value.show")
            }
        )

        XCTAssertTrue(editor.nameField.nextKeyView === editor.valueField)
        XCTAssertTrue(editor.valueField.nextKeyView === reveal)
        XCTAssertTrue(reveal.nextKeyView === editor.tagsField)

        reveal.performClick(nil)
        XCTAssertTrue(editor.nameField.nextKeyView === editor.revealedField)
        XCTAssertTrue(editor.revealedField.nextKeyView === reveal)
        XCTAssertNil(editor.valueField.nextKeyView)

        reveal.performClick(nil)
        XCTAssertTrue(editor.nameField.nextKeyView === editor.valueField)
        XCTAssertTrue(editor.valueField.nextKeyView === reveal)
        XCTAssertNil(editor.revealedField.nextKeyView)
    }

    // MARK: - InlineSearchPanel source contracts

    func testInlineSearchPanelEmitsVoiceOverAnnouncementsForHitsAndActionPopover() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/InlineSearchPanel.swift")
        XCTAssertTrue(source.contains("loc.p(\"ax.search.resultsCount\""))
        XCTAssertTrue(source.contains("DevTypeAccessibility.announce(resultsAnnouncement)"))
        XCTAssertTrue(source.contains("loc.s(\"ax.palette.actionsOpened\""))
        XCTAssertTrue(source.contains("loc.s(\"ax.palette.actionsClosed\")"))
        XCTAssertTrue(source.contains("self.announcePopoverSelection()"))
    }
}
