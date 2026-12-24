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
        ThemeEngine.shared.resetSimulation()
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
        var group = SnippetGroup(name: "General")
        group.snippets = snippets
        return try makeStore(groups: [group])
    }

    private func makeStore(groups: [SnippetGroup]) throws -> SnippetStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeInspectorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectories.append(directory)
        let file = directory.appendingPathComponent("library.json")
        try JSONEncoder().encode(SnippetDocument(groups: groups)).write(to: file)
        return SnippetStore(fileURL: file)
    }

    private func makeHostedManager(
        store: SnippetStore,
        width: CGFloat,
        height: CGFloat = 600,
        initiallyVisible: Bool = true
    ) -> (NSWindow, SnippetManagerViewController) {
        UserDefaults.standard.set(initiallyVisible, forKey: SnippetInspectorLayoutPolicy.defaultsKey)
        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        window.setContentSize(NSSize(width: width, height: height))
        controller.view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        controller.view.layoutSubtreeIfNeeded()
        window.orderBack(nil)
        controller.updateInspectorLayoutForCurrentWidth()
        return (window, controller)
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
        // A typed snippet may not be saved blank (PR #516); search-only blanks are covered below.
        let blankTyped = SnippetInspectorValidator.validate(
            draft: emptyTrigger,
            baseline: baseline,
            groupID: group.id,
            groups: [group]
        )
        XCTAssertFalse(blankTyped.isValid)
        XCTAssertEqual(blankTyped.triggerValidation, .emptySubmitted)
        var withAliases = baseline
        withAliases.triggerAliases = [":a1"]
        let appliedEmpty = emptyTrigger.applying(to: withAliases)
        XCTAssertEqual(appliedEmpty.triggerKeyword, "")
        XCTAssertTrue(appliedEmpty.triggerAliases.isEmpty)
        XCTAssertFalse(appliedEmpty.isRegexTrigger)
        XCTAssertFalse(appliedEmpty.isParameterizedTrigger)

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

        let searchOnlyBaseline = SnippetModel(
            title: "Runbook",
            triggerKeyword: "",
            replacementText: "Runbook body",
            invocationMode: .searchOnly
        )
        let searchOnlyGroup = SnippetGroup(name: "General", snippets: [searchOnlyBaseline, other])
        let searchOnlyEmptyDraft = SnippetInspectorDraft(
            title: "Runbook",
            triggerKeyword: "",
            replacementText: "Updated runbook body"
        )
        XCTAssertTrue(
            SnippetInspectorValidator.validate(
                draft: searchOnlyEmptyDraft,
                baseline: searchOnlyBaseline,
                groupID: searchOnlyGroup.id,
                groups: [searchOnlyGroup]
            ).isValid
        )
        let searchOnlyDormantDraft = SnippetInspectorDraft(
            title: "Runbook",
            triggerKeyword: ":beta",
            replacementText: "Updated runbook body"
        )
        XCTAssertTrue(
            SnippetInspectorValidator.validate(
                draft: searchOnlyDormantDraft,
                baseline: searchOnlyBaseline,
                groupID: searchOnlyGroup.id,
                groups: [searchOnlyGroup]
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
        XCTAssertFalse(SnippetInspectorLayoutPolicy.shouldShowInspector(userWantsVisible: false, windowWidth: 1_200))

        XCTAssertEqual(
            SnippetInspectorLayoutPolicy.defaultWindowWidth(visibleScreenWidth: 1_440),
            SnippetInspectorLayoutPolicy.expandedWindowDefaultWidth
        )
        XCTAssertEqual(
            SnippetInspectorLayoutPolicy.defaultWindowWidth(visibleScreenWidth: 1_024),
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
        controller.view.frame = NSRect(x: 0, y: 0, width: 1_080, height: 600)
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
        controller.view.frame = NSRect(x: 0, y: 0, width: 1_080, height: 600)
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
        controller.view.frame = NSRect(x: 0, y: 0, width: 1_080, height: 600)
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
        controller.view.frame = NSRect(x: 0, y: 0, width: 1_080, height: 600)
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
        controller.view.frame = NSRect(x: 0, y: 0, width: 1_080, height: 600)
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

    // MARK: - 4. Adaptive Popover Inspector Below 940pt

    func testInspectorPresentationPolicyCoversHiddenDockedAndPopoverModes() {
        XCTAssertEqual(
            SnippetInspectorLayoutPolicy.presentationMode(userWantsVisible: false, windowWidth: 1_080),
            .hidden
        )
        XCTAssertEqual(
            SnippetInspectorLayoutPolicy.presentationMode(userWantsVisible: false, windowWidth: 700),
            .hidden
        )
        XCTAssertEqual(
            SnippetInspectorLayoutPolicy.presentationMode(userWantsVisible: true, windowWidth: 700),
            .popover
        )
        XCTAssertEqual(
            SnippetInspectorLayoutPolicy.presentationMode(userWantsVisible: true, windowWidth: 920),
            .popover
        )
        XCTAssertEqual(
            SnippetInspectorLayoutPolicy.presentationMode(userWantsVisible: true, windowWidth: 939),
            .popover
        )
        XCTAssertEqual(
            SnippetInspectorLayoutPolicy.presentationMode(userWantsVisible: true, windowWidth: 940),
            .docked
        )
        XCTAssertEqual(
            SnippetInspectorLayoutPolicy.presentationMode(userWantsVisible: true, windowWidth: 1_080),
            .docked
        )
    }

    func testInspectorPresentsInPopoverBelow940ptAndUpdatesFocusAndTooltips() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body")
        let store = try makeStore(snippets: [first])
        let (window, controller) = makeHostedManager(store: store, width: 920, initiallyVisible: false)
        defer {
            controller.inspectorPopover.close()
            window.orderOut(nil)
        }

        let loc = LocalizationManager.shared
        XCTAssertFalse(controller.isInspectorCurrentlyVisible)
        XCTAssertFalse(controller.isInspectorPopoverShown)
        XCTAssertTrue(controller.inspectorCard.isHidden)
        XCTAssertEqual(controller.inspectorToggleButton?.toolTip, loc.s("inspector.toggle.popover.tooltip"))

        // Toggling at 920pt opens the inspector in an anchored popover with 310pt width.
        controller.toggleInspector()
        XCTAssertTrue(controller.userWantsInspectorVisible)
        XCTAssertTrue(controller.isInspectorPopoverShown)
        XCTAssertFalse(controller.isInspectorDocked)
        XCTAssertTrue(controller.isInspectorCurrentlyVisible)
        XCTAssertTrue(controller.inspectorCard.isHidden)
        XCTAssertTrue(controller.inspectorPopover.isShown)
        XCTAssertTrue(controller.inspectorPopover.contentViewController === controller.inspectorController)
        XCTAssertEqual(
            controller.inspectorPopover.contentSize.width,
            SnippetInspectorLayoutPolicy.inspectorWidth,
            accuracy: 1.0
        )

        // Popover mode keeps inspector controls out of the main window's focus loop.
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let mainFocusViews = controller.focusSections().flatMap { $0 }
        XCTAssertFalse(mainFocusViews.contains(controller.inspectorController.titleField))
        XCTAssertEqual(
            controller.inspectorToggleButton?.accessibilityValue() as? String,
            loc.s("ax.selected")
        )

        // Narrowing further to 700pt keeps popover mode functional via Option-Command-I.
        window.setContentSize(NSSize(width: 700, height: 460))
        controller.view.frame = NSRect(x: 0, y: 0, width: 700, height: 460)
        controller.view.layoutSubtreeIfNeeded()
        controller.updateInspectorLayoutForCurrentWidth()
        XCTAssertTrue(controller.isInspectorPopoverShown)

        let toggleEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.option, .command],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "i",
                charactersIgnoringModifiers: "i",
                isARepeat: false,
                keyCode: UInt16(kVK_ANSI_I)
            )
        )
        XCTAssertTrue(controller.view.performKeyEquivalent(with: toggleEvent))
        XCTAssertFalse(controller.isInspectorPopoverShown)
        XCTAssertFalse(controller.isInspectorCurrentlyVisible)
    }

    func testInspectorReparentsAcross940ptPreservingDraftAndBodyUndoHistory() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Original Alpha")
        let store = try makeStore(snippets: [first])
        let (window, controller) = makeHostedManager(store: store, width: 1_080, initiallyVisible: true)
        defer {
            controller.inspectorPopover.close()
            window.orderOut(nil)
        }

        XCTAssertTrue(controller.isInspectorDocked)
        XCTAssertFalse(controller.isInspectorPopoverShown)

        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let bodyUndo = try XCTUnwrap(controller.inspectorController.bodyTextView.undoManager)
        bodyUndo.registerUndo(withTarget: controller.inspectorController.bodyTextView) { textView in
            textView.string = "Original Alpha"
        }
        controller.inspectorController.titleField.stringValue = "Alpha Draft"
        controller.inspectorController.bodyTextView.string = "Unsaved Draft Body"
        controller.inspectorController.textDidChange(
            Notification(name: NSText.didChangeNotification, object: controller.inspectorController.bodyTextView)
        )
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)
        XCTAssertTrue(bodyUndo.canUndo)

        // Narrow below 940pt: moves into popover without discarding unsaved text or undo history.
        window.setContentSize(NSSize(width: 820, height: 600))
        controller.view.frame = NSRect(x: 0, y: 0, width: 820, height: 600)
        controller.view.layoutSubtreeIfNeeded()
        controller.updateInspectorLayoutForCurrentWidth()

        XCTAssertTrue(controller.isInspectorPopoverShown)
        XCTAssertFalse(controller.isInspectorDocked)
        XCTAssertTrue(controller.inspectorCard.isHidden)
        XCTAssertEqual(controller.inspectorController.titleField.stringValue, "Alpha Draft")
        XCTAssertEqual(controller.inspectorController.bodyTextView.string, "Unsaved Draft Body")
        XCTAssertTrue(controller.inspectorController.bodyTextView.undoManager === bodyUndo)
        XCTAssertTrue(bodyUndo.canUndo)

        // Widen back to >= 940pt: closes popover and re-docks inside inspectorCard intact.
        window.setContentSize(NSSize(width: 1_080, height: 600))
        controller.view.frame = NSRect(x: 0, y: 0, width: 1_080, height: 600)
        controller.view.layoutSubtreeIfNeeded()
        controller.updateInspectorLayoutForCurrentWidth()

        XCTAssertTrue(controller.isInspectorDocked)
        XCTAssertFalse(controller.isInspectorPopoverShown)
        XCTAssertFalse(controller.inspectorCard.isHidden)
        XCTAssertTrue(controller.inspectorController.view.superview === controller.inspectorCard.contentView)
        XCTAssertEqual(controller.inspectorController.titleField.stringValue, "Alpha Draft")
        XCTAssertEqual(controller.inspectorController.bodyTextView.string, "Unsaved Draft Body")
        XCTAssertTrue(controller.inspectorController.bodyTextView.undoManager === bodyUndo)
        XCTAssertTrue(bodyUndo.canUndo)
        XCTAssertTrue(controller.focusSections().flatMap { $0 }.contains(controller.inspectorController.titleField))
    }

    func testInvalidDraftGuardsPopoverCloseNavigationAndWindowClose() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body")
        let second = SnippetModel(title: "Beta", triggerKeyword: ":beta", replacementText: "Beta body")
        let store = try makeStore(snippets: [first, second])
        let (window, controller) = makeHostedManager(store: store, width: 920, initiallyVisible: true)
        defer {
            controller.inspectorPopover.close()
            window.orderOut(nil)
        }

        XCTAssertTrue(controller.isInspectorPopoverShown)
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertEqual(controller.inspectorController.inspectedSnippetID, first.id)

        // Make the draft invalid (empty trigger).
        controller.inspectorController.triggerField.stringValue = ""
        controller.inspectorController.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: controller.inspectorController.triggerField)
        )
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)
        XCTAssertEqual(controller.inspectorController.validateCurrentDraft()?.isValid, false)

        var promptCount = 0
        var nextButtonIndex = 1 // Cancel ("Keep Editing")
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            promptCount += 1
            handler?(nextButtonIndex)
        }

        // 1. Popover dismissal attempt with invalid draft keeps popover open and prompts.
        XCTAssertFalse(controller.popoverShouldClose(controller.inspectorPopover))
        XCTAssertEqual(promptCount, 1)
        XCTAssertTrue(controller.isInspectorPopoverShown)
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)

        // 2. setInspectorUserPreference(false) routes through the same guard.
        controller.setInspectorUserPreference(false)
        XCTAssertEqual(promptCount, 2)
        XCTAssertTrue(controller.userWantsInspectorVisible)
        XCTAssertTrue(controller.isInspectorPopoverShown)

        // 3. showAllSnippets(filteredBy:) routes through the same guard.
        controller.showAllSnippets(filteredBy: .enabled)
        XCTAssertEqual(promptCount, 3)
        XCTAssertEqual(controller.activeFilter, .all)
        XCTAssertTrue(controller.isInspectorPopoverShown)

        // 4. selectSnippet(withID:) routes through the same guard.
        controller.selectSnippet(withID: second.id)
        XCTAssertEqual(promptCount, 4)
        XCTAssertEqual(controller.inspectorController.inspectedSnippetID, first.id)
        XCTAssertTrue(controller.isInspectorPopoverShown)

        // 5. windowShouldClose(_:) blocks close and keeps inspector visible.
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertEqual(promptCount, 5)
        XCTAssertTrue(controller.isInspectorPopoverShown)

        // 6. Confirming discard allows navigation to proceed and clears the invalid draft.
        nextButtonIndex = 0 // Confirm ("Discard Edits")
        controller.showAllSnippets(filteredBy: .enabled)
        XCTAssertEqual(promptCount, 6)
        XCTAssertFalse(controller.inspectorController.hasUnsavedChanges)
        XCTAssertEqual(controller.activeFilter, .enabled)
    }

    func testInspectorDisplaysInheritedGroupAffixesLiveAndValidatesComposedLength() {
        let snippet = SnippetModel(title: "Sig", triggerKeyword: "sig", replacementText: "Best regards")
        let parent = SnippetGroup(name: "Work", snippets: [], triggerPrefix: ":work.")
        let child = SnippetGroup(
            name: "Engineering",
            snippets: [snippet],
            parentID: parent.id,
            triggerPrefix: "eng.",
            triggerSuffix: "!"
        )
        let groups = [parent, child]

        let inspector = SnippetInspectorPaneController(loc: .shared)
        inspector.groupsProvider = { groups }
        _ = inspector.view
        inspector.display(
            .single(
                SnippetInspectorPaneController.Context(
                    snippet: snippet,
                    groupName: child.name,
                    groupID: child.id
                )
            )
        )

        XCTAssertFalse(inspector.effectiveTriggerLabel.isHidden)
        XCTAssertTrue(inspector.effectiveTriggerLabel.stringValue.contains(":work.eng.sig!"))

        // Typing updates the effective trigger preview live.
        inspector.triggerField.stringValue = "mail"
        inspector.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: inspector.triggerField)
        )
        XCTAssertFalse(inspector.effectiveTriggerLabel.isHidden)
        XCTAssertTrue(inspector.effectiveTriggerLabel.stringValue.contains(":work.eng.mail!"))

        // Composed trigger length exceeding AbbreviationMatcher.matchableTriggerLimit fails validation
        // even when the raw trigger alone is shorter than the limit.
        let affixOverhead = ":work.eng.".count + "!".count
        let rawLength = AbbreviationMatcher.matchableTriggerLimit - affixOverhead + 1
        let longRawTrigger = String(repeating: "a", count: rawLength)
        XCTAssertLessThanOrEqual(longRawTrigger.count, AbbreviationMatcher.matchableTriggerLimit)
        let tooLongDraft = SnippetInspectorDraft(
            title: "Sig",
            triggerKeyword: longRawTrigger,
            replacementText: "Best regards"
        )
        let validation = SnippetInspectorValidator.validate(
            draft: tooLongDraft,
            baseline: snippet,
            groupID: child.id,
            groups: groups
        )
        XCTAssertFalse(validation.isValid)
        XCTAssertEqual(
            validation.triggerValidation,
            .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
        )
    }

    func testInspectorEscapeRevertsDirtyDraftBeforeDismissingPopoverAndSetsShortcutTooltips() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Original Body")
        let store = try makeStore(snippets: [first])
        let (window, controller) = makeHostedManager(store: store, width: 920, initiallyVisible: true)
        defer {
            controller.inspectorPopover.close()
            window.orderOut(nil)
        }

        let loc = LocalizationManager.shared
        XCTAssertEqual(controller.inspectorController.saveButton.toolTip, loc.s("inspector.save.tooltip"))
        XCTAssertEqual(controller.inspectorController.revertButton.toolTip, loc.s("inspector.revert.tooltip"))

        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(controller.isInspectorPopoverShown)

        controller.inspectorController.bodyTextView.string = "Dirty Body"
        controller.inspectorController.textDidChange(
            Notification(name: NSText.didChangeNotification, object: controller.inspectorController.bodyTextView)
        )
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)

        // First Escape reverts dirty edits without closing the popover.
        controller.inspectorController.cancelOperation(nil)
        XCTAssertFalse(controller.inspectorController.hasUnsavedChanges)
        XCTAssertEqual(controller.inspectorController.bodyTextView.string, "Original Body")
        XCTAssertTrue(controller.isInspectorPopoverShown)

        // Second Escape while clean dismisses the popover.
        controller.inspectorController.cancelOperation(nil)
        XCTAssertFalse(controller.isInspectorPopoverShown)
        XCTAssertFalse(controller.isInspectorCurrentlyVisible)
    }

    func testOutsideClickPopoverDismissalKeepsTheDockedPreferenceAndRedocksWhenWidened() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body")
        let store = try makeStore(snippets: [first])
        let (window, controller) = makeHostedManager(store: store, width: 920, initiallyVisible: true)
        defer {
            controller.inspectorPopover.close()
            window.orderOut(nil)
        }
        XCTAssertTrue(controller.isInspectorPopoverShown)

        // AppKit closing the semitransient popover on its own (an outside click) is not the
        // user turning the inspector off.
        controller.inspectorPopover.close()
        spinMainLoop(until: { !controller.isInspectorPopoverShown })
        XCTAssertFalse(controller.isInspectorPopoverShown)
        XCTAssertFalse(controller.isInspectorCurrentlyVisible)
        XCTAssertTrue(controller.userWantsInspectorVisible)
        XCTAssertTrue(SnippetInspectorLayoutPolicy.loadPersistedVisibility())

        // A relayout at the same compact width does not pop it straight back open.
        controller.updateInspectorLayoutForCurrentWidth()
        XCTAssertFalse(controller.isInspectorPopoverShown)

        // Widening past 940pt re-docks it.
        window.setContentSize(NSSize(width: 1_080, height: 600))
        controller.view.frame = NSRect(x: 0, y: 0, width: 1_080, height: 600)
        controller.view.layoutSubtreeIfNeeded()
        controller.updateInspectorLayoutForCurrentWidth()
        XCTAssertTrue(controller.isInspectorDocked)
        XCTAssertFalse(controller.inspectorCard.isHidden)
    }

    func testDiscardConfirmationAlreadyShowingDeclinesInsteadOfDroppingTheContinuation() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body")
        let store = try makeStore(snippets: [first])
        let (window, controller) = makeHostedManager(store: store, width: 1_080, initiallyVisible: true)
        defer {
            controller.isConfirmingInspectorDiscard = false
            window.orderOut(nil)
        }

        var promptCount = 0
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in promptCount += 1 }
        defer { DevTypeAlert.presenterOverride = nil }

        controller.isConfirmingInspectorDiscard = true
        var proceeded = false
        var cancelled = false
        controller.confirmDiscardInvalidInspectorDraft(
            onProceed: { proceeded = true },
            onCancel: { cancelled = true }
        )
        XCTAssertEqual(promptCount, 0, "a second confirmation must not stack on the first")
        XCTAssertFalse(proceeded)
        XCTAssertTrue(cancelled, "the caller's continuation was silently dropped")
    }

    private func resolvedFirstResponderView(in window: NSWindow) -> NSView? {
        guard let responder = window.firstResponder as? NSView else { return nil }
        if let textView = responder as? NSTextView,
           textView.isFieldEditor,
           let delegateView = textView.delegate as? NSView {
            return delegateView
        }
        return responder
    }

    func testPopoverFocusHandoffAndRestorationAcrossExplicitAndTransientDismissal() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body")
        let store = try makeStore(snippets: [first])
        let (window, controller) = makeHostedManager(store: store, width: 920, initiallyVisible: false)
        defer {
            controller.inspectorPopover.close()
            window.orderOut(nil)
        }

        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(window.makeFirstResponder(controller.tableView))
        XCTAssertTrue(resolvedFirstResponderView(in: window) === controller.tableView)

        // Opening the popover sets initialFirstResponder and moves focus into the first active control.
        controller.toggleInspector()
        XCTAssertTrue(controller.isInspectorPopoverShown)
        let popoverWindow = try XCTUnwrap(controller.inspectorController.view.window)
        XCTAssertTrue(popoverWindow.initialFirstResponder === controller.inspectorController.titleField)
        XCTAssertTrue(resolvedFirstResponderView(in: popoverWindow) === controller.inspectorController.titleField)

        // Explicit dismissal via applyInspectorUserPreference(false) restores focus to the prior responder.
        controller.toggleInspector()
        XCTAssertFalse(controller.isInspectorPopoverShown)
        XCTAssertTrue(resolvedFirstResponderView(in: window) === controller.tableView)

        // Reopen with a prior responder that becomes disabled before transient dismissal;
        // popoverDidClose(_:) falls back to inspectorToggleButton.
        let toggle = try XCTUnwrap(controller.inspectorToggleButton)
        let priorControl = try XCTUnwrap(controller.keyLoopEditSnippetButton)
        priorControl.isEnabled = true
        XCTAssertTrue(window.makeFirstResponder(priorControl))
        controller.toggleInspector()
        XCTAssertTrue(controller.isInspectorPopoverShown)

        priorControl.isEnabled = false
        controller.inspectorPopover.close()
        spinMainLoop(until: { !controller.isInspectorPopoverShown })
        XCTAssertFalse(controller.isInspectorPopoverShown)
        XCTAssertTrue(resolvedFirstResponderView(in: window) === toggle)
    }

    func testPopoverKeyViewLoopRefreshesOnSnippetSwitchAndExternalConflictAndRepairsFocus() throws {
        let editable = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body")
        var readOnly = SnippetModel(title: "Markdown", triggerKeyword: ":md", replacementText: "**Bold**")
        readOnly.isPlainText = false
        readOnly.contentFormat = .markdown
        let store = try makeStore(snippets: [editable, readOnly])
        let (window, controller) = makeHostedManager(store: store, width: 920, initiallyVisible: false)
        defer {
            controller.inspectorPopover.close()
            window.orderOut(nil)
        }

        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.toggleInspector()
        XCTAssertTrue(controller.isInspectorPopoverShown)
        let popoverWindow = try XCTUnwrap(controller.inspectorController.view.window)
        XCTAssertTrue(popoverWindow.initialFirstResponder === controller.inspectorController.titleField)
        XCTAssertTrue(resolvedFirstResponderView(in: popoverWindow) === controller.inspectorController.titleField)
        XCTAssertTrue(controller.inspectorController.titleField.nextKeyView === controller.inspectorController.triggerField)

        // Switching to a read-only snippet refreshes the popover loop, clears stale links,
        // and repairs focus off the now-disabled titleField onto the first active control.
        controller.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertNil(controller.inspectorController.titleField.nextKeyView)
        XCTAssertTrue(popoverWindow.initialFirstResponder === controller.inspectorController.advancedEditorButton)
        XCTAssertTrue(
            resolvedFirstResponderView(in: popoverWindow) === controller.inspectorController.advancedEditorButton
        )

        // Switching back to the editable snippet restores the editable loop and initialFirstResponder.
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(popoverWindow.initialFirstResponder === controller.inspectorController.titleField)
        XCTAssertTrue(controller.inspectorController.titleField.nextKeyView === controller.inspectorController.triggerField)

        // Raising an external conflict while the popover is open adds the reload button to the loop.
        controller.inspectorController.bodyTextView.string = "Local Draft"
        controller.inspectorController.textDidChange(
            Notification(name: NSText.didChangeNotification, object: controller.inspectorController.bodyTextView)
        )
        _ = store.mutateGroups { groups in
            groups[0].snippets[0].replacementText = "External Edit"
            return true
        }
        controller.reloadGroups()
        XCTAssertTrue(controller.inspectorController.hasExternalConflict)
        let reloadButton = controller.inspectorController.externalConflictBanner.reloadButton
        XCTAssertTrue(popoverWindow.initialFirstResponder === reloadButton)
        XCTAssertTrue(reloadButton.nextKeyView === controller.inspectorController.titleField)
    }

    func testThemedTextViewScalesLiveWithoutRecordingUndoOrClearingSpeechHighlights() throws {
        defer { ThemeEngine.shared.resetSimulation() }
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let inspector = SnippetInspectorPaneController(loc: .shared)
        _ = inspector.view
        let snippet = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Hello world preview")
        inspector.display(
            .single(
                SnippetInspectorPaneController.Context(
                    snippet: snippet,
                    groupName: "General",
                    groupID: nil
                )
            )
        )

        XCTAssertTrue((inspector.bodyTextView as NSTextView) is ThemedTextView)
        XCTAssertTrue((inspector.macroPreviewTextView as NSTextView) is ThemedTextView)
        let baseBodySize = try XCTUnwrap(inspector.bodyTextView.font?.pointSize)
        let basePreviewSize = try XCTUnwrap(inspector.macroPreviewTextView.font?.pointSize)
        let bodyUndo = try XCTUnwrap(inspector.bodyTextView.undoManager)
        XCTAssertFalse(bodyUndo.canUndo)

        // Apply a temporary speech highlight to macroPreviewTextView before scaling.
        let layoutManager = try XCTUnwrap(inspector.macroPreviewTextView.layoutManager)
        let highlightRange = NSRange(location: 0, length: 5)
        layoutManager.addTemporaryAttributes(
            SpokenWordRangeHighlighter.highlightAttributes(),
            forCharacterRange: highlightRange
        )

        let scaledSnapshot = ThemeSnapshot(textScale: 1.5)
        ThemeEngine.shared.applySimulatedSnapshot(scaledSnapshot)

        let scaledBodySize = try XCTUnwrap(inspector.bodyTextView.font?.pointSize)
        let scaledPreviewSize = try XCTUnwrap(inspector.macroPreviewTextView.font?.pointSize)
        XCTAssertGreaterThan(scaledBodySize, baseBodySize)
        XCTAssertGreaterThan(scaledPreviewSize, basePreviewSize)
        XCTAssertEqual(
            scaledBodySize,
            scaledSnapshot.font(for: .callout, family: .monospaced).pointSize,
            accuracy: 0.01
        )
        XCTAssertEqual(
            scaledPreviewSize,
            scaledSnapshot.font(for: .caption2, family: .system).pointSize,
            accuracy: 0.01
        )
        XCTAssertFalse(bodyUndo.canUndo, "Theme scaling must not record spurious undo actions on bodyTextView")
        let attrsAfterScale = layoutManager.temporaryAttributes(atCharacterIndex: 0, effectiveRange: nil)
        XCTAssertNotNil(
            attrsAfterScale[.backgroundColor],
            "Theme scaling must preserve temporary speech highlight attributes on macroPreviewTextView"
        )
    }

    func testInspectorToggleExposesNonColorBadgeAndLocalizedUnsavedAccessibilityForHiddenDraft() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body")
        let store = try makeStore(snippets: [first])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        controller.view.frame = NSRect(x: 0, y: 0, width: 1_080, height: 600)
        controller.view.layoutSubtreeIfNeeded()
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        let toggle = try XCTUnwrap(controller.inspectorToggleButton)
        let loc = LocalizationManager.shared
        let unsavedText = loc.s("inspector.unsaved")
        XCTAssertFalse(toggle.hasStatusBadge)

        // Create an invalid unsaved draft and collapse below 940pt without a host window so the draft stays hidden.
        controller.inspectorController.triggerField.stringValue = ""
        controller.inspectorController.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: controller.inspectorController.triggerField)
        )
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)

        controller.view.frame = NSRect(x: 0, y: 0, width: 700, height: 460)
        controller.view.layoutSubtreeIfNeeded()
        controller.updateInspectorLayoutForCurrentWidth()

        XCTAssertFalse(controller.isInspectorCurrentlyVisible)
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)
        XCTAssertTrue(toggle.hasStatusBadge)
        let axValue = try XCTUnwrap(toggle.accessibilityValue() as? String)
        XCTAssertTrue(axValue.contains(loc.s("ax.notSelected")), "Expected notSelected in \(axValue)")
        XCTAssertTrue(axValue.contains(unsavedText), "Expected localized unsaved status in \(axValue)")
        XCTAssertTrue(toggle.toolTip?.contains(unsavedText) == true)
        XCTAssertTrue(toggle.accessibilityHelp()?.contains(unsavedText) == true)

        // Reverting the hidden draft clears the non-color badge and unsaved accessibility cues.
        controller.inspectorController.discardChanges()
        controller.updateInspectorToggleAppearance()
        XCTAssertFalse(toggle.hasStatusBadge)
        XCTAssertEqual(toggle.accessibilityValue() as? String, loc.s("ax.notSelected"))
        XCTAssertEqual(toggle.toolTip, loc.s("inspector.toggle.popover.tooltip"))
    }

    func testAdaptiveInspectorLocalizationKeysExistInAllLanguages() {
        let keys = [
            "inspector.save.tooltip",
            "inspector.revert.tooltip",
            "inspector.toggle.docked.tooltip",
            "inspector.toggle.popover.tooltip",
            "palette.preview.matchedAlias"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "Missing \(key) in \(language.rawValue)")
            }
        }
    }

    // MARK: - 5. Popover Focus Management, Dynamic Type & Hidden Draft Indicators

    private func isFirstResponder(_ responder: NSResponder?, matching view: NSView) -> Bool {
        if responder === view {
            return true
        }
        if let textView = responder as? NSTextView,
           textView.isFieldEditor,
           let delegateView = textView.delegate as? NSView {
            return delegateView === view
        }
        return false
    }

    private func walkClosedKeyViewLoop(startingAt start: NSView, limit: Int = 32) -> [NSView] {
        var visited: [NSView] = [start]
        var current = start.nextKeyView
        while let next = current, next !== start, visited.count < limit {
            visited.append(next)
            current = next.nextKeyView
        }
        XCTAssertTrue(
            current === start,
            "Expected key-view loop starting at \(type(of: start)) to close back on itself"
        )
        return visited
    }

    func testPopoverFocusEntryAndRestorationAcrossDismissalPaths() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body")
        let store = try makeStore(snippets: [first])
        let (window, controller) = makeHostedManager(store: store, width: 920, initiallyVisible: false)
        defer {
            controller.inspectorPopover.close()
            window.orderOut(nil)
        }

        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(window.makeFirstResponder(controller.tableView))
        XCTAssertTrue(isFirstResponder(window.firstResponder, matching: controller.tableView))

        // 1. Opening below 940pt attaches WindowFocusManager, sets initialFirstResponder, and moves focus in.
        controller.toggleInspector()
        XCTAssertTrue(controller.isInspectorPopoverShown)
        XCTAssertTrue(controller.inspectorPopoverFocusManager.isAttached)
        XCTAssertGreaterThan(controller.inspectorPopoverFocusManager.totalObserverCount, 0)

        let popoverWindow = try XCTUnwrap(controller.inspectorController.view.window)
        XCTAssertFalse(popoverWindow.autorecalculatesKeyViewLoop)
        XCTAssertTrue(popoverWindow.initialFirstResponder === controller.inspectorController.titleField)
        XCTAssertTrue(
            isFirstResponder(popoverWindow.firstResponder, matching: controller.inspectorController.titleField),
            "Opening the popover must move keyboard focus to the first active inspector control"
        )

        // 2. Closing via toggleInspector() (applyInspectorUserPreference(false)) detaches and restores tableView.
        controller.toggleInspector()
        XCTAssertFalse(controller.isInspectorPopoverShown)
        XCTAssertFalse(controller.inspectorPopoverFocusManager.isAttached)
        XCTAssertEqual(controller.inspectorPopoverFocusManager.totalObserverCount, 0)
        XCTAssertTrue(
            isFirstResponder(window.firstResponder, matching: controller.tableView),
            "Closing the popover must restore focus to the saved responder"
        )

        // 3. Closing via Escape restores focus to a previously focused text field (filterField).
        XCTAssertTrue(window.makeFirstResponder(controller.filterField))
        controller.toggleInspector()
        XCTAssertTrue(controller.isInspectorPopoverShown)
        controller.inspectorController.cancelOperation(nil)
        XCTAssertFalse(controller.isInspectorPopoverShown)
        XCTAssertFalse(controller.inspectorPopoverFocusManager.isAttached)
        XCTAssertTrue(
            isFirstResponder(window.firstResponder, matching: controller.filterField),
            "Escape dismissal must restore focus to the saved control"
        )

        // 4. Transient AppKit dismissal with no prior control focused falls back to inspectorToggleButton.
        XCTAssertTrue(window.makeFirstResponder(nil))
        controller.toggleInspector()
        XCTAssertTrue(controller.isInspectorPopoverShown)
        XCTAssertTrue(controller.inspectorPopoverFocusManager.isAttached)

        controller.inspectorPopover.close()
        spinMainLoop(until: { !controller.isInspectorPopoverShown })
        XCTAssertFalse(controller.inspectorPopoverFocusManager.isAttached)
        XCTAssertEqual(controller.inspectorPopoverFocusManager.totalObserverCount, 0)
        let toggleButton = try XCTUnwrap(controller.inspectorToggleButton)
        XCTAssertTrue(
            isFirstResponder(window.firstResponder, matching: toggleButton),
            "Transient dismissal without a saved control must fall back to inspectorToggleButton"
        )

        // 5. If the saved responder becomes disabled while the popover is open, restore falls back to toggleButton.
        let editButton = try XCTUnwrap(controller.keyLoopEditSnippetButton)
        editButton.isEnabled = true
        XCTAssertTrue(window.makeFirstResponder(editButton))
        controller.toggleInspector()
        XCTAssertTrue(controller.isInspectorPopoverShown)
        editButton.isEnabled = false
        controller.toggleInspector()
        XCTAssertFalse(controller.isInspectorPopoverShown)
        XCTAssertTrue(
            isFirstResponder(window.firstResponder, matching: toggleButton),
            "Closing the popover must fall back to inspectorToggleButton when the saved responder is ineligible"
        )
    }

    func testPopoverKeyViewLoopRefreshesAcrossSelectionStatesAndRepairsFocus() throws {
        let editable = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body")
        let editableSecond = SnippetModel(title: "Beta", triggerKeyword: ":beta", replacementText: "Beta body")
        var readOnlyMarkdown = SnippetModel(title: "Rich", triggerKeyword: ":rich", replacementText: "**bold**")
        readOnlyMarkdown.isPlainText = false
        readOnlyMarkdown.contentFormat = .markdown
        let secret = SnippetModel(title: "API Key", triggerKeyword: ":sec", replacementText: "secret", isSecret: true)
        var image = SnippetModel(title: "Logo", triggerKeyword: ":logo", replacementText: "")
        image.imagePath = "logo.png"

        // Library documents cannot carry secrets (they live in the separate secret store), so the
        // manager table lists four rows and the secret state is driven through the inspector below.
        let store = try makeStore(snippets: [editable, editableSecond, readOnlyMarkdown, image])
        let (window, controller) = makeHostedManager(store: store, width: 920, initiallyVisible: false)
        defer {
            controller.inspectorPopover.close()
            window.orderOut(nil)
        }

        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.toggleInspector()
        XCTAssertTrue(controller.isInspectorPopoverShown)

        let inspector = controller.inspectorController
        let popoverWindow = try XCTUnwrap(inspector.view.window)

        // Editable state: titleField, triggerField, bodyTextView, and advancedEditorButton form a closed loop.
        let editableActive = controller.inspectorPopoverFocusManager.activeViews
        XCTAssertTrue(editableActive.contains(where: { $0 === inspector.titleField }))
        XCTAssertTrue(editableActive.contains(where: { $0 === inspector.triggerField }))
        XCTAssertTrue(editableActive.contains(where: { $0 === inspector.bodyTextView }))
        XCTAssertTrue(editableActive.contains(where: { $0 === inspector.advancedEditorButton }))
        let editableLoop = walkClosedKeyViewLoop(startingAt: inspector.titleField)
        XCTAssertEqual(editableLoop.count, editableActive.count)
        XCTAssertTrue(isFirstResponder(popoverWindow.firstResponder, matching: inspector.titleField))

        // Switch to read-only markdown snippet while popover stays open: editable fields drop out and focus repairs.
        controller.tableView.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        let readOnlyActive = controller.inspectorPopoverFocusManager.activeViews
        XCTAssertFalse(readOnlyActive.contains(where: { $0 === inspector.titleField }))
        XCTAssertFalse(readOnlyActive.contains(where: { $0 === inspector.triggerField }))
        XCTAssertFalse(readOnlyActive.contains(where: { $0 === inspector.bodyTextView }))
        XCTAssertTrue(readOnlyActive.contains(where: { $0 === inspector.advancedEditorButton }))
        XCTAssertNil(inspector.titleField.nextKeyView)
        XCTAssertNil(inspector.triggerField.nextKeyView)
        XCTAssertTrue(popoverWindow.initialFirstResponder === inspector.advancedEditorButton)
        XCTAssertTrue(
            isFirstResponder(popoverWindow.firstResponder, matching: inspector.advancedEditorButton),
            "Focus on a disabled editable field must repair to the next active control"
        )

        // Switch to image snippet: only advancedEditorButton remains active (speech controls hidden).
        controller.tableView.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        XCTAssertTrue(controller.snippets[3].isImageSnippet)
        let imageActive = controller.inspectorPopoverFocusManager.activeViews
        XCTAssertEqual(imageActive.count, 1)
        XCTAssertTrue(imageActive.first === inspector.advancedEditorButton)

        // Switch to secret snippet: all controls are hidden/excluded.
        inspector.display(.single(SnippetInspectorPaneController.Context(snippet: secret, groupName: "General", groupID: nil)))
        XCTAssertTrue(controller.inspectorPopoverFocusManager.activeViews.isEmpty)
        XCTAssertNil(inspector.advancedEditorButton.nextKeyView)

        // Multi-select state: no active inspector controls.
        controller.tableView.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        XCTAssertTrue(controller.inspectorPopoverFocusManager.activeViews.isEmpty)

        // Empty selection state: no active inspector controls.
        controller.tableView.deselectAll(nil)
        XCTAssertTrue(controller.inspectorPopoverFocusManager.activeViews.isEmpty)

        // Switching back to an editable snippet restores the closed popover loop.
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let restoredActive = controller.inspectorPopoverFocusManager.activeViews
        XCTAssertTrue(restoredActive.contains(where: { $0 === inspector.titleField }))
        XCTAssertTrue(restoredActive.contains(where: { $0 === inspector.bodyTextView }))
        XCTAssertEqual(walkClosedKeyViewLoop(startingAt: inspector.titleField).count, restoredActive.count)
    }

    func testInspectorTextViewsScaleLiveWithThemeEnginePreservingUndoAndSpeechHighlight() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Hello world preview text")
        let store = try makeStore(snippets: [first])
        let (window, controller) = makeHostedManager(store: store, width: 920, initiallyVisible: true)
        defer {
            ThemeEngine.shared.resetSimulation()
            controller.inspectorPopover.close()
            window.orderOut(nil)
        }

        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let inspector = controller.inspectorController

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        let baseBodyFont = try XCTUnwrap(inspector.bodyTextView.font)
        let basePreviewFont = try XCTUnwrap(inspector.macroPreviewTextView.font)

        // Seed undo history on bodyTextView and a temporary speech highlight on macroPreviewTextView.
        let bodyUndo = try XCTUnwrap(inspector.bodyTextView.undoManager)
        bodyUndo.registerUndo(withTarget: inspector.bodyTextView) { textView in
            textView.string = "Restored"
        }
        XCTAssertTrue(bodyUndo.canUndo)

        let previewText = inspector.macroPreviewTextView.string
        let highlightRange = inspector.speechSession.highlighter.apply(
            progress: SpeechSynthesisProgress(
                utf16Location: 0,
                utf16Length: 5,
                totalUTF16Length: (previewText as NSString).length
            ),
            spokenText: previewText
        )
        XCTAssertNotNil(highlightRange)

        // Applying textScale 1.5 updates both fonts live without reopening the popover.
        let scaledSnapshot = ThemeSnapshot(textScale: 1.5)
        ThemeEngine.shared.applySimulatedSnapshot(scaledSnapshot)

        let expectedBodyFont = scaledSnapshot.font(for: .callout, family: .monospaced)
        let expectedPreviewFont = scaledSnapshot.font(for: .caption2, family: .system)
        XCTAssertEqual(inspector.bodyTextView.font?.pointSize ?? 0, expectedBodyFont.pointSize, accuracy: 0.01)
        XCTAssertEqual(inspector.macroPreviewTextView.font?.pointSize ?? 0, expectedPreviewFont.pointSize, accuracy: 0.01)
        XCTAssertGreaterThan(inspector.bodyTextView.font?.pointSize ?? 0, baseBodyFont.pointSize)
        XCTAssertGreaterThan(inspector.macroPreviewTextView.font?.pointSize ?? 0, basePreviewFont.pointSize)

        // Undo history and temporary speech highlight attributes remain intact.
        XCTAssertTrue(bodyUndo.canUndo)
        let tempAttributes = inspector.macroPreviewTextView.layoutManager?.temporaryAttributes(
            atCharacterIndex: 0,
            effectiveRange: nil
        )
        XCTAssertNotNil(tempAttributes?[.backgroundColor])
        XCTAssertEqual(inspector.speechSession.highlighter.highlightedRange, highlightRange)
    }

    func testHiddenUnsavedDraftExposesNonColorBadgeTooltipAndVoiceOverStatus() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Original body")
        let store = try makeStore(snippets: [first])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        controller.view.frame = NSRect(x: 0, y: 0, width: 1_080, height: 600)
        controller.view.layoutSubtreeIfNeeded()
        controller.updateInspectorLayoutForCurrentWidth()
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        let loc = LocalizationManager.shared
        let toggleButton = try XCTUnwrap(controller.inspectorToggleButton)
        XCTAssertTrue(controller.isInspectorCurrentlyVisible)
        XCTAssertFalse(toggleButton.hasStatusBadge)
        XCTAssertEqual(toggleButton.accessibilityValue() as? String, loc.s("ax.selected"))

        // Create an unsaved draft while visible: still no hidden-draft badge.
        controller.inspectorController.triggerField.stringValue = ""
        controller.inspectorController.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: controller.inspectorController.triggerField)
        )
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)
        XCTAssertFalse(toggleButton.hasStatusBadge)

        // Collapse inspector below 940pt (no window to host popover) so the unsaved draft is hidden.
        controller.view.frame = NSRect(x: 0, y: 0, width: 700, height: 460)
        controller.view.layoutSubtreeIfNeeded()
        controller.updateInspectorLayoutForCurrentWidth()

        XCTAssertFalse(controller.isInspectorCurrentlyVisible)
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)
        XCTAssertTrue(toggleButton.hasStatusBadge)

        let unsavedText = loc.s("inspector.unsaved")
        let accessibilityValue = try XCTUnwrap(toggleButton.accessibilityValue() as? String)
        XCTAssertTrue(accessibilityValue.contains(loc.s("ax.notSelected")))
        XCTAssertTrue(accessibilityValue.contains(unsavedText))
        XCTAssertTrue(toggleButton.toolTip?.contains(unsavedText) == true)
        XCTAssertTrue(toggleButton.accessibilityHelp()?.contains(unsavedText) == true)

        // Clearing the draft removes the badge and restores the normal VoiceOver/tooltip strings.
        controller.inspectorController.discardChanges()
        controller.updateInspectorToggleAppearance()
        XCTAssertFalse(toggleButton.hasStatusBadge)
        XCTAssertEqual(toggleButton.accessibilityValue() as? String, loc.s("ax.notSelected"))
        XCTAssertEqual(toggleButton.toolTip, loc.s("inspector.toggle.popover.tooltip"))
    }

    // MARK: - 6. Inline RTFD Inspector Editing & Package Sync

    private func makeRichTextStore() throws -> RichTextDocumentStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeInspectorRTFDTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectories.append(directory)
        return RichTextDocumentStore(directory: directory)
    }

    private func makeRTFDSnippet(
        title: String = "Rich Snippet",
        trigger: String = ":rich",
        rtfdPath: String,
        replacement: String = "Hello World"
    ) -> SnippetModel {
        SnippetModel(
            title: title,
            triggerKeyword: trigger,
            replacementText: replacement,
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: rtfdPath
        )
    }

    func testInspectorRTFDDirtyDetectionCoversFormattingChangesAndMetadataOnlyEdits() throws {
        let rtfdStore = try makeRichTextStore()
        let initial = NSMutableAttributedString(
            string: "Hello World",
            attributes: [.font: NSFont.systemFont(ofSize: 13)]
        )
        initial.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 13), range: NSRange(location: 0, length: 5))
        let rtfdPath = try rtfdStore.save(attributedString: initial)
        let snippet = makeRTFDSnippet(rtfdPath: rtfdPath, replacement: "Hello World")
        let group = SnippetGroup(name: "General", snippets: [snippet])

        let inspector = SnippetInspectorPaneController(loc: .shared)
        inspector.richTextStore = rtfdStore
        inspector.groupsProvider = { [group] }
        _ = inspector.view
        inspector.display(
            .single(
                SnippetInspectorPaneController.Context(
                    snippet: snippet,
                    groupName: group.name,
                    groupID: group.id
                )
            )
        )

        XCTAssertTrue(inspector.bodyTextView.isRichText)
        XCTAssertTrue(inspector.bodyTextView.importsGraphics)
        XCTAssertTrue(inspector.bodyTextView.isEditable)
        XCTAssertFalse(inspector.rtfdLoadFailed)
        XCTAssertFalse(inspector.hasUnsavedChanges)
        XCTAssertEqual(inspector.bodyTextView.string, "Hello World")

        // Formatting-only edit (no text change) marks the RTFD draft dirty and plans a new package.
        inspector.bodyTextView.textStorage?.addAttribute(
            .underlineStyle,
            value: NSUnderlineStyle.single.rawValue,
            range: NSRange(location: 6, length: 5)
        )
        inspector.textDidChange(
            Notification(name: NSText.didChangeNotification, object: inspector.bodyTextView)
        )
        XCTAssertTrue(inspector.hasUnsavedChanges)
        let formattingCommit = try XCTUnwrap(inspector.pendingValidCommit())
        XCTAssertNotNil(formattingCommit.pendingRTFDDocument)

        // Reverting restores the clean baseline.
        inspector.discardChanges()
        XCTAssertFalse(inspector.hasUnsavedChanges)

        // Editing only the title keeps the existing RTFD package without staging a duplicate.
        inspector.titleField.stringValue = "Renamed Rich Snippet"
        inspector.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: inspector.titleField)
        )
        XCTAssertTrue(inspector.hasUnsavedChanges)
        let titleOnlyCommit = try XCTUnwrap(inspector.pendingValidCommit())
        XCTAssertNil(titleOnlyCommit.pendingRTFDDocument)
        XCTAssertEqual(titleOnlyCommit.updated.title, "Renamed Rich Snippet")
        XCTAssertEqual(titleOnlyCommit.updated.rtfdPath, rtfdPath)
    }

    /// The inspector side of `testUntouchedSnippetWithImageStaysCleanAsTimePasses`.
    func testInspectorRTFDSnippetWithImageStaysCleanAsTimePasses() throws {
        let rtfdStore = try makeRichTextStore()
        let image = NSImage(size: NSSize(width: 2, height: 2), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        let wrapper = FileWrapper(
            regularFileWithContents: try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        )
        wrapper.preferredFilename = "dot.png"
        let document = NSMutableAttributedString(string: "Hello ")
        document.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: wrapper)))
        let snippet = makeRTFDSnippet(rtfdPath: try rtfdStore.save(attributedString: document), replacement: "Hello ")
        let group = SnippetGroup(name: "General", snippets: [snippet])

        let inspector = SnippetInspectorPaneController(loc: .shared)
        inspector.richTextStore = rtfdStore
        inspector.groupsProvider = { [group] }
        _ = inspector.view
        inspector.display(.single(SnippetInspectorPaneController.Context(
            snippet: snippet,
            groupName: group.name,
            groupID: group.id
        )))
        XCTAssertFalse(inspector.rtfdLoadFailed)
        XCTAssertFalse(inspector.hasUnsavedChanges)

        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertFalse(inspector.hasUnsavedChanges)
        XCTAssertNil(inspector.pendingValidCommit())
    }

    func testInspectorResetsBodyTextViewToPlainTextWhenSelectingNonRTFDSnippet() throws {
        let rtfdStore = try makeRichTextStore()
        let rtfdPath = try rtfdStore.save(
            attributedString: NSAttributedString(
                string: "Styled Body",
                attributes: [.font: NSFont.boldSystemFont(ofSize: 14)]
            )
        )
        let rtfdSnippet = makeRTFDSnippet(rtfdPath: rtfdPath, replacement: "Styled Body")
        let plainSnippet = SnippetModel(title: "Plain", triggerKeyword: ":plain", replacementText: "Plain Body")
        let group = SnippetGroup(name: "General", snippets: [rtfdSnippet, plainSnippet])

        let inspector = SnippetInspectorPaneController(loc: .shared)
        inspector.richTextStore = rtfdStore
        inspector.groupsProvider = { [group] }
        _ = inspector.view

        inspector.display(
            .single(
                SnippetInspectorPaneController.Context(
                    snippet: rtfdSnippet,
                    groupName: group.name,
                    groupID: group.id
                )
            )
        )
        XCTAssertTrue(inspector.bodyTextView.isRichText)
        XCTAssertTrue(inspector.bodyTextView.importsGraphics)
        XCTAssertNotNil(inspector.bodyTextView.onValidatedRichTextPaste)

        inspector.display(
            .single(
                SnippetInspectorPaneController.Context(
                    snippet: plainSnippet,
                    groupName: group.name,
                    groupID: group.id
                )
            )
        )
        XCTAssertFalse(inspector.bodyTextView.isRichText)
        XCTAssertFalse(inspector.bodyTextView.importsGraphics)
        XCTAssertNil(inspector.bodyTextView.onValidatedRichTextPaste)
        XCTAssertEqual(inspector.bodyTextView.string, "Plain Body")
        XCTAssertTrue(inspector.bodyTextView.isEditable)
    }

    func testInspectorPolicyKeepsRTFDReadOnlyWhenCombinedWithReadOnlyFeatures() {
        let standardRTFD = makeRTFDSnippet(rtfdPath: "rich.rtfd", replacement: "Simple rich text")
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: standardRTFD), .editable)

        let fillInRTFD = makeRTFDSnippet(rtfdPath: "fill.rtfd", replacement: "Hi %filltext:name=Name%")
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: fillInRTFD), .readOnly(.fillIns))

        let scriptRTFD = makeRTFDSnippet(rtfdPath: "script.rtfd", replacement: "{{shell:date}}")
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: scriptRTFD), .readOnly(.executableScript))

        var regexRTFD = makeRTFDSnippet(trigger: ":pr(?P<id>\\d+)", rtfdPath: "regex.rtfd", replacement: "#{{id}}")
        regexRTFD.isRegexTrigger = true
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: regexRTFD), .readOnly(.regexTrigger))

        var paramRTFD = makeRTFDSnippet(trigger: ":iss{num:digits}", rtfdPath: "param.rtfd", replacement: "#{{num}}")
        paramRTFD.isParameterizedTrigger = true
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: paramRTFD), .readOnly(.parameterizedTrigger))
    }

    func testInspectorRTFDFailedLoadLocksBodyAndPreservesPackageOnTitleSave() throws {
        let rtfdStore = try makeRichTextStore()
        let missingPath = "missing-package.rtfd"
        let snippet = makeRTFDSnippet(
            title: "Unloaded Rich",
            trigger: ":unloaded",
            rtfdPath: missingPath,
            replacement: "Fallback text"
        )
        let group = SnippetGroup(name: "General", snippets: [snippet])

        let inspector = SnippetInspectorPaneController(loc: .shared)
        inspector.richTextStore = rtfdStore
        inspector.groupsProvider = { [group] }
        _ = inspector.view
        inspector.display(
            .single(
                SnippetInspectorPaneController.Context(
                    snippet: snippet,
                    groupName: group.name,
                    groupID: group.id
                )
            )
        )

        XCTAssertTrue(inspector.rtfdLoadFailed)
        XCTAssertFalse(inspector.bodyTextView.isEditable)
        XCTAssertTrue(inspector.titleField.isEditable)
        XCTAssertTrue(inspector.triggerField.isEditable)
        XCTAssertFalse(inspector.hasUnsavedChanges)

        inspector.titleField.stringValue = "Updated Title While Unloaded"
        inspector.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: inspector.titleField)
        )
        XCTAssertTrue(inspector.hasUnsavedChanges)

        let commit = try XCTUnwrap(inspector.pendingValidCommit())
        XCTAssertNil(commit.pendingRTFDDocument)
        XCTAssertEqual(commit.updated.title, "Updated Title While Unloaded")
        XCTAssertEqual(commit.updated.rtfdPath, missingPath)
        XCTAssertEqual(commit.updated.replacementText, "Fallback text")
    }

    func testInspectorRTFDMaterializationPopulatesUneditedSnippetAndProtectsDirtyDraft() throws {
        let rtfdStore = try makeRichTextStore()
        let rtfdPath = try rtfdStore.save(
            attributedString: NSAttributedString(
                string: "Materialized Rich Body",
                attributes: [.font: NSFont.boldSystemFont(ofSize: 13)]
            )
        )
        let packageURL = try XCTUnwrap(rtfdStore.containedURL(forRTFDPath: rtfdPath))
        let stashedURL = packageURL.deletingLastPathComponent().appendingPathComponent("stashed-\(rtfdPath)")
        try FileManager.default.moveItem(at: packageURL, to: stashedURL)

        let snippet = makeRTFDSnippet(rtfdPath: rtfdPath, replacement: "Placeholder")
        let group = SnippetGroup(name: "General", snippets: [snippet])

        let inspector = SnippetInspectorPaneController(loc: .shared)
        inspector.richTextStore = rtfdStore
        inspector.groupsProvider = { [group] }
        _ = inspector.view
        inspector.display(
            .single(
                SnippetInspectorPaneController.Context(
                    snippet: snippet,
                    groupName: group.name,
                    groupID: group.id
                )
            )
        )
        XCTAssertTrue(inspector.rtfdLoadFailed)
        XCTAssertFalse(inspector.bodyTextView.isEditable)

        // Restore package on disk and post materialization notification.
        try FileManager.default.moveItem(at: stashedURL, to: packageURL)
        NotificationCenter.default.post(
            name: RichTextDocumentStore.didMaterializePackageNotification,
            object: rtfdStore,
            userInfo: ["path": rtfdPath, "url": packageURL]
        )
        spinMainLoop(until: { !inspector.rtfdLoadFailed })

        XCTAssertFalse(inspector.rtfdLoadFailed)
        XCTAssertTrue(inspector.bodyTextView.isEditable)
        XCTAssertEqual(inspector.bodyTextView.string, "Materialized Rich Body")
        XCTAssertFalse(inspector.hasUnsavedChanges)

        // An unsaved inline edit must not be overwritten by a subsequent notification.
        inspector.bodyTextView.string = "User Unsaved Rich Edit"
        inspector.textDidChange(
            Notification(name: NSText.didChangeNotification, object: inspector.bodyTextView)
        )
        XCTAssertTrue(inspector.hasUnsavedChanges)

        NotificationCenter.default.post(
            name: RichTextDocumentStore.didMaterializePackageNotification,
            object: rtfdStore,
            userInfo: ["path": rtfdPath, "url": packageURL]
        )
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        XCTAssertEqual(inspector.bodyTextView.string, "User Unsaved Rich Edit")
    }

    func testInspectorRTFDImageFileDropKeepsTheFileBytes() throws {
        let rtfdStore = try makeRichTextStore()
        let rtfdPath = try rtfdStore.save(
            attributedString: NSAttributedString(
                string: "Body",
                attributes: [.font: NSFont.systemFont(ofSize: 13)]
            )
        )
        let snippet = makeRTFDSnippet(rtfdPath: rtfdPath, replacement: "Body")
        let group = SnippetGroup(name: "General", snippets: [snippet])

        let inspector = SnippetInspectorPaneController(loc: .shared)
        inspector.richTextStore = rtfdStore
        inspector.groupsProvider = { [group] }
        _ = inspector.view
        inspector.display(
            .single(
                SnippetInspectorPaneController.Context(
                    snippet: snippet,
                    groupName: group.name,
                    groupID: group.id
                )
            )
        )

        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )
        )
        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.5]))
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-inspector-drop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("drop.jpg")
        try jpeg.write(to: file)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.writeObjects([file as NSURL])
        XCTAssertTrue(inspector.handleRichTextPaste(from: pasteboard, at: NSRange(location: 0, length: 0)))

        let savedPath = try rtfdStore.save(attributedString: inspector.bodyTextView.attributedString())
        XCTAssertEqual(try rtfdStore.exportEntries(forRTFDPath: savedPath)["drop.jpg"], jpeg)
    }

    func testInspectorRTFDPasteRejectsInvalidAttachmentPayload() throws {
        let rtfdStore = try makeRichTextStore()
        let rtfdPath = try rtfdStore.save(
            attributedString: NSAttributedString(
                string: "Safe Body",
                attributes: [.font: NSFont.systemFont(ofSize: 13)]
            )
        )
        let snippet = makeRTFDSnippet(rtfdPath: rtfdPath, replacement: "Safe Body")
        let group = SnippetGroup(name: "General", snippets: [snippet])

        let inspector = SnippetInspectorPaneController(loc: .shared)
        inspector.richTextStore = rtfdStore
        inspector.groupsProvider = { [group] }
        _ = inspector.view
        inspector.display(
            .single(
                SnippetInspectorPaneController.Context(
                    snippet: snippet,
                    groupName: group.name,
                    groupID: group.id
                )
            )
        )

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.declareTypes([.png], owner: nil)
        pasteboard.setData(Data("corrupt-png-bytes".utf8), forType: .png)

        let handled = inspector.handleRichTextPaste(from: pasteboard, at: NSRange(location: 0, length: 0))
        XCTAssertTrue(handled)
        XCTAssertEqual(inspector.bodyTextView.string, "Safe Body")
        XCTAssertEqual(
            inspector.bodyErrorLabel.stringValue,
            LocalizationManager.shared.s("editor.richtext.imageRejected")
        )
    }

    func testManagerInlineRTFDSaveCommitsNewPackageAndUpdatesReplacementText() throws {
        let rtfdStore = try makeRichTextStore()
        let initialPath = try rtfdStore.save(
            attributedString: NSAttributedString(
                string: "Original Rich",
                attributes: [.font: NSFont.systemFont(ofSize: 13)]
            )
        )
        let snippet = makeRTFDSnippet(rtfdPath: initialPath, replacement: "Original Rich")
        let store = try makeStore(snippets: [snippet])
        let (window, controller) = makeHostedManager(store: store, width: 1_080, initiallyVisible: true)
        defer { window.orderOut(nil) }

        controller.inspectorController.richTextStore = rtfdStore
        controller.tableView.deselectAll(nil)
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertEqual(controller.inspectorController.bodyTextView.string, "Original Rich")

        let updatedDoc = NSAttributedString(
            string: "Updated Rich Body",
            attributes: [.font: NSFont.boldSystemFont(ofSize: 14)]
        )
        controller.inspectorController.bodyTextView.textStorage?.setAttributedString(updatedDoc)
        controller.inspectorController.textDidChange(
            Notification(name: NSText.didChangeNotification, object: controller.inspectorController.bodyTextView)
        )
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)

        controller.inspectorController.saveTapped()
        spinMainLoop(until: {
            let saved = store.loadGroups().flatMap(\.snippets).first { $0.id == snippet.id }
            return saved?.rtfdPath != initialPath && !controller.inspectorController.hasUnsavedChanges
        })

        let saved = try XCTUnwrap(store.loadGroups().flatMap(\.snippets).first { $0.id == snippet.id })
        XCTAssertNotEqual(saved.rtfdPath, initialPath)
        XCTAssertFalse(saved.rtfdPath.isEmpty)
        XCTAssertEqual(saved.replacementText, "Updated Rich Body")
        XCTAssertEqual(rtfdStore.loadAttributedString(path: saved.rtfdPath)?.string, "Updated Rich Body")
        XCTAssertFalse(controller.inspectorController.hasUnsavedChanges)
    }

    func testManagerInlineRTFDSaveConflictRollsBackStagedPackageAndPreservesOriginal() throws {
        let rtfdStore = try makeRichTextStore()
        let initialPath = try rtfdStore.save(
            attributedString: NSAttributedString(
                string: "Original Rich",
                attributes: [.font: NSFont.systemFont(ofSize: 13)]
            )
        )
        let snippet = makeRTFDSnippet(rtfdPath: initialPath, replacement: "Original Rich")
        let store = try makeStore(snippets: [snippet])
        let (window, controller) = makeHostedManager(store: store, width: 1_080, initiallyVisible: true)
        defer { window.orderOut(nil) }

        let lock = NSLock()
        var savedPaths: [String] = []
        var deletedPaths: [String] = []
        let baseResources = SnippetEditResourceAccess.using(
            secretStore: .shared,
            richTextStore: rtfdStore,
            snippetStore: store
        )
        var trackedResources = baseResources
        trackedResources.saveRTFD = { attributed in
            let result = baseResources.saveRTFD(attributed)
            if case .success(let path) = result {
                lock.lock()
                savedPaths.append(path)
                lock.unlock()
            }
            return result
        }
        trackedResources.deleteRTFD = { path in
            let result = baseResources.deleteRTFD(path)
            lock.lock()
            deletedPaths.append(path)
            lock.unlock()
            return result
        }

        controller.inspectorController.richTextStore = rtfdStore
        controller.inlineEditResourcesOverride = trackedResources
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in handler?(0) }

        controller.tableView.deselectAll(nil)
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.inspectorController.bodyTextView.textStorage?.setAttributedString(
            NSAttributedString(string: "Conflicting Inline Edit")
        )
        controller.inspectorController.textDidChange(
            Notification(name: NSText.didChangeNotification, object: controller.inspectorController.bodyTextView)
        )
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)

        // Mutate the store concurrently before saving so the inline transaction detects a conflict.
        _ = store.mutateGroups { groups in
            groups[0].snippets[0].title = "Concurrent External Edit"
            return true
        }

        controller.inspectorController.saveTapped()
        spinMainLoop(until: {
            lock.lock()
            let count = deletedPaths.count
            lock.unlock()
            return count == 1 && controller.inspectorController.hasExternalConflict
        })

        lock.lock()
        let staged = savedPaths
        let rolledBack = deletedPaths
        lock.unlock()

        XCTAssertEqual(staged.count, 1)
        XCTAssertEqual(rolledBack, staged)
        if let stagedPath = staged.first {
            XCTAssertNil(rtfdStore.loadAttributedString(path: stagedPath))
        }
        XCTAssertEqual(rtfdStore.loadAttributedString(path: initialPath)?.string, "Original Rich")

        let persisted = try XCTUnwrap(store.loadGroups().flatMap(\.snippets).first { $0.id == snippet.id })
        XCTAssertEqual(persisted.rtfdPath, initialPath)
        XCTAssertEqual(persisted.title, "Concurrent External Edit")
        XCTAssertTrue(controller.inspectorController.hasUnsavedChanges)
        XCTAssertTrue(controller.inspectorController.hasExternalConflict)
    }

    /// The inspector body is a theme-scaled `ThemedTextView` (#425) that also edits RTFD inline
    /// (#456). A text-scale broadcast must not restyle a rich document's own runs (setting `font`
    /// restyles every run) or dirty the draft, and plain-text mode must scale again afterwards.
    func testThemeTextScaleLeavesInlineRTFDRunFontsUntouchedAndRescalesPlainBody() throws {
        defer { ThemeEngine.shared.resetSimulation() }
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let rtfdStore = try makeRichTextStore()
        let rich = NSMutableAttributedString(
            string: "Hello World",
            attributes: [.font: NSFont.systemFont(ofSize: 13)]
        )
        rich.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 13), range: NSRange(location: 0, length: 5))
        let rtfdPath = try rtfdStore.save(attributedString: rich)
        let richSnippet = makeRTFDSnippet(rtfdPath: rtfdPath, replacement: "Hello World")
        let plainSnippet = SnippetModel(title: "Plain", triggerKeyword: ":plain", replacementText: "Plain body")
        let group = SnippetGroup(name: "General", snippets: [richSnippet, plainSnippet])

        let inspector = SnippetInspectorPaneController(loc: .shared)
        inspector.richTextStore = rtfdStore
        inspector.groupsProvider = { [group] }
        _ = inspector.view
        func show(_ snippet: SnippetModel) {
            inspector.display(
                .single(
                    SnippetInspectorPaneController.Context(snippet: snippet, groupName: group.name, groupID: group.id)
                )
            )
        }

        show(richSnippet)
        XCTAssertTrue(inspector.bodyTextView.isRichText)
        XCTAssertFalse(inspector.hasUnsavedChanges)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let storage = try XCTUnwrap(inspector.bodyTextView.textStorage)
        let boldRun = try XCTUnwrap(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let regularRun = try XCTUnwrap(storage.attribute(.font, at: 6, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(boldRun.fontDescriptor.symbolicTraits.contains(.bold), "Bold run must stay bold")
        XCTAssertFalse(regularRun.fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertEqual(boldRun.pointSize, 13, accuracy: 0.01)
        XCTAssertEqual(regularRun.pointSize, 13, accuracy: 0.01)
        XCTAssertFalse(inspector.hasUnsavedChanges, "A theme broadcast must not dirty an RTFD draft")

        show(plainSnippet)
        XCTAssertFalse(inspector.bodyTextView.isRichText)
        let expected = ThemeEngine.shared.snapshot.font(for: .callout, weight: .regular, family: .monospaced)
        XCTAssertEqual(inspector.bodyTextView.font?.pointSize ?? 0, expected.pointSize, accuracy: 0.01)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        let unscaled = ThemeEngine.shared.snapshot.font(for: .callout, weight: .regular, family: .monospaced)
        XCTAssertEqual(inspector.bodyTextView.font?.pointSize ?? 0, unscaled.pointSize, accuracy: 0.01)
    }

    // MARK: - Trigger Aliases Display (Preview, Inspector, Manager Row)

    func testPalettePreviewPaneShowsTriggerAliasesAndNotesMatchedAlias() {
        let loc = LocalizationManager.shared
        let pane = PalettePreviewPaneView()
        let groupID = UUID()
        let aliased = SnippetModel(
            title: "Work Signature",
            triggerKeyword: "sig",
            triggerAliases: ["sign", "s"],
            replacementText: "Best regards"
        )

        // Browsing / primary match
        pane.configure(
            for: .snippet(SearchHit(
                snippet: aliased,
                groupID: groupID,
                groupName: "Work",
                score: 100,
                highlights: [],
                effectiveTrigger: ":w.sig",
                effectiveTriggers: [":w.sig", ":w.sign", ":w.s"]
            )),
            loc: loc
        )
        XCTAssertEqual(pane.triggerPill.accessibilityValue() as? String, ":w.sig")
        XCTAssertFalse(pane.aliasesLabel.isHidden)
        XCTAssertTrue(pane.aliasesLabel.stringValue.contains(":w.sign"))
        XCTAssertTrue(pane.aliasesLabel.stringValue.contains(":w.s"))
        XCTAssertEqual(pane.triggerPill.toolTip, ":w.sig, :w.sign, :w.s")

        // Matched alias keeps primary in triggerPill and marks matched alias in aliasesLabel
        pane.configure(
            for: .snippet(SearchHit(
                snippet: aliased,
                groupID: groupID,
                groupName: "Work",
                score: 100,
                highlights: [],
                effectiveTrigger: ":w.sign",
                effectiveTriggers: [":w.sig", ":w.sign", ":w.s"]
            )),
            loc: loc
        )
        XCTAssertEqual(pane.triggerPill.accessibilityValue() as? String, ":w.sig")
        XCTAssertFalse(pane.aliasesLabel.isHidden)
        XCTAssertTrue(pane.aliasesLabel.stringValue.contains(loc.s("palette.preview.matchedAlias", ":w.sign")))
        XCTAssertTrue(pane.aliasesLabel.stringValue.contains(":w.s"))

        // Snippet without aliases hides aliasesLabel
        let plain = SnippetModel(title: "Plain", triggerKeyword: ":plain", replacementText: "Body")
        pane.configure(
            for: .snippet(SearchHit(snippet: plain, groupID: groupID, groupName: "General", score: 100)),
            loc: loc
        )
        XCTAssertTrue(pane.aliasesLabel.isHidden)

        // Secret snippet hides aliasesLabel
        let secret = SnippetModel(
            title: "Secret",
            triggerKeyword: ":sec",
            triggerAliases: [":sec2"],
            replacementText: "hidden",
            isSecret: true
        )
        pane.configure(
            for: .snippet(SearchHit(snippet: secret, groupID: groupID, groupName: "Secrets", score: 100)),
            loc: loc
        )
        XCTAssertTrue(pane.aliasesLabel.isHidden)
    }

    func testInspectorDisplaysResolvedTriggerAliasesAndHidesWhenAbsent() throws {
        let aliased = SnippetModel(
            title: "Signature",
            triggerKeyword: "sig",
            triggerAliases: ["sign", "s"],
            replacementText: "Best regards"
        )
        let plain = SnippetModel(
            title: "Plain",
            triggerKeyword: "plain",
            replacementText: "Plain text"
        )
        let secret = SnippetModel(
            title: "API Key",
            triggerKeyword: ":key",
            replacementText: "secret",
            isSecret: true
        )
        let workGroup = SnippetGroup(
            name: "Work",
            snippets: [aliased, plain, secret],
            triggerPrefix: ":w."
        )
        let store = try makeStore(groups: [workGroup])
        let (window, controller) = makeHostedManager(store: store, width: 1_080, initiallyVisible: true)
        defer { window.orderOut(nil) }

        let inspector = controller.inspectorController
        inspector.groupsProvider = { [workGroup] }

        inspector.display(.single(.init(snippet: aliased, groupName: workGroup.name, groupID: workGroup.id)))
        XCTAssertFalse(inspector.triggerAliasesLabel.isHidden)
        XCTAssertTrue(inspector.triggerAliasesLabel.stringValue.contains(":w.sign"))
        XCTAssertTrue(inspector.triggerAliasesLabel.stringValue.contains(":w.s"))
        XCTAssertFalse(inspector.triggerAliasesLabel.stringValue.contains(":w.sig,"))

        // Editing primary trigger to match an alias still keeps the alias visible so the
        // duplicate error is explainable inline.
        inspector.triggerField.stringValue = "sign"
        inspector.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: inspector.triggerField))
        XCTAssertFalse(inspector.triggerAliasesLabel.isHidden)
        XCTAssertTrue(inspector.triggerAliasesLabel.stringValue.contains(":w.sign"))

        inspector.display(.single(.init(snippet: plain, groupName: workGroup.name, groupID: workGroup.id)))
        XCTAssertTrue(inspector.triggerAliasesLabel.isHidden)
        XCTAssertTrue(inspector.triggerAliasesLabel.stringValue.isEmpty)

        inspector.display(.single(.init(snippet: secret, groupName: workGroup.name, groupID: workGroup.id)))
        XCTAssertTrue(inspector.triggerAliasesLabel.isHidden)
    }

    func testSnippetRowViewShowsAliasBadgeTooltipsVoiceOverAndCompactLayout() {
        let row = SnippetRowView(frame: NSRect(x: 0, y: 0, width: 420, height: 34))
        row.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 34))
        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            row.topAnchor.constraint(equalTo: container.topAnchor),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            row.widthAnchor.constraint(equalToConstant: 420),
            row.heightAnchor.constraint(equalToConstant: 34)
        ])

        let aliased = SnippetModel(
            title: "Very Long Snippet Title That Should Truncate Cleanly In Compact Density",
            triggerKeyword: "sig",
            triggerAliases: ["sign", "s"],
            replacementText: "Best regards"
        )
        row.configure(
            with: aliased,
            effectiveTrigger: ":w.sig",
            effectiveAliases: [":w.sign", ":w.s", ":w.sig", ":w.sign"],
            usageCount: 4,
            isCompact: true
        )
        container.layoutSubtreeIfNeeded()

        XCTAssertFalse(row.aliasBadge.isHidden)
        XCTAssertEqual(row.aliasBadge.accessibilityValue() as? String, "+2")
        XCTAssertEqual(row.triggerPill.toolTip, ":w.sig, :w.sign, :w.s")
        XCTAssertEqual(row.aliasBadge.toolTip, ":w.sig, :w.sign, :w.s")
        let axLabel = row.accessibilityLabel() ?? ""
        XCTAssertTrue(axLabel.contains(":w.sig"))
        XCTAssertTrue(axLabel.contains(":w.sign"))
        XCTAssertTrue(axLabel.contains(":w.s"))
        let triggerMinXInRow = row.convert(row.triggerPill.bounds, from: row.triggerPill).minX
        XCTAssertGreaterThan(triggerMinXInRow, 160, "Compact row must leave room for titleLabel when aliasBadge is visible")

        // Reusing the row for a snippet without aliases hides the badge
        let plain = SnippetModel(title: "Plain", triggerKeyword: ":plain", replacementText: "Body")
        row.configure(with: plain, effectiveTrigger: ":plain", effectiveAliases: [], usageCount: 0, isCompact: false)
        XCTAssertTrue(row.aliasBadge.isHidden)
        XCTAssertNil(row.aliasBadge.toolTip)
        XCTAssertEqual(row.triggerPill.toolTip, ":plain")

        // Empty trigger hides the badge
        let noTrigger = SnippetModel(title: "No Trigger", triggerKeyword: "", replacementText: "Body")
        row.configure(with: noTrigger, effectiveTrigger: "", effectiveAliases: [":ignored"], usageCount: 0, isCompact: false)
        XCTAssertTrue(row.aliasBadge.isHidden)
    }
}
