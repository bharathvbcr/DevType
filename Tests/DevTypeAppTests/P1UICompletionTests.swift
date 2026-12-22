import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
import SourceTreeTestSupport
@testable import DevTypeAppCore

@MainActor
final class P1UICompletionTests: XCTestCase {
    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        previousLanguage = LocalizationManager.shared.language
    }

    override func tearDown() {
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        }
        super.tearDown()
    }

    func testManagerUsesReachableOverflowControlsAtTheMinimumSupportedWidth() throws {
        _ = NSApplication.shared

        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            let loc = LocalizationManager.shared
            let controller = SnippetManagerViewController()
            controller.view.frame = NSRect(x: 0, y: 0, width: 700, height: 560)
            controller.view.layoutSubtreeIfNeeded()

            let views = descendants(of: controller.view)
            // The filters wrap. A sideways scroller held them all too, but showed no sign of it.
            let filterChips = try XCTUnwrap(views.compactMap { $0 as? AdaptiveFlowRow }.first {
                $0.identifier?.rawValue == "manager.filterChips"
            })
            let filterTitles = Set(filterChips.arrangedViews.compactMap { ($0 as? NSButton)?.title })
            XCTAssertEqual(
                filterTitles,
                Set(SnippetFilterChip.allCases.map { loc.s($0.localizationKey) }),
                "Every localized filter must be in the filter row"
            )
            for chip in filterChips.arrangedViews {
                XCTAssertTrue(
                    filterChips.bounds.insetBy(dx: -0.5, dy: -0.5).contains(chip.frame),
                    "\(language): filter chip \(chip.frame) is cut off by its row \(filterChips.bounds)"
                )
            }

            let utilityOverflow = try XCTUnwrap(views.compactMap { $0 as? NSPopUpButton }.first {
                $0.identifier?.rawValue == "manager.utilityOverflow"
            })
            XCTAssertEqual(
                Set(utilityOverflow.itemTitles.dropFirst()),
                Set([
                    loc.s("manager.bulk.findReplace"),
                    loc.s("manager.import"),
                    loc.s("import.source.macOSTextReplacements"),
                    loc.s("manager.export"),
                    loc.s("manager.reset")
                ])
            )
            for item in utilityOverflow.itemArray.dropFirst() {
                XCTAssertTrue(item.target === controller)
                XCTAssertNotNil(item.action)
            }

            let bulkOverflow = try XCTUnwrap(views.compactMap { $0 as? NSPopUpButton }.first {
                $0.identifier?.rawValue == "manager.bulkOverflow"
            })
            XCTAssertEqual(
                Set(bulkOverflow.itemTitles.dropFirst()),
                Set([
                    loc.s("manager.bulk.enable"),
                    loc.s("manager.bulk.disable"),
                    loc.s("manager.bulk.pin"),
                    loc.s("manager.bulk.unpin"),
                    loc.s("manager.bulk.manageTags"),
                    loc.s("manager.bulk.moveToGroup"),
                    loc.s("manager.bulk.duplicate"),
                    loc.s("manager.bulk.prefixSuffix"),
                    loc.s("manager.bulk.findReplace"),
                    loc.s("manager.bulk.export")
                ])
            )
            for item in bulkOverflow.itemArray.dropFirst() {
                XCTAssertTrue(item.target === controller)
                XCTAssertNotNil(item.action)
            }
        }
    }

    func testManagerAndAIPreviewInstallExplicitNonOverlapLayoutContracts() throws {
        let manager = try source("Sources/DevTypeAppCore/SnippetManagerViewController.swift")
        XCTAssertTrue(manager.contains(
            "primaryStack.trailingAnchor.constraint(lessThanOrEqualTo: utilityStack.leadingAnchor"
        ))
        XCTAssertTrue(manager.contains(
            "bulkLeftStack.trailingAnchor.constraint(lessThanOrEqualTo: bulkRightStack.leadingAnchor"
        ))

        let preview = try source("Sources/DevTypeAppCore/AIPreviewPanel.swift")
        XCTAssertTrue(preview.contains(
            "let secondaryActions = NSStackView(views: [expandButton, diffButton, retryButton, copyButton])"
        ))
        XCTAssertTrue(preview.contains(
            "secondaryActions.bottomAnchor.constraint(equalTo: primaryActions.topAnchor"
        ))
        XCTAssertTrue(preview.contains(
            "cancel.trailingAnchor.constraint(lessThanOrEqualTo: primaryActions.leadingAnchor"
        ))
        XCTAssertFalse(preview.contains(
            "diffButton.trailingAnchor.constraint(equalTo: retryButton.leadingAnchor"
        ))
    }

    func testShortcutCatalogContainsOnlyWiredCommandsWithExactModifiers() {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let search = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_S),
            carbonModifiers: UInt32(controlKey)
        )
        let ai = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_A),
            carbonModifiers: UInt32(optionKey)
        )
        let voice = DevTypeShortcut(
            keyCode: UInt32(kVK_F9),
            carbonModifiers: UInt32(cmdKey)
        )
        // PR #92's Speak Selection is a registered built-in hotkey (BuiltInHotkey.speakSelection,
        // registered by HotkeyManager.registerAll, handled by AppDelegate.toggleSpeakSelection),
        // so it belongs in the catalog. Passed explicitly so the row does not read the user's
        // persisted binding.
        let speak = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_S),
            carbonModifiers: UInt32(cmdKey | optionKey)
        )
        let pauseSpeech = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_P),
            carbonModifiers: UInt32(cmdKey | optionKey)
        )

        let actual = ShortcutReferenceCatalog.make(
            loc: loc,
            inlineSearch: search,
            aiPalette: ai,
            voice: voice,
            speakSelection: speak,
            pauseResumeSpeech: pauseSpeech,
            toggleExpansion: nil,
            toggleMuteFrontmostApp: nil,
            newSnippetFromSelection: nil,
            newSnippetFromClipboard: nil,
            editLastExpandedSnippet: nil,
            cancelActiveTask: .cancelActiveTaskDefault,
            focusActivityHUD: nil
        ).map { ($0.title, $0.keyCaps) }
        let expected: [(String, [String])] = [
            (loc.s("home.hotkeys.search"), search.keyCaps),
            (loc.s("home.hotkeys.ai"), ai.keyCaps),
            (loc.s("home.hotkeys.dictation"), voice.keyCaps),
            (loc.s("home.hotkeys.speakSelection"), ["⌥", "⌘", "S"]),
            (loc.s("home.hotkeys.pauseResumeSpeech"), ["⌥", "⌘", "P"]),
            (loc.s("home.hotkeys.toggleExpansion"), [loc.s("shortcut.none")]),
            (loc.s("home.hotkeys.toggleMuteFrontmostApp"), [loc.s("shortcut.none")]),
            (loc.s("home.hotkeys.newSnippetFromSelection"), [loc.s("shortcut.none")]),
            (loc.s("home.hotkeys.newSnippetFromClipboard"), [loc.s("shortcut.none")]),
            (loc.s("home.hotkeys.editLastExpandedSnippet"), [loc.s("shortcut.none")]),
            (loc.s("home.hotkeys.cancelActiveTask"), ["⌃", "⌥", "⌘", "X"]),
            (loc.s("home.hotkeys.focusActivityHUD"), [loc.s("shortcut.none")]),

            (loc.s("common.edit"), ["↩"]),
            (loc.s("manager.context.duplicate"), ["⌘", "D"]),
            (loc.s("manager.context.delete"), ["⌫"]),
            (loc.s("edit.undo"), ["⌘", "Z"]),
            (loc.s("edit.redo"), ["⇧", "⌘", "Z"]),
            (loc.s("manager.bulk.selectAll"), ["⌘", "A"]),
            (loc.s("manager.group.addSubgroup"), ["⇧", "⌘", "N"]),
            (loc.s("manager.moveToGroup"), ["⌃", "⌘", "M"]),

            (loc.s("search.hint.navigate"), ["↑", "↓"]),
            (loc.s("search.hint.expand"), ["↩"]),
            (loc.s("search.hint.jump"), ["⌘", "1…9"]),
            (loc.s("palette.section.commands"), [">"]),
            (loc.s("palette.math.title"), ["="]),
            (loc.s("search.hint.close"), ["⎋"]),

            (loc.s("ai.preview.action.replace"), ["↩"]),
            (loc.s("ai.preview.replaceAndCopy"), ["⌥", "↩"]),
            (loc.s("common.copy"), ["⌘", "C"]),
            (loc.s("common.retry"), ["⌘", "R"]),
            (loc.s("common.cancel"), ["⎋"]),

            (loc.s("editor.save"), ["⌘", "↩"]),
            (loc.s("editor.macroGuide"), ["⇧", "⌘", "/"]),

            (loc.s("menu.preferences"), ["⌘", ","]),
            (loc.s("menu.manage"), ["⇧", "⌘", "M"]),
            (loc.s("menu.recovery"), ["⇧", "⌘", "P"]),
            (loc.s("menu.diagnostics"), ["⇧", "⌘", "D"]),
            (loc.s("mainMenu.closeWindow"), ["⌘", "W"]),
            (loc.s("mainMenu.minimize"), ["⌘", "M"]),
            (loc.s("mainMenu.hideApp"), ["⌘", "H"]),
            (loc.s("mainMenu.hideOthers"), ["⌥", "⌘", "H"]),
            (loc.s("menu.quit"), ["⌘", "Q"])
        ]

        XCTAssertEqual(actual.count, expected.count)
        for (index, expectedEntry) in expected.enumerated() {
            XCTAssertEqual(actual[index].0, expectedEntry.0, "Wrong command at row \(index)")
            XCTAssertEqual(actual[index].1, expectedEntry.1, "Wrong shortcut at row \(index)")
        }
    }

    func testVoiceInputsAndPrivateEditorControlsHaveStableAccessibleNames() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let controller = PreferencesViewController(hotkeyManager: nil)
        _ = controller.view
        defer { controller.viewWillDisappear() }
        // Panes are built on first selection, so reach the Voice controls the way a user does.
        // The labels under test belong to that pane; nothing here inspects any other.
        controller.select(.voice)

        let views = descendants(of: controller.view)
        let secureField = try XCTUnwrap(views.compactMap { $0 as? NSSecureTextField }.first)
        XCTAssertEqual(secureField.accessibilityLabel(), loc.s("prefs.voice.gemini.keyLabel"))
        XCTAssertEqual(
            try textField(placeholder: "http://localhost:11434/v1/chat/completions", in: views)
                .accessibilityLabel(),
            loc.s("prefs.voice.localLLM.endpointLabel")
        )
        XCTAssertEqual(
            try textField(placeholder: loc.s("prefs.voice.localLLM.customPlaceholder"), in: views)
                .accessibilityLabel(),
            loc.s("prefs.voice.cleanupModels")
        )
        XCTAssertEqual(
            try textField(placeholder: loc.s("prefs.voice.dict.spokenPlaceholder"), in: views)
                .accessibilityLabel(),
            loc.s("prefs.voice.dict.column.spoken")
        )
        XCTAssertEqual(
            try textField(placeholder: loc.s("prefs.voice.dict.replacementPlaceholder"), in: views)
                .accessibilityLabel(),
            loc.s("prefs.voice.dict.column.replacement")
        )
        XCTAssertEqual(
            try textField(placeholder: loc.s("prefs.voice.triggers.phrasePlaceholder"), in: views)
                .accessibilityLabel(),
            loc.s("prefs.voice.triggers.column.phrase")
        )

        let preferencesSource = try PreferencesSource.read()
        for contract in [
            "geminiAPIKeyField.setAccessibilityLabel(loc.s(\"prefs.voice.gemini.keyLabel\"))",
            "geminiAPIKeyField.setAccessibilityTitleUIElement(geminiLabel)",
            "localLLMEndpointField.setAccessibilityLabel(loc.s(\"prefs.voice.localLLM.endpointLabel\"))",
            "localLLMEndpointField.setAccessibilityTitleUIElement(localEndpointLabel)",
            "localLLMModelPopup.setAccessibilityLabel(loc.s(\"prefs.voice.cleanupModels\"))",
            "localLLMModelPopup.setAccessibilityTitleUIElement(localModelLabel)",
            "localLLMModelField.setAccessibilityLabel(loc.s(\"prefs.voice.cleanupModels\"))",
            "localLLMModelField.setAccessibilityTitleUIElement(localModelLabel)",
            "voiceDictSpokenField.setAccessibilityLabel(loc.s(\"prefs.voice.dict.column.spoken\"))",
            "voiceDictReplacementField.setAccessibilityLabel(loc.s(\"prefs.voice.dict.column.replacement\"))",
            "voiceTriggerPhraseField.setAccessibilityLabel(loc.s(\"prefs.voice.triggers.column.phrase\"))",
            "voiceTriggerActionPopup.setAccessibilityLabel(loc.s(\"prefs.voice.triggers.column.action\"))"
        ] {
            XCTAssertTrue(preferencesSource.contains(contract), "Missing accessibility contract: \(contract)")
        }

        let editor = try source("Sources/DevTypeAppCore/SecretEditorSheet.swift")
        XCTAssertTrue(editor.contains("field.setAccessibilityLabel(loc.s(key))"))
        XCTAssertTrue(editor.contains("field.setAccessibilityTitleUIElement(label)"))
        XCTAssertTrue(editor.contains("(\"secrets.value\", valueField)"))

        let preview = try source("Sources/DevTypeAppCore/AIPreviewPanel.swift")
        XCTAssertTrue(preview.contains(
            "tonePopup.setAccessibilityLabel(loc.s(\"ai.preview.tone.label\"))"
        ))
    }

    private func source(_ relativePath: String) throws -> String {
        try SourceTree.text(relativePath)
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func textField(placeholder: String, in views: [NSView]) throws -> NSTextField {
        try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first {
            $0.placeholderString == placeholder
        })
    }
}
