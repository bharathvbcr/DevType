import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

private final class SpySpeechSynthesizer: SpeechSynthesizing {
    var voices: [SpeechVoiceDescriptor]
    private(set) var availableVoicesCallCount = 0
    private(set) var spokenRequests: [SpeechSynthesisRequest] = []
    private(set) var stopSpeakingCallCount = 0
    private(set) var isSpeaking = false
    var onPlaybackStateChanged: ((Bool) -> Void)?

    init(voices: [SpeechVoiceDescriptor]) {
        self.voices = voices
    }

    func availableVoices() -> [SpeechVoiceDescriptor] {
        availableVoicesCallCount += 1
        return voices
    }

    func speak(_ request: SpeechSynthesisRequest) {
        spokenRequests.append(request)
        isSpeaking = true
        onPlaybackStateChanged?(true)
    }

    func stopSpeaking() {
        stopSpeakingCallCount += 1
        let wasSpeaking = isSpeaking
        isSpeaking = false
        if wasSpeaking {
            onPlaybackStateChanged?(false)
        }
    }
}

@MainActor
final class SpeechPreferencesViewControllerTests: XCTestCase {

    private let sampleVoices: [SpeechVoiceDescriptor] = [
        SpeechVoiceDescriptor(identifier: "com.apple.voice.en.samantha", name: "Samantha", language: "en-US"),
        SpeechVoiceDescriptor(identifier: "com.apple.voice.ja.kyoko", name: "Kyoko", language: "ja-JP"),
        SpeechVoiceDescriptor(identifier: "com.apple.voice.ko.yuna", name: "Yuna", language: "ko-KR")
    ]

    override func setUp() {
        super.setUp()
        SpeechPreferences.resetAllForTesting()
    }

