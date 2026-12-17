import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class BulkFindReplaceSheetTests: XCTestCase {
    private var savedLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        BulkFindReplaceSheet.dismiss()
        SnippetManagerViewController.libraryOverride = nil
        LocalizationManager.shared.language = savedLanguage
        super.tearDown()
    }

    private func makeStore(groups: [SnippetGroup]) throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BulkFindReplaceSheetTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "BulkFindReplaceSheetTests.\(UUID().uuidString)"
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
        let outcome = store.saveGroups(groups)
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

    // MARK: - BulkFindReplacePlan pure logic

    func testPlanHandlesLiteralCaseSensitivityWholeWordAndEmptyFind() {
        let plainOne = SnippetModel(
            title: "Support Email",
            triggerKeyword: ";sup",
            replacementText: "Contact support@oldcorp.com or OLDCORP.COM for oldcorp.company."
        )
        let markdownOne = SnippetModel(
            title: "Release Notes",
            triggerKeyword: ";rel",
            replacementText: "Visit [Portal](https://oldcorp.com) for updates.",
            isPlainText: false,
            contentFormat: .markdown
        )

        // Empty find keeps Apply disabled.
        let emptyPlan = BulkFindReplacePlan.make(
            snippets: [plainOne, markdownOne],
            findText: "",
            replaceText: "newcorp.com",
            isCaseSensitive: false,
            isWholeWord: false,
            isRegex: false
        )
        XCTAssertFalse(emptyPlan.canApply)
        XCTAssertEqual(emptyPlan.changedCount, 0)
        XCTAssertEqual(emptyPlan.totalMatchCount, 0)
        XCTAssertNil(emptyPlan.regexError)
        XCTAssertTrue(emptyPlan.rows.isEmpty)

        // Case-insensitive literal match hits both plain text and Markdown.
        let insensitivePlan = BulkFindReplacePlan.make(
            snippets: [plainOne, markdownOne],
            findText: "oldcorp.com",
            replaceText: "newcorp.com",
            isCaseSensitive: false,
            isWholeWord: false,
            isRegex: false
        )
        XCTAssertTrue(insensitivePlan.canApply)
        XCTAssertEqual(insensitivePlan.changedCount, 2)
        XCTAssertEqual(insensitivePlan.totalMatchCount, 4)
        XCTAssertEqual(
            insensitivePlan.replacementsByID[plainOne.id],
            "Contact support@newcorp.com or newcorp.com for newcorp.company."
        )
        XCTAssertEqual(
            insensitivePlan.replacementsByID[markdownOne.id],
            "Visit [Portal](https://newcorp.com) for updates."
        )

        // Case-sensitive + whole-word excludes OLDCORP.COM and oldcorp.company.
        let strictPlan = BulkFindReplacePlan.make(
            snippets: [plainOne, markdownOne],
            findText: "oldcorp.com",
            replaceText: "newcorp.com",
            isCaseSensitive: true,
            isWholeWord: true,
            isRegex: false
        )
        XCTAssertTrue(strictPlan.canApply)
        XCTAssertEqual(strictPlan.changedCount, 2)
        XCTAssertEqual(strictPlan.totalMatchCount, 2)
        XCTAssertEqual(
            strictPlan.replacementsByID[plainOne.id],
            "Contact support@newcorp.com or OLDCORP.COM for oldcorp.company."
        )

        // Literal replacement with `$1` treats `$1` literally, not as a regex backreference.
        let literalDollarPlan = BulkFindReplacePlan.make(
            snippets: [markdownOne],
            findText: "oldcorp.com",
            replaceText: "$1-corp.com",
            isCaseSensitive: false,
            isWholeWord: false,
            isRegex: false
        )
        XCTAssertEqual(
            literalDollarPlan.replacementsByID[markdownOne.id],
            "Visit [Portal](https://$1-corp.com) for updates."
        )

        // No-op replacement (find == replace) keeps Apply disabled.
        let noOpPlan = BulkFindReplacePlan.make(
            snippets: [markdownOne],
            findText: "oldcorp.com",
            replaceText: "oldcorp.com",
            isCaseSensitive: true,
            isWholeWord: false,
            isRegex: false
        )
        XCTAssertFalse(noOpPlan.canApply)
        XCTAssertEqual(noOpPlan.changedCount, 0)
    }

    func testPlanHandlesRegexMatchingAndInvalidRegexSyntaxErrors() {
        let ticket = SnippetModel(
            title: "Ticket Link",
            triggerKeyword: ";tkt",
            replacementText: "See https://legacy.example/issues/1234 and https://legacy.example/issues/5678."
        )

        let regexPlan = BulkFindReplacePlan.make(
            snippets: [ticket],
            findText: #"https://legacy\.example/issues/(\d+)"#,
            replaceText: "https://tracker.newcorp.com/browse/ENG-$1",
            isCaseSensitive: false,
            isWholeWord: false,
            isRegex: true
        )
        XCTAssertTrue(regexPlan.canApply)
        XCTAssertNil(regexPlan.regexError)
        XCTAssertEqual(regexPlan.changedCount, 1)
        XCTAssertEqual(regexPlan.totalMatchCount, 2)
        XCTAssertEqual(
            regexPlan.replacementsByID[ticket.id],
            "See https://tracker.newcorp.com/browse/ENG-1234 and https://tracker.newcorp.com/browse/ENG-5678."
        )

        // Invalid regex pattern surfaces error and disables Apply.
        let invalidPlan = BulkFindReplacePlan.make(
            snippets: [ticket],
            findText: "(unclosed[group",
            replaceText: "x",
            isCaseSensitive: false,
            isWholeWord: false,
            isRegex: true
        )
        XCTAssertFalse(invalidPlan.canApply)
        XCTAssertNotNil(invalidPlan.regexError)
        XCTAssertEqual(invalidPlan.changedCount, 0)
        XCTAssertEqual(invalidPlan.totalMatchCount, 0)
        XCTAssertTrue(invalidPlan.replacementsByID.isEmpty)
    }

    func testPlanSkipsRTFDSecretImageAndAITransformSnippets() {
        let plain = SnippetModel(
            title: "Plain",
            triggerKeyword: ";p",
            replacementText: "oldcorp.com"
        )
        let markdown = SnippetModel(
            title: "Markdown",
            triggerKeyword: ";m",
            replacementText: "**oldcorp.com**",
            isPlainText: false,
            contentFormat: .markdown
        )
        let rtfd = SnippetModel(
            title: "Rich Signature",
            triggerKeyword: ";r",
            replacementText: "oldcorp.com fallback",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "signature.rtfd"
        )
        let secret = SnippetModel(
            title: "API Token",
            triggerKeyword: ";s",
            replacementText: "oldcorp.com",
            isSecret: true
        )
        let image = SnippetModel(
            title: "Logo",
            triggerKeyword: ";i",
            replacementText: "oldcorp.com",
            imagePath: "logo.png"
        )
        let ai = SnippetModel(
            title: "Rewrite",
            triggerKeyword: ";a",
            replacementText: "oldcorp.com",
            aiTransform: "fix_grammar"
        )

        let plan = BulkFindReplacePlan.make(
            snippets: [plain, markdown, rtfd, secret, image, ai],
            findText: "oldcorp.com",
            replaceText: "newcorp.com",
            isCaseSensitive: false,
            isWholeWord: false,
            isRegex: false
        )

        XCTAssertTrue(plan.canApply)
        XCTAssertEqual(plan.changedCount, 2)
        XCTAssertEqual(plan.totalMatchCount, 2)
        XCTAssertEqual(plan.skippedCount, 4)
        XCTAssertEqual(plan.skippedBreakdown[.rtfd], 1)
        XCTAssertEqual(plan.skippedBreakdown[.secret], 1)
        XCTAssertEqual(plan.skippedBreakdown[.image], 1)
        XCTAssertEqual(plan.skippedBreakdown[.aiTransform], 1)
        XCTAssertEqual(Set(plan.replacementsByID.keys), Set([plain.id, markdown.id]))
        XCTAssertNil(plan.replacementsByID[rtfd.id])
        XCTAssertNil(plan.replacementsByID[secret.id])
        XCTAssertNil(plan.replacementsByID[image.id])
        XCTAssertNil(plan.replacementsByID[ai.id])

        // Only ineligible snippets -> Apply stays disabled.
        let onlySkipped = BulkFindReplacePlan.make(
            snippets: [rtfd, secret, image, ai],
            findText: "oldcorp.com",
            replaceText: "newcorp.com",
            isCaseSensitive: false,
            isWholeWord: false,
            isRegex: false
        )
        XCTAssertFalse(onlySkipped.canApply)
        XCTAssertEqual(onlySkipped.changedCount, 0)
        XCTAssertEqual(onlySkipped.skippedCount, 4)
    }

    // MARK: - BulkFindReplaceController UI & Scope

    func testControllerDefaultScopesLivePreviewAndRegexErrorReporting() {
        let s1 = SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "Hello oldcorp.com")
        let s2 = SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "Other group oldcorp.com")

        // When no rows are selected and a group is active, defaults to Current Group.
        let groupContext = BulkFindReplaceScopeContext(
            selectedSnippets: [],
            currentGroupSnippets: [s1],
            currentGroupName: "Support",
            allSnippets: [s1, s2]
        )
        XCTAssertEqual(groupContext.defaultScope, .currentGroup)
        XCTAssertFalse(groupContext.isAvailable(.selected))
        XCTAssertTrue(groupContext.isAvailable(.currentGroup))

        // When no rows and no group are selected, defaults to All Snippets.
        let allContext = BulkFindReplaceScopeContext(
            selectedSnippets: [],
            currentGroupSnippets: [],
            currentGroupName: nil,
            allSnippets: [s1, s2]
        )
        XCTAssertEqual(allContext.defaultScope, .allSnippets)
        XCTAssertFalse(allContext.isAvailable(.selected))
        XCTAssertFalse(allContext.isAvailable(.currentGroup))

        var recordedAnnouncements: [String] = []
        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0,
            post: { message, _, _ in recordedAnnouncements.append(message) },
            schedule: { _, block in
                block()
                return {}
            }
        )

        var completedOptions: BulkFindReplaceOptions?
        let controller = BulkFindReplaceController(
            context: groupContext,
            loc: .shared,
            announcementCoordinator: coordinator
        ) { options in
            completedOptions = options
        }
        _ = controller.view

        XCTAssertFalse(controller.applyButton.isEnabled)
        XCTAssertEqual(controller.scopeControl.selectedSegment, BulkFindReplaceScope.currentGroup.rawValue)
        XCTAssertTrue(controller.regexErrorLabel.isHidden)

        // Typing find/replace updates live preview without mutating snippets.
        controller.findField.stringValue = "oldcorp.com"
        controller.replaceField.stringValue = "newcorp.com"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.findField))
        XCTAssertTrue(controller.applyButton.isEnabled)
        XCTAssertEqual(controller.currentPlan.changedCount, 1)
        XCTAssertFalse(recordedAnnouncements.isEmpty)

        // Switching scope to All Snippets expands matches to 2.
        controller.scopeControl.selectedSegment = BulkFindReplaceScope.allSnippets.rawValue
        controller.scopeChanged()
        XCTAssertEqual(controller.currentPlan.changedCount, 2)

        // Invalid regex shows inline error and disables Apply.
        controller.regexCheckbox.state = .on
        controller.findField.stringValue = "[invalid"
        controller.optionToggled()
        XCTAssertFalse(controller.regexErrorLabel.isHidden)
        XCTAssertFalse(controller.applyButton.isEnabled)
        XCTAssertFalse(controller.wholeWordCheckbox.isEnabled)

        // Fixing regex re-enables Apply and allows keyboard submit.
        controller.findField.stringValue = #"oldcorp\.com"#
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.findField))
        XCTAssertTrue(controller.regexErrorLabel.isHidden)
        XCTAssertTrue(controller.applyButton.isEnabled)

        controller.submitFromKeyboard()
        XCTAssertEqual(
            completedOptions,
            BulkFindReplaceOptions(
                scope: .allSnippets,
                findText: #"oldcorp\.com"#,
                replaceText: "newcorp.com",
                isCaseSensitive: false,
                isWholeWord: false,
                isRegex: true
            )
        )
    }

    // MARK: - SnippetManagerViewController integration (Commit, Undo/Redo, Stale Check)

    func testBulkFindReplaceCommitsAtomicallySupportsUndoRedoAndSkipsRTFD() throws {
        let oldDate = Date(timeIntervalSince1970: 1_000_000)
        let plain = SnippetModel(
            title: "Support",
            triggerKeyword: ";sup",
            replacementText: "Email help@oldcorp.com",
            updatedAt: oldDate
        )
        let markdown = SnippetModel(
            title: "Docs",
            triggerKeyword: ";doc",
            replacementText: "[Docs](https://oldcorp.com)",
            isPlainText: false,
            contentFormat: .markdown,
            updatedAt: oldDate
        )
        let rtfd = SnippetModel(
            title: "Signature",
            triggerKeyword: ";sig",
            replacementText: "oldcorp.com fallback",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "sig.rtfd",
            updatedAt: oldDate
        )

        let store = try makeStore(groups: [SnippetGroup(name: "Work", snippets: [plain, markdown, rtfd])])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer {
            BulkFindReplaceSheet.dismiss()
            window.close()
        }

        controller.tableView.selectRowIndexes(IndexSet([0, 1, 2]), byExtendingSelection: false)
        controller.bulkFindReplaceSelected()

        XCTAssertTrue(BulkFindReplaceSheet.isOpen)
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? BulkFindReplaceKeyablePanel }.first
        )
        XCTAssertEqual(panel.keyboardPolicy, .form)

        let contentView = try XCTUnwrap(panel.contentView)
        let views = descendants(of: contentView)
        let findField = try XCTUnwrap(
            views.compactMap { $0 as? GlassTextField }.first {
                $0.accessibilityLabel() == LocalizationManager.shared.s("manager.bulk.findReplace.ax.find")
            }
        )
        let replaceField = try XCTUnwrap(
            views.compactMap { $0 as? GlassTextField }.first {
                $0.accessibilityLabel() == LocalizationManager.shared.s("manager.bulk.findReplace.ax.replace")
            }
        )
        let sheetController = try XCTUnwrap(findField.delegate as? BulkFindReplaceController)
        XCTAssertEqual(sheetController.selectedScope, .selected)

        findField.stringValue = "oldcorp.com"
        replaceField.stringValue = "newcorp.com"
        sheetController.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: findField))
        XCTAssertEqual(sheetController.currentPlan.changedCount, 2)
        XCTAssertEqual(sheetController.currentPlan.skippedCount, 1)
        XCTAssertTrue(sheetController.applyButton.isEnabled)

        XCTAssertTrue(
            panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r", modifiers: .command))
        )
        XCTAssertFalse(BulkFindReplaceSheet.isOpen)

        XCTAssertTrue(
            waitForCondition {
                let live = store.loadGroups()[0].snippets
                return live[0].replacementText == "Email help@newcorp.com"
                    && live[1].replacementText == "[Docs](https://newcorp.com)"
            },
            "Plain and Markdown snippets should update atomically"
        )
        let updatedSnippets = store.loadGroups()[0].snippets
        XCTAssertGreaterThan(updatedSnippets[0].updatedAt, oldDate)
        XCTAssertGreaterThan(updatedSnippets[1].updatedAt, oldDate)
        XCTAssertEqual(updatedSnippets[2].replacementText, "oldcorp.com fallback", "RTFD snippet must remain untouched")
        XCTAssertEqual(updatedSnippets[2].updatedAt, oldDate)

        // Single undo restores both modified snippets.
        XCTAssertTrue(waitForCondition { controller.snippetUndoManager.canUndo })
        controller.snippetUndoManager.undo()
        XCTAssertTrue(
            waitForCondition {
                let live = store.loadGroups()[0].snippets
                return live[0].replacementText == "Email help@oldcorp.com"
                    && live[1].replacementText == "[Docs](https://oldcorp.com)"
            },
            "Single undo must restore all modified snippet bodies"
        )

        // Single redo reapplies both modified snippets.
        XCTAssertTrue(waitForCondition { controller.snippetUndoManager.canRedo })
        controller.snippetUndoManager.redo()
        XCTAssertTrue(
            waitForCondition {
                let live = store.loadGroups()[0].snippets
                return live[0].replacementText == "Email help@newcorp.com"
                    && live[1].replacementText == "[Docs](https://newcorp.com)"
            },
            "Single redo must reapply all modified snippet bodies"
        )
    }

    func testBulkFindReplaceRejectsStaleSnapshotAndShowsWarning() throws {
        let plain = SnippetModel(
            title: "Support",
            triggerKeyword: ";sup",
            replacementText: "Email help@oldcorp.com"
        )
        let store = try makeStore(groups: [SnippetGroup(name: "Work", snippets: [plain])])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer {
            BulkFindReplaceSheet.dismiss()
            window.close()
        }

        controller.tableView.selectRowIndexes(IndexSet([0]), byExtendingSelection: false)
        controller.bulkFindReplaceSelected()

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? BulkFindReplaceKeyablePanel }.first
        )
        let contentView = try XCTUnwrap(panel.contentView)
        let views = descendants(of: contentView)
        let findField = try XCTUnwrap(
            views.compactMap { $0 as? GlassTextField }.first {
                $0.accessibilityLabel() == LocalizationManager.shared.s("manager.bulk.findReplace.ax.find")
            }
        )
        let replaceField = try XCTUnwrap(
            views.compactMap { $0 as? GlassTextField }.first {
                $0.accessibilityLabel() == LocalizationManager.shared.s("manager.bulk.findReplace.ax.replace")
            }
        )
        let sheetController = try XCTUnwrap(findField.delegate as? BulkFindReplaceController)

        // Mutate the snippet externally while the sheet is open.
        _ = store.mutateGroups { groups in
            groups[0].snippets[0].replacementText = "Changed externally oldcorp.com"
            return true
        }

        var warningMessage: String?
        DevTypeAlert.presenterOverride = { _, message, _, _, _, handler in
            warningMessage = message
            handler(0)
        }

        findField.stringValue = "oldcorp.com"
        replaceField.stringValue = "newcorp.com"
        sheetController.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: findField))
        sheetController.submitFromKeyboard()

        XCTAssertTrue(
            waitForCondition { warningMessage == LocalizationManager.shared.s("manager.action.stale.message") },
            "Stale batch should be rejected and display stale-action warning"
        )
        XCTAssertEqual(
            store.loadGroups()[0].snippets[0].replacementText,
            "Changed externally oldcorp.com",
            "Stale batch must not overwrite external edits"
        )
    }

    // MARK: - Source contracts

    func testBulkFindReplaceSheetFollowsModalContracts() throws {
        let sheet = try SourceTree.text("Sources/DevTypeAppCore/BulkFindReplaceSheet.swift")
        XCTAssertTrue(sheet.contains("ModalSheetPresenter("))
        XCTAssertTrue(sheet.contains("panel.keyboardPolicy = .form"))
        XCTAssertTrue(sheet.contains("BulkFindReplaceKeyablePanel: FormKeyablePanel"))
        XCTAssertTrue(sheet.contains("panel.dtLockContentSize("))
        let assignment = try XCTUnwrap(sheet.range(of: "panel.contentView = "))
        let lock = try XCTUnwrap(sheet.range(of: "dtLockContentSize("))
        XCTAssertLessThan(assignment.lowerBound, lock.lowerBound)
    }
}
