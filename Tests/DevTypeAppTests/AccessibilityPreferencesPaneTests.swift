import AppKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

@MainActor
final class AccessibilityPreferencesPaneTests: XCTestCase {

    /// Stands in for every live setting the pane can change, so nothing here reaches
    /// `UserDefaults.standard`, the speakers or System Settings.
    private final class FakeSettings {
        var system = DevTypeAccessibility.SystemDisplayOptions()
        var assistive: [AccessibilityPreferencesViewController.AssistiveTechnology] = []
        var undoEnabled = true
        var undoWindow: TimeInterval?
        var wait: TimeInterval?
        var verbosity = VoiceOverFeedbackVerbosity.all
        var soundFeedback = true
        var previews = 0
        var previewStyle = AIPreviewStyle.automatic
        var systemOpens = 0
        var recoveryOpens = 0
        var openedTabs: [PreferencesTab] = []

        var environment: AccessibilityPreferencesViewController.Environment {
            AccessibilityPreferencesViewController.Environment(
                systemDisplayOptions: { self.system },
                assistiveTechnologies: { self.assistive },
                isExpansionUndoEnabled: { self.undoEnabled },
                undoWindow: { self.undoWindow ?? InjectTiming.undoExpansionWindow },
                setUndoWindow: { self.undoWindow = $0 },
                shorterTriggerWait: { self.wait ?? EventTapEngine.defaultPrefixDebounceInterval },
                setShorterTriggerWait: { self.wait = $0 },
                expansionVerbosity: { self.verbosity },
                setExpansionVerbosity: { self.verbosity = $0 },
                isSoundFeedbackEnabled: { self.soundFeedback },
                setSoundFeedbackEnabled: { self.soundFeedback = $0 },
                previewSoundCues: { self.previews += 1 },
                aiPreviewStyle: { self.previewStyle },
                setAIPreviewStyle: { self.previewStyle = $0 },
                openSystemAccessibilityOptions: {
                    self.systemOpens += 1
                    return true
                },
                openPermissionRecovery: { self.recoveryOpens += 1 },
                openPreferencesTab: { self.openedTabs.append($0) }
            )
        }
    }

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var originalDisplayDefaults: UserDefaults!
    private var originalCueDefaults: UserDefaults!
    private var settings: FakeSettings!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "devtype-accessibility-pane-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        originalDisplayDefaults = AccessibilityDisplayPreferences.defaults
        originalCueDefaults = VoiceSoundCuePreferences.defaults
        AccessibilityDisplayPreferences.defaults = defaults
        VoiceSoundCuePreferences.defaults = defaults
        settings = FakeSettings()
        ThemeEngine.shared.resetSimulation()
    }

    override func tearDown() {
        AccessibilityDisplayPreferences.defaults = originalDisplayDefaults
        VoiceSoundCuePreferences.defaults = originalCueDefaults
        defaults.removePersistentDomain(forName: suiteName)
        ThemeEngine.shared.resetSimulation()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makePane() -> AccessibilityPreferencesViewController {
        let pane = AccessibilityPreferencesViewController(environment: settings.environment)
        pane.loadView()
        pane.reload()
        return pane
    }

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    private func control<Control: NSView>(
        _ type: Control.Type,
        labeled key: String,
        in pane: NSViewController,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> Control {
        let label = LocalizationManager.shared.s(key)
        return try XCTUnwrap(
            descendants(pane.view).compactMap { $0 as? Control }.first { $0.accessibilityLabel() == label },
            "No \(type) labeled \(label)",
            file: file,
            line: line
        )
    }

    private func choose(_ index: Int, in popup: NSPopUpButton) throws {
        popup.selectItem(at: index)
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(popup.action), to: popup.target, from: popup))
    }

    private func set(_ toggle: NSSwitch, on: Bool) throws {
        toggle.state = on ? .on : .off
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(toggle.action), to: toggle.target, from: toggle))
    }

    private func drag(_ row: AccessibleSliderRow, to value: Double) throws {
        row.slider.doubleValue = value
        XCTAssertTrue(
            NSApplication.shared.sendAction(try XCTUnwrap(row.slider.action), to: row.slider.target, from: row.slider)
        )
    }

    // MARK: - Display

    func testTextSizePopupStoresTheScaleAndReflowsOpenLabels() throws {
        let pane = makePane()
        let label = DevTypeTheme.makeLabel("Sample", style: .body, color: .labelColor)
        let standardSize = try XCTUnwrap(label.font).pointSize
        let popup = try control(NSPopUpButton.self, labeled: "prefs.accessibility.textSize", in: pane)
        XCTAssertEqual(popup.itemTitles.dropFirst(), ["110%", "125%", "150%"])
        XCTAssertEqual(popup.indexOfSelectedItem, 0)

        try choose(3, in: popup)
        XCTAssertEqual(AccessibilityDisplayPreferences.textScale, 1.5)
        XCTAssertEqual(ThemeEngine.shared.snapshot.textScale, 1.5)
        XCTAssertGreaterThan(try XCTUnwrap(label.font).pointSize, standardSize)

        try choose(0, in: popup)
        XCTAssertNil(AccessibilityDisplayPreferences.textScale)
        XCTAssertEqual(try XCTUnwrap(label.font).pointSize, standardSize)
    }

    func testOverridesStillWinOverStoredPreferences() {
        AccessibilityDisplayPreferences.textScale = 1.5
        AccessibilityDisplayPreferences.reduceMotion = true
        XCTAssertTrue(DevTypeAccessibility.reduceMotion)
        XCTAssertTrue(ThemeEngine.shared.snapshot.reduceMotion)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.1, reduceMotion: false))
        XCTAssertFalse(DevTypeAccessibility.reduceMotion)
        XCTAssertEqual(ThemeEngine.shared.snapshot.textScale, 1.1)

        ThemeEngine.shared.resetSimulation()
        XCTAssertTrue(AccessibilityDisplayPreferences.reduceMotion, "resetting a simulation keeps the stored choice")
        XCTAssertEqual(ThemeEngine.shared.snapshot.textScale, 1.5)
    }

    func testDisplaySwitchAddsContrastForDevTypeOnly() throws {
        let pane = makePane()
        let toggle = try control(NSSwitch.self, labeled: "prefs.accessibility.increaseContrast", in: pane)
        XCTAssertTrue(toggle.isEnabled)

        try set(toggle, on: true)
        XCTAssertTrue(AccessibilityDisplayPreferences.increaseContrast)
        XCTAssertTrue(ThemeEngine.shared.snapshot.increaseContrast)
        XCTAssertEqual(toggle.state, .on)
    }

    func testDisplaySwitchIsOnAndLockedWhileMacOSAlreadyAsksForIt() throws {
        settings.system.reduceMotion = true
        let pane = makePane()
        let toggle = try control(NSSwitch.self, labeled: "prefs.accessibility.reduceMotion", in: pane)
        XCTAssertEqual(toggle.state, .on)
        XCTAssertFalse(toggle.isEnabled)
        XCTAssertEqual(
            toggle.accessibilityHelp(),
            LocalizationManager.shared.s("prefs.accessibility.onInSystemSettings")
        )
        XCTAssertFalse(AccessibilityDisplayPreferences.reduceMotion, "showing the system value must not store it")

        settings.system.reduceMotion = false
        ThemeEngine.shared.refreshFromSystem()
        XCTAssertEqual(toggle.state, .off)
        XCTAssertTrue(toggle.isEnabled)
    }

    // MARK: - Speech, timing, sound

    func testSpokenFeedbackControlsStoreTheirChoices() throws {
        let pane = makePane()
        try choose(1, in: control(NSPopUpButton.self, labeled: "prefs.general.voiceOverFeedback", in: pane))
        XCTAssertEqual(settings.verbosity, .errorsAndUndoOnly)

        let speech = try control(NSPopUpButton.self, labeled: "prefs.accessibility.messageSpeech", in: pane)
        XCTAssertEqual(speech.numberOfItems, 2, "there is deliberately no off")
        try choose(1, in: speech)
        XCTAssertEqual(AccessibilityDisplayPreferences.messageSpeech, .warningsAndErrors)

        try set(control(NSSwitch.self, labeled: "prefs.accessibility.shortcutHints", in: pane), on: false)
        XCTAssertFalse(AccessibilityDisplayPreferences.speaksShortcutHints)
    }

    func testTimingSlidersStoreValuesSpeakUnitsAndReset() throws {
        let pane = makePane()
        try drag(pane.undoSliderForTesting, to: 4)
        try drag(pane.waitSliderForTesting, to: 1)
        XCTAssertEqual(try XCTUnwrap(settings.undoWindow), 4, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(settings.wait), 1, accuracy: 0.001)
        XCTAssertEqual(
            pane.undoSliderForTesting.slider.accessibilityValueDescription(),
            LocalizationManager.shared.s("prefs.accessibility.seconds", 4.0)
        )
        XCTAssertEqual(
            pane.waitSliderForTesting.slider.accessibilityValueDescription(),
            LocalizationManager.shared.s("prefs.accessibility.milliseconds", 1_000)
        )
        try choose(2, in: control(NSPopUpButton.self, labeled: "prefs.accessibility.messageDuration", in: pane))
        XCTAssertEqual(AccessibilityDisplayPreferences.messageDuration, .longest)

        var announced: [String] = []
        pane.statusAnnouncer = PreferencesStatusAnnouncer { message, _ in announced.append(message) }
        let reset = try control(CapsuleButton.self, labeled: "prefs.accessibility.timing.reset", in: pane)
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(reset.action), to: reset.target, from: reset))
        XCTAssertNil(settings.undoWindow)
        XCTAssertNil(settings.wait)
        XCTAssertEqual(AccessibilityDisplayPreferences.messageDuration, .standard)
        XCTAssertEqual(pane.undoSliderForTesting.slider.doubleValue, InjectTiming.undoExpansionWindow, accuracy: 0.001)
        XCTAssertEqual(announced.count, 1)
    }

    func testUndoSliderIsDisabledWhileBackspaceUndoIsOff() {
        settings.undoEnabled = false
        let pane = makePane()
        XCTAssertFalse(pane.undoSliderForTesting.slider.isEnabled)
        settings.undoEnabled = true
        pane.reload()
        XCTAssertTrue(pane.undoSliderForTesting.slider.isEnabled)
    }

    func testSoundControlsShareTheVoiceSettingAndPreviewOnce() async throws {
        let pane = makePane()
        try set(control(NSSwitch.self, labeled: "prefs.accessibility.sound.dictation", in: pane), on: false)
        XCTAssertFalse(settings.soundFeedback)
        try set(control(NSSwitch.self, labeled: "prefs.accessibility.sound.alert", in: pane), on: true)
        XCTAssertTrue(VoiceSoundCuePreferences.usesSystemAlertSound)

        let preview = try control(CapsuleButton.self, labeled: "prefs.accessibility.sound.preview", in: pane)
        let action = try XCTUnwrap(preview.action)
        NSApplication.shared.sendAction(action, to: preview.target, from: preview)
        NSApplication.shared.sendAction(action, to: preview.target, from: preview)
        let deadline = Date().addingTimeInterval(5)
        while settings.previews == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(settings.previews, 1, "a second press while a preview plays is ignored")
    }

    // MARK: - Assistive technology and links

    func testDetectedAssistiveTechnologyIsNamed() {
        let loc = LocalizationManager.shared
        let pane = makePane()
        XCTAssertEqual(pane.detectedLabelForTesting.stringValue, loc.s("prefs.accessibility.assistive.none"))
        settings.assistive = [.voiceOver, .switchControl]
        pane.reload()
        XCTAssertTrue(
            pane.detectedLabelForTesting.stringValue.contains(loc.s("prefs.accessibility.assistive.switchControl"))
        )
    }

    func testAIPreviewStyleAndLinks() throws {
        let pane = makePane()
        try choose(1, in: control(NSPopUpButton.self, labeled: "prefs.accessibility.aiResults", in: pane))
        XCTAssertEqual(settings.previewStyle, .alwaysFullPanel)

        for key in [
            "prefs.accessibility.openSystem",
            "prefs.accessibility.checkPermission",
            "prefs.accessibility.openHotkeys"
        ] {
            let button = try control(CapsuleButton.self, labeled: key, in: pane)
            XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(button.action), to: button.target, from: button))
        }
        XCTAssertEqual(settings.systemOpens, 1)
        XCTAssertEqual(settings.recoveryOpens, 1)
        XCTAssertEqual(settings.openedTabs, [.hotkeys])
    }

    // MARK: - Layout

    func testRowsFitTheNarrowestWindowAt150Percent() throws {
        AccessibilityDisplayPreferences.textScale = 1.5
        let pane = makePane()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 560),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 560))
        window.contentView = host
        host.addSubview(pane.view)
        NSLayoutConstraint.activate([
            pane.view.topAnchor.constraint(equalTo: host.topAnchor),
            pane.view.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            pane.view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            pane.view.widthAnchor.constraint(equalToConstant: 460)
        ])
        host.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()

        let rows = descendants(pane.view).compactMap { $0 as? PreferenceRowView }
        XCTAssertFalse(rows.isEmpty)
        for row in rows {
            for view in row.subviews {
                XCTAssertGreaterThanOrEqual(view.frame.minX, -4, "\(view) starts outside its row")
                XCTAssertLessThanOrEqual(view.frame.maxX, row.bounds.maxX + 4, "\(view) runs past its row")
            }
        }
        let bars = descendants(pane.view).compactMap { $0 as? AdaptiveButtonBar }
        XCTAssertFalse(bars.isEmpty)
        for button in bars.flatMap(\.arrangedButtons) {
            let bar = try XCTUnwrap(button.superview)
            XCTAssertLessThanOrEqual(button.frame.maxX, bar.bounds.maxX + 0.5, "a button runs past its bar")
        }
    }

    func testEmptyStateSubtitleWidensWithTextSize() {
        let subtitle = NSTextField(wrappingLabelWithString: "Subtitle")
        let constraint = subtitle.dtBindMaxWidth(base: 280)
        XCTAssertEqual(constraint.constant, ThemeEngine.shared.snapshot.scaled(280))
        AccessibilityDisplayPreferences.textScale = 1.5
        XCTAssertEqual(constraint.constant, 420)
    }
}
