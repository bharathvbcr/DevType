import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AIPreferencesOrganizationTests: XCTestCase {

    private var savedOutputModes: [AITransformKind: AIOutputMode?] = [:]

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedOutputModes.removeAll()
        for kind in AITransformKind.builtInPalette {
            let key = "devtype.ai.outputMode.\(kind.rawValue)"
            if let raw = UserDefaults.standard.string(forKey: key) {
                savedOutputModes[kind] = AIOutputMode(rawValue: raw)
            } else {
                savedOutputModes[kind] = nil
            }
            AIPreferences.resetOutputMode(for: kind)
        }
    }

    override func tearDown() {
        for (kind, mode) in savedOutputModes {
            if let mode {
                AIPreferences.setOutputMode(mode, for: kind)
            } else {
                AIPreferences.resetOutputMode(for: kind)
            }
        }
        savedOutputModes.removeAll()
        super.tearDown()
    }

    func testSegmentSwitchingPreservesStateAndUpdatesActiveContainer() throws {
        let controller = AIPreferencesViewController(isFeatureAvailable: true)
        _ = controller.view

        XCTAssertEqual(controller.segmentControl.segmentCount, 3)
        XCTAssertEqual(controller.selectedSegment, .general)
        XCTAssertEqual(controller.segmentControl.selectedSegment, AIPreferencesSegment.general.rawValue)

        let generalContainer = try XCTUnwrap(controller.segmentContainer(for: .general))
        let outputModesContainer = try XCTUnwrap(controller.segmentContainer(for: .outputModes))
        let appAccessContainer = try XCTUnwrap(controller.segmentContainer(for: .appAccess))

        XCTAssertNotNil(generalContainer.superview)
        XCTAssertNil(outputModesContainer.superview)
        XCTAssertNil(appAccessContainer.superview)

        controller.selectSegment(.appAccess)
        XCTAssertEqual(controller.selectedSegment, .appAccess)
        XCTAssertEqual(controller.segmentControl.selectedSegment, AIPreferencesSegment.appAccess.rawValue)
        XCTAssertNil(generalContainer.superview)
        XCTAssertNotNil(appAccessContainer.superview)

        controller.aiAllowlistField.stringValue = "com.example.TestApp"

        controller.selectSegment(.outputModes)
        XCTAssertEqual(controller.selectedSegment, .outputModes)
        XCTAssertNotNil(outputModesContainer.superview)
        XCTAssertNil(appAccessContainer.superview)

        controller.selectSegment(.appAccess)
        XCTAssertEqual(controller.aiAllowlistField.stringValue, "com.example.TestApp")
        XCTAssertNotNil(appAccessContainer.superview)
    }

    func testOutputModeCategoriesCoverAllBuiltInPaletteActions() {
        let builtIn = AITransformKind.builtInPalette
        XCTAssertEqual(builtIn.count, 24)

        let writing = AIOutputModesFilter.filter(actions: builtIn, category: .writing, query: "", localize: { $0 })
        let code = AIOutputModesFilter.filter(actions: builtIn, category: .code, query: "", localize: { $0 })
        let formatTranslate = AIOutputModesFilter.filter(actions: builtIn, category: .formatAndTranslate, query: "", localize: { $0 })

        XCTAssertFalse(writing.isEmpty)
        XCTAssertFalse(code.isEmpty)
        XCTAssertFalse(formatTranslate.isEmpty)
        XCTAssertEqual(writing.count + code.count + formatTranslate.count, builtIn.count)

        let combined = Set(writing).union(code).union(formatTranslate)
        XCTAssertEqual(combined, Set(builtIn))
    }

    func testOutputModesSheetFiltersBySearchQueryAndCategory() {
        let loc = LocalizationManager()
        loc.language = .en
        let sheet = AIOutputModesSheetController(loc: loc)
        _ = sheet.view

        XCTAssertEqual(sheet.filteredActions.count, 24)
        XCTAssertEqual(sheet.selectedCategory, .all)

        sheet.applySearchQuery("SQL")
        XCTAssertEqual(sheet.filteredActions, [.sqlQuery])

        sheet.applySearchQuery("   ")
        XCTAssertEqual(sheet.filteredActions.count, 24)

        sheet.selectCategory(.code)
        XCTAssertTrue(sheet.filteredActions.contains(.sqlQuery))
        XCTAssertTrue(sheet.filteredActions.contains(.explainCode))
        XCTAssertFalse(sheet.filteredActions.contains(.proofread))

        sheet.applySearchQuery("Proofread")
        XCTAssertTrue(sheet.filteredActions.isEmpty)

        sheet.selectCategory(.writing)
        XCTAssertEqual(sheet.filteredActions, [.proofread])

        sheet.applySearchQuery("definitely-not-an-action")
        XCTAssertTrue(sheet.filteredActions.isEmpty)
    }

    func testOutputModesSheetPersistsChangesAndUpdatesOverrideSummary() throws {
        let loc = LocalizationManager()
        loc.language = .en
        let controller = AIPreferencesViewController(isFeatureAvailable: true)
        _ = controller.view
        controller.reload()

        XCTAssertTrue(AIOutputModesSummary.overriddenKinds().isEmpty)
        XCTAssertTrue(controller.overrideSummaryText.contains("24"))

        var changeCount = 0
        var dismissCount = 0
        let sheet = AIOutputModesSheetController(
            loc: loc,
            onChange: { changeCount += 1 },
            onDismiss: { dismissCount += 1 }
        )
        _ = sheet.view

        sheet.applySearchQuery("SQL")
        let sqlPopup = try XCTUnwrap(sheet.popup(for: .sqlQuery))
        sqlPopup.selectItem(at: 0) // Direct (default is Preview)
        if let action = sqlPopup.action {
            NSApp.sendAction(action, to: sqlPopup.target, from: sqlPopup)
        }

        XCTAssertEqual(AIPreferences.outputMode(for: .sqlQuery), .direct)
        XCTAssertEqual(changeCount, 1)
        XCTAssertEqual(AIOutputModesSummary.overriddenKinds(), [.sqlQuery])

        controller.reloadOutputModesSummary()
        XCTAssertTrue(controller.overrideSummaryText.contains("1"))

        sheet.restoreDefaultsClicked()
        XCTAssertEqual(AIPreferences.outputMode(for: .sqlQuery), AITransformKind.sqlQuery.defaultOutputMode)
        XCTAssertTrue(AIOutputModesSummary.overriddenKinds().isEmpty)

        sheet.doneClicked()
        sheet.doneClicked()
        XCTAssertEqual(dismissCount, 1, "Dismissing the sheet must be idempotent.")
    }

    func testForgetRepetitionControlIsDestructiveCapsuleButton() throws {
        let controller = AIPreferencesViewController(isFeatureAvailable: true)
        _ = controller.view

        let button = try XCTUnwrap(controller.forgetRepetitionButton)
        XCTAssertEqual(button.style, .destructive)

        let source = try SourceTree.text("Sources/DevTypeAppCore/Preferences/AIPreferencesViewController.swift")
        XCTAssertFalse(
            source.contains("bezelStyle = .rounded"),
            "AI preferences must use CapsuleButton rather than bare rounded NSButton controls."
        )
    }

    func testLappiControlsAndCopyAreRemovedFromPreferences() throws {
        let aiSource = try SourceTree.text("Sources/DevTypeAppCore/Preferences/AIPreferencesViewController.swift")
        let retiredTokens = [
            "lappiAskSwitch",
            "lappiRecordSwitch",
            "prefs.ai.lappiAsk",
            "prefs.ai.lappiRecord",
            "LappiPreferences"
        ]
        for token in retiredTokens {
            XCTAssertFalse(
                aiSource.contains(token),
                "AIPreferencesViewController must not expose untrained Lappi token: \(token)"
            )
        }

        let retiredKeys = [
            "prefs.ai.lappiAsk",
            "prefs.ai.lappiAsk.hint",
            "prefs.ai.lappiRecord",
            "prefs.ai.lappiRecord.hint"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in retiredKeys {
                XCTAssertNil(
                    table[key],
                    "\(language.rawValue) Preferences.strings must not contain retired Lappi key \(key)"
                )
            }
        }

        // LappiPreferences itself remains intact for LappiRecordTests / LappiRequestTests.
        XCTAssertEqual(LappiPreferences.askEnabledKey, "devtype.lappi.askEnabled")
        XCTAssertEqual(LappiPreferences.recordEnabledKey, "devtype.lappi.recordEnabled")
    }

    func testPreferencesLocalizationReplacementDismissesOutputModesSheet() throws {
        let prefsSource = try SourceTree.text("Sources/DevTypeAppCore/Preferences/PreferencesViewController.swift")
        XCTAssertTrue(
            prefsSource.contains("ai.dismissOutputModesSheet()"),
            "PreferencesViewController must dismiss AIOutputModesSheetController cleanly on localization rebuild."
        )
    }

    func testNewAIPreferencesLocalizationKeysResolveInAllLanguages() {
        let requiredKeys = [
            "prefs.ai.segments.label",
            "prefs.ai.segment.general",
            "prefs.ai.segment.outputModes",
            "prefs.ai.segment.appAccess",
            "prefs.ai.smartFeatures",
            "prefs.ai.typedRepetition",
            "prefs.ai.output.customizedSummary",
            "prefs.ai.output.allDefault",
            "prefs.ai.output.customizeAll",
            "prefs.ai.output.sheet.title",
            "prefs.ai.output.sheet.searchPlaceholder",
            "prefs.ai.output.sheet.empty",
            "prefs.ai.output.category.all",
            "prefs.ai.output.category.writing",
            "prefs.ai.output.category.code",
            "prefs.ai.output.category.formatTranslate"
        ]

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in requiredKeys {
                let value = table[key]
                XCTAssertNotNil(value, "\(language.rawValue) is missing \(key)")
                XCTAssertFalse(
                    value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                    "\(language.rawValue) has empty value for \(key)"
                )
            }
        }
    }
}
