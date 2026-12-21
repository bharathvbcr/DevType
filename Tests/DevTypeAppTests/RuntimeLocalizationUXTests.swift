import AppKit
import ExpanderEngine
import XCTest
import SourceTreeTestSupport
@testable import DevTypeAppCore

private final class WeakReference<Object: AnyObject> {
    weak var value: Object?

    init(_ value: Object?) {
        self.value = value
    }
}

@MainActor
final class RuntimeLocalizationUXTests: XCTestCase {
    func testEveryAIActionDescriptionAndBehaviorResolvesInEveryLanguage() {
        for kind in AITransformKind.allCases {
            let presentation = AIActionPresentation(kind: kind)
            for language in AppLanguage.concreteCases {
                let table = LocalizationManager.stringTable(for: language)
                XCTAssertNotNil(
                    table[presentation.descriptionKey],
                    "\(language.rawValue) is missing \(presentation.descriptionKey)"
                )
                XCTAssertNotNil(
                    table[presentation.behavior.localizationKey],
                    "\(language.rawValue) is missing \(presentation.behavior.localizationKey)"
                )
            }
        }
    }

    func testAIActionBehaviorClassificationCoversEveryKind() {
        let expected: [AITransformKind: AIActionBehavior] = [
            .proofread: .preserves,
            .rewrite: .rewrites,
            .paraphrase: .rewrites,
            .expand: .expands,
            .condense: .shortens,
            .mergeRewrite: .shortens,
            .formal: .rewrites,
            .friendly: .rewrites,
            .bulletize: .rewrites,
            .promptEnhance: .rewrites,
            .explainCode: .expands,
            .generateDocstring: .expands,
            .fixCode: .rewrites,
            .toJson: .rewrites,
            .generateUnitTests: .expands,
            .gitCommitMessage: .shortens,
            .explainRegex: .expands,
            .sqlQuery: .rewrites,
            .removeMarkdown: .shortens,
            .toMarkdown: .rewrites,
            .toTable: .rewrites,
            .translate: .preserves,
            .translateTelugu: .preserves,
            .translateHindi: .preserves,
            .custom: .rewrites,
            .complete: .expands
        ]

        XCTAssertEqual(Set(expected.keys), Set(AITransformKind.allCases))
        for kind in AITransformKind.allCases {
            XCTAssertEqual(AIActionPresentation(kind: kind).behavior, expected[kind])
        }
    }

    func testAIActionFilterUsesLocalizedTitleDescriptionAndBehavior() {
        let strings = [
            "ai.kind.proofread": "Correct",
            "ai.kind.proofread.description": "Grammar and spelling",
            "ai.kind.condense": "Tighten",
            "ai.kind.condense.description": "Remove filler",
            "ai.badge.preserves": "Same size",
            "ai.badge.shortens": "Compact"
        ]
        let localize: (String) -> String = { strings[$0] ?? $0 }
        let actions: [AITransformKind] = [.proofread, .condense]

        XCTAssertEqual(
            AIActionPaletteProjection(actions: actions, query: "grammar", localize: localize).actions,
            [.proofread]
        )
        XCTAssertEqual(
            AIActionPaletteProjection(actions: actions, query: "compact", localize: localize).actions,
            [.condense]
        )
        XCTAssertEqual(
            AIActionPaletteProjection(actions: actions, query: "  ", localize: localize).actions,
            actions
        )
    }

    func testAIActionProjectionMakesNoResultsAnExplicitState() {
        let projection = AIActionPaletteProjection(
            actions: [.proofread, .condense],
            query: "definitely-not-present",
            localize: { $0 }
        )

        XCTAssertTrue(projection.actions.isEmpty)
        XCTAssertTrue(projection.showsEmptyState)
        XCTAssertNil(projection.initialSelection)
    }

    func testVisibleStatusPillsUseLocalizedKeys() throws {
        XCTAssertEqual(SnippetStore.ImportPreview.Status.isNew.localizationKey, "import.preview.status.new")
        XCTAssertEqual(SnippetStore.ImportPreview.Status.isUpdate.localizationKey, "import.preview.status.update")
        XCTAssertEqual(SnippetStore.ImportPreview.Status.isConflict.localizationKey, "import.preview.status.conflict")
        XCTAssertEqual(SnippetStore.ImportPreview.Status.isSkipped.localizationKey, "import.preview.status.skipped")

        let requiredKeys = [
            "import.preview.status.new",
            "import.preview.status.update",
            "import.preview.status.conflict",
            "import.preview.status.skipped",
            "import.preview.stat.skipped",
            "import.preview.stat.newGroups.other",
            "import.preview.stat.conflict.other",
            "import.preview.confirm.merge.other",
            "import.preview.confirm.skip.other",
            "import.preview.confirm.duplicate.other",
            "ai.palette.quick",
            "ai.palette.empty",
            "ai.palette.emptyHint",
            "manager.groups.caption",
            "manager.resources.cleanupFailed.title",
            "manager.resources.cleanupFailed.message",
            "manager.action.stale.message"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in requiredKeys {
                let value = table[key]
                XCTAssertNotNil(value, "\(language.rawValue) is missing \(key)")
                XCTAssertFalse(value?.isEmpty ?? true, "\(language.rawValue) has empty \(key)")
            }
        }

        let appDelegate = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")
        XCTAssertTrue(appDelegate.contains("PillBadgeView(text: loc.s(\"status.active\")"))
        XCTAssertFalse(appDelegate.contains("PillBadgeView(text: \"Active\""))
    }

