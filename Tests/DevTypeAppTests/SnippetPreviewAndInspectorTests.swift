import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SnippetPreviewAndInspectorTests: XCTestCase {
    private var previousInspectorPref: Any?
    private var tempDirectories: [URL] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousInspectorPref = UserDefaults.standard.object(forKey: SnippetInspectorLayoutPolicy.defaultsKey)
        UserDefaults.standard.set(true, forKey: SnippetInspectorLayoutPolicy.defaultsKey)
    }

    override func tearDown() {
        SnippetManagerViewController.libraryOverride = nil
        DevTypeAlert.presenterOverride = nil
        if let previousInspectorPref {
            UserDefaults.standard.set(previousInspectorPref, forKey: SnippetInspectorLayoutPolicy.defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: SnippetInspectorLayoutPolicy.defaultsKey)
        }
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    private func makeStore(snippets: [SnippetModel]) throws -> SnippetStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeInspectorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectories.append(directory)
        let file = directory.appendingPathComponent("library.json")
        var group = SnippetGroup(name: "General")
        group.snippets = snippets
        try JSONEncoder().encode(SnippetDocument(groups: [group])).write(to: file)
        return SnippetStore(fileURL: file)
    }

    private func spinMainLoop(until condition: () -> Bool, timeout: TimeInterval = 3.0) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    // MARK: - 1. Inline Search Preview Pane (⌘Y)

    func testInlineSearchPaletteKeyboardPolicyResolvesCommandYToTogglePreview() throws {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "y",
                charactersIgnoringModifiers: "y",
                isARepeat: false,
                keyCode: UInt16(kVK_ANSI_Y)
            )
        )

        var toggledCount = 0
        let handlers = ModalSheetKeyboardHandlers(
            shortcut: { shortcut, _ in
                if shortcut == .togglePreview {
                    toggledCount += 1
                    return true
                }
                return false
            }
        )

        let resolution = ModalSheetKeyboardPolicy.inlineSearchPalette.resolveKeyEquivalent(
            event,
            in: panel,
            handlers: handlers
        )
        XCTAssertEqual(resolution, .handled)
        XCTAssertEqual(toggledCount, 1)
    }

    func testPalettePreviewPaneMasksSecretsAndRendersStandardSnippets() {
        let loc = LocalizationManager.shared
        let pane = PalettePreviewPaneView()
        let groupID = UUID()
        let standard = SnippetModel(
            title: "Greeting",
            triggerKeyword: ":hi",
            replacementText: "Hello there,\nLine two"
        )
        pane.configure(
            for: .snippet(SearchHit(snippet: standard, groupID: groupID, groupName: "General", score: 100)),
            loc: loc
        )
        XCTAssertFalse(pane.isShowingSecretPlaceholder)
        XCTAssertEqual(pane.bodyTextView.string, MacroPreview.render(standard.replacementText))
        XCTAssertEqual(pane.titleLabel.stringValue, "Greeting")

        let secret = SnippetModel(
            title: "API Key",
            triggerKeyword: ":apikey",
            replacementText: "super-secret-plaintext-should-never-appear",
            isSecret: true
        )
        pane.configure(
            for: .snippet(SearchHit(snippet: secret, groupID: groupID, groupName: "Secrets", score: 100)),
            loc: loc
        )
        XCTAssertTrue(pane.isShowingSecretPlaceholder)
        XCTAssertFalse(pane.bodyTextView.string.contains("super-secret-plaintext"))
        XCTAssertEqual(pane.secretMaskLabel.stringValue, secret.maskedReplacement)
    }

    func testPalettePreviewPaneBadgesOutOfScopeHitsAndShowsTheComposedTrigger() {
        let loc = LocalizationManager.shared
        let pane = PalettePreviewPaneView()
        let snippet = SnippetModel(title: "Select", triggerKeyword: "sel", replacementText: "SELECT ")
        pane.configure(
            for: .snippet(SearchHit(
                snippet: snippet, groupID: UUID(), groupName: "SQL", score: 100,
                highlights: [], isOutOfScope: true, effectiveTrigger: ":w.sel"
            )),
            loc: loc
        )
        XCTAssertFalse(pane.outOfScopeBadge.isHidden)
        XCTAssertEqual(pane.triggerPill.accessibilityValue() as? String, ":w.sel")

        pane.configure(
            for: .snippet(SearchHit(snippet: snippet, groupID: UUID(), groupName: "SQL", score: 100)),
            loc: loc
        )
        XCTAssertTrue(pane.outOfScopeBadge.isHidden)
        XCTAssertEqual(pane.triggerPill.accessibilityValue() as? String, "sel")
    }

    func testInlineSearchControllerTogglesPreviewWidthAndUpdatesSelection() throws {
        let first = SnippetModel(title: "Zqxj Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body text")
        let second = SnippetModel(title: "Zqxj Beta", triggerKeyword: ":beta", replacementText: "Beta body text")
        let store = try makeStore(snippets: [first, second])
        let loc = LocalizationManager.shared
        let controller = InlineSearchController(
            store: store,
            loc: loc,
            onPick: { _ in },
            onCancel: {}
        )
        let panel = FormKeyablePanel(
            contentRect: NSRect(
                x: 100,
                y: 100,
                width: InlineSearchPanel.collapsedPanelWidth,
                height: InlineSearchPanel.panelHeight
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = controller
        _ = controller.view
        // Results load on appearance; the panel is never put on screen here.
        controller.viewDidAppear()
        // An empty query lists palette commands (date tools) above snippets; narrow to the two.
        controller.searchField.stringValue = "zqxj"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        controller.view.layoutSubtreeIfNeeded()

        XCTAssertFalse(controller.isPreviewVisible)
        XCTAssertEqual(panel.frame.width, InlineSearchPanel.collapsedPanelWidth, accuracy: 1.0)

        controller.togglePreviewPane()
        XCTAssertTrue(controller.isPreviewVisible)
        XCTAssertEqual(panel.frame.width, InlineSearchPanel.expandedPanelWidth, accuracy: 1.0)
        // The two titles tie on the query, so either may rank first; the pane must follow.
        let bodies: Set<String> = ["Alpha body text", "Beta body text"]
        let firstBody = controller.previewPane.bodyTextView.string
        XCTAssertTrue(bodies.contains(firstBody), firstBody)

        _ = controller.moveSelection(by: 1)
        XCTAssertEqual(controller.previewPane.bodyTextView.string, bodies.subtracting([firstBody]).first)

        controller.togglePreviewPane()
        XCTAssertFalse(controller.isPreviewVisible)
        XCTAssertEqual(panel.frame.width, InlineSearchPanel.collapsedPanelWidth, accuracy: 1.0)
    }

    // MARK: - 2. Inspector Policy, Validation, and Layout Policy

    func testInspectorPolicyClassifiesStandardAndReadOnlySnippets() {
        let standard = SnippetModel(title: "Note", triggerKeyword: ":note", replacementText: "Hello %Y")
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: standard), .editable)

        let secret = SnippetModel(title: "Secret", triggerKeyword: ":sec", replacementText: "hidden", isSecret: true)
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: secret), .readOnly(.secret))

        var image = SnippetModel(title: "Logo", triggerKeyword: ":logo", replacementText: "")
        image.imagePath = "logo.png"
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: image), .readOnly(.image))

        var markdown = SnippetModel(title: "Rich", triggerKeyword: ":rich", replacementText: "**bold**")
        markdown.isPlainText = false
        markdown.contentFormat = .markdown
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: markdown), .readOnly(.markdown))

        let fillIn = SnippetModel(
            title: "Form",
            triggerKeyword: ":form",
            replacementText: "Hi %filltext:name=Name%"
        )
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: fillIn), .readOnly(.fillIns))

        var regex = SnippetModel(title: "PR", triggerKeyword: ":pr(?P<id>\\d+)", replacementText: "#{{id}}")
        regex.isRegexTrigger = true
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: regex), .readOnly(.regexTrigger))

        let param = SnippetModel(
            title: "Issue",
            triggerKeyword: ":iss{num:digits}",
            replacementText: "#{{num}}",
            isParameterizedTrigger: true
        )
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: param), .readOnly(.parameterizedTrigger))

        let script = SnippetModel(title: "Date", triggerKeyword: ":sh", replacementText: "{{shell:date}}")
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: script), .readOnly(.executableScript))

        var ai = SnippetModel(title: "Polish", triggerKeyword: ":pol", replacementText: "Polish")
        ai.aiTransform = "proofread"
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: ai), .readOnly(.aiTransform))
    }

    func testInspectorValidatorEnforcesParityWithEditorSheet() {
        let baseline = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body")
        let other = SnippetModel(title: "Beta", triggerKeyword: ":beta", replacementText: "Beta body")
        let group = SnippetGroup(name: "General", snippets: [baseline, other])

        let validDraft = SnippetInspectorDraft(title: "Alpha 2", triggerKeyword: ":alpha2", replacementText: "Updated")
        XCTAssertTrue(
            SnippetInspectorValidator.validate(
                draft: validDraft,
                baseline: baseline,
                groupID: group.id,
                groups: [group]
            ).isValid
        )

        let emptyTrigger = SnippetInspectorDraft(title: "Alpha", triggerKeyword: "   ", replacementText: "Updated")
        XCTAssertFalse(
            SnippetInspectorValidator.validate(
                draft: emptyTrigger,
                baseline: baseline,
                groupID: group.id,
                groups: [group]
            ).isValid
        )

        let emptyBody = SnippetInspectorDraft(title: "Alpha", triggerKeyword: ":alpha", replacementText: "")
        XCTAssertFalse(
            SnippetInspectorValidator.validate(
                draft: emptyBody,
                baseline: baseline,
                groupID: group.id,
                groups: [group]
            ).isValid
        )

        let duplicateTrigger = SnippetInspectorDraft(title: "Alpha", triggerKeyword: ":beta", replacementText: "Updated")
        XCTAssertFalse(
            SnippetInspectorValidator.validate(
                draft: duplicateTrigger,
                baseline: baseline,
                groupID: group.id,
                groups: [group]
            ).isValid
        )

        let scriptInjection = SnippetInspectorDraft(
            title: "Alpha",
            triggerKeyword: ":alpha",
            replacementText: "{{shell:whoami}}"
        )
        XCTAssertFalse(
            SnippetInspectorValidator.validate(
                draft: scriptInjection,
                baseline: baseline,
                groupID: group.id,
                groups: [group]
            ).isValid
        )
    }

    func testInspectorValidatorEvaluatesComposedLengthPlaceholderAndIgnoreGroupAffixes() {
        let prefix = String(repeating: "p", count: 10)
        let baselineWithAffixes = SnippetModel(
            title: "Prefixed",
            triggerKeyword: "ok",
            replacementText: "Body",
            ignoreGroupAffixes: false
        )
        let baselineIgnoringAffixes = SnippetModel(
            title: "OptOut",
            triggerKeyword: "ok2",
            replacementText: "Body",
            ignoreGroupAffixes: true
        )
        let directCollision = SnippetModel(
            title: "Direct",
            triggerKeyword: prefix + "sel",
            replacementText: "Other",
            ignoreGroupAffixes: true
        )
        let unprefixedCollision = SnippetModel(
            title: "Unprefixed",
            triggerKeyword: "raw",
            replacementText: "Other",
            ignoreGroupAffixes: true
        )
        let prefixedGroup = SnippetGroup(
            name: "Prefixed",
            snippets: [baselineWithAffixes, baselineIgnoringAffixes, directCollision, unprefixedCollision],
            triggerPrefix: prefix
        )

        // 1. Length limit is enforced on the composed trigger when affixes apply, and ignored on opt-out.
        let nearLimitTrigger = String(repeating: "a", count: AbbreviationMatcher.matchableTriggerLimit - 4)
        let overLimitDraft = SnippetInspectorDraft(
            title: "Long",
            triggerKeyword: nearLimitTrigger,
            replacementText: "Body"
        )
        let composedTooLong = SnippetInspectorValidator.validate(
            draft: overLimitDraft,
            baseline: baselineWithAffixes,
            groupID: prefixedGroup.id,
            groups: [prefixedGroup],
            detectionEnabled: true
        )
        XCTAssertEqual(
            composedTooLong.triggerValidation,
            .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
        )
        XCTAssertFalse(composedTooLong.isValid)

        let optOutWithinLimit = SnippetInspectorValidator.validate(
            draft: overLimitDraft,
            baseline: baselineIgnoringAffixes,
            groupID: prefixedGroup.id,
            groups: [prefixedGroup],
            detectionEnabled: true
        )
        XCTAssertTrue(optOutWithinLimit.isValid)

        // 2. Placeholder syntax is checked on the composed trigger (e.g. group affixes contribute braces).
        let bracePrefixGroup = SnippetGroup(
            name: "Braces",
            snippets: [baselineWithAffixes, baselineIgnoringAffixes],
            triggerPrefix: "pr{",
            triggerSuffix: "}"
        )
        let composedPlaceholderDraft = SnippetInspectorDraft(
            title: "Param",
            triggerKeyword: "num:digits",
            replacementText: "Body"
        )
        let composedPlaceholderResult = SnippetInspectorValidator.validate(
            draft: composedPlaceholderDraft,
            baseline: baselineWithAffixes,
            groupID: bracePrefixGroup.id,
            groups: [bracePrefixGroup],
            detectionEnabled: true
        )
        XCTAssertEqual(
            composedPlaceholderResult.bodyIssue,
            .requiresAdvancedEditorForParameterizedTrigger
        )
        XCTAssertFalse(composedPlaceholderResult.isValid)

        let optOutPlaceholderResult = SnippetInspectorValidator.validate(
            draft: composedPlaceholderDraft,
            baseline: baselineIgnoringAffixes,
            groupID: bracePrefixGroup.id,
            groups: [bracePrefixGroup],
            detectionEnabled: true
        )
        XCTAssertNil(optOutPlaceholderResult.bodyIssue)
        XCTAssertTrue(optOutPlaceholderResult.isValid)

        // 3. Conflict detection respects baseline.ignoreGroupAffixes:
        //    - With affixes enabled, "sel" composes to prefix + "sel" and collides with directCollision.
        //    - With ignoreGroupAffixes == true, "sel" stays "sel" (no conflict), while "raw" collides
        //      with unprefixedCollision.
        let selDraft = SnippetInspectorDraft(title: "Select", triggerKeyword: "sel", replacementText: "Body")
        let withAffixesConflict = SnippetInspectorValidator.validate(
            draft: selDraft,
            baseline: baselineWithAffixes,
            groupID: prefixedGroup.id,
            groups: [prefixedGroup],
            detectionEnabled: true
        )
        XCTAssertEqual(withAffixesConflict.triggerValidation, .duplicate(trigger: prefix + "sel"))

        let optOutNoConflict = SnippetInspectorValidator.validate(
            draft: selDraft,
            baseline: baselineIgnoringAffixes,
            groupID: prefixedGroup.id,
            groups: [prefixedGroup],
            detectionEnabled: true
        )
        XCTAssertTrue(optOutNoConflict.isValid)

        let rawDraft = SnippetInspectorDraft(title: "Raw", triggerKeyword: "raw", replacementText: "Body")
        let optOutRawConflict = SnippetInspectorValidator.validate(
            draft: rawDraft,
            baseline: baselineIgnoringAffixes,
            groupID: prefixedGroup.id,
            groups: [prefixedGroup],
            detectionEnabled: true
        )
        XCTAssertEqual(optOutRawConflict.triggerValidation, .duplicate(trigger: "raw"))
    }

    func testInspectorLayoutPolicyAutoCollapseAndDefaultWidth() {
        XCTAssertFalse(SnippetInspectorLayoutPolicy.shouldShowInspector(userWantsVisible: true, windowWidth: 700))
        XCTAssertFalse(SnippetInspectorLayoutPolicy.shouldShowInspector(userWantsVisible: true, windowWidth: 900))
        XCTAssertTrue(SnippetInspectorLayoutPolicy.shouldShowInspector(userWantsVisible: true, windowWidth: 940))
        XCTAssertFalse(SnippetInspectorLayoutPolicy.shouldShowInspector(userWantsVisible: false, windowWidth: 1200))

        XCTAssertEqual(
            SnippetInspectorLayoutPolicy.defaultWindowWidth(visibleScreenWidth: 1440),
            SnippetInspectorLayoutPolicy.expandedWindowDefaultWidth
        )
        XCTAssertEqual(
            SnippetInspectorLayoutPolicy.defaultWindowWidth(visibleScreenWidth: 1024),
            SnippetInspectorLayoutPolicy.compactWindowDefaultWidth
        )
    }

    // MARK: - 3. Manager Inline Inspector Integration

    func testManagerInlineEditCommitsOnRowSwitchAndSupportsSnippetUndo() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Original Alpha")
        let second = SnippetModel(title: "Beta", triggerKeyword: ":beta", replacementText: "Original Beta")
        let store = try makeStore(snippets: [first, second])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        controller.view.frame = NSRect(x: 0, y: 0, width: 1080, height: 600)
        controller.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(controller.isInspectorCurrentlyVisible)

        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertEqual(controller.inspectorController.inspectedSnippetID, first.id)
        XCTAssertEqual(controller.inspectorController.bodyTextView.string, "Original Alpha")

        // Edit inline
        controller.inspectorController.bodyTextView.string = "Updated Alpha Body"
        controller.inspectorController.textDidChange(
            Notification(name: NSText.didChangeNotification, object: controller.inspectorController.bodyTextView)
        )
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)

        // Switching rows flushes the valid edit into SnippetStore and registers undo.
        // The store write lands on its mutation queue before the main-queue completion
        // registers the undo action, so wait for both rather than returning on the write alone.
        controller.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        spinMainLoop(until: {
            store.loadGroups().flatMap(\.snippets).first { $0.id == first.id }?.replacementText == "Updated Alpha Body"
                && controller.snippetUndoManager.canUndo
        })
        XCTAssertEqual(
            store.loadGroups().flatMap(\.snippets).first { $0.id == first.id }?.replacementText,
            "Updated Alpha Body"
        )
        XCTAssertTrue(controller.snippetUndoManager.canUndo)

        // Undo restores the prior snippet text
        controller.snippetUndoManager.undo()
        spinMainLoop(until: {
            store.loadGroups().flatMap(\.snippets).first { $0.id == first.id }?.replacementText == "Original Alpha"
        })
        XCTAssertEqual(
            store.loadGroups().flatMap(\.snippets).first { $0.id == first.id }?.replacementText,
            "Original Alpha"
        )
    }

    /// Loading a snippet into the inspector clears the body field's typing history. The body
    /// text view resolved its undo manager through the responder chain to the manager's
    /// snippet-level `snippetUndoManager`, so every inspector reload (the reconcile after a
    /// commit, a filter pass, an external update) wiped the committed edit's undo.
    func testInspectorReloadKeepsCommittedSnippetUndo() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Original Alpha")
        let second = SnippetModel(title: "Beta", triggerKeyword: ":beta", replacementText: "Original Beta")
        let store = try makeStore(snippets: [first, second])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        controller.view.frame = NSRect(x: 0, y: 0, width: 1080, height: 600)
        controller.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(controller.isInspectorCurrentlyVisible)

        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.inspectorController.bodyTextView.string = "Updated Alpha Body"
        controller.inspectorController.textDidChange(
            Notification(name: NSText.didChangeNotification, object: controller.inspectorController.bodyTextView)
        )
        controller.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        spinMainLoop(until: {
            store.loadGroups().flatMap(\.snippets).first { $0.id == first.id }?.replacementText == "Updated Alpha Body"
                && controller.snippetUndoManager.canUndo
        })
        XCTAssertTrue(controller.snippetUndoManager.canUndo)
        XCTAssertEqual(controller.inspectorController.inspectedSnippetID, second.id)

        // A filter pass reconciles the inspector against the reloaded rows and reloads Beta.
        controller.applyFilterAndReloadTable()
        XCTAssertEqual(controller.inspectorController.inspectedSnippetID, second.id)
        XCTAssertTrue(
            controller.snippetUndoManager.canUndo,
            "reloading the inspector must not clear the manager's snippet undo"
        )
        XCTAssertFalse(
            controller.inspectorController.bodyTextView.undoManager === controller.snippetUndoManager,
            "the body field's typing history must not share the snippet-level undo stack"
        )
    }

    func testExternalReloadProtectsUnsavedInlineDraft() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Original Alpha")
        let store = try makeStore(snippets: [first])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        controller.view.frame = NSRect(x: 0, y: 0, width: 1080, height: 600)
        controller.view.layoutSubtreeIfNeeded()
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        controller.inspectorController.bodyTextView.string = "My Unsaved Draft"
        controller.inspectorController.textDidChange(
            Notification(name: NSText.didChangeNotification, object: controller.inspectorController.bodyTextView)
        )
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)

        // Simulate an external SnippetStore update to the same snippet
        _ = store.mutateGroups { groups in
            groups[0].snippets[0].replacementText = "Externally Updated"
            return true
        }
        controller.reloadGroups()

        // Draft must remain intact and external conflict flag should be raised
        XCTAssertEqual(controller.inspectorController.bodyTextView.string, "My Unsaved Draft")
        XCTAssertTrue(controller.inspectorController.hasExternalConflict)
    }

    func testManagerAutoCollapsesInspectorAt700ptAndPersistsUserToggle() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Body")
        let store = try makeStore(snippets: [first])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        controller.view.frame = NSRect(x: 0, y: 0, width: 1080, height: 600)
        controller.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(controller.userWantsInspectorVisible)
        XCTAssertTrue(controller.isInspectorCurrentlyVisible)
        XCTAssertFalse(controller.inspectorCard.isHidden)

        // Narrowing to minimum supported 700pt width auto-collapses without losing preference
        controller.view.frame = NSRect(x: 0, y: 0, width: 700, height: 460)
        controller.view.layoutSubtreeIfNeeded()
        controller.updateInspectorLayoutForCurrentWidth()
        XCTAssertTrue(controller.userWantsInspectorVisible)
        XCTAssertFalse(controller.isInspectorCurrentlyVisible)
        XCTAssertTrue(controller.inspectorCard.isHidden)

        // Widening restores inspector automatically
        controller.view.frame = NSRect(x: 0, y: 0, width: 1080, height: 600)
        controller.view.layoutSubtreeIfNeeded()
        controller.updateInspectorLayoutForCurrentWidth()
        XCTAssertTrue(controller.isInspectorCurrentlyVisible)
        XCTAssertFalse(controller.inspectorCard.isHidden)

        // Explicit toggle persists to UserDefaults and SnippetManagerLocalizationState
        controller.toggleInspector()
        XCTAssertFalse(controller.userWantsInspectorVisible)
        XCTAssertFalse(SnippetInspectorLayoutPolicy.loadPersistedVisibility())
        XCTAssertFalse(controller.localizationState().isInspectorVisible)
    }
}
