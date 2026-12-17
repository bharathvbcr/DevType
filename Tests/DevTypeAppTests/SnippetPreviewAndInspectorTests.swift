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

        var rtfd = SnippetModel(title: "Rich Doc", triggerKeyword: ":rtfd", replacementText: "Styled body")
        rtfd.isPlainText = false
        rtfd.contentFormat = .rtfd
        rtfd.rtfdPath = "sample.rtfd"
        XCTAssertEqual(SnippetInspectorPolicy.editability(for: rtfd), .readOnly(.richText))
        XCTAssertEqual(SnippetInspectorReadOnlyReason.richText.localizationKey, "inspector.readonly.richText")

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

    // MARK: - 4. Adaptive Popover Inspector Below 940pt

    func testInspectorPresentationPolicyCoversHiddenDockedAndPopoverModes() {
        XCTAssertEqual(
            SnippetInspectorLayoutPolicy.presentationMode(userWantsVisible: false, windowWidth: 1080),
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
            SnippetInspectorLayoutPolicy.presentationMode(userWantsVisible: true, windowWidth: 1080),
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
        let (window, controller) = makeHostedManager(store: store, width: 1080, initiallyVisible: true)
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
        window.setContentSize(NSSize(width: 1080, height: 600))
        controller.view.frame = NSRect(x: 0, y: 0, width: 1080, height: 600)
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

    func testInspectorDisplaysInheritedGroupAffixesLiveAndValidatesComposedLength() throws {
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
        window.setContentSize(NSSize(width: 1080, height: 600))
        controller.view.frame = NSRect(x: 0, y: 0, width: 1080, height: 600)
        controller.view.layoutSubtreeIfNeeded()
        controller.updateInspectorLayoutForCurrentWidth()
        XCTAssertTrue(controller.isInspectorDocked)
        XCTAssertFalse(controller.inspectorCard.isHidden)
    }

    func testDiscardConfirmationAlreadyShowingDeclinesInsteadOfDroppingTheContinuation() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body")
        let store = try makeStore(snippets: [first])
        let (window, controller) = makeHostedManager(store: store, width: 1080, initiallyVisible: true)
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

    func testRTFDInspectorRendersReadOnlyRichPreviewAndRestoresPlainTextOnSwitch() throws {
        let rtfdDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeInspectorRTFD-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rtfdDirectory, withIntermediateDirectories: true)
        tempDirectories.append(rtfdDirectory)

        let richTextStore = RichTextDocumentStore(directory: rtfdDirectory)
        let richFont = NSFont.boldSystemFont(ofSize: 18)
        let styledDocument = NSAttributedString(
            string: "Bold Greeting",
            attributes: [
                .font: richFont,
                .foregroundColor: NSColor.systemRed
            ]
        )
        let packagePath = try richTextStore.save(attributedString: styledDocument)

        var rtfdSnippet = SnippetModel(
            title: "Styled Note",
            triggerKeyword: ":styled",
            replacementText: "Bold Greeting"
        )
        rtfdSnippet.isPlainText = false
        rtfdSnippet.contentFormat = .rtfd
        rtfdSnippet.rtfdPath = packagePath

        let plainSnippet = SnippetModel(
            title: "Plain Note",
            triggerKeyword: ":plain",
            replacementText: "Plain body text"
        )

        let loc = LocalizationManager.shared
        let inspector = SnippetInspectorPaneController(loc: loc, richTextStore: richTextStore)
        _ = inspector.view
        inspector.display(
            .single(
                SnippetInspectorPaneController.Context(
                    snippet: rtfdSnippet,
                    groupName: "General",
                    groupID: nil
                )
            )
        )

        XCTAssertEqual(inspector.editability, .readOnly(.richText))
        XCTAssertTrue(inspector.isShowingReadOnlyBanner)
        XCTAssertEqual(inspector.readOnlyBannerLabel.stringValue, loc.s("inspector.readonly.richText"))
        XCTAssertFalse(inspector.advancedEditorButton.isHidden)
        XCTAssertFalse(inspector.titleField.isEditable)
        XCTAssertFalse(inspector.triggerField.isEditable)
        XCTAssertFalse(inspector.bodyTextView.isEditable)
        XCTAssertTrue(inspector.saveButton.isHidden)
        XCTAssertTrue(inspector.revertButton.isHidden)
        XCTAssertTrue(inspector.dirtyBadge.isHidden)
        XCTAssertFalse(inspector.hasUnsavedChanges)
        XCTAssertNil(inspector.pendingValidCommit())

        // Rich-text preview renders loaded attributed document and preserves macro preview & speech bar.
        XCTAssertTrue(inspector.bodyTextView.isRichText)
        XCTAssertEqual(inspector.bodyTextView.string, "Bold Greeting")
        let renderedFont = inspector.bodyTextView.attributedString().attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertNotNil(renderedFont)
        XCTAssertTrue(
            renderedFont?.fontDescriptor.symbolicTraits.contains(.bold) == true,
            "RTFD preview should preserve bold styling from the .rtfd package"
        )
        XCTAssertEqual(inspector.macroPreviewText, "Bold Greeting")
        XCTAssertFalse(inspector.speechControlBar.isHidden)

        // Attempting to trigger change delegate on a read-only RTFD snippet cannot produce dirty state.
        inspector.titleField.stringValue = "Tampered Title"
        inspector.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: inspector.titleField)
        )
        inspector.textDidChange(
            Notification(name: NSText.didChangeNotification, object: inspector.bodyTextView)
        )
        XCTAssertFalse(inspector.hasUnsavedChanges)
        XCTAssertNil(inspector.pendingValidCommit())
        XCTAssertTrue(inspector.saveButton.isHidden)
        XCTAssertTrue(inspector.revertButton.isHidden)

        // Switching to a standard plain-text snippet resets isRichText and restores monospaced styling.
        inspector.display(
            .single(
                SnippetInspectorPaneController.Context(
                    snippet: plainSnippet,
                    groupName: "General",
                    groupID: nil
                )
            )
        )

        XCTAssertEqual(inspector.editability, .editable)
        XCTAssertFalse(inspector.isShowingReadOnlyBanner)
        XCTAssertTrue(inspector.titleField.isEditable)
        XCTAssertTrue(inspector.triggerField.isEditable)
        XCTAssertTrue(inspector.bodyTextView.isEditable)
        XCTAssertFalse(inspector.bodyTextView.isRichText)
        XCTAssertEqual(inspector.bodyTextView.string, "Plain body text")
        XCTAssertEqual(inspector.bodyTextView.font, DevTypeTheme.mono(.callout))
        let plainRenderedFont = inspector.bodyTextView.attributedString().attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(plainRenderedFont, DevTypeTheme.mono(.callout))
        let plainRenderedColor = inspector.bodyTextView.attributedString().attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(plainRenderedColor, DevTypeTheme.textPrimary)
    }

    func testRTFDInspectorFallsBackToPlainTextAndRefreshesOnPackageMaterialization() throws {
        let rtfdDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeInspectorRTFDMaterialize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rtfdDirectory, withIntermediateDirectories: true)
        tempDirectories.append(rtfdDirectory)

        let richTextStore = RichTextDocumentStore(directory: rtfdDirectory)
        let pendingPath = "pending-\(UUID().uuidString).rtfd"

        var rtfdSnippet = SnippetModel(
            title: "Cloud Rich",
            triggerKeyword: ":cloud",
            replacementText: "Plain fallback while downloading"
        )
        rtfdSnippet.isPlainText = false
        rtfdSnippet.contentFormat = .rtfd
        rtfdSnippet.rtfdPath = pendingPath

        let inspector = SnippetInspectorPaneController(loc: .shared, richTextStore: richTextStore)
        _ = inspector.view
        inspector.display(
            .single(
                SnippetInspectorPaneController.Context(
                    snippet: rtfdSnippet,
                    groupName: "General",
                    groupID: nil
                )
            )
        )

        // Package not yet on disk: inspector stays read-only and shows replacementText fallback.
        XCTAssertEqual(inspector.editability, .readOnly(.richText))
        XCTAssertFalse(inspector.bodyTextView.isEditable)
        XCTAssertFalse(inspector.bodyTextView.isRichText)
        XCTAssertEqual(inspector.bodyTextView.string, "Plain fallback while downloading")
        XCTAssertEqual(inspector.macroPreviewText, "Plain fallback while downloading")

        // Materialize the package at pendingPath and post didMaterializePackageNotification.
        let downloadedDoc = NSAttributedString(
            string: "Materialized Rich Text",
            attributes: [.font: NSFont.boldSystemFont(ofSize: 16)]
        )
        let savedName = try richTextStore.save(attributedString: downloadedDoc)
        let savedURL = rtfdDirectory.appendingPathComponent(savedName, isDirectory: true)
        let targetURL = rtfdDirectory.appendingPathComponent(pendingPath, isDirectory: true)
        try FileManager.default.moveItem(at: savedURL, to: targetURL)

        NotificationCenter.default.post(
            name: RichTextDocumentStore.didMaterializePackageNotification,
            object: richTextStore,
            userInfo: ["path": pendingPath, "url": targetURL]
        )
        spinMainLoop(until: { inspector.bodyTextView.isRichText && inspector.bodyTextView.string == "Materialized Rich Text" })

        XCTAssertTrue(inspector.bodyTextView.isRichText)
        XCTAssertEqual(inspector.bodyTextView.string, "Materialized Rich Text")
        XCTAssertEqual(inspector.macroPreviewText, "Materialized Rich Text")
        XCTAssertFalse(inspector.bodyTextView.isEditable)
        XCTAssertFalse(inspector.hasUnsavedChanges)
    }

    func testAdaptiveInspectorLocalizationKeysExistInAllLanguages() {
        let keys = [
            "inspector.readonly.richText",
            "inspector.save.tooltip",
            "inspector.revert.tooltip",
            "inspector.toggle.docked.tooltip",
            "inspector.toggle.popover.tooltip"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "Missing \(key) in \(language.rawValue)")
            }
        }
    }
}
