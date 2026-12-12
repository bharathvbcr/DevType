import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class BulkDialogAndEmptyFilterTests: XCTestCase {
    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        DevTypeAlert.presenterOverride = nil
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        SnippetManagerViewController.libraryOverride = nil
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        }
        super.tearDown()
    }

    private func makeStore(snippets: [SnippetModel]) throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BulkDialogAndEmptyFilterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "BulkDialogAndEmptyFilterTests.\(UUID().uuidString)"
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

    private func descendants(of root: NSView) -> [NSView] {
        var result: [NSView] = []
        var stack = root.subviews
        while let current = stack.popLast() {
            result.append(current)
            stack.append(contentsOf: current.subviews)
        }
        return result
    }

    // MARK: - Empty Filter Chip State

    func testEmptyFilterChipUsesLocalizedFilterEmptyMessageWithoutEmptyQuotes() throws {
        let snippet = SnippetModel(title: "Greeting", triggerKeyword: ":hi", replacementText: "Hello")
        let store = try makeStore(snippets: [snippet])
        SnippetManagerViewController.libraryOverride = store

        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            let loc = LocalizationManager.shared
            let controller = SnippetManagerViewController()
            _ = controller.view

            controller.filterField.stringValue = ""
            controller.activeFilter = .disabled
            controller.applyFilterAndReloadTable()

            XCTAssertFalse(controller.emptyState.isHidden)
            let labels = descendants(of: controller.emptyState)
                .compactMap { $0 as? NSTextField }
                .map(\.stringValue)

            XCTAssertTrue(
                labels.contains(loc.s("snippets.filter.empty")),
                "\(language.rawValue) empty filter state must show snippets.filter.empty, got \(labels)"
            )
            for label in labels {
                XCTAssertFalse(label.contains("“”"), "\(language.rawValue) label leaked empty curly quotes: \(label)")
                XCTAssertFalse(label.contains("\"\""), "\(language.rawValue) label leaked empty straight quotes: \(label)")
                XCTAssertFalse(label.contains("「」"), "\(language.rawValue) label leaked empty Japanese quotes: \(label)")
            }
        }
    }

    // MARK: - Bulk Delete Confirmation

    func testBulkDeleteUsesDevTypeAlertConfirmWithCountAwareCopyAndDeletesOnConfirm() throws {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let first = SnippetModel(title: "One", triggerKeyword: ":one", replacementText: "1")
        let second = SnippetModel(title: "Two", triggerKeyword: ":two", replacementText: "2")
        let third = SnippetModel(title: "Three", triggerKeyword: ":three", replacementText: "3")
        let store = try makeStore(snippets: [first, second, third])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        _ = controller.view
        controller.tableView.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)

        var capturedTitle: String?
        var capturedMessage: String?
        var capturedStyle: NSAlert.Style?
        var capturedButtons: [String] = []
        let deleted = expectation(description: "bulk delete saved")
        var armed = false
        let token = store.addGroupListener { groups in
            guard armed else { return }
            if groups.flatMap(\.snippets).count == 1 {
                deleted.fulfill()
            }
        }
        defer { store.removeListener(token: token) }

        DevTypeAlert.presenterOverride = { title, message, style, buttons, _, handler in
            capturedTitle = title
            capturedMessage = message
            capturedStyle = style
            capturedButtons = buttons
            armed = true
            handler?(0)
        }

        controller.bulkDeleteSelected()
        wait(for: [deleted], timeout: 5)

        XCTAssertEqual(capturedStyle, .critical)
        XCTAssertEqual(capturedTitle, loc.s("manager.bulk.delete.confirm.title", 2))
        XCTAssertEqual(capturedMessage, loc.s("manager.bulk.delete.confirm.message", 2))
        XCTAssertEqual(capturedButtons, [loc.s("common.delete"), loc.s("common.cancel")])
        XCTAssertEqual(store.loadGroups().flatMap(\.snippets).map(\.id), [third.id])
    }

    func testBulkDeleteCancelPerformsNoMutation() throws {
        LocalizationManager.shared.language = .en
        let first = SnippetModel(title: "One", triggerKeyword: ":one", replacementText: "1")
        let second = SnippetModel(title: "Two", triggerKeyword: ":two", replacementText: "2")
        let store = try makeStore(snippets: [first, second])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        _ = controller.view
        controller.tableView.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)

        var alertPresented = false
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            alertPresented = true
            handler?(1)
        }

        controller.bulkDeleteSelected()

        XCTAssertTrue(alertPresented)
        XCTAssertEqual(store.loadGroups().flatMap(\.snippets).count, 2)
    }

    // MARK: - Bulk Prefix / Suffix Accessory & Preview

    func testBulkPrefixSuffixAccessoryDefaultsPreviewAndApplyButtonState() {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let selected = [
            SnippetModel(title: "Sig", triggerKeyword: "sig", replacementText: "Signature"),
            SnippetModel(title: "Addr", triggerKeyword: "addr", replacementText: "Address"),
            SnippetModel(title: "PR", triggerKeyword: "prchk", replacementText: "Checklist"),
            SnippetModel(title: "SQL", triggerKeyword: "", replacementText: "SELECT 1")
        ]

        let applyButton = NSButton(title: "", target: nil, action: nil)
        let accessory = BulkPrefixSuffixAccessoryController(
            selectedSnippets: selected,
            applyButton: applyButton,
            localization: loc
        )

        XCTAssertEqual(accessory.view.frame.size, BulkPrefixSuffixAccessoryController.accessorySize)
        XCTAssertEqual(accessory.skipEmptyCheckbox.state, .on)
        XCTAssertFalse(applyButton.isEnabled, "Apply must start disabled when prefix and suffix are empty")
        XCTAssertEqual(applyButton.title, loc.s("manager.bulk.prefixSuffix.apply", 3))
        XCTAssertTrue(accessory.previewLabel.stringValue.contains(loc.s("manager.bulk.prefixSuffix.preview.skipped", 1)))

        accessory.prefixField.stringValue = ":"
        accessory.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: accessory.prefixField))

        XCTAssertTrue(applyButton.isEnabled)
        XCTAssertEqual(applyButton.title, loc.s("manager.bulk.prefixSuffix.apply", 3))
        XCTAssertEqual(
            accessory.previewLabel.stringValue,
            "Preview: sig -> :sig, addr -> :addr (+1 more) · 1 without trigger skipped"
        )

        accessory.skipEmptyCheckbox.state = .off
        accessory.refresh()

        XCTAssertTrue(applyButton.isEnabled)
        XCTAssertEqual(applyButton.title, loc.s("manager.bulk.prefixSuffix.apply", 4))
        XCTAssertFalse(accessory.previewLabel.stringValue.contains("skipped"))
    }

    func testBulkPrefixSuffixDisablesApplyWhenAllSelectedSnippetsAreTriggerlessAndGuardIsOn() {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let triggerless = [
            SnippetModel(title: "Note A", triggerKeyword: "", replacementText: "A"),
            SnippetModel(title: "Note B", triggerKeyword: "", replacementText: "B")
        ]

        let applyButton = NSButton(title: "", target: nil, action: nil)
        let accessory = BulkPrefixSuffixAccessoryController(
            selectedSnippets: triggerless,
            applyButton: applyButton,
            localization: loc
        )

        accessory.prefixField.stringValue = ":"
        accessory.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: accessory.prefixField))

        XCTAssertFalse(applyButton.isEnabled, "Apply must stay disabled when zero snippets are eligible")
        XCTAssertEqual(applyButton.title, loc.s("manager.bulk.prefixSuffix.apply", 0))
        XCTAssertTrue(accessory.previewLabel.stringValue.contains(loc.s("manager.bulk.prefixSuffix.preview.noChanges")))

        accessory.skipEmptyCheckbox.state = .off
        accessory.refresh()

        XCTAssertTrue(applyButton.isEnabled)
        XCTAssertEqual(applyButton.title, loc.s("manager.bulk.prefixSuffix.apply", 2))
        XCTAssertEqual(accessory.previewLabel.stringValue, "Preview: (none) -> :, (none) -> :")
    }

    // MARK: - Bulk Prefix / Suffix Mutation Behavior

    func testApplyBulkPrefixSuffixSkipsTriggerlessByDefaultAndIncludesWhenUnchecked() throws {
        let withTrigger = SnippetModel(title: "Sig", triggerKeyword: "sig", replacementText: "Signature")
        let triggerless = SnippetModel(title: "SQL", triggerKeyword: "", replacementText: "SELECT 1")
        let store = try makeStore(snippets: [withTrigger, triggerless])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        _ = controller.view

        let skippedDone = expectation(description: "prefix applied skipping triggerless")
        controller.applyBulkPrefixSuffix(
            to: [withTrigger, triggerless],
            prefix: ":",
            suffix: "",
            skipEmptyTriggers: true
        ) { result in
            if case .saved = result {
                skippedDone.fulfill()
            } else {
                XCTFail("Expected .saved, got \(result)")
            }
        }
        wait(for: [skippedDone], timeout: 5)

        let afterSkipped = store.loadGroups().flatMap(\.snippets)
        XCTAssertEqual(afterSkipped.first { $0.id == withTrigger.id }?.triggerKeyword, ":sig")
        XCTAssertEqual(afterSkipped.first { $0.id == triggerless.id }?.triggerKeyword, "")

        let includeDone = expectation(description: "suffix applied including triggerless")
        controller.applyBulkPrefixSuffix(
            to: afterSkipped,
            prefix: "",
            suffix: "!",
            skipEmptyTriggers: false
        ) { result in
            if case .saved = result {
                includeDone.fulfill()
            } else {
                XCTFail("Expected .saved, got \(result)")
            }
        }
        wait(for: [includeDone], timeout: 5)

        let afterIncluded = store.loadGroups().flatMap(\.snippets)
        XCTAssertEqual(afterIncluded.first { $0.id == withTrigger.id }?.triggerKeyword, ":sig!")
        XCTAssertEqual(afterIncluded.first { $0.id == triggerless.id }?.triggerKeyword, "!")
    }

    func testApplyBulkPrefixSuffixNoOpsOnEmptyInputsOrZeroEligibleSnippets() throws {
        let triggerless = SnippetModel(title: "SQL", triggerKeyword: "", replacementText: "SELECT 1")
        let store = try makeStore(snippets: [triggerless])
        let initialRevision = store.libraryRevision
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        _ = controller.view

        var completionCalled = false
        controller.applyBulkPrefixSuffix(
            to: [triggerless],
            prefix: "",
            suffix: "",
            skipEmptyTriggers: false
        ) { _ in
            completionCalled = true
        }
        controller.applyBulkPrefixSuffix(
            to: [triggerless],
            prefix: ":",
            suffix: "",
            skipEmptyTriggers: true
        ) { _ in
            completionCalled = true
        }

        XCTAssertFalse(completionCalled)
        XCTAssertEqual(store.libraryRevision, initialRevision)
        XCTAssertEqual(store.loadGroups().flatMap(\.snippets).first?.triggerKeyword, "")
    }
}
