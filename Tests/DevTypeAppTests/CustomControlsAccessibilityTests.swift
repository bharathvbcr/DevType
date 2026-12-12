import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class CustomControlsAccessibilityTests: XCTestCase {
    private var savedLanguage: AppLanguage = .en

    override func setUp() {
        super.setUp()
        savedLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        LocalizationManager.shared.language = savedLanguage
        super.tearDown()
    }

    // MARK: - Helpers

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func keyEvent(
        keyCode: Int,
        modifiers: NSEvent.ModifierFlags = [],
        characters: String = ""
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
                keyCode: UInt16(keyCode)
            )
        )
    }

    private final class SplitActionTarget: NSObject {
        var primaryCount = 0
        var disclosureCount = 0

        @objc func handlePrimary() {
            primaryCount += 1
        }

        @objc func handleDisclosure() {
            disclosureCount += 1
        }
    }

    // MARK: - SplitCapsuleButton

    func testSplitCapsuleButtonSupportsKeyboardFocusAndActions() throws {
        _ = NSApplication.shared
        let target = SplitActionTarget()
        let button = SplitCapsuleButton(
            title: "New Snippet",
            symbol: "plus",
            disclosureTooltip: "Add from Template",
            target: target,
            primaryAction: #selector(SplitActionTarget.handlePrimary),
            disclosureAction: #selector(SplitActionTarget.handleDisclosure)
        )

        XCTAssertTrue(button.acceptsFirstResponder)
        XCTAssertTrue(button.canBecomeKeyView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView?.addSubview(button)
        button.needsDisplay = false
        XCTAssertTrue(window.makeFirstResponder(button))
        XCTAssertTrue(window.firstResponder === button)
        XCTAssertTrue(button.needsDisplay)

        button.keyDown(with: try keyEvent(keyCode: kVK_Space, characters: " "))
        XCTAssertEqual(target.primaryCount, 1)
        XCTAssertEqual(target.disclosureCount, 0)

        button.keyDown(with: try keyEvent(keyCode: kVK_Return, characters: "\r"))
        XCTAssertEqual(target.primaryCount, 2)
        XCTAssertEqual(target.disclosureCount, 0)

        button.keyDown(with: try keyEvent(keyCode: kVK_DownArrow))
        XCTAssertEqual(target.primaryCount, 2)
        XCTAssertEqual(target.disclosureCount, 1)

        XCTAssertTrue(button.accessibilityPerformPress())
        XCTAssertEqual(target.primaryCount, 3)

        button.needsDisplay = false
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertTrue(button.needsDisplay)
    }

    // MARK: - ShortcutRecorderView

    func testShortcutRecorderAccessibilityPerformPressArmsAndFocuses() {
        _ = NSApplication.shared
        let recorder = ShortcutRecorderView(
            shortcut: nil,
            accessibilityLabel: "Command Palette"
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView?.addSubview(recorder)

        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(recorder.accessibilityLabel(), "Command Palette")
        XCTAssertTrue(recorder.accessibilityPerformPress())
        XCTAssertTrue(window.firstResponder === recorder)
        XCTAssertTrue(recorder.isRecording)
    }

    func testShortcutRecorderBareKeyShowsLocalizedNeedsModifierErrorAcrossLanguages() throws {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared

        for language in AppLanguage.concreteCases {
            loc.language = language
            let recorder = ShortcutRecorderView(
                shortcut: nil,
                accessibilityLabel: loc.s("prefs.hotkeys.inlineSearch")
            )
            XCTAssertTrue(recorder.accessibilityPerformPress())

            recorder.keyDown(with: try keyEvent(keyCode: kVK_ANSI_A, modifiers: [], characters: "a"))

            let expected = loc.s("shortcut.needsModifier")
            XCTAssertTrue(recorder.isRecording, "Bare key should keep recorder armed in \(language.rawValue)")
            XCTAssertEqual(recorder.errorMessage, expected)
            XCTAssertEqual(recorder.accessibilityValue() as? String, expected)

            recorder.keyDown(with: try keyEvent(keyCode: kVK_Escape))
            XCTAssertFalse(recorder.isRecording)
            XCTAssertNil(recorder.errorMessage)
        }
    }

    func testAllFivePreferencesShortcutPickersHaveDistinctLocalizedLabels() throws {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        loc.language = .en

        let hotkeys = HotkeysPreferencesViewController()
        let voice = VoicePreferencesViewController()
        let ai = AIPreferencesViewController()

        let hotkeysRecorders = descendants(of: hotkeys.view).compactMap { $0 as? ShortcutRecorderView }
        let voiceRecorders = descendants(of: voice.view).compactMap { $0 as? ShortcutRecorderView }
        let aiRecorders = descendants(of: ai.view).compactMap { $0 as? ShortcutRecorderView }

        XCTAssertEqual(hotkeysRecorders.count, 3)
        XCTAssertEqual(voiceRecorders.count, 1)
        XCTAssertEqual(aiRecorders.count, 1)

        let allRecorders = hotkeysRecorders + voiceRecorders + aiRecorders
        let labels = allRecorders.compactMap { $0.accessibilityLabel() }
        XCTAssertEqual(labels.count, 5)
        XCTAssertEqual(Set(labels).count, 5, "All 5 shortcut pickers must expose distinct VoiceOver labels")
        XCTAssertEqual(
            Set(labels),
            Set([
                loc.s("prefs.hotkeys.inlineSearch"),
                loc.s("prefs.hotkeys.speakSelection"),
                loc.s("prefs.hotkeys.macros"),
                loc.s("prefs.voice.triggerKey"),
                loc.s("prefs.ai.hotkey")
            ])
        )

        for recorder in allRecorders {
            XCTAssertTrue(recorder.accessibilityPerformPress())
            XCTAssertTrue(recorder.isRecording)
        }
    }

    // MARK: - Home controls

    func testHomeBannerAndSnippetRowRedrawOnFocusChanges() {
        _ = NSApplication.shared
        let banner = HomeInteractiveBannerButton()
        let snippet = SnippetModel(title: "Sig", triggerKeyword: ":sig", replacementText: "Best,")
        let row = HomeSnippetRowButton(snippet: snippet, tooltip: "Open", target: nil, action: nil)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView?.addSubview(banner)
        window.contentView?.addSubview(row)

        banner.needsDisplay = false
        row.needsDisplay = false

        XCTAssertTrue(window.makeFirstResponder(banner))
        XCTAssertTrue(window.firstResponder === banner)
        XCTAssertTrue(banner.needsDisplay)

        banner.needsDisplay = false
        XCTAssertTrue(window.makeFirstResponder(row))
        XCTAssertTrue(window.firstResponder === row)
        XCTAssertTrue(banner.needsDisplay)
        XCTAssertTrue(row.needsDisplay)
    }

    func testHomeIncompleteChecklistRowsExposeSingleFocusableButtonWithCombinedLabel() throws {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        loc.language = .en

        let suiteName = "com.devtype.tests.checklistA11y.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        let home = HomeViewController(
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {}
        )
        home.view.frame = NSRect(x: 0, y: 0, width: 760, height: 640)
        home.view.layoutSubtreeIfNeeded()
        home.refresh()

        let dismissButton = try XCTUnwrap(
            descendants(of: home.view)
                .compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString("dismissChecklistTapped") }
        )
        let cardContent = try XCTUnwrap(dismissButton.superview?.superview)
        let checklistButtons = descendants(of: cardContent)
            .compactMap { $0 as? NSButton }
            .filter { $0 !== dismissButton }

        // 3 incomplete steps -> exactly 1 focusable NSButton per row (no duplicate title button).
        XCTAssertEqual(checklistButtons.count, 3)

        let expectedTitles = [
            loc.s("home.checklist.step.expand"),
            loc.s("home.checklist.step.createSnippet"),
            loc.s("home.checklist.step.searchPalette")
        ]
        for (button, stepTitle) in zip(checklistButtons, expectedTitles) {
            let axLabel = try XCTUnwrap(button.accessibilityLabel())
            XCTAssertTrue(
                axLabel.contains(stepTitle),
                "Action button accessibility label \"\(axLabel)\" should include step title \"\(stepTitle)\""
            )
        }
    }
}
