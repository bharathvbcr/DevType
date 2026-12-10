import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
private final class FakeSpeechOutputPreviewService: SpeechOutputPreviewServicing {
    var voices: [SpeechVoiceDescriptor]
    private(set) var isSpeaking: Bool = false
    var onPlaybackStateChanged: ((Bool) -> Void)?

    private(set) var previewCalls: [(text: String, configuration: SpeechOutputConfiguration)] = []
    private(set) var stopCallCount: Int = 0

    init(voices: [SpeechVoiceDescriptor] = []) {
        self.voices = voices
    }

    func availableVoices() -> [SpeechVoiceDescriptor] {
        voices
    }

    func resolvedVoice(for identifier: String?) -> SpeechVoiceDescriptor? {
        let trimmed = identifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        return voices.first { $0.identifier == trimmed }
    }

    func preview(text: String, configuration: SpeechOutputConfiguration) {
        previewCalls.append((text: text, configuration: configuration))
        isSpeaking = true
        onPlaybackStateChanged?(true)
    }

    func stop() {
        stopCallCount += 1
        if isSpeaking {
            isSpeaking = false
            onPlaybackStateChanged?(false)
        }
    }
}

@MainActor
final class SpeechOutputPopoverTests: XCTestCase {

    private let sampleVoices = [
        SpeechVoiceDescriptor(
            identifier: "com.apple.voice.compact.en-US.Alex",
            name: "Alex",
            language: "en-US"
        ),
        SpeechVoiceDescriptor(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US"
        )
    ]

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        VoicePreferences.resetAllForTesting()
    }

    override func tearDown() {
        VoicePreferences.resetAllForTesting()
        super.tearDown()
    }

    func testSummaryReflectsActiveVoiceRateAndMissingVoiceFallback() {
        let service = FakeSpeechOutputPreviewService(voices: sampleVoices)
        let pane = VoicePreferencesViewController(
            onLocalizationBlockingOperationDidEnd: nil,
            speechPreviewService: service
        )
        _ = pane.view
        pane.reload()

        let defaultVoiceTitle = LocalizationManager.shared.s("prefs.voice.speech.voice.systemDefault")
        XCTAssertTrue(pane.speechOutputSummaryLabel.stringValue.contains(defaultVoiceTitle))
        XCTAssertTrue(pane.speechOutputSummaryLabel.stringValue.contains("1.0x"))

        // Missing stored voice falls back to System Default in summary.
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.missing.Ghost"
        pane.refreshSpeechOutputSummary()
        XCTAssertTrue(pane.speechOutputSummaryLabel.stringValue.contains(defaultVoiceTitle))

        // Installed voice displays its name and updated rate.
        VoicePreferences.speechVoiceIdentifier = sampleVoices[1].identifier
        VoicePreferences.speechRate = 0.75
        pane.refreshSpeechOutputSummary()
        XCTAssertTrue(pane.speechOutputSummaryLabel.stringValue.contains("Samantha"))
        XCTAssertTrue(pane.speechOutputSummaryLabel.stringValue.contains("1.5x"))
    }

    func testPopoverControlsPersistChangesUpdateSummaryAndResetToDefaults() throws {
        let service = FakeSpeechOutputPreviewService(voices: sampleVoices)
        var summaryUpdates = 0
        var closeRequests = 0
        let popoverVC = SpeechOutputPopoverViewController(
            previewService: service,
            onPreferencesChanged: { summaryUpdates += 1 },
            onRequestClose: { closeRequests += 1 }
        )
        _ = popoverVC.view

        // System Default + 2 installed voices.
        XCTAssertEqual(popoverVC.voicePopup.numberOfItems, 3)
        XCTAssertEqual(popoverVC.voicePopup.indexOfSelectedItem, 0)

        // Select Samantha (index 2).
        popoverVC.voicePopup.selectItem(at: 2)
        popoverVC.voiceSelectionChanged(popoverVC.voicePopup)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, sampleVoices[1].identifier)

        // Adjust sliders.
        popoverVC.rateSlider.floatValue = 0.75
        popoverVC.rateSliderChanged(popoverVC.rateSlider)
        XCTAssertEqual(VoicePreferences.speechRate, 0.75, accuracy: 0.0001)
        XCTAssertEqual(popoverVC.rateValueLabel.stringValue, "1.5x")

        popoverVC.pitchSlider.floatValue = 1.3
        popoverVC.pitchSliderChanged(popoverVC.pitchSlider)
        XCTAssertEqual(VoicePreferences.speechPitch, 1.3, accuracy: 0.0001)
        XCTAssertEqual(popoverVC.pitchValueLabel.stringValue, "1.3x")

        popoverVC.volumeSlider.floatValue = 0.5
        popoverVC.volumeSliderChanged(popoverVC.volumeSlider)
        XCTAssertEqual(VoicePreferences.speechVolume, 0.5, accuracy: 0.0001)
        XCTAssertEqual(popoverVC.volumeValueLabel.stringValue, "50%")
        XCTAssertEqual(summaryUpdates, 4)

        // Preview toggles play -> stop.
        popoverVC.togglePreviewPlayback()
        XCTAssertTrue(service.isSpeaking)
        XCTAssertEqual(service.previewCalls.count, 1)
        XCTAssertEqual(service.previewCalls[0].configuration.voiceIdentifier, sampleVoices[1].identifier)
        XCTAssertEqual(
            popoverVC.previewButton.title,
            LocalizationManager.shared.s("prefs.voice.speech.stop")
        )

        // Reset stops playback and restores defaults.
        popoverVC.resetToDefaults()
        XCTAssertFalse(service.isSpeaking)
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.defaultSpeechRate, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.defaultSpeechPitch, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.defaultSpeechVolume, accuracy: 0.0001)
        XCTAssertEqual(popoverVC.voicePopup.indexOfSelectedItem, 0)
        XCTAssertEqual(
            popoverVC.previewButton.title,
            LocalizationManager.shared.s("prefs.voice.speech.preview")
        )

        // Escape key (cancelOperation) stops active preview and requests popover dismissal.
        popoverVC.togglePreviewPlayback()
        XCTAssertTrue(service.isSpeaking)
        popoverVC.cancelOperation(nil)
        XCTAssertFalse(service.isSpeaking)
        XCTAssertEqual(closeRequests, 1)
    }

    func testRetireLiveOperationsAndPopoverDidCloseStopPlaybackAndTearDownPopover() throws {
        let service = FakeSpeechOutputPreviewService(voices: sampleVoices)
        let pane = VoicePreferencesViewController(
            onLocalizationBlockingOperationDidEnd: nil,
            speechPreviewService: service
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = pane
        pane.reload()

        let configureButton = try XCTUnwrap(pane.speechOutputConfigureButton)
        pane.openSpeechOutputPopover(configureButton)
        XCTAssertNotNil(pane.speechOutputPopover)
        let popoverVC = try XCTUnwrap(pane.speechOutputPopoverController)
        _ = popoverVC.view

        popoverVC.togglePreviewPlayback()
        XCTAssertTrue(service.isSpeaking)

        // retireLiveOperations must stop playback and close the popover.
        pane.retireLiveOperations()
        XCTAssertFalse(service.isSpeaking)
        XCTAssertNil(pane.speechOutputPopover)
        XCTAssertNil(pane.speechOutputPopoverController)

        // Re-open and verify popoverDidClose stops playback and clears references.
        pane.openSpeechOutputPopover(configureButton)
        let reopenedPopover = try XCTUnwrap(pane.speechOutputPopover)
        let reopenedVC = try XCTUnwrap(pane.speechOutputPopoverController)
        _ = reopenedVC.view
        reopenedVC.togglePreviewPlayback()
        XCTAssertTrue(service.isSpeaking)

        pane.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: reopenedPopover))
        XCTAssertFalse(service.isSpeaking)
        XCTAssertNil(pane.speechOutputPopover)
        XCTAssertNil(pane.speechOutputPopoverController)

        window.close()
    }

    func testLocalizationReplacementClosesSpeechPopoverOnPreferencesHost() throws {
        let controller = PreferencesViewController(hotkeyManager: nil)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 680),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        controller.select(.voice)

        let voice = try XCTUnwrap(
            controller.children.compactMap { $0 as? VoicePreferencesViewController }.first
        )
        let configureButton = try XCTUnwrap(voice.speechOutputConfigureButton)
        voice.openSpeechOutputPopover(configureButton)
        XCTAssertNotNil(voice.speechOutputPopover)

        controller.prepareForLocalizationReplacement()
        XCTAssertNil(voice.speechOutputPopover)
        XCTAssertNil(voice.speechOutputPopoverController)

        window.close()
    }

    func testGuardrailsKeepSixVoiceCardsAndSevenPreferencesTabs() throws {
        XCTAssertEqual(PreferencesTab.allCases.count, 7)

        let voiceVCSource = try SourceTree.text(
            "Sources/DevTypeAppCore/Preferences/Voice/VoicePreferencesViewController.swift"
        )
        XCTAssertTrue(
            voiceVCSource.contains("for card in [permCard, modelsCard, optionsCard, hotkeyCard, dictCard, triggersCard]"),
            "Speech output must live inside the existing Voice options card, not as a new card."
        )
    }
}
