import AppKit
import XCTest
@testable import ExpanderEngine
@testable import DevTypeAppCore

/// Verifies the split AI Preferences cards, Lappi developer-only gating, collapsible grouped
/// Output Modes section, and relocated Typed Repetition card in Snippets Preferences.
@MainActor
final class AISnippetsPreferencesTests: XCTestCase {

    private let loc = LocalizationManager.shared

    private var savedAIEnabled = true
    private var savedTypedTriggers = false
    private var savedProviderMode: AIProviderMode = .automatic
    private var savedLocalModelOverride: String?
    private var savedRemovesMarkdown = true
    private var savedSemanticRouting = false
    private var savedTagSuggestions = false
    private var savedLappiAsk = false
    private var savedLappiRecord = false
    private var savedRepetitionEnabled = false
    private var savedRepetitionConsentVersion = 0
    private var savedOutputModes: [AITransformKind: AIOutputMode] = [:]

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedAIEnabled = AIPreferences.isEnabled
        savedTypedTriggers = AIPreferences.isTypedTriggersEnabled
        savedProviderMode = AIPreferences.providerMode
        savedLocalModelOverride = AIPreferences.localModelOverride
        savedRemovesMarkdown = AIPreferences.removesMarkdown
        savedSemanticRouting = AIPreferences.isSemanticRoutingEnabled
        savedTagSuggestions = SnippetTagSuggester.isEnabled
        savedLappiAsk = LappiPreferences.isAskEnabled
        savedLappiRecord = LappiPreferences.isRecordEnabled
        savedRepetitionEnabled = TypedRepetitionPreferences.isEnabled
        savedRepetitionConsentVersion = TypedRepetitionPreferences.grantedConsentVersion
        savedOutputModes = Dictionary(
            uniqueKeysWithValues: AITransformKind.builtInPalette.map { ($0, AIPreferences.outputMode(for: $0)) }
        )

