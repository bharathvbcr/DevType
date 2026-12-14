import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class BulkOperationsAndEmptyFilterTests: XCTestCase {
    private var savedLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedLanguage = LocalizationManager.shared.language
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        BulkTriggerEditSheet.dismiss()
        SnippetManagerViewController.libraryOverride = nil
        LocalizationManager.shared.language = savedLanguage
        super.tearDown()
    }

    private func makeStore(snippets: [SnippetModel]) throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BulkOperationsAndEmptyFilterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "BulkOperationsAndEmptyFilterTests.\(UUID().uuidString)"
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
        let outcome = store.saveGroups([SnippetGroup(name: "General", snippets: snippets)])
        XCTAssertTrue(outcome.didSave)
        return store
    }

    private func waitForCondition(
        timeout: TimeInterval = 5,
        _ predicate: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func keyEvent(
        keyCode: UInt16,
        characters: String,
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
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }

    // MARK: - Empty filter chip copy

    func testEmptyNonAllFilterChipsDisplayLocalizedFilterEmptyCopyWithoutEmptyQuotes() throws {
        let enabledSnippet = SnippetModel(
            title: "Work Signature",
            triggerKeyword: "sig",
            replacementText: "Best regards",
            enabled: true
        )
        let store = try makeStore(snippets: [enabledSnippet])
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        _ = controller.view

        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            let expectedSubtitle = LocalizationManager.shared.s("snippets.filter.empty")

            for filter in [SnippetListFilter.disabled, .conflicts, .images, .tagged] {
                controller.filterField.stringValue = ""
                controller.activeFilter = filter
                controller.applyFilterAndReloadTable()

                XCTAssertFalse(controller.emptyState.isHidden, "\(language.rawValue) \(filter) should show empty state")
                let labels = controller.emptyState.subviews.compactMap { $0 as? NSTextField }
                let texts = labels.map(\.stringValue)
                XCTAssertTrue(
                    texts.contains(expectedSubtitle),
                    "\(language.rawValue) \(filter) should display snippets.filter.empty (\(expectedSubtitle)), got \(texts)"
                )
                for text in texts {
                    XCTAssertFalse(text.contains("\u{201C}\u{201D}"), "Empty English quotes found in: \(text)")
                    XCTAssertFalse(text.contains("「」"), "Empty Japanese quotes found in: \(text)")
                    XCTAssertFalse(text.contains("\"\""), "Empty ASCII quotes found in: \(text)")
                }
            }
        }
    }

    // MARK: - Bulk delete confirmation

    func testBulkDeleteUsesDevTypeAlertConfirmAndDeletesOnlyAfterConfirmation() throws {
        LocalizationManager.shared.language = .en
        let first = SnippetModel(title: "Alpha", triggerKeyword: "a", replacementText: "Alpha body")
        let second = SnippetModel(title: "Beta", triggerKeyword: "b", replacementText: "Beta body")
        let third = SnippetModel(title: "Gamma", triggerKeyword: "c", replacementText: "Gamma body")
        let store = try makeStore(snippets: [first, second, third])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        let window = NSWindow(contentViewController: controller)
        defer { window.close() }

        controller.tableView.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)

        var capturedTitle: String?
        var capturedMessage: String?
        var capturedStyle: NSAlert.Style?
        var capturedButtons: [String] = []
        var capturedHandler: ((Int) -> Void)?

        DevTypeAlert.presenterOverride = { title, message, style, buttons, _, handler in
            capturedTitle = title
            capturedMessage = message
            capturedStyle = style
            capturedButtons = buttons
            capturedHandler = handler
        }

        controller.bulkDeleteSelected()

        XCTAssertEqual(capturedStyle, .critical)
        XCTAssertEqual(capturedTitle, LocalizationManager.shared.p("manager.bulk.delete.confirm.title", count: 2, 2))
        XCTAssertEqual(capturedMessage, LocalizationManager.shared.p("manager.bulk.delete.confirm.message", count: 2, 2))
        XCTAssertEqual(capturedButtons.first, LocalizationManager.shared.s("common.delete"))
        XCTAssertEqual(store.loadGroups()[0].snippets.count, 3, "Snippets must not be deleted before confirmation")

        // Cancel preserves all snippets.
        capturedHandler?(1)
        XCTAssertEqual(store.loadGroups()[0].snippets.count, 3)

        // Confirm deletes only the two selected snippets.
        controller.bulkDeleteSelected()
        capturedHandler?(0)

        XCTAssertTrue(
            waitForCondition { store.loadGroups()[0].snippets.count == 1 },
            "Confirmed bulk delete should remove the selected snippets"
        )
        XCTAssertEqual(store.loadGroups()[0].snippets.map(\.id), [third.id])
        // The store saves on its mutation queue; the undo entry is registered by the completion
        // that follows on main, so wait for that rather than racing it.
        XCTAssertTrue(waitForCondition { controller.snippetUndoManager.canUndo })
    }

    // MARK: - BulkTriggerEditPlan pure logic

    func testBulkTriggerEditPlanSkipsTriggerlessByDefaultAndUpdatesPreviewCounts() {
        let withTriggerOne = SnippetModel(title: "Work Signature", triggerKeyword: "sig", replacementText: "Hi")
        let withTriggerTwo = SnippetModel(title: "Mailing Address", triggerKeyword: "addr", replacementText: "742")
        let triggerless = SnippetModel(title: "Meeting Notes", triggerKeyword: "", replacementText: "## Notes")
        let selection = [withTriggerOne, withTriggerTwo, triggerless]

        // Empty prefix & suffix disables Apply even when triggerless snippets exist.
        let initialPlan = BulkTriggerEditPlan.make(
            snippets: selection,
            prefix: "",
            suffix: "",
            skipTriggerless: true
        )
        XCTAssertFalse(initialPlan.canApply)
        XCTAssertEqual(initialPlan.changedCount, 0)
        XCTAssertEqual(initialPlan.skippedCount, 1)
        XCTAssertEqual(initialPlan.triggerlessCount, 1)
        XCTAssertEqual(initialPlan.rows[0].state, .unchanged(trigger: "sig"))
        XCTAssertEqual(initialPlan.rows[2].state, .skippedTriggerless)

        // Adding prefix ":" updates eligible triggers and skips triggerless snippet.
        let prefixedPlan = BulkTriggerEditPlan.make(
            snippets: selection,
            prefix: ":",
            suffix: "",
            skipTriggerless: true
        )
        XCTAssertTrue(prefixedPlan.canApply)
        XCTAssertEqual(prefixedPlan.changedCount, 2)
        XCTAssertEqual(prefixedPlan.skippedCount, 1)
        XCTAssertEqual(prefixedPlan.rows[0].state, .changed(before: "sig", after: ":sig"))
        XCTAssertEqual(prefixedPlan.rows[1].state, .changed(before: "addr", after: ":addr"))
        XCTAssertEqual(prefixedPlan.rows[2].state, .skippedTriggerless)

        // Unchecking skipTriggerless includes the triggerless snippet.
        let includeTriggerlessPlan = BulkTriggerEditPlan.make(
            snippets: selection,
            prefix: ":",
            suffix: ";",
            skipTriggerless: false
        )
        XCTAssertTrue(includeTriggerlessPlan.canApply)
        XCTAssertEqual(includeTriggerlessPlan.changedCount, 3)
        XCTAssertEqual(includeTriggerlessPlan.skippedCount, 0)
        XCTAssertEqual(includeTriggerlessPlan.rows[2].state, .changed(before: "", after: ":;"))

        // Only triggerless snippets selected with skip enabled -> zero changes -> Apply disabled.
        let onlyTriggerlessPlan = BulkTriggerEditPlan.make(
            snippets: [triggerless],
            prefix: ":",
            suffix: "",
            skipTriggerless: true
        )
        XCTAssertFalse(onlyTriggerlessPlan.canApply)
        XCTAssertEqual(onlyTriggerlessPlan.changedCount, 0)
        XCTAssertEqual(onlyTriggerlessPlan.skippedCount, 1)
    }

    // MARK: - BulkTriggerEditSheet UI & integration

    func testBulkTriggerEditSheetLivePreviewAndKeyboardHandling() throws {
        LocalizationManager.shared.language = .en
        let snippets = [
            SnippetModel(title: "Work Signature", triggerKeyword: "sig", replacementText: "Hi"),
            SnippetModel(title: "Meeting Notes", triggerKeyword: "", replacementText: "## Notes")
        ]

        var completedOptions: BulkTriggerEditOptions?
        var completionCalled = false
        let controller = BulkTriggerEditController(
            snippets: snippets,
            loc: .shared
        ) { options in
            completionCalled = true
            completedOptions = options
        }
        _ = controller.view

        XCTAssertEqual(controller.skipEmptyCheckbox.state, .on)
        XCTAssertFalse(controller.applyButton.isEnabled)
        XCTAssertEqual(controller.numberOfRows(in: controller.previewTableView), 2)

        // Typing a prefix updates live preview and enables Apply.
        controller.prefixField.stringValue = ":"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.prefixField))
        XCTAssertTrue(controller.applyButton.isEnabled)
        XCTAssertEqual(controller.currentPlan.changedCount, 1)
        XCTAssertEqual(controller.currentPlan.skippedCount, 1)
        XCTAssertEqual(controller.applyButton.title, LocalizationManager.shared.p("manager.bulk.prefixSuffix.apply", count: 1, 1))

        // Submitting invokes completion with prefix and skipTriggerless = true.
        controller.submitFromKeyboard()
        XCTAssertTrue(completionCalled)
        XCTAssertEqual(completedOptions, BulkTriggerEditOptions(prefix: ":", suffix: "", skipTriggerless: true))
    }

    func testBulkPrefixSuffixSelectedCommitsViaSheetAndRegistersSingleUndo() throws {
        LocalizationManager.shared.language = .en
        let first = SnippetModel(title: "Work Signature", triggerKeyword: "sig", replacementText: "Best regards")
        let second = SnippetModel(title: "Meeting Notes", triggerKeyword: "", replacementText: "## Notes")
        let store = try makeStore(snippets: [first, second])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer {
            BulkTriggerEditSheet.dismiss()
            window.close()
        }

        controller.tableView.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        controller.bulkPrefixSuffixSelected()

        XCTAssertTrue(BulkTriggerEditSheet.isOpen)
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? BulkTriggerEditKeyablePanel }.first
        )
        XCTAssertEqual(panel.keyboardPolicy, .form)

        let contentView = try XCTUnwrap(panel.contentView)
        let views = descendants(of: contentView)
        let prefixField = try XCTUnwrap(
            views.compactMap { $0 as? GlassTextField }.first {
                $0.accessibilityLabel() == LocalizationManager.shared.s("manager.bulk.prefixSuffix.ax.prefix")
            }
        )
        let sheetController = try XCTUnwrap(prefixField.delegate as? BulkTriggerEditController)
        prefixField.stringValue = ":"
        sheetController.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: prefixField))
        XCTAssertTrue(sheetController.applyButton.isEnabled)

        // Command-Return submits the sheet.
        XCTAssertTrue(
            panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r", modifiers: .command))
        )
        XCTAssertFalse(BulkTriggerEditSheet.isOpen)

        XCTAssertTrue(
            waitForCondition { store.loadGroups()[0].snippets[0].triggerKeyword == ":sig" },
            "Eligible snippet trigger should be updated"
        )
        XCTAssertEqual(
            store.loadGroups()[0].snippets[1].triggerKeyword,
            "",
            "Triggerless snippet must remain empty when skip is enabled"
        )
        // Saved on the mutation queue; the undo entry lands in the main-queue completion.
        XCTAssertTrue(waitForCondition { controller.snippetUndoManager.canUndo })

        // Single undo restores the prior trigger.
        controller.snippetUndoManager.undo()
        XCTAssertTrue(
            waitForCondition { store.loadGroups()[0].snippets[0].triggerKeyword == "sig" },
            "Undo must restore the original trigger"
        )
    }

    // MARK: - Source contracts

    func testBulkTriggerEditSheetAndBulkDeleteFollowContracts() throws {
        let sheet = try SourceTree.text("Sources/DevTypeAppCore/BulkTriggerEditSheet.swift")
        XCTAssertTrue(sheet.contains("ModalSheetPresenter("))
        XCTAssertTrue(sheet.contains("panel.keyboardPolicy = .form"))
        XCTAssertTrue(sheet.contains("BulkTriggerEditKeyablePanel: FormKeyablePanel"))
        XCTAssertTrue(sheet.contains("panel.dtLockContentSize("))
        let assignment = try XCTUnwrap(sheet.range(of: "panel.contentView = "))
        let lock = try XCTUnwrap(sheet.range(of: "dtLockContentSize("))
        XCTAssertLessThan(assignment.lowerBound, lock.lowerBound)

        let bulk = try SourceTree.text("Sources/DevTypeAppCore/SnippetManagerViewController+Bulk.swift")
        XCTAssertFalse(bulk.contains("let alert = NSAlert()"), "Bulk actions must not instantiate raw NSAlert dialogs")
        XCTAssertTrue(bulk.contains("DevTypeAlert.confirm("))
        XCTAssertTrue(bulk.contains("destructive: true"))
        XCTAssertTrue(bulk.contains("style: .critical"))
        XCTAssertTrue(bulk.contains("BulkTriggerEditSheet.present("))
    }
}