    override func tearDown() {
        SpeechPreferences.resetAllForTesting()
        super.tearDown()
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func sendAction(of control: NSControl) throws {
        let action = try XCTUnwrap(control.action)
        XCTAssertTrue(NSApp.sendAction(action, to: control.target, from: control))
    }

    // MARK: - Routing, Shortcuts & Accessibility

    func testSpeechTabExistsWithLocalizedMetadataAndSidebarShortcutsMatchVisibleOrder() {
        _ = NSApplication.shared
        XCTAssertTrue(PreferencesTab.allCases.contains(.speech))
        XCTAssertTrue(PreferencesTab.visibleCases.contains(.speech))
        XCTAssertFalse(PreferencesTab.speech.title.isEmpty)
        XCTAssertNotEqual(PreferencesTab.speech.title, "prefs.tab.speech")
        XCTAssertFalse(PreferencesTab.speech.subtitle.isEmpty)
        XCTAssertNotEqual(PreferencesTab.speech.subtitle, "prefs.tab.speech.subtitle")
        XCTAssertEqual(PreferencesTab.speech.symbol, "speaker.wave.2")

        let spy = SpySpeechSynthesizer(voices: sampleVoices)
        let controller = PreferencesViewController(hotkeyManager: nil, speechService: spy)
        let navRows = descendants(of: controller.view).compactMap { $0 as? SidebarNavRow }
        let visible = PreferencesTab.visibleCases

        XCTAssertEqual(navRows.count, visible.count)
        for (index, (row, tab)) in zip(navRows, visible).enumerated() {
            XCTAssertEqual(row.tab, tab)
            XCTAssertEqual(row.keyEquivalent, String(index + 1))
            XCTAssertEqual(row.keyEquivalentModifierMask, [.command])
            XCTAssertEqual(row.accessibilityLabel(), tab.title)
        }
    }

    func testSpeechPaneIsLazilyBuiltOnlyWhenSelected() {
        _ = NSApplication.shared
        let spy = SpySpeechSynthesizer(voices: sampleVoices)
        let controller = PreferencesViewController(hotkeyManager: nil, speechService: spy)
        _ = controller.view
        defer { controller.viewWillDisappear() }

        XCTAssertEqual(
            spy.availableVoicesCallCount,
            0,
            "Opening Preferences on Home must not enumerate local speech voices eagerly"
        )
        XCTAssertNil(controller.paneReloadCounts[.speech])

        controller.select(.general)
        XCTAssertEqual(spy.availableVoicesCallCount, 0)

        controller.select(.speech)
        XCTAssertGreaterThan(
            spy.availableVoicesCallCount,
            0,
            "Opening the Speech tab must lazily build the pane and enumerate voices"
        )
        XCTAssertEqual(controller.paneReloadCounts[.speech], 1)
    }

    // MARK: - Voice Filtering, Fallback & Cadence Controls

    func testLocaleFilteringUpdatesVoicePopupAndFallsBackToSystemDefaultForMissingVoice() throws {
        _ = NSApplication.shared
        SpeechPreferences.voiceIdentifier = "com.apple.voice.missing.removed"
        let spy = SpySpeechSynthesizer(voices: sampleVoices)
        let pane = SpeechPreferencesViewController(speechService: spy)
        _ = pane.view
        pane.reload()

        // Missing saved voice falls back to System Default (index 0).
        XCTAssertEqual(pane.voicePopup.indexOfSelectedItem, 0)
        XCTAssertEqual(pane.voicePopup.numberOfItems, 1 + sampleVoices.count)

        // Filter to ja-JP.
        let jaIndex = try XCTUnwrap(
            (0..<pane.localeFilterPopup.numberOfItems).first {
                (pane.localeFilterPopup.item(at: $0)?.representedObject as? String) == "ja-JP"
            }
        )
        pane.localeFilterPopup.selectItem(at: jaIndex)
        try sendAction(of: pane.localeFilterPopup)

        XCTAssertEqual(SpeechPreferences.localeFilter, "ja-JP")
        XCTAssertEqual(pane.voicePopup.numberOfItems, 2) // System Default + Kyoko
        XCTAssertEqual(
            pane.voicePopup.item(at: 1)?.representedObject as? String,
            "com.apple.voice.ja.kyoko"
        )

        // Pick Kyoko and verify persistence.
        pane.voicePopup.selectItem(at: 1)
        try sendAction(of: pane.voicePopup)
        XCTAssertEqual(SpeechPreferences.voiceIdentifier, "com.apple.voice.ja.kyoko")
    }

    func testCadenceSlidersPersistAndResetButtonRestoresDefaults() throws {
        _ = NSApplication.shared
        let spy = SpySpeechSynthesizer(voices: sampleVoices)
        let pane = SpeechPreferencesViewController(speechService: spy)
        _ = pane.view
        pane.reload()

        pane.rateSlider.doubleValue = 0.72
        try sendAction(of: pane.rateSlider)
        pane.pitchSlider.doubleValue = 1.45
        try sendAction(of: pane.pitchSlider)
        pane.volumeSlider.doubleValue = 0.60
        try sendAction(of: pane.volumeSlider)

        XCTAssertEqual(SpeechPreferences.speakingRate, 0.72, accuracy: 0.01)
        XCTAssertEqual(SpeechPreferences.pitchMultiplier, 1.45, accuracy: 0.01)
        XCTAssertEqual(SpeechPreferences.volume, 0.60, accuracy: 0.01)

        // Start a preview, then click Reset — preview must stop and cadence must reset.
        let previewButton = try XCTUnwrap(pane.previewButton)
        let resetButton = try XCTUnwrap(pane.resetButton)
        previewButton.performClick(nil)
        XCTAssertTrue(pane.isPreviewPlaying)

        resetButton.performClick(nil)

        XCTAssertFalse(pane.isPreviewPlaying)
        XCTAssertFalse(spy.isSpeaking)
        XCTAssertEqual(SpeechPreferences.speakingRate, SpeechPreferences.defaultSpeakingRate, accuracy: 0.001)
        XCTAssertEqual(SpeechPreferences.pitchMultiplier, SpeechPreferences.defaultPitchMultiplier, accuracy: 0.001)
        XCTAssertEqual(SpeechPreferences.volume, SpeechPreferences.defaultVolume, accuracy: 0.001)
    }

    // MARK: - Preview Lifecycle Cleanup

    func testPreviewStopsOnSecondClickTabSwitchWindowCloseAndLocalizationRebuild() throws {
        _ = NSApplication.shared
        let spy = SpySpeechSynthesizer(voices: sampleVoices)
        let controller = PreferencesViewController(hotkeyManager: nil, speechService: spy)
        _ = controller.view
        controller.select(.speech)

        let speechPane = try XCTUnwrap(
            controller.children.compactMap { $0 as? SpeechPreferencesViewController }.first
        )
        let previewButton = try XCTUnwrap(speechPane.previewButton)

        // 1. Play and Stop via button toggle.
        previewButton.performClick(nil)
        XCTAssertTrue(speechPane.isPreviewPlaying)
        XCTAssertEqual(spy.spokenRequests.count, 1)
        XCTAssertEqual(previewButton.title, LocalizationManager.shared.s("prefs.speech.preview.stop"))

        previewButton.performClick(nil)
        XCTAssertFalse(speechPane.isPreviewPlaying)
        XCTAssertFalse(spy.isSpeaking)
        XCTAssertEqual(previewButton.title, LocalizationManager.shared.s("prefs.speech.preview.play"))

        // 2. Play then switch away to another tab.
        previewButton.performClick(nil)
        XCTAssertTrue(spy.isSpeaking)
        controller.select(.voice)
        XCTAssertFalse(spy.isSpeaking, "Switching away from Speech tab must stop preview audio")
        XCTAssertFalse(speechPane.isPreviewPlaying)

        // 3. Play then close window (viewWillDisappear).
        controller.select(.speech)
        previewButton.performClick(nil)
        XCTAssertTrue(spy.isSpeaking)
        controller.viewWillDisappear()
        XCTAssertFalse(spy.isSpeaking, "Closing Preferences must stop preview audio")

        // 4. Play then prepareForLocalizationReplacement.
        previewButton.performClick(nil)
        XCTAssertTrue(spy.isSpeaking)
        controller.prepareForLocalizationReplacement()
        XCTAssertFalse(spy.isSpeaking, "Live language rebuild must stop preview audio")
    }

    func testLocalizationStatePreservesSelectedSpeechTabAndScrollOrigin() {
        _ = NSApplication.shared
        let spy = SpySpeechSynthesizer(voices: sampleVoices)
        let state = PreferencesLocalizationState(
            selectedTab: .speech,
            macroArgument: "",
            aiAllowlistBundleID: "",
            voiceDictionarySpoken: "",
            voiceDictionaryReplacement: "",
            voiceTriggerPhrase: "",
            geminiAPIKey: "",
            localLLMEndpoint: "",
            localLLMModel: "",
            scrollOrigins: [.speech: NSPoint(x: 0, y: 0)]
        )
        let controller = PreferencesViewController(
            hotkeyManager: nil,
            restorationState: state,
            speechService: spy
        )
        _ = controller.view
        defer { controller.viewWillDisappear() }

        let restored = controller.localizationState()
        XCTAssertEqual(restored.selectedTab, .speech)
        XCTAssertNotNil(restored.scrollOrigins[.speech])
    }
}