        for kind in AITransformKind.builtInPalette {
            AIPreferences.resetOutputMode(for: kind)
        }
        TypedRepetitionPreferences.revokeConsent()
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        AIPreferences.isEnabled = savedAIEnabled
        AIPreferences.isTypedTriggersEnabled = savedTypedTriggers
        AIPreferences.providerMode = savedProviderMode
        AIPreferences.localModelOverride = savedLocalModelOverride
        AIPreferences.removesMarkdown = savedRemovesMarkdown
        AIPreferences.isSemanticRoutingEnabled = savedSemanticRouting
        SnippetTagSuggester.isEnabled = savedTagSuggestions
        LappiPreferences.isAskEnabled = savedLappiAsk
        LappiPreferences.isRecordEnabled = savedLappiRecord
        for kind in AITransformKind.builtInPalette {
            if let mode = savedOutputModes[kind], mode != kind.defaultOutputMode {
                AIPreferences.setOutputMode(mode, for: kind)
            } else {
                AIPreferences.resetOutputMode(for: kind)
            }
        }
        TypedRepetitionPreferences.grantedConsentVersion = savedRepetitionConsentVersion
        TypedRepetitionPreferences.isEnabled = savedRepetitionEnabled
        super.tearDown()
    }

    // MARK: - AI pane cards and Lappi gating

    func testDefaultAIPaneShowsFiveFocusedCardsAndZeroLappiOrRepetitionControls() throws {
        let savedConsent = AIPreferences.hasCloudTextConsent
        defer { AIPreferences.hasCloudTextConsent = savedConsent }
        AIPreferences.hasCloudTextConsent = false
        AIPreferences.providerMode = .automatic
        let pane = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: false)
        _ = pane.view
        pane.reload()

        let cards = allSubviews(of: pane.view).compactMap { $0 as? GlassCardView }
        XCTAssertEqual(cards.count, 6, "AI pane should present six focused GlassCardView cards")
        XCTAssertEqual(
            cards.map { $0.accessibilityLabel() ?? "" },
            [
                loc.s("prefs.ai.enable.card"),
                loc.s("prefs.ai.hotkey"),
                loc.s("prefs.ai.behavior"),
                loc.s("prefs.ai.writingMemory.card"),
                loc.s("prefs.ai.outputModes"),
                loc.s("prefs.ai.allowlist")
            ]
        )

        let switches = allSubviews(of: pane.view).compactMap { $0 as? NSSwitch }
        let switchLabels = switches.compactMap { $0.accessibilityLabel() }
        XCTAssertEqual(
            switchLabels,
            [
                loc.s("prefs.ai.enable"),
                loc.s("prefs.ai.cloud.consent"),
                loc.s("prefs.ai.typedTriggers"),
                loc.s("prefs.ai.removeMarkdown"),
                loc.s("prefs.ai.semanticRouting"),
                loc.s("prefs.ai.tagSuggestions"),
                loc.s("prefs.ai.writingMemory.enable")
            ]
        )
        // Cloud upload consent (PR #566) sits in the cloud section: off, and out of sight until the
        // user picks the cloud provider.
        let consentSwitch = try XCTUnwrap(switches.first { $0.accessibilityLabel() == loc.s("prefs.ai.cloud.consent") })
        XCTAssertEqual(consentSwitch.state, .off)
        XCTAssertTrue(isHiddenInHierarchy(consentSwitch))
        XCTAssertFalse(switchLabels.contains(loc.s("prefs.ai.lappiAsk")))
        XCTAssertFalse(switchLabels.contains(loc.s("prefs.ai.lappiRecord")))
        XCTAssertFalse(switchLabels.contains(loc.s("prefs.repetition")))

        let labelTexts = allSubviews(of: pane.view)
            .compactMap { $0 as? NSTextField }
            .map(\.stringValue)
            .joined(separator: "\n")
        XCTAssertFalse(labelTexts.contains("Lappi"), "Default AI pane must not expose Lappi copy")
        XCTAssertFalse(labelTexts.contains("Application Support/Lappi"), "Default AI pane must not expose internal paths")
        XCTAssertFalse(labelTexts.contains("LAPPI_COLLECT"), "Default AI pane must not expose environment variables")

        let nonPopupButtons = allSubviews(of: pane.view)
            .compactMap { $0 as? NSButton }
            .filter { !($0 is NSPopUpButton) }
        XCTAssertFalse(nonPopupButtons.isEmpty)
        for button in nonPopupButtons {
            XCTAssertTrue(
                button is CapsuleButton,
                "Every non-popup action button in AI Preferences must use CapsuleButton (found \(type(of: button)) '\(button.title)')"
            )
        }
    }

    func testExperimentalLappiFlagHelperRequiresExplicitOptIn() {
        XCTAssertFalse(AIPreferencesViewController.shouldShowExperimentalLappi(environment: [:]))
        XCTAssertFalse(AIPreferencesViewController.shouldShowExperimentalLappi(environment: [
            AIPreferencesViewController.experimentalLappiEnvKey: "0"
        ]))
        #if DEBUG
        XCTAssertTrue(AIPreferencesViewController.shouldShowExperimentalLappi(environment: [
            AIPreferencesViewController.experimentalLappiEnvKey: "1"
        ]))
        #else
        XCTAssertFalse(AIPreferencesViewController.shouldShowExperimentalLappi(environment: [
            AIPreferencesViewController.experimentalLappiEnvKey: "1"
        ]))
        #endif
    }

    func testExperimentalLappiOptInRendersBothSwitchesAndPersistsPreferences() throws {
        LappiPreferences.isAskEnabled = false
        LappiPreferences.isRecordEnabled = false

        let pane = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: true)
        _ = pane.view
        pane.reload()

        let switches = allSubviews(of: pane.view).compactMap { $0 as? NSSwitch }
        let askSwitch = try XCTUnwrap(switches.first { $0.accessibilityLabel() == loc.s("prefs.ai.lappiAsk") })
        let recordSwitch = try XCTUnwrap(switches.first { $0.accessibilityLabel() == loc.s("prefs.ai.lappiRecord") })

        askSwitch.state = .on
        trigger(askSwitch)
        recordSwitch.state = .on
        trigger(recordSwitch)

        XCTAssertTrue(LappiPreferences.isAskEnabled)
        XCTAssertTrue(LappiPreferences.isRecordEnabled)
    }

    // MARK: - Assistant Behavior persistence

    func testAssistantBehaviorSwitchesPersistAcrossPreferences() throws {
        AIPreferences.removesMarkdown = true
        AIPreferences.isSemanticRoutingEnabled = false
        SnippetTagSuggester.isEnabled = false

        let pane = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: false)
        _ = pane.view
        pane.reload()

        let switches = allSubviews(of: pane.view).compactMap { $0 as? NSSwitch }
        let markdownSwitch = try XCTUnwrap(switches.first { $0.accessibilityLabel() == loc.s("prefs.ai.removeMarkdown") })
        let routingSwitch = try XCTUnwrap(switches.first { $0.accessibilityLabel() == loc.s("prefs.ai.semanticRouting") })
        let tagSwitch = try XCTUnwrap(switches.first { $0.accessibilityLabel() == loc.s("prefs.ai.tagSuggestions") })

        XCTAssertEqual(markdownSwitch.state, .on)
        XCTAssertEqual(routingSwitch.state, .off)
        XCTAssertEqual(tagSwitch.state, .off)

        markdownSwitch.state = .off
        trigger(markdownSwitch)
        routingSwitch.state = .on
        trigger(routingSwitch)
        tagSwitch.state = .on
        trigger(tagSwitch)

        XCTAssertFalse(AIPreferences.removesMarkdown)
        XCTAssertTrue(AIPreferences.isSemanticRoutingEnabled)
        XCTAssertTrue(SnippetTagSuggester.isEnabled)
    }

    func testTypedTriggersSwitchPersistsAndFollowsGlobalAIEnablement() throws {
        AIPreferences.isEnabled = true
        AIPreferences.isTypedTriggersEnabled = false

        let pane = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: false)
        _ = pane.view
        pane.reload()

        let switches = allSubviews(of: pane.view).compactMap { $0 as? NSSwitch }
        let enableSwitch = try XCTUnwrap(switches.first { $0.accessibilityLabel() == loc.s("prefs.ai.enable") })
        let typedTriggersSwitch = try XCTUnwrap(switches.first { $0.accessibilityLabel() == loc.s("prefs.ai.typedTriggers") })

        XCTAssertEqual(enableSwitch.state, .on)
        XCTAssertEqual(typedTriggersSwitch.state, .off)
        XCTAssertTrue(typedTriggersSwitch.isEnabled)

        typedTriggersSwitch.state = .on
        trigger(typedTriggersSwitch)
        XCTAssertTrue(AIPreferences.isTypedTriggersEnabled)

        enableSwitch.state = .off
        trigger(enableSwitch)
        XCTAssertFalse(AIPreferences.isEnabled)
        XCTAssertFalse(typedTriggersSwitch.isEnabled)
    }

    func testUnsupportedOSAIPaneIsVisibleInPreferencesAndShowsEnableAndShortcutControls() throws {
        XCTAssertTrue(PreferencesTab.visibleCases.contains(.ai))

        AIPreferences.isEnabled = true
        let pane = AIPreferencesViewController(featureAvailable: false, showExperimentalLappi: false)
        _ = pane.view
        pane.reload()

        let cards = allSubviews(of: pane.view).compactMap { $0 as? GlassCardView }
        XCTAssertEqual(
            cards.map { $0.accessibilityLabel() ?? "" },
            [
                loc.s("prefs.ai.enable.card"),
                loc.s("prefs.ai.hotkey")
            ]
        )

        let switches = allSubviews(of: pane.view).compactMap { $0 as? NSSwitch }
        let enableSwitch = try XCTUnwrap(switches.first { $0.accessibilityLabel() == loc.s("prefs.ai.enable") })
        XCTAssertEqual(switches.count, 1)
        XCTAssertEqual(enableSwitch.state, .on)

        enableSwitch.state = .off
        trigger(enableSwitch)
        XCTAssertFalse(AIPreferences.isEnabled)

        let recorders = allSubviews(of: pane.view).compactMap { $0 as? ShortcutRecorderView }
        XCTAssertEqual(recorders.count, 1)

        let labels = allSubviews(of: pane.view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains(loc.s("ai.availability.requirement")))
        XCTAssertTrue(labels.contains(loc.s("prefs.ai.localOnly.hint")))
    }

    // MARK: - Output Mode per Action disclosure, grouping, summary, and restore defaults

    func testOutputModesStartsCollapsedExpandsAll24GroupedActionsAndUpdatesSummary() throws {
        let pane = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: false)
        _ = pane.view
        pane.reload()

        XCTAssertFalse(pane.isOutputModesExpanded, "Output Modes list must be collapsed by default")

        let buttons = allSubviews(of: pane.view).compactMap { $0 as? CapsuleButton }
        let disclosure = try XCTUnwrap(buttons.first { $0.title == loc.s("prefs.ai.outputModes.showAll") })
        let restoreDefaults = try XCTUnwrap(buttons.first { $0.title == loc.s("prefs.ai.output.restoreDefaults") })

        let actionLabels = Set(AITransformKind.builtInPalette.map { loc.s($0.localizationKey) })
        let popups = allSubviews(of: pane.view)
            .compactMap { $0 as? NSPopUpButton }
            .filter { actionLabels.contains($0.accessibilityLabel() ?? "") }
        XCTAssertEqual(popups.count, AITransformKind.builtInPalette.count)
        XCTAssertEqual(popups.count, 24)

        let rewritePopup = try XCTUnwrap(popups.first { $0.accessibilityLabel() == loc.s(AITransformKind.rewrite.localizationKey) })
        XCTAssertTrue(isHiddenInHierarchy(rewritePopup), "Per-action popups must be hidden while collapsed")

        // Verify all three category headers exist inside the modes card.
        let labels = allSubviews(of: pane.view).compactMap { $0 as? NSTextField }
        let labelStrings = Set(labels.map(\.stringValue))
        XCTAssertTrue(labelStrings.contains(loc.s("prefs.ai.outputModes.section.writing")))
        XCTAssertTrue(labelStrings.contains(loc.s("prefs.ai.outputModes.section.code")))
        XCTAssertTrue(labelStrings.contains(loc.s("prefs.ai.outputModes.section.formatTranslate")))

        // Default summary: 24 built-in actions, 2 Direct (proofread, removeMarkdown), 22 Preview.
        let defaultSummary = loc.s("prefs.ai.outputModes.summary.default", 24, 2, 22)
        XCTAssertTrue(
            labels.contains { $0.stringValue == defaultSummary },
            "Expected default summary '\(defaultSummary)'"
        )

        // Expand disclosure.
        trigger(disclosure)
        XCTAssertTrue(pane.isOutputModesExpanded)
        XCTAssertEqual(disclosure.title, loc.s("prefs.ai.outputModes.hideAll"))
        XCTAssertFalse(isHiddenInHierarchy(rewritePopup), "Per-action popups must be visible once expanded")

        // Override Rewrite from Preview -> Direct and verify summary + persistence.
        rewritePopup.selectItem(at: 0)
        trigger(rewritePopup)
        XCTAssertEqual(AIPreferences.outputMode(for: .rewrite), .direct)

        let customSummary = loc.s("prefs.ai.outputModes.summary.custom", 24, 3, 21, 1)
        XCTAssertTrue(
            labels.contains { $0.stringValue == customSummary },
            "Expected updated custom summary '\(customSummary)'"
        )

        // Restore Defaults resets every override and returns to the default summary.
        trigger(restoreDefaults)
        XCTAssertEqual(AIPreferences.outputMode(for: .rewrite), AITransformKind.rewrite.defaultOutputMode)
        XCTAssertTrue(
            labels.contains { $0.stringValue == defaultSummary },
            "Expected summary to return to '\(defaultSummary)' after Restore Defaults"
        )

        // Collapse disclosure again.
        trigger(disclosure)
        XCTAssertFalse(pane.isOutputModesExpanded)
        XCTAssertEqual(disclosure.title, loc.s("prefs.ai.outputModes.showAll"))
        XCTAssertTrue(isHiddenInHierarchy(rewritePopup))
    }

    func testDefaultAIPaneUnlocksFullControlsAndPersistsProviderMode() throws {
        AIPreferences.providerMode = .automatic
        let pane = AIPreferencesViewController()
        _ = pane.view
        pane.reload()

        let cards = allSubviews(of: pane.view).compactMap { $0 as? GlassCardView }
        XCTAssertEqual(cards.count, 6, "Default AI pane should unlock all 6 cards across macOS 14+")

        let popups = allSubviews(of: pane.view).compactMap { $0 as? NSPopUpButton }
        let providerPopup = try XCTUnwrap(popups.first { $0.accessibilityLabel() == loc.s("prefs.ai.provider") })
        XCTAssertEqual(providerPopup.numberOfItems, AIProviderMode.allCases.count)

        // Items carry their mode in representedObject (no tags are set), so select by mode.
        func selectMode(_ mode: AIProviderMode) throws {
            let index = try XCTUnwrap(providerPopup.itemArray.firstIndex {
                ($0.representedObject as? String) == mode.rawValue
            })
            providerPopup.selectItem(at: index)
        }
        try selectMode(.localLLM)
        trigger(providerPopup)
        XCTAssertEqual(AIPreferences.providerMode, .localLLM)

        try selectMode(.appleIntelligence)
        trigger(providerPopup)
        XCTAssertEqual(AIPreferences.providerMode, .appleIntelligence)
    }

    // MARK: - Snippets Typed Repetition card

    func testSnippetsPaneShowsTypedRepetitionCardWithDestructiveCapsuleButtonAndConsentFlow() throws {
        let pane = SnippetsPreferencesViewController()
        _ = pane.view
        pane.reload()

        let cards = allSubviews(of: pane.view).compactMap { $0 as? GlassCardView }
        XCTAssertTrue(
            cards.contains { $0.accessibilityLabel() == loc.s("prefs.snippets.repetition.card") },
            "Snippets pane must include a dedicated Typed Repetition card"
        )

        let switches = allSubviews(of: pane.view).compactMap { $0 as? NSSwitch }
        let repetitionSwitch = try XCTUnwrap(
            switches.first { $0.accessibilityLabel() == loc.s("prefs.repetition") },
            "Snippets pane must include the typed-repetition consent switch"
        )
        XCTAssertEqual(repetitionSwitch.state, .off)

        let buttons = allSubviews(of: pane.view).compactMap { $0 as? CapsuleButton }
        let forgetButton = try XCTUnwrap(
            buttons.first { $0.title == loc.s("prefs.repetition.forget") },
            "Snippets pane must style Forget What I've Typed as a CapsuleButton"
        )
        XCTAssertEqual(forgetButton.buttonStyle, .destructive)

        // Confirming the consent prompt enables typed repetition and keeps the switch on.
        var shownTitles: [String] = []
        DevTypeAlert.presenterOverride = { title, _, _, _, _, handler in
            shownTitles.append(title)
            handler?(0)
        }
        repetitionSwitch.state = .on
        trigger(repetitionSwitch)
        XCTAssertEqual(shownTitles, [loc.s("prefs.repetition.consent.title")])
        XCTAssertTrue(TypedRepetitionPreferences.isActive)
        XCTAssertEqual(repetitionSwitch.state, .on)

        // Turning it off revokes consent immediately.
        repetitionSwitch.state = .off
        trigger(repetitionSwitch)
        XCTAssertFalse(TypedRepetitionPreferences.isActive)

        // Clicking Forget What I've Typed shows the confirmation info alert.
        shownTitles.removeAll()
        trigger(forgetButton)
        XCTAssertEqual(shownTitles, [loc.s("prefs.repetition.forget")])
    }

    func testNewLocalizationKeysExistInAllShippedLanguages() {
        let keys = [
            "prefs.ai.behavior",
            "prefs.ai.typedTriggers",
            "prefs.ai.typedTriggers.hint",
            "prefs.ai.localOnly.hint",
            "prefs.ai.outputModes.summary.default",
            "prefs.ai.outputModes.summary.custom",
            "prefs.ai.outputModes.showAll",
            "prefs.ai.outputModes.hideAll",
            "prefs.ai.outputModes.section.writing",
            "prefs.ai.outputModes.section.code",
            "prefs.ai.outputModes.section.formatTranslate",
            "prefs.snippets.repetition.card"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "\(key) is missing from \(language.rawValue)")
            }
        }
    }

    // MARK: - Helpers

    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(allSubviews(of:))
    }

    private func isHiddenInHierarchy(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let node = current {
            if node.isHidden { return true }
            current = node.superview
        }
        return false
    }

    private func trigger(_ control: NSControl) {
        guard let target = control.target as? NSObject, let action = control.action else {
            XCTFail("Control \(control) is missing target or action")
            return
        }
        target.perform(action, with: control)
    }
}
