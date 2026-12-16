import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class ModalSheetScalingAndFocusTests: XCTestCase {

    private var savedTextScaleOverride: CGFloat?
    private var savedLanguage: AppLanguage = .en
    private var savedGuideDismissed = false

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedTextScaleOverride = DevTypeAccessibility.textScaleOverride
        savedLanguage = LocalizationManager.shared.language
        savedGuideDismissed = SnippetEditorGuideView.isDismissed
        SnippetEditorGuideView.isDismissed = true
        LocalizationManager.shared.language = .en
        DevTypeAccessibility.textScaleOverride = nil
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
    }

    override func tearDown() {
        TestExpansionLab.dismiss()
        BulkTagEditSheet.dismiss()
        BulkTriggerEditSheet.dismiss()
        BulkTagEditSheet.dismiss()
        SnippetImportPreviewSheet.dismiss()
        SnippetEditorSheet.dismiss()
        DevTypeAlert.presenterOverride = nil
        AIPreviewPanel.close()
        AIActionPanel.close()
        WindowContentSizeLock.visibleFrameOverride = nil
        DevTypeAccessibility.textScaleOverride = savedTextScaleOverride
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: savedTextScaleOverride ?? 1.0))
        LocalizationManager.shared.language = savedLanguage
        SnippetEditorGuideView.isDismissed = savedGuideDismissed
        super.tearDown()
    }

    // MARK: - Helpers

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func walkLoop(from start: NSView, limit: Int = 64) -> [NSView] {
        var visited: [NSView] = []
        var current: NSView? = start
        while let view = current, visited.count < limit {
            visited.append(view)
            let next = view.nextKeyView
            if next === start {
                break
            }
            current = next
        }
        return visited
    }

    private func assertClosedLoop(
        _ views: [NSView],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertFalse(views.isEmpty, "Key-view loop must not be empty", file: file, line: line)
        for index in views.indices {
            let next = views[(index + 1) % views.count]
            XCTAssertTrue(
                views[index].nextKeyView === next,
                "Expected \(Swift.type(of: views[index])).nextKeyView to point to \(Swift.type(of: next))",
                file: file,
                line: line
            )
        }
    }

    private func assertSingleAccessibleRow(
        _ row: NSView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(row.isAccessibilityElement(), "Row must be an accessibility element", file: file, line: line)
        XCTAssertEqual(row.accessibilityRole(), .row, "Row must expose .row accessibility role", file: file, line: line)
        XCTAssertFalse((row.accessibilityLabel() ?? "").isEmpty, "Row must expose a non-empty label", file: file, line: line)
        let allowedInteractiveIDs = Set(
            ((row.accessibilityChildren() as? [NSView]) ?? []).map(ObjectIdentifier.init)
        )
        for child in descendants(of: row).dropFirst() {
            if allowedInteractiveIDs.contains(ObjectIdentifier(child)) {
                XCTAssertTrue(
                    child.isAccessibilityElement(),
                    "Interactive child \(Swift.type(of: child)) listed in accessibilityChildren must remain an accessibility element",
                    file: file,
                    line: line
                )
                continue
            }
            XCTAssertFalse(
                child.isAccessibilityElement(),
                "Row descendant \(Swift.type(of: child)) must be hidden from accessibility",
                file: file,
                line: line
            )
        }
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
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }

    private func applyTextScale(_ scale: CGFloat) {
        DevTypeAccessibility.textScaleOverride = scale
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: scale))
    }

    private func makeImportPreviewSet(
        yaml: String,
        existingGroups: [SnippetGroup] = [],
        existingSnippetsInImportedGroup: [SnippetModel] = []
    ) throws -> SnippetStore.ImportPreviewSet {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeSheetTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("import.yml")
        try yaml.write(to: fileURL, atomically: true, encoding: .utf8)
        let plan = try SnippetImporter.prepareImport(from: fileURL)
        var groups = existingGroups
        if !existingSnippetsInImportedGroup.isEmpty, let importedName = plan.groups.first?.name {
            // A trigger only collides inside the same group (SnippetStore.previewImport), and the
            // imported group is named after the temp file, so the existing side must use that name.
            groups.append(SnippetGroup(name: importedName, snippets: existingSnippetsInImportedGroup))
        }
        return SnippetStore.previewImportAllModes(plan, against: groups)
    }

    // MARK: - 1. CapsuleButton.symbol

    func testCapsuleButtonMutableSymbolRebuildsIconAndIntrinsicSize() {
        let button = CapsuleButton(title: "Approve Command", symbol: "touchid", style: .primary)
        XCTAssertEqual(button.symbol, "touchid")
        let widthWithSymbol = button.intrinsicContentSize.width

        button.symbol = nil
        XCTAssertNil(button.symbol)
        let widthWithoutSymbol = button.intrinsicContentSize.width
        XCTAssertLessThan(
            widthWithoutSymbol,
            widthWithSymbol - 10,
            "Clearing CapsuleButton.symbol must reclaim horizontal icon width"
        )

        button.symbol = "checkmark.shield"
        XCTAssertEqual(button.symbol, "checkmark.shield")
        XCTAssertEqual(button.intrinsicContentSize.width, widthWithSymbol, accuracy: 0.5)
    }

    // MARK: - 2. SnippetEditorSheet Script Trust Card

    func testScriptTrustCardScalesAt15xClearsSymbolOnRevokeDisablesDuringApprovalAndAnnounces() throws {
        applyTextScale(1.5)

        var announcements: [String] = []
        var pendingCompletion: ((Result<String, ScriptApprovalError>) -> Void)?
        let group = SnippetGroup(name: "General")
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        defer { panel.close() }

        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: .shared,
            announcement: { announcements.append($0) },
            // The approval handler is injected at construction; it cannot be reassigned later.
            scriptApprovalHandler: { _, content, _, completion in
                pendingCompletion = { result in
                    completion(result)
                }
                _ = content
            },
            persist: { _, _ in .refused(.failed("test host")) },
            onDismiss: {}
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight))

        controller.replacementView.string = "%shell:echo hello-from-script-trust-card%"
        controller.refreshScriptTrustState()
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()

        let trustCard = try XCTUnwrap(controller.scriptTrustCard)
        let commandLabel = try XCTUnwrap(controller.scriptTrustCommandLabel)
        let actionButton = try XCTUnwrap(controller.scriptTrustActionButton)
        let cancelButton = try XCTUnwrap(controller.cancelButton)
        let saveButton = try XCTUnwrap(controller.saveButton)
        let rootBounds = try XCTUnwrap(panel.contentView).bounds

        XCTAssertFalse(trustCard.isHidden)
        XCTAssertEqual(controller.scriptTrustHeightConstraint?.isActive, false)
        XCTAssertGreaterThan(
            trustCard.bounds.height,
            84,
            "At 1.5x Dynamic Type the script trust card must grow beyond the old 84pt fixed cap"
        )
        XCTAssertGreaterThanOrEqual(commandLabel.frame.minY, 0)
        XCTAssertLessThanOrEqual(commandLabel.frame.maxY, trustCard.bounds.height + 0.5)
        XCTAssertTrue(rootBounds.contains(cancelButton.frame))
        XCTAssertTrue(rootBounds.contains(saveButton.frame))

        // In-flight biometric approval disables the button and removes it from the key-view loop.
        controller.scriptTrustActionTapped()
        XCTAssertTrue(controller.isApprovingScript)
        XCTAssertFalse(actionButton.isEnabled)
        let inFlightLoop = walkLoop(from: controller.titleField)
        XCTAssertFalse(inFlightLoop.contains(where: { $0 === actionButton }))

        // Completing approval switches to Revoke with no symbol, re-enables button, and announces.
        let hash = try XCTUnwrap(ScriptMacroExtractor.contentHash(for: controller.replacementView.string))
        pendingCompletion?(.success(hash))
        XCTAssertFalse(controller.isApprovingScript)
        XCTAssertTrue(actionButton.isEnabled)
        XCTAssertNil(actionButton.symbol, "Revoke button must clear the Touch ID symbol")
        XCTAssertEqual(actionButton.title, LocalizationManager.shared.s("editor.script.revoke"))
        XCTAssertEqual(announcements.last, LocalizationManager.shared.s("editor.script.trust.approved.title"))

        // Tapping again revokes approval, restores the approve symbol, and announces.
        controller.scriptTrustActionTapped()
        XCTAssertNotNil(actionButton.symbol, "Approve button must restore its symbol after revocation")
        XCTAssertEqual(actionButton.title, LocalizationManager.shared.s("editor.script.approve"))
        XCTAssertEqual(announcements.last, LocalizationManager.shared.s("editor.script.trust.unapproved.title"))
    }

    // MARK: - 3. SnippetImportPreviewSheet Scaling, Zero-Item Gating, Focus, and AX

    func testImportPreviewSheetZeroItemGatingFocusAndAccessibleRows() throws {
        let existing = SnippetModel(title: "Greeting", triggerKeyword: ":hi", replacementText: "Existing Hi")
        let yaml = """
        matches:
          - trigger: ":hi"
            replace: "Incoming Hi"
          - trigger: ""
            replace: "Missing trigger diagnostic"
        """
        let previewSet = try makeImportPreviewSet(yaml: yaml, existingSnippetsInImportedGroup: [existing])
        XCTAssertEqual(previewSet.preview(for: .skipConflicts).newCount, 0, "the fixture must collide")

        var confirmedModes: [SnippetStore.ImportMode] = []
        SnippetImportPreviewSheet.present(
            from: nil,
            previewSet: previewSet,
            onConfirm: { confirmedModes.append($0) }
        )

        let window = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? ModalSheetWindow }.first { $0.contentViewController is SnippetImportPreviewSheet }
        )
        let sheet = try XCTUnwrap(window.contentViewController as? SnippetImportPreviewSheet)

        // Initial focus lands on the active mode card, not the highlightless table.
        let initialResponder = try XCTUnwrap(window.firstResponder as? NSView)
        XCTAssertEqual(initialResponder.accessibilityRole(), .radioButton)
        XCTAssertTrue(window.initialFirstResponder === initialResponder)

        // Skip-conflicts mode has 0 new items -> confirm disabled & Return blocked.
        sheet.selectMode(.skipConflicts)
        XCTAssertFalse(sheet.canConfirmActiveMode)
        let buttons = descendants(of: sheet.view).compactMap { $0 as? CapsuleButton }
        let confirmButton = try XCTUnwrap(
            buttons.first(where: { $0.action == NSSelectorFromString("confirmTapped") })
        )
        XCTAssertFalse(confirmButton.isEnabled)

        sheet.confirmFromKeyboard()
        XCTAssertTrue(confirmedModes.isEmpty, "Zero-item mode must block keyboard confirmation")
        let returnEvent = try keyEvent(keyCode: 36, characters: "\r")
        _ = window.performKeyEquivalent(with: returnEvent)
        XCTAssertTrue(confirmedModes.isEmpty, "Return key must not confirm when mode imports zero items")

        // Accessible rows: both importable and diagnostic rows collapse child views.
        let table = try XCTUnwrap(descendants(of: sheet.view).compactMap { $0 as? NSTableView }.first)
        let importRow = try XCTUnwrap(sheet.tableView(table, viewFor: nil, row: 0))
        assertSingleAccessibleRow(importRow)

        let tabControl = try XCTUnwrap(descendants(of: sheet.view).compactMap { $0 as? NSSegmentedControl }.first)
        tabControl.selectedSegment = SnippetImportPreviewSheet.ActiveTab.diagnostics.rawValue
        _ = tabControl.sendAction(tabControl.action, to: tabControl.target)
        if sheet.numberOfRows(in: table) > 0 {
            let diagnosticRow = try XCTUnwrap(sheet.tableView(table, viewFor: nil, row: 0))
            assertSingleAccessibleRow(diagnosticRow)
        }
    }

    func testImportPreviewSheetBarsAndFilterChipsFitAt15xWithoutOverlap() throws {
        applyTextScale(1.5)
        let yaml = """
        matches:
          - trigger: ":hi"
            replace: "Hello"
          - trigger: ""
            replace: "Skipped diagnostic"
        """
        let previewSet = try makeImportPreviewSet(yaml: yaml)
        SnippetImportPreviewSheet.present(from: nil, previewSet: previewSet, onConfirm: { _ in })

        let window = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? ModalSheetWindow }.first { $0.contentViewController is SnippetImportPreviewSheet }
        )
        let sheet = try XCTUnwrap(window.contentViewController as? SnippetImportPreviewSheet)
        let tabControl = try XCTUnwrap(descendants(of: sheet.view).compactMap { $0 as? NSSegmentedControl }.first)
        tabControl.selectedSegment = SnippetImportPreviewSheet.ActiveTab.diagnostics.rawValue
        _ = tabControl.sendAction(tabControl.action, to: tabControl.target)
        window.contentView?.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()

        let buttons = descendants(of: sheet.view).compactMap { $0 as? CapsuleButton }
        let exportButton = try XCTUnwrap(
            buttons.first(where: { $0.action == NSSelectorFromString("exportReportTapped") })
        )
        let cancelButton = try XCTUnwrap(
            buttons.first(where: { $0.action == NSSelectorFromString("cancelTapped") })
        )
        let footerBar = try XCTUnwrap(exportButton.superview)
        XCTAssertGreaterThanOrEqual(
            footerBar.bounds.height,
            exportButton.intrinsicContentSize.height + 16,
            "footerBar must expand to fit 1.5x CapsuleButtons with padding"
        )
        let exportRectInFooter = exportButton.convert(exportButton.bounds, to: footerBar)
        let cancelRectInFooter = cancelButton.convert(cancelButton.bounds, to: footerBar)
        XCTAssertLessThanOrEqual(
            exportRectInFooter.maxX + 11.5,
            cancelRectInFooter.minX,
            "exportButton and actionButtonsRow must keep a horizontal gap at 1.5x"
        )

        let filterChips = descendants(of: sheet.view).compactMap { $0 as? ThemedButton }
        XCTAssertFalse(filterChips.isEmpty)
        for chip in filterChips {
            XCTAssertGreaterThanOrEqual(chip.bounds.height, 24)
        }
    }

    // MARK: - 4. BulkTriggerEditSheet Focus Loop, Scaling, Scroll Container, and AX

    func testBulkTriggerEditSheetKeyViewLoopScalingAndAccessibleRows() throws {
        let snippets = [
            SnippetModel(title: "Work Signature", triggerKeyword: "sig", replacementText: "Best"),
            SnippetModel(title: "No Trigger", triggerKeyword: "", replacementText: "Plain")
        ]

        BulkTriggerEditSheet.present(from: nil, snippets: snippets) { _ in }
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? BulkTriggerEditKeyablePanel }.first
        )
        let contentView = try XCTUnwrap(panel.contentView)
        let prefixField = try XCTUnwrap(
            descendants(of: contentView).compactMap { $0 as? GlassTextField }.first {
                $0.accessibilityLabel() == LocalizationManager.shared.s("manager.bulk.prefixSuffix.ax.prefix")
            }
        )
        let controller = try XCTUnwrap(prefixField.delegate as? BulkTriggerEditController)

        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)
        XCTAssertTrue(panel.initialFirstResponder === controller.prefixField)

        // With empty prefix/suffix, applyButton is disabled and skipped in the closed loop.
        let initialLoop = walkLoop(from: controller.prefixField)
        assertClosedLoop(initialLoop)
        XCTAssertEqual(initialLoop.count, 5)
        XCTAssertTrue(initialLoop[0] === controller.prefixField)
        XCTAssertTrue(initialLoop[1] === controller.suffixField)
        XCTAssertTrue(initialLoop[2] === controller.skipEmptyCheckbox)
        XCTAssertTrue(initialLoop[3] === controller.previewTableView)
        XCTAssertTrue(initialLoop[4] === controller.cancelButton)

        // Entering a prefix enables applyButton and inserts it into the closed loop.
        controller.prefixField.stringValue = ":"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.prefixField))
        let enabledLoop = walkLoop(from: controller.prefixField)
        assertClosedLoop(enabledLoop)
        XCTAssertEqual(enabledLoop.count, 6)
        XCTAssertTrue(enabledLoop[3] === controller.previewTableView)
        XCTAssertTrue(enabledLoop[5] === controller.applyButton)

        // Accessible preview rows collapse child views.
        let previewRow = try XCTUnwrap(controller.tableView(controller.previewTableView, viewFor: nil, row: 0))
        assertSingleAccessibleRow(previewRow)

        // 1.5x Dynamic Type scales skipEmptyCheckbox and engages ThemedSheetScrollContainer when clamped.
        let baseCheckboxFontSize = controller.skipEmptyCheckbox.font?.pointSize ?? 0
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_280, height: 500)
        applyTextScale(1.5)
        contentView.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()

        let scaledCheckboxFontSize = controller.skipEmptyCheckbox.font?.pointSize ?? 0
        XCTAssertGreaterThan(scaledCheckboxFontSize, baseCheckboxFontSize)

        let scrollContainer = try XCTUnwrap(
            descendants(of: contentView).compactMap { $0 as? ThemedSheetScrollContainer }.first
        )
        XCTAssertTrue(scrollContainer.isClamped)
    }

    // MARK: - 5. TestExpansionLab Single-Instance, Escape, Scaling, VoiceOver, Localization

    func testExpansionLabSingleInstanceEscapeKeyLoopScalingAndVoiceOver() throws {
        applyTextScale(1.5)
        var announcements: [String] = []
        let snippet = SnippetModel(title: "Lab", triggerKeyword: ";lab", replacementText: "Hello Lab")
        let prepared = MacroExpansionResult(
            text: "Hello Lab",
            cursorOffset: nil,
            trailingKeys: [],
            fillFields: [],
            needsFillIn: false
        )

        let firstSession = TestExpansionLabSession(
            snippet: snippet,
            prepared: prepared,
            plan: .axPlusHID,
            planLabel: LocalizationManager.shared.s("lab.plan.axhid"),
            announcement: { announcements.append($0) }
        )
        let secondSession = TestExpansionLabSession(
            snippet: snippet,
            prepared: prepared,
            plan: .axPlusHID,
            planLabel: LocalizationManager.shared.s("lab.plan.axhid")
        )

        XCTAssertTrue(TestExpansionLab.presentSession(firstSession, from: nil, autoInject: false))
        XCTAssertTrue(TestExpansionLab.isOpen)
        XCTAssertFalse(
            TestExpansionLab.presentSession(secondSession, from: nil, autoInject: false),
            "Calling presentSession while a lab session is active must not open a second window"
        )

        let window = try XCTUnwrap(firstSession.window)
        let textView = try XCTUnwrap(firstSession.textView)
        let closeButton = try XCTUnwrap(firstSession.closeButton)
        window.contentView?.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()

        // Key-view loop links textView <-> closeButton.
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === textView)
        let loop = walkLoop(from: textView)
        assertClosedLoop(loop)
        XCTAssertEqual(loop.count, 2)
        XCTAssertTrue(loop[0] === textView)
        XCTAssertTrue(loop[1] === closeButton)

        // Audit rows expand beyond 20pt at 1.5x and expose single accessible rows.
        XCTAssertEqual(firstSession.auditRows.count, 6)
        for row in firstSession.auditRows {
            XCTAssertGreaterThan(
                row.bounds.height,
                20,
                "Audit rows must expand beyond 20pt at 1.5x Dynamic Type"
            )
            assertSingleAccessibleRow(row)
        }

        // evaluateResult announces both mismatch and pass via VoiceOver.
        textView.string = "Wrong text"
        firstSession.evaluateResult(outcome: .failedSilent)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertTrue(announcements[0].contains(LocalizationManager.shared.s("lab.outcome.failed")))

        textView.string = "Hello Lab"
        firstSession.evaluateResult(outcome: .succeeded)
        XCTAssertEqual(announcements.count, 2)
        XCTAssertTrue(announcements[1].contains(LocalizationManager.shared.s("lab.outcome.succeeded")))

        // Pressing Escape while FormMultilineTextView has focus dismisses the lab.
        XCTAssertTrue(window.makeFirstResponder(textView))
        let escapeEvent = try keyEvent(keyCode: 53, characters: "\u{1b}")
        XCTAssertTrue(window.performKeyEquivalent(with: escapeEvent))
        XCTAssertFalse(TestExpansionLab.isOpen)
    }

    func testExpansionLabFillInRefusalMessageIsLocalizedAcrossEnglishJapaneseAndKorean() {
        var values: [AppLanguage: String] = [:]
        for language in [AppLanguage.en, .ja, .ko] {
            LocalizationManager.shared.language = language
            let localized = LocalizationManager.shared.s("lab.refused.fillIn")
            XCTAssertFalse(localized.isEmpty)
            XCTAssertNotEqual(localized, "lab.refused.fillIn")
            values[language] = localized
        }
        XCTAssertNotEqual(values[.en], values[.ja])
        XCTAssertNotEqual(values[.en], values[.ko])
        XCTAssertNotEqual(values[.ja], values[.ko])
    }

    // MARK: - 6. FormModalSheetScaffold & BulkTagEditSheet

    func testFormModalSheetScaffoldAndBulkTagEditSheetKeyLoopDirtyCancelAndScaling() throws {
        var alertCount = 0
        var pendingHandler: ((Int) -> Void)?
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            alertCount += 1
            pendingHandler = handler
        }

        let snippets = [
            SnippetModel(
                title: "Alpha",
                triggerKeyword: ";a",
                replacementText: "alpha",
                tags: ["work", "release", "engineering", "documentation", "automation", "quarterly"]
            ),
            SnippetModel(
                title: "Beta",
                triggerKeyword: ";b",
                replacementText: "beta",
                tags: ["ops", "oncall", "triage", "customer-support", "follow-up"]
            )
        ]

        // 1. Clean dismissal closes immediately without a discard confirmation prompt.
        var completions: [BulkTagEditOptions?] = []
        BulkTagEditSheet.present(from: nil, snippets: snippets) { completions.append($0) }
        XCTAssertTrue(BulkTagEditSheet.isOpen)

        let cleanPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? BulkTagEditKeyablePanel }.first { $0.isVisible }
        )
        XCTAssertTrue(cleanPanel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 0)
        XCTAssertFalse(BulkTagEditSheet.isOpen)
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(completions[0])

        // 2. Present again to inspect FormModalSheetScaffold chrome, key loop, 1.5x layout, and dirty cancel.
        BulkTagEditSheet.present(from: nil, snippets: snippets) { completions.append($0) }
        XCTAssertTrue(BulkTagEditSheet.isOpen)

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? BulkTagEditKeyablePanel }.first { $0.isVisible }
        )
        let contentView = try XCTUnwrap(panel.contentView)
        let addField = try XCTUnwrap(
            descendants(of: contentView).compactMap { $0 as? NSTextField }.first {
                $0.accessibilityLabel() == LocalizationManager.shared.s("manager.bulk.tags.ax.add")
            }
        )
        let controller = try XCTUnwrap(addField.delegate as? BulkTagEditController)
        let scaffold = try XCTUnwrap(controller.scaffold)

        // Key equivalents and pinned footer structure.
        XCTAssertEqual(controller.cancelButton.keyEquivalent, "\u{1b}")
        XCTAssertEqual(controller.applyButton.keyEquivalent, "\r")
        XCTAssertTrue(controller.summaryLabel.isDescendant(of: scaffold.footerView))
        XCTAssertTrue(controller.cancelButton.isDescendant(of: scaffold.footerView))
        XCTAssertTrue(controller.applyButton.isDescendant(of: scaffold.footerView))
        XCTAssertTrue(controller.existingTagsLabel.isDescendant(of: scaffold.bodyView))

        // Initial key-view loop excludes disabled applyButton.
        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)
        XCTAssertTrue(panel.initialFirstResponder === controller.addTagsField)
        XCTAssertFalse(controller.applyButton.isEnabled)
        XCTAssertFalse(controller.hasUnsavedChanges)

        let initialLoop = walkLoop(from: controller.addTagsField)
        assertClosedLoop(initialLoop)
        XCTAssertEqual(initialLoop.count, 3)
        XCTAssertTrue(initialLoop[0] === controller.addTagsField)
        XCTAssertTrue(initialLoop[1] === controller.removeTagsField)
        XCTAssertTrue(initialLoop[2] === controller.cancelButton)
        XCTAssertNil(controller.applyButton.nextKeyView)

        // Entering non-empty tag input marks the controller dirty, enables applyButton, and adds it to the loop.
        controller.addTagsField.stringValue = "urgent"
        controller.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: controller.addTagsField)
        )
        XCTAssertTrue(controller.hasUnsavedChanges)
        XCTAssertTrue(controller.applyButton.isEnabled)

        let enabledLoop = walkLoop(from: controller.addTagsField)
        assertClosedLoop(enabledLoop)
        XCTAssertEqual(enabledLoop.count, 4)
        XCTAssertTrue(enabledLoop[3] === controller.applyButton)

        // 1.5x Dynamic Type engages ThemedSheetScrollContainer with zero overlap between body and pinned footer.
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_280, height: 320)
        applyTextScale(1.5)
        contentView.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()

        let scrollContainer = try XCTUnwrap(
            descendants(of: contentView).compactMap { $0 as? ThemedSheetScrollContainer }.first
        )
        XCTAssertTrue(scrollContainer.isClamped)
        let scrollFrame = scrollContainer.scrollView.convert(scrollContainer.scrollView.bounds, to: contentView)
        let footerFrame = scaffold.footerView.convert(scaffold.footerView.bounds, to: contentView)
        let summaryFrame = controller.summaryLabel.convert(controller.summaryLabel.bounds, to: contentView)
        XCTAssertFalse(
            scrollFrame.intersects(footerFrame),
            "Scrollable body viewport must stay disjoint from the pinned footer at 1.5x Dynamic Type"
        )
        XCTAssertTrue(
            footerFrame.contains(summaryFrame),
            "summaryLabel must remain inside the pinned footer"
        )

        // Dirty cancel prompts before discarding; Keep Editing preserves input, Discard closes and calls completion(nil).
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 1)
        XCTAssertTrue(BulkTagEditSheet.isOpen)
        XCTAssertEqual(completions.count, 1)

        pendingHandler?(1)
        XCTAssertTrue(BulkTagEditSheet.isOpen)
        XCTAssertEqual(controller.addTagsField.stringValue, "urgent")
        XCTAssertEqual(completions.count, 1)

        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 2)
        pendingHandler?(0)
        XCTAssertFalse(BulkTagEditSheet.isOpen)
        XCTAssertEqual(completions.count, 2)
        XCTAssertNil(completions[1])
    }

    // MARK: - 7. Floating panel titles and bulk edit coalesced VoiceOver announcements

    func testFloatingPanelsExposeLocalizedWindowAndAccessibilityTitles() throws {
        let loc = LocalizationManager.shared
        let snippet = SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello")
        let group = SnippetGroup(name: SnippetDocument.defaultGroupName, snippets: [snippet])

        // SnippetEditorSheet — add mode
        SnippetEditorSheet.present(
            from: nil,
            existing: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc
        ) { _, _ in .refused(.failed("test host never persists")) }
        let addEditorPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? EditorKeyablePanel }.first
        )
        let addTitle = loc.s("editor.add")
        XCTAssertEqual(addEditorPanel.title, addTitle)
        XCTAssertEqual(addEditorPanel.accessibilityTitle(), addTitle)
        XCTAssertEqual(addEditorPanel.accessibilityLabel(), addTitle)
        SnippetEditorSheet.dismiss()

        // SnippetEditorSheet — edit mode
        SnippetEditorSheet.present(
            from: nil,
            existing: snippet,
            groups: [group],
            currentGroupID: group.id,
            loc: loc
        ) { _, _ in .refused(.failed("test host never persists")) }
        // The add-mode panel closed above can still be alive in NSApp.windows (closed, not yet
        // deallocated), so pick the panel the presenter has on screen.
        let editEditorPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? EditorKeyablePanel }.first { $0.isVisible }
        )
        let editTitle = loc.s("editor.edit")
        XCTAssertEqual(editEditorPanel.title, editTitle)
        XCTAssertEqual(editEditorPanel.accessibilityTitle(), editTitle)
        XCTAssertEqual(editEditorPanel.accessibilityLabel(), editTitle)
        SnippetEditorSheet.dismiss()

        // BulkTriggerEditSheet
        BulkTriggerEditSheet.present(from: nil, snippets: [snippet], loc: loc) { _ in }
        let bulkTriggerPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? BulkTriggerEditKeyablePanel }.first
        )
        let bulkTriggerTitle = loc.s("manager.bulk.prefixSuffix.title")
        XCTAssertEqual(bulkTriggerPanel.title, bulkTriggerTitle)
        XCTAssertEqual(bulkTriggerPanel.accessibilityTitle(), bulkTriggerTitle)
        XCTAssertEqual(bulkTriggerPanel.accessibilityLabel(), bulkTriggerTitle)
        BulkTriggerEditSheet.dismiss()

        // BulkTagEditSheet
        BulkTagEditSheet.present(from: nil, snippets: [snippet], loc: loc) { _ in }
        let bulkTagPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? BulkTagEditKeyablePanel }.first
        )
        let bulkTagTitle = loc.s("manager.bulk.tags.title")
        XCTAssertEqual(bulkTagPanel.title, bulkTagTitle)
        XCTAssertEqual(bulkTagPanel.accessibilityTitle(), bulkTagTitle)
        XCTAssertEqual(bulkTagPanel.accessibilityLabel(), bulkTagTitle)
        BulkTagEditSheet.dismiss()

        // AIActionPanel
        AIActionPanel.present(
            input: "Selected text",
            source: .live,
            loc: loc,
            modelUnavailable: .appleIntelligenceNotEnabled,
            onPick: { _, _ in }
        )
        let actionPanel = try XCTUnwrap(
            NSApp.windows
                .compactMap { $0 as? FormKeyablePanel }
                .first { $0.isVisible && $0.keyboardPolicy == .aiActionPalette }
        )
        let actionTitle = loc.s("ai.palette.title")
        XCTAssertEqual(actionPanel.title, actionTitle)
        XCTAssertEqual(actionPanel.accessibilityTitle(), actionTitle)
        XCTAssertEqual(actionPanel.accessibilityLabel(), actionTitle)
        AIActionPanel.close()

        // AIPreviewPanel — initial kind and updated kind via kindPopup
        AIPreviewPanel.present(
            input: "Original input text",
            kind: .rewrite,
            sourceApp: nil,
            modelAvailable: true,
            loc: loc,
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, _, _, _ in
                AITransformDiscardHandle.unattached()
            }
        )
        let previewPanel = try XCTUnwrap(
            NSApp.windows
                .compactMap { $0 as? FormKeyablePanel }
                .first { $0.isVisible && $0.keyboardPolicy == .aiPreview }
        )
        let rewriteTitle = loc.s(AITransformKind.rewrite.localizationKey)
        XCTAssertEqual(previewPanel.title, rewriteTitle)
        XCTAssertEqual(previewPanel.accessibilityTitle(), rewriteTitle)
        XCTAssertEqual(previewPanel.accessibilityLabel(), rewriteTitle)

        let previewContent = try XCTUnwrap(previewPanel.contentView)
        let kindPopup = try XCTUnwrap(
            descendants(of: previewContent)
                .compactMap { $0 as? NSPopUpButton }
                .first { $0.accessibilityLabel() == loc.s("ai.preview.kind") }
        )
        let proofreadIndex = try XCTUnwrap(
            kindPopup.itemArray.firstIndex {
                ($0.representedObject as? String) == AITransformKind.proofread.rawValue
            }
        )
        kindPopup.selectItem(at: proofreadIndex)
        let kindAction = try XCTUnwrap(kindPopup.action)
        XCTAssertTrue(NSApp.sendAction(kindAction, to: kindPopup.target, from: kindPopup))

        let proofreadTitle = loc.s(AITransformKind.proofread.localizationKey)
        XCTAssertEqual(previewPanel.title, proofreadTitle)
        XCTAssertEqual(previewPanel.accessibilityTitle(), proofreadTitle)
        XCTAssertEqual(previewPanel.accessibilityLabel(), proofreadTitle)
        AIPreviewPanel.close()
    }

    func testBulkEditControllersPostCoalescedPreviewAnnouncementsAndCancelOnReset() {
        let loc = LocalizationManager.shared
        let snippets = [
            SnippetModel(title: "Work Signature", triggerKeyword: "sig", replacementText: "Best", tags: ["work"]),
            SnippetModel(title: "No Trigger", triggerKeyword: "", replacementText: "Plain", tags: [])
        ]

        // BulkTriggerEditController
        var triggerAnnouncements: [String] = []
        var triggerPendingBlock: (() -> Void)?
        var triggerCancelledCount = 0
        let triggerCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, _, _ in triggerAnnouncements.append(message) },
            schedule: { _, block in
                triggerPendingBlock = block
                return {
                    triggerCancelledCount += 1
                    triggerPendingBlock = nil
                }
            }
        )
        let triggerController = BulkTriggerEditController(
            snippets: snippets,
            loc: loc,
            announcementCoordinator: triggerCoordinator,
            onFinish: { _ in }
        )
        _ = triggerController.view
        XCTAssertNil(triggerPendingBlock, "Initial loadView must not schedule a coalesced announcement")
        XCTAssertTrue(triggerAnnouncements.isEmpty)

        triggerController.prefixField.stringValue = ":"
        triggerController.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: triggerController.prefixField)
        )
        XCTAssertNotNil(triggerPendingBlock)
        triggerPendingBlock?()
        XCTAssertEqual(triggerAnnouncements, [triggerController.previewSummaryLabel.stringValue])

        triggerController.suffixField.stringValue = "!"
        triggerController.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: triggerController.suffixField)
        )
        triggerController.announcementCoordinator.reset()
        XCTAssertGreaterThanOrEqual(triggerCancelledCount, 1)
        XCTAssertNil(triggerPendingBlock)

        // BulkTagEditController
        var tagAnnouncements: [String] = []
        var tagPendingBlock: (() -> Void)?
        var tagCancelledCount = 0
        let tagCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, _, _ in tagAnnouncements.append(message) },
            schedule: { _, block in
                tagPendingBlock = block
                return {
                    tagCancelledCount += 1
                    tagPendingBlock = nil
                }
            }
        )
        let tagController = BulkTagEditController(
            snippets: snippets,
            loc: loc,
            announcementCoordinator: tagCoordinator,
            onFinish: { _ in }
        )
        _ = tagController.view
        XCTAssertNil(tagPendingBlock, "Initial loadView must not schedule a coalesced announcement")
        XCTAssertTrue(tagAnnouncements.isEmpty)

        tagController.addTagsField.stringValue = "urgent"
        tagController.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: tagController.addTagsField)
        )
        XCTAssertNotNil(tagPendingBlock)
        tagPendingBlock?()
        XCTAssertEqual(tagAnnouncements, [tagController.summaryLabel.stringValue])

        tagController.removeTagsField.stringValue = "work"
        tagController.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: tagController.removeTagsField)
        )
        tagController.announcementCoordinator.reset()
        XCTAssertGreaterThanOrEqual(tagCancelledCount, 1)
        XCTAssertNil(tagPendingBlock)
    }
}