    func testImportModeSelectorRendersItsLocalizedLabelAndAccessibilityName() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/SnippetImportPreviewSheet.swift")

        XCTAssertTrue(
            source.contains("root.addSubview(modeStrip)"),
            "The mode comparison strip must be attached to the preview sheet root view."
        )
        XCTAssertTrue(
            source.contains("modeStrip.setAccessibilityRole(NSAccessibility.Role.radioGroup)"),
            "VoiceOver needs the mode comparison strip exposed as a radio group."
        )
        XCTAssertTrue(
            source.contains("modeStrip.setAccessibilityLabel(loc.s(\"import.preview.mode\"))"),
            "VoiceOver needs the mode comparison strip's localized purpose."
        )
        XCTAssertTrue(
            source.contains("setAccessibilityRole(NSAccessibility.Role.radioButton)"),
            "Each selectable mode card must expose the radioButton accessibility role."
        )
        XCTAssertFalse(source.contains("modePopup"))
    }

    func testLongLivedWindowLanguageRefreshPreservesUserState() throws {
        let preferences = try SourceTree.text("Sources/DevTypeAppCore/PreferencesWindowController.swift")
        let manager = try SourceTree.text("Sources/DevTypeAppCore/SnippetManagerViewController.swift")
        let delegate = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")

        XCTAssertTrue(preferences.contains("func refreshLocalization()"))
        XCTAssertTrue(preferences.contains("localizationState()"))
        XCTAssertTrue(preferences.contains("restorationState:"))
        // The state type moved out of the view controller's family into its own file.
        let localizationState = try SourceTree.text("Sources/DevTypeAppCore/SnippetManagerLocalizationState.swift")
        XCTAssertTrue(localizationState.contains("struct SnippetManagerLocalizationState"))
        XCTAssertTrue(manager.contains("localizationState()"))
        XCTAssertTrue(manager.contains("snippetUndoManager:"))
        XCTAssertTrue(delegate.contains("refreshSnippetManagerLocalization()"))
        XCTAssertTrue(delegate.contains("PreferencesWindowController.shared.refreshLocalization()"))
    }

    func testPreferencesControllerRestoresEveryUncommittedEditorValue() {
        _ = NSApplication.shared
        let state = PreferencesLocalizationState(
            selectedTab: .general,
            macroArgument: "draft macro argument",
            aiAllowlistBundleID: "com.example.Draft",
            voiceDictionarySpoken: "spoken draft",
            voiceDictionaryReplacement: "replacement draft",
            voiceTriggerPhrase: "trigger draft",
            geminiAPIKey: "unsaved credential draft",
            localLLMEndpoint: "http://127.0.0.1:1234/v1/chat/completions",
            localLLMModel: "draft-model",
            scrollOrigins: Dictionary(
                uniqueKeysWithValues: PreferencesTab.visibleCases.map { ($0, NSPoint.zero) }
            )
        )
        let controller = PreferencesViewController(
            hotkeyManager: nil,
            restorationState: state
        )

        _ = controller.view

        XCTAssertEqual(controller.localizationState(), state)
    }

    func testSnippetManagerRebuildRebindsTheStableUndoTarget() {
        let undoManager = UndoManager()
        var original: SnippetManagerViewController? = SnippetManagerViewController(
            restorationState: nil,
            snippetUndoManager: undoManager
        )
        let target = original!.snippetUndoTarget
        let releasedOriginal = WeakReference(original)

        let replacement = SnippetManagerViewController(
            restorationState: nil,
            snippetUndoManager: undoManager,
            snippetUndoTarget: target
        )
        original = nil

        XCTAssertNil(releasedOriginal.value)
        XCTAssertTrue(target.owner === replacement)
        XCTAssertTrue(replacement.undoManager === undoManager)
    }

    func testRestoredAllSnippetsSelectionDoesNotBecomeTheFirstGroup() {
        _ = NSApplication.shared
        let state = SnippetManagerLocalizationState(
            selectedGroupID: nil,
            selectedSnippetIDs: [],
            filterText: "",
            filter: .all,
            isCompactDensity: false,
            sortMode: .manual,
            groupScrollOrigin: .zero,
            snippetScrollOrigin: .zero
        )
        let controller = SnippetManagerViewController(restorationState: state)

        _ = controller.view

        XCTAssertNil(controller.localizationState().selectedGroupID)
    }

    func testAIActionPanelNoLongerRendersOrFiltersWithEnglishLiterals() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/AIActionPanel.swift")
        let retired = [
            "Fix grammar, spelling, and typos",
            "Improve clarity, flow, and tone",
            "Preserves length",
            "Shortens",
            "Expands",
            "Rewrites",
            "\"Quick\"",
            "Custom instruction…"
        ]
        for literal in retired {
            XCTAssertFalse(source.contains(literal), "AI action UI still embeds English: \(literal)")
        }
        XCTAssertTrue(source.contains("emptyState.isHidden = !projection.showsEmptyState"))
        XCTAssertTrue(source.contains("tableView.deselectAll(nil)"))
    }
}
