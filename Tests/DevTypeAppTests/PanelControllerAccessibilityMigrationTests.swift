import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class PanelControllerAccessibilityMigrationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        InlineSearchPanel.sourceAppProviderForTesting = nil
        InlineSearchPanel.sourceAppActivatorForTesting = nil
        InlineSearchPanel.close()
    }

    override func tearDown() {
        InlineSearchPanel.sourceAppProviderForTesting = nil
        InlineSearchPanel.sourceAppActivatorForTesting = nil
        InlineSearchPanel.close()
        GroupEditorSheet.dismiss()
        MacroPalettePanel.dismiss()
        FillInBuilderSheet.dismiss()
        FillInPanel.dismissFromOutsideInteraction()
        LocalizationManager.shared.language = .en
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeStore(
        snippets: [SnippetModel] = [],
        secrets: [SecretModel] = []
    ) throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PanelMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "PanelMigrationTests.\(UUID().uuidString)"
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

    private func makeWindow(hosting controller: NSViewController, size: NSSize = NSSize(width: 720, height: 560)) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        // Callers close this window in a defer; keep AppKit from also releasing it on close.
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func makeAnnouncementRecorder() -> (
        coordinator: VoiceOverAnnouncementCoordinator,
        announced: () -> [(String, NSAccessibilityPriorityLevel)]
    ) {
        var recorded: [(String, NSAccessibilityPriorityLevel)] = []
        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0,
            post: { message, priority, _ in
                recorded.append((message, priority))
            },
            schedule: { _, block in
                block()
                return {}
            }
        )
        return (coordinator, { recorded })
    }

    // MARK: - 1. ExpansionStageView Accessibility Semantics

    func testExpansionStageViewExposesGroupWithReachableTestRunButtonAndRunningLabel() throws {
        let loc = LocalizationManager.shared
        let stage = ExpansionStageView(frame: NSRect(x: 0, y: 0, width: 520, height: 48))
        stage.updatePreview("echo hello", fillInsText: nil)

        // Default (no executable script): staticText leaf with no exposed child array.
        stage.updateScriptState(
            hasExecutable: false,
            isApproved: false,
            isGloballyEnabled: true,
            isRunning: false,
            loc: loc
        )
        XCTAssertTrue(stage.testRunButton.isHidden)
        XCTAssertTrue(stage.isAccessibilityElement())
        XCTAssertEqual(stage.accessibilityRole(), .staticText)

        // Executable script present (idle): group container exposing summary child + testRunButton.
        stage.updateScriptState(
            hasExecutable: true,
            isApproved: true,
            isGloballyEnabled: true,
            isRunning: false,
            loc: loc
        )
        stage.layoutSubtreeIfNeeded()
        XCTAssertFalse(stage.testRunButton.isHidden)
        XCTAssertFalse(stage.isAccessibilityElement())
        XCTAssertEqual(stage.accessibilityRole(), .group)
        let children = try XCTUnwrap(stage.accessibilityChildren())
        XCTAssertEqual(children.count, 2)
        let summaryChild = try XCTUnwrap(children.first as? NSAccessibilityElement)
        XCTAssertEqual(summaryChild.accessibilityRole(), .staticText)
        XCTAssertFalse((summaryChild.accessibilityValue() as? String ?? "").isEmpty)
        XCTAssertTrue(children.contains { ($0 as AnyObject) === stage.testRunButton })
        XCTAssertTrue(stage.testRunButton.isAccessibilityElement())
        XCTAssertTrue(stage.testRunButton.isEnabled)
        XCTAssertEqual(stage.testRunButton.accessibilityLabel(), loc.s("ax.editor.script.testRun"))

        // While running: button is disabled and exposes localized running label.
        stage.updateScriptState(
            hasExecutable: true,
            isApproved: true,
            isGloballyEnabled: true,
            isRunning: true,
            loc: loc
        )
        XCTAssertFalse(stage.testRunButton.isEnabled)
        XCTAssertEqual(stage.testRunButton.accessibilityLabel(), loc.s("ax.editor.script.testing"))

        // Removing executable script reverts cleanly to staticText leaf.
        stage.updateScriptState(
            hasExecutable: false,
            isApproved: false,
            isGloballyEnabled: true,
            isRunning: false,
            loc: loc
        )
        XCTAssertTrue(stage.isAccessibilityElement())
        XCTAssertEqual(stage.accessibilityRole(), .staticText)
    }

    // MARK: - 2. Borderless Panel Window Titles

    func testAllFiveBorderlessPanelsConfigureLocalizedWindowTitles() throws {
        let store = try makeStore(snippets: [
            SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello")
        ])
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.makeKeyAndOrderFront(nil)
        defer { hostWindow.close() }

        for language in [AppLanguage.en, .ja, .ko] {
            LocalizationManager.shared.language = language
            let loc = LocalizationManager.shared

            // GroupEditorSheet (add & edit)
            GroupEditorSheet.present(
                from: nil,
                existing: nil,
                validate: { _ in nil },
                completion: { _ in }
            )
            let addGroupPanel = try XCTUnwrap(
                NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first { $0.isVisible }
            )
            XCTAssertEqual(addGroupPanel.title, loc.s("groupeditor.add"))
            XCTAssertEqual(addGroupPanel.accessibilityTitle(), loc.s("groupeditor.add"))
            GroupEditorSheet.dismiss()

            GroupEditorSheet.present(
                from: nil,
                existing: SnippetGroup(name: "Work"),
                validate: { _ in nil },
                completion: { _ in }
            )
            let editGroupPanel = try XCTUnwrap(
                NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first { $0.isVisible }
            )
            XCTAssertEqual(editGroupPanel.title, loc.s("groupeditor.edit"))
            XCTAssertEqual(editGroupPanel.accessibilityTitle(), loc.s("groupeditor.edit"))
            GroupEditorSheet.dismiss()

            // MacroPalettePanel
            XCTAssertTrue(MacroPalettePanel.present(from: hostWindow, loc: loc) { _ in })
            let macroPanel = try XCTUnwrap(
                NSApp.windows.compactMap { $0 as? MacroPaletteKeyablePanel }.first { $0.isVisible }
            )
            XCTAssertEqual(macroPanel.title, loc.s("macro.palette.title"))
            XCTAssertEqual(macroPanel.accessibilityTitle(), loc.s("macro.palette.title"))
            MacroPalettePanel.dismiss()

            // FillInPanel (explicit title + blank fallback)
            let fillInPanel = FillInPanel.present(
                title: "Reply Template",
                fields: [FillField(id: 0, name: "Name", kind: .text, defaultValue: "Alex")],
                loc: loc
            ) { _ in }
            XCTAssertEqual(fillInPanel.title, "Reply Template")
            XCTAssertEqual(fillInPanel.accessibilityTitle(), "Reply Template")
            FillInPanel.dismissFromOutsideInteraction()

            let fallbackFillInPanel = FillInPanel.present(
                title: "   ",
                fields: [FillField(id: 0, name: "Name", kind: .text, defaultValue: "Alex")],
                loc: loc
            ) { _ in }
            XCTAssertEqual(fallbackFillInPanel.title, loc.s("fillin.title"))
            XCTAssertEqual(fallbackFillInPanel.accessibilityTitle(), loc.s("fillin.title"))
            FillInPanel.dismissFromOutsideInteraction()

            // FillInBuilderSheet (new & edit)
            FillInBuilderSheet.present(from: hostWindow, initial: FillInSpec(), isEditing: false, loc: loc, onSave: { _ in })
            let newBuilderPanel = try XCTUnwrap(
                NSApp.windows.compactMap { $0 as? FillInBuilderKeyablePanel }.first { $0.isVisible }
            )
            XCTAssertEqual(newBuilderPanel.title, loc.s("fillin.builder.title"))
            XCTAssertEqual(newBuilderPanel.accessibilityTitle(), loc.s("fillin.builder.title"))
            FillInBuilderSheet.dismiss()

            FillInBuilderSheet.present(
                from: hostWindow,
                initial: FillInSpec(kind: .text, name: "Name"),
                isEditing: true,
                loc: loc,
                onSave: { _ in }
            )
            let editBuilderPanel = try XCTUnwrap(
                NSApp.windows.compactMap { $0 as? FillInBuilderKeyablePanel }.first { $0.isVisible }
            )
            XCTAssertEqual(editBuilderPanel.title, loc.s("fillin.builder.editTitle"))
            XCTAssertEqual(editBuilderPanel.accessibilityTitle(), loc.s("fillin.builder.editTitle"))
            FillInBuilderSheet.dismiss()

            // InlineSearchPanel (.insert, .copy, .copySecrets)
            // A real other app: whatever is frontmost may be this test process, which routes
            // `.insert` to `.copy`.
            let finder = try XCTUnwrap(
                NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
            )
            InlineSearchPanel.sourceAppProviderForTesting = { finder }
            for mode in [InlineSearchPanel.Mode.insert, .copy, .copySecrets] {
                InlineSearchPanel.open(store: store, loc: loc, mode: mode) { _, _, _ in }
                let deadline = Date().addingTimeInterval(2.0)
                while !InlineSearchPanel.isOpen, Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
                let searchPanel = try XCTUnwrap(InlineSearchPanel.activePanelForTesting)
                XCTAssertEqual(searchPanel.title, loc.s(mode.titleKey))
                XCTAssertEqual(searchPanel.accessibilityTitle(), loc.s(mode.titleKey))
                InlineSearchPanel.close()
            }
        }
    }

    // MARK: - 3. AccessiblePanelController Migration & Focus Rescue

    func testMigratedControllersInheritAccessiblePanelController() throws {
        let loc = LocalizationManager.shared
        let store = try makeStore()

        let snippetEditor = SnippetEditorController(
            existing: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: loc,
            persist: { _, _ in
                SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
            },
            onDismiss: {}
        )
        let inlineSearch = InlineSearchController(
            store: store,
            loc: loc,
            mode: .insert,
            context: .none,
            onPick: { _ in },
            onCancel: {}
        )
        let fillInBuilder = FillInBuilderController(loc: loc, onSave: { _ in }, onCancel: {})

        XCTAssertTrue(snippetEditor is AccessiblePanelController)
        XCTAssertTrue(inlineSearch is AccessiblePanelController)
        XCTAssertTrue(fillInBuilder is AccessiblePanelController)
    }

    func testSnippetEditorControllerRescuesFocusWhenGuideHidden() throws {
        let loc = LocalizationManager.shared
        let editor = SnippetEditorController(
            existing: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: loc,
            persist: { _, _ in
                SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
            },
            onDismiss: {}
        )
        let window = makeWindow(hosting: editor)
        defer { window.close() }

        let guideView = try XCTUnwrap(editor.guideView)
        if guideView.isHidden {
            editor.toggleGuide()
        }
        XCTAssertFalse(guideView.isHidden)

        let guideButton = try XCTUnwrap(
            descendants(of: guideView).compactMap { $0 as? NSButton }.first { !$0.isHidden && $0.isEnabled }
        )
        XCTAssertTrue(window.makeFirstResponder(guideButton))
        XCTAssertTrue(window.firstResponder === guideButton)

        editor.toggleGuide()
        XCTAssertTrue(guideView.isHidden)
        XCTAssertFalse(window.firstResponder === guideButton, "Hiding guideView must rescue focus off its hidden button")
        let rescuedView = try XCTUnwrap(window.firstResponder as? NSView)
        XCTAssertFalse(rescuedView.isHiddenOrHasHiddenAncestor)
    }

    func testFillInFormControllerClearDraftTappedRescuesFocusFromHiddenBanner() throws {
        let loc = LocalizationManager.shared
        let fillInForm = FillInFormController(
            title: "Reply",
            fields: [FillField(id: 0, name: "Name", kind: .text, defaultValue: "Alice")],
            restoredDraft: [0: "Bob"],
            loc: loc,
            preview: { _ in FillInPreview(text: "Hello") },
            onSubmit: { _ in },
            onCancel: {},
            onClearDraft: {}
        )
        let window = makeWindow(hosting: fillInForm)
        defer { window.close() }

        let clearButton = try XCTUnwrap(
            descendants(of: fillInForm.view)
                .compactMap { $0 as? NSButton }
                .first { $0.title == loc.s("common.clear") }
        )
        XCTAssertFalse(clearButton.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(window.makeFirstResponder(clearButton))
        XCTAssertTrue(window.firstResponder === clearButton)

        fillInForm.clearDraftTapped()
        XCTAssertTrue(clearButton.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(
            window.firstResponder === clearButton,
            "Clearing the draft banner must rescue focus off the hidden clear button"
        )
        let rescuedView = try XCTUnwrap(window.firstResponder as? NSView)
        XCTAssertFalse(rescuedView.isHiddenOrHasHiddenAncestor)
    }

    func testInlineSearchControllerCloseActionPopoverRescuesFocusEvenWhenRestoreFocusFalse() throws {
        let loc = LocalizationManager.shared
        let store = try makeStore(snippets: [
            SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "alpha")
        ])
        let controller = InlineSearchController(
            store: store,
            loc: loc,
            mode: .insert,
            context: .none,
            onPick: { _ in },
            onCancel: {}
        )
        let window = makeWindow(hosting: controller, size: NSSize(width: 640, height: 460))
        defer { window.close() }
        controller.viewDidAppear()

        // With an empty query the command section leads the list, so no snippet row is
        // selected and the actions button has nothing to open. Search for the snippet first.
        let searchField = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSTextField }.first { $0.isEditable }
        )
        searchField.stringValue = "Alpha"
        let searchDelegate = try XCTUnwrap(searchField.delegate as? NSControlTextEditingDelegate)
        searchDelegate.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: searchField))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let expectedActionsLabel = "\(loc.s("search.hint.actions")) ⌘K"
        let actionsButton = try XCTUnwrap(
            descendants(of: controller.view)
                .compactMap { $0 as? NSButton }
                .first { $0.accessibilityLabel() == expectedActionsLabel }
        )
        actionsButton.performClick(nil)

        let popover = try XCTUnwrap(
            descendants(of: controller.view).first { $0.accessibilityRole() == .menu }
        )
        XCTAssertFalse(popover.isHidden)

        let popoverButton = try XCTUnwrap(
            descendants(of: popover).compactMap { $0 as? NSButton }.first { !$0.isHidden && $0.isEnabled }
        )
        XCTAssertTrue(window.makeFirstResponder(popoverButton))
        XCTAssertTrue(window.firstResponder === popoverButton)

        controller.closeActionPopover(restoreFocus: false)
        XCTAssertTrue(popover.isHidden)
        XCTAssertFalse(
            window.firstResponder === popoverButton,
            "Closing actionPopover with restoreFocus: false must still rescue focus off the hidden popover"
        )
        let rescuedView = try XCTUnwrap(window.firstResponder as? NSView)
        XCTAssertFalse(rescuedView.isHiddenOrHasHiddenAncestor)
    }

    // MARK: - 4. InlineSearchPanel Toggle Source-App Reactivation

    func testInlineSearchPanelToggleReactivatesPriorSourceAppOnClose() throws {
        let store = try makeStore(snippets: [
            SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "alpha")
        ])
        let expectedApp = NSRunningApplication.current
        var activatedApps: [NSRunningApplication] = []
        InlineSearchPanel.sourceAppProviderForTesting = { expectedApp }
        InlineSearchPanel.sourceAppActivatorForTesting = { activatedApps.append($0) }

        InlineSearchPanel.toggle(store: store, mode: .copy) { _, _, _ in }
        InlineSearchPanel.toggle(store: store, mode: .copy) { _, _, _ in }

        XCTAssertFalse(InlineSearchPanel.isOpen)
        XCTAssertEqual(activatedApps.count, 1)
        XCTAssertTrue(activatedApps.first === expectedApp)
    }

    // MARK: - 5. InlineSearchPanel Accessibility Polish

    func testPaletteHeaderCellViewExposesAccessibleStaticText() {
        let loc = LocalizationManager.shared
        let cell = PaletteHeaderCellView()
        cell.configure(section: .snippets, loc: loc)
        XCTAssertTrue(cell.isAccessibilityElement())
        XCTAssertEqual(cell.accessibilityRole(), .staticText)
        XCTAssertEqual(cell.accessibilityLabel(), loc.s(PaletteSection.snippets.titleKey))
    }

    func testInlineSearchPreviewPaneBodyTextViewIncludedInKeyViewLoopWhenVisible() throws {
        let loc = LocalizationManager.shared
        let store = try makeStore(snippets: [
            SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "Hello preview world")
        ])
        let controller = InlineSearchController(
            store: store,
            loc: loc,
            mode: .insert,
            context: .none,
            onPick: { _ in },
            onCancel: {}
        )
        let window = makeWindow(hosting: controller, size: NSSize(width: 880, height: 460))
        defer { window.close() }
        controller.viewDidAppear()

        let previewPane = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? PalettePreviewPaneView }.first
        )

        // Initially hidden: bodyTextView is excluded from keyViewLoopSections.
        XCTAssertFalse(
            controller.keyViewLoopSections.flatMap { $0 }.contains { $0 === previewPane.bodyTextView }
        )

        // When preview is visible with text: bodyTextView is included in keyViewLoopSections and active loop.
        controller.setPreviewVisible(true, announce: false)
        XCTAssertFalse(previewPane.isHidden)
        XCTAssertTrue(
            controller.keyViewLoopSections.flatMap { $0 }.contains { $0 === previewPane.bodyTextView }
        )
        XCTAssertTrue(
            controller.keyViewLoopCoordinator.activeViews.contains { $0 === previewPane.bodyTextView }
        )

        // Focus bodyTextView, then hide preview: focus is rescued and bodyTextView is removed from loop.
        XCTAssertTrue(window.makeFirstResponder(previewPane.bodyTextView))
        controller.setPreviewVisible(false, announce: false)
        XCTAssertTrue(previewPane.isHidden)
        XCTAssertFalse(
            controller.keyViewLoopCoordinator.activeViews.contains { $0 === previewPane.bodyTextView }
        )
        XCTAssertFalse(window.firstResponder === previewPane.bodyTextView)
    }

    func testSearchHitCellViewUsesCopyHelpForCopyModeAndOutOfScopeRows() {
        let loc = LocalizationManager.shared
        let snippet = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "alpha")
        let inScopeHit = SearchHit(snippet: snippet, groupID: UUID(), groupName: "General", score: 100)
        let outOfScopeHit = SearchHit(
            snippet: snippet,
            groupID: UUID(),
            groupName: "General",
            score: 100,
            highlights: [],
            isOutOfScope: true
        )

        let cell = SearchHitCellView()

        // Expand mode + in-scope + jump number
        cell.configureSnippet(with: inScopeHit, jumpNumber: 2, copiesOnReturn: false)
        XCTAssertEqual(cell.accessibilityHelp(), loc.s("ax.searchRow.help", 2))

        // Copy mode + jump number
        cell.configureSnippet(with: inScopeHit, jumpNumber: 3, copiesOnReturn: true)
        XCTAssertEqual(cell.accessibilityHelp(), loc.s("ax.searchRow.copyHelp", 3))

        // Copy mode + no jump number
        cell.configureSnippet(with: inScopeHit, jumpNumber: nil, copiesOnReturn: true)
        XCTAssertEqual(cell.accessibilityHelp(), loc.s("ax.searchRow.copyHelpNoJump"))

        // Out-of-scope row in insert mode still copies on Return
        cell.configureSnippet(with: outOfScopeHit, jumpNumber: 1, copiesOnReturn: false)
        XCTAssertEqual(cell.accessibilityHelp(), loc.s("ax.searchRow.copyHelp", 1))
    }

    // MARK: - 6. FillInBuilderSheet Captions & Keyboard Save Feedback

    func testFillInBuilderHidesDuplicateCaptionsAndSaveFromKeyboardAnnouncesAndFocusesInvalidField() throws {
        let loc = LocalizationManager.shared
        let recorder = makeAnnouncementRecorder()
        var savedCount = 0

        let builder = FillInBuilderController(
            initial: FillInSpec(kind: .part, name: "Optional", content: "nested %fillpartend%"),
            loc: loc,
            announcementCoordinator: recorder.coordinator,
            onSave: { _ in savedCount += 1 },
            onCancel: {}
        )
        let window = makeWindow(hosting: builder, size: NSSize(width: 440, height: 520))
        defer { window.close() }

        // Caption labels must not expose duplicate staticText elements alongside labeled controls.
        let captionTitles = Set([
            loc.s("fillin.builder.type"),
            loc.s("fillin.builder.name"),
            loc.s("fillin.builder.default"),
            loc.s("fillin.builder.options"),
            loc.s("fillin.builder.partContent"),
            loc.s("fillin.builder.branches"),
            loc.s("fillin.builder.defaultBranch")
        ])
        let captionLabels = descendants(of: builder.view)
            .compactMap { $0 as? NSTextField }
            .filter { !$0.isEditable && captionTitles.contains($0.stringValue) }
        XCTAssertEqual(captionLabels.count, 9)
        for label in captionLabels {
            XCTAssertFalse(
                label.isAccessibilityElement(),
                "Field caption '\(label.stringValue)' must be hidden from VoiceOver to avoid duplicate announcements"
            )
        }

        // Focus an editable text field (not partContentView), then press Cmd+Return while invalid.
        XCTAssertFalse(builder.saveButton.isEnabled)
        let nameField = try XCTUnwrap(
            descendants(of: builder.view).compactMap { $0 as? NSTextField }.first { $0.isEditable }
        )
        XCTAssertTrue(window.makeFirstResponder(nameField))
        let countBefore = recorder.announced().count

        builder.saveFromKeyboard()

        XCTAssertEqual(savedCount, 0)
        let newAnnouncements = Array(recorder.announced().dropFirst(countBefore))
        XCTAssertTrue(
            newAnnouncements.contains { $0.1 == .high && !$0.0.isEmpty },
            "saveFromKeyboard on an invalid form must announce the active validation error at high priority"
        )
        let focusedTextView = try XCTUnwrap(
            window.firstResponder as? NSTextView,
            "saveFromKeyboard on invalid part content must move focus to the invalid content NSTextView"
        )
        XCTAssertEqual(focusedTextView.string, "nested %fillpartend%")
    }

    // MARK: - 7. Localization Parity

    func testNewAccessibilityLocalizationKeysExistInAllLanguages() {
        let requiredKeys = [
            "ax.searchRow.copyHelp",
            "ax.searchRow.copyHelpNoJump",
            "ax.editor.script.testing",
            "search.panel.title",
            "search.panel.title.copy",
            "search.panel.title.copySecrets"
        ]
        for language in [AppLanguage.en, .ja, .ko] {
            LocalizationManager.shared.language = language
            let loc = LocalizationManager.shared
            for key in requiredKeys {
                let value = loc.s(key)
                XCTAssertFalse(value.isEmpty, "Missing value for \(key) in \(language)")
                XCTAssertNotEqual(value, key, "Key \(key) fell back to raw key in \(language)")
            }
            XCTAssertTrue(
                loc.s("ax.searchRow.copyHelp").contains("%d"),
                "ax.searchRow.copyHelp must keep %d placeholder in \(language)"
            )
        }
    }
}
