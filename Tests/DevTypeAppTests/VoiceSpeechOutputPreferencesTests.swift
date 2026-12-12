import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

private final class MockSpeechSynthesizer: SpeechSynthesizing, @unchecked Sendable {
    private let lock = UnfairLock()
    var voices: [SpeechVoiceDescriptor]
    private var speakingStorage = false
    private var stateHandlerStorage: (@MainActor @Sendable (Bool) -> Void)?
    private var spokenUtterancesStorage: [(text: String, configuration: SpeechOutputConfiguration)] = []
    private var stopCallCountStorage = 0

    init(voices: [SpeechVoiceDescriptor] = [
        SpeechVoiceDescriptor(identifier: "com.apple.voice.en-US.Samantha", name: "Samantha", language: "en-US"),
        SpeechVoiceDescriptor(identifier: "com.apple.voice.ja-JP.Kyoko", name: "Kyoko", language: "ja-JP")
    ]) {
        self.voices = voices
    }

    var isSpeaking: Bool {
        lock.withLock { speakingStorage }
    }

    var onSpeakingStateChanged: (@MainActor @Sendable (Bool) -> Void)? {
        get { lock.withLock { stateHandlerStorage } }
        set { lock.withLock { stateHandlerStorage = newValue } }
    }

    var spokenUtterances: [(text: String, configuration: SpeechOutputConfiguration)] {
        lock.withLock { spokenUtterancesStorage }
    }

    var stopCallCount: Int {
        lock.withLock { stopCallCountStorage }
    }

    func availableVoices() async -> [SpeechVoiceDescriptor] {
        voices
    }

    @discardableResult
    func speak(_ text: String, configuration: SpeechOutputConfiguration) async throws -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let handler = lock.withLock { () -> (@MainActor @Sendable (Bool) -> Void)? in
            spokenUtterancesStorage.append((text: text, configuration: configuration))
            speakingStorage = true
            return stateHandlerStorage
        }
        if let handler {
            await MainActor.run {
                handler(true)
            }
        }
        return true
    }

    func stop() async {
        let (wasSpeaking, handler) = lock.withLock { () -> (Bool, (@MainActor @Sendable (Bool) -> Void)?) in
            stopCallCountStorage += 1
            let active = speakingStorage
            speakingStorage = false
            return (active, stateHandlerStorage)
        }
        if wasSpeaking, let handler {
            await MainActor.run {
                handler(false)
            }
        }
    }

    @MainActor
    func simulateFinish() {
        let handler = lock.withLock { () -> (@MainActor @Sendable (Bool) -> Void)? in
            guard speakingStorage else { return nil }
            speakingStorage = false
            return stateHandlerStorage
        }
        handler?(false)
    }
}

private final class PreferencesFakeSpeechBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    struct SpokenCall: Equatable, Sendable {
        let text: String
        let voiceIdentifier: String
        let generation: SessionGeneration
    }

    private let lock = UnfairLock()
    private let voices: [SynthesisVoiceCandidate]
    private var eventHandler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?
    private var spokenCallsStorage: [SpokenCall] = []
    private var stopCountStorage = 0

    init(voices: [SynthesisVoiceCandidate]) {
        self.voices = voices
    }

    var spokenCalls: [SpokenCall] {
        lock.withLock { spokenCallsStorage }
    }

    var stopCount: Int {
        lock.withLock { stopCountStorage }
    }

    func setEventHandler(_ handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?) {
        lock.withLock { eventHandler = handler }
    }

    func availableVoices() -> [SynthesisVoiceCandidate] {
        voices
    }

    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        _ = (rate, pitchMultiplier, volume)
        lock.withLock {
            spokenCallsStorage.append(
                SpokenCall(text: text, voiceIdentifier: voiceIdentifier, generation: generation)
            )
        }
        return true
    }

    func pause() -> Bool { true }
    func resume() -> Bool { true }

    @discardableResult
    func stopImmediately() -> Bool {
        lock.withLock {
            stopCountStorage += 1
            return true
        }
    }
}

@MainActor
final class VoiceSpeechOutputPreferencesTests: XCTestCase {
    private var savedLanguage: Any?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedLanguage = LanguageDefaultsFixture.current()
        LocalizationManager.shared.language = .en
        VoicePreferences.resetAllForTesting()
    }

    override func tearDown() {
        VoicePreferences.resetAllForTesting()
        LanguageDefaultsFixture.restore(savedLanguage)
        super.tearDown()
    }

    private func makeIsolatedRecorder() -> VoiceDiagnosticsRecorder {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-prefs-tts-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return VoiceDiagnosticsRecorder(
            traceURL: dir.appendingPathComponent("voice-trace.jsonl"),
            terminalManifestURL: dir.appendingPathComponent("voice-terminal-manifest.json")
        )
    }

    func testVoicePopupFallsBackToSystemDefaultWhenStoredVoiceIsMissing() async {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.removed.Ghost"
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()
        await controller.voiceSpeechLoadTask?.value

        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertNil(controller.voiceSpeechVoicePopup.selectedItem?.representedObject)

        controller.voiceSpeechPreviewButtonTapped()
        await controller.voiceSpeechPreviewTask?.value

        XCTAssertEqual(mock.spokenUtterances.count, 1)
        XCTAssertNil(mock.spokenUtterances[0].configuration.voiceIdentifier)
        XCTAssertTrue(mock.isSpeaking)
    }

    func testVoiceSelectionAndSlidersPersistClampedValuesAndUpdateReadouts() async {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()
        await controller.voiceSpeechLoadTask?.value

        controller.voiceSpeechVoicePopup.selectItem(at: 2)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.ja-JP.Kyoko")

        controller.voiceSpeechRateSlider.doubleValue = 0.75
        controller.voiceSpeechRateSliderChanged(controller.voiceSpeechRateSlider)
        XCTAssertEqual(VoicePreferences.speechRate, 0.75, accuracy: 0.001)
        XCTAssertEqual(controller.voiceSpeechRateValueLabel.stringValue, "75%")

        controller.voiceSpeechPitchSlider.doubleValue = 1.5
        controller.voiceSpeechPitchSliderChanged(controller.voiceSpeechPitchSlider)
        XCTAssertEqual(VoicePreferences.speechPitch, 1.5, accuracy: 0.001)
        XCTAssertEqual(controller.voiceSpeechPitchValueLabel.stringValue, "1.50x")

        controller.voiceSpeechVolumeSlider.doubleValue = 0.4
        controller.voiceSpeechVolumeSliderChanged(controller.voiceSpeechVolumeSlider)
        XCTAssertEqual(VoicePreferences.speechVolume, 0.4, accuracy: 0.001)
        XCTAssertEqual(controller.voiceSpeechVolumeValueLabel.stringValue, "40%")

        // Reopening Preferences restores the persisted selections.
        let reopened = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = reopened.view
        reopened.reload()
        await reopened.voiceSpeechLoadTask?.value
        XCTAssertEqual(reopened.voiceSpeechVoicePopup.indexOfSelectedItem, 2)
        XCTAssertEqual(reopened.voiceSpeechRateSlider.doubleValue, 0.75, accuracy: 0.001)
        XCTAssertEqual(reopened.voiceSpeechPitchSlider.doubleValue, 1.5, accuracy: 0.001)
        XCTAssertEqual(reopened.voiceSpeechVolumeSlider.doubleValue, 0.4, accuracy: 0.001)
    }

    func testPreviewButtonTogglesPlayStopAndResetsOnCompletion() async throws {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()
        await controller.voiceSpeechLoadTask?.value

        let previewButton = try XCTUnwrap(controller.voiceSpeechPreviewButton)
        let loc = LocalizationManager.shared

        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.preview"))

        controller.voiceSpeechPreviewButtonTapped()
        await controller.voiceSpeechPreviewTask?.value
        XCTAssertTrue(mock.isSpeaking)
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.stopPreview"))
        XCTAssertEqual(mock.spokenUtterances.last?.text, loc.s("prefs.voice.speech.samplePhrase"))
        XCTAssertFalse(
            controller.blocksLocalizationReplacement,
            "Active speech preview must not block live localization replacement."
        )

        // Clicking again stops playback immediately.
        controller.voiceSpeechPreviewButtonTapped()
        await controller.voiceSpeechStopTask?.value
        XCTAssertFalse(mock.isSpeaking)
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.preview"))

        // Starting again and letting playback finish naturally resets the button title.
        controller.voiceSpeechPreviewButtonTapped()
        await controller.voiceSpeechPreviewTask?.value
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.stopPreview"))
        mock.simulateFinish()
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.preview"))
    }

    func testResetToDefaultsStopsPreviewAndRestoresFactoryCadence() async throws {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.en-US.Samantha"
        VoicePreferences.speechRate = 0.85
        VoicePreferences.speechPitch = 1.6
        VoicePreferences.speechVolume = 0.25

        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()
        await controller.voiceSpeechLoadTask?.value

        controller.voiceSpeechPreviewButtonTapped()
        await controller.voiceSpeechPreviewTask?.value
        XCTAssertTrue(mock.isSpeaking)

        controller.voiceSpeechResetButtonTapped()
        await controller.voiceSpeechStopTask?.value
        await controller.voiceSpeechLoadTask?.value

        XCTAssertFalse(mock.isSpeaking)
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.defaultSpeechRate, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.defaultSpeechPitch, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.defaultSpeechVolume, accuracy: 0.001)
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechPreviewButton).title,
            LocalizationManager.shared.s("prefs.voice.speech.preview")
        )
    }

    func testRetireLiveOperationsAndDeinitStopActiveSpeechPreview() async {
        let mock = MockSpeechSynthesizer()
        var controller: VoicePreferencesViewController? = VoicePreferencesViewController(
            speechSynthesizer: mock
        )
        _ = controller?.view
        controller?.reload()
        await controller?.voiceSpeechLoadTask?.value

        controller?.voiceSpeechPreviewButtonTapped()
        await controller?.voiceSpeechPreviewTask?.value
        XCTAssertTrue(mock.isSpeaking)

        controller?.retireLiveOperations()
        await controller?.voiceSpeechStopTask?.value
        XCTAssertFalse(mock.isSpeaking)
        XCTAssertEqual(
            controller?.voiceSpeechPreviewButton?.title,
            LocalizationManager.shared.s("prefs.voice.speech.preview")
        )

        controller?.voiceSpeechPreviewButtonTapped()
        await controller?.voiceSpeechPreviewTask?.value
        XCTAssertTrue(mock.isSpeaking)
        let stopCountBeforeDeinit = mock.stopCallCount

        controller = nil
        for _ in 0..<50 where mock.stopCallCount <= stopCountBeforeDeinit {
            await Task.yield()
        }
        XCTAssertFalse(mock.isSpeaking)
        XCTAssertGreaterThan(mock.stopCallCount, stopCountBeforeDeinit)
    }

    func testSwitchingAwayFromVoiceTabAndLocalizationReplacementStopSpeechPreview() async throws {
        let mock = MockSpeechSynthesizer()
        let host = PreferencesViewController(hotkeyManager: nil, speechSynthesizer: mock)
        _ = host.view
        host.select(.voice)

        let voice = try XCTUnwrap(host.children.compactMap { $0 as? VoicePreferencesViewController }.first)
        await voice.voiceSpeechLoadTask?.value
        voice.voiceSpeechPreviewButtonTapped()
        await voice.voiceSpeechPreviewTask?.value
        XCTAssertTrue(mock.isSpeaking)

        host.select(.general)
        await voice.voiceSpeechStopTask?.value
        XCTAssertFalse(mock.isSpeaking)

        host.select(.voice)
        await voice.voiceSpeechLoadTask?.value
        voice.voiceSpeechPreviewButtonTapped()
        await voice.voiceSpeechPreviewTask?.value
        XCTAssertTrue(mock.isSpeaking)
        XCTAssertFalse(host.blocksLocalizationReplacement)

        host.prepareForLocalizationReplacement()
        await voice.voiceSpeechStopTask?.value
        XCTAssertFalse(mock.isSpeaking)
    }

    func testCoordinatorBackedPreferencesFiltersThirdPartyVoicesAndCleansLegacyPreference() async throws {
        UserDefaults.standard.set(
            "com.thirdparty.audiounit.voice.Alice",
            forKey: VoicePreferences.ttsVoiceIdentifierKey
        )

        let backend = PreferencesFakeSpeechBackend(voices: [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US"
            ),
            SynthesisVoiceCandidate(
                identifier: "com.thirdparty.audiounit.voice.Alice",
                name: "Alice ThirdParty",
                language: "en-US",
                isThirdPartyAudioUnitExtension: true
            ),
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.ja-JP.Kyoko",
                name: "Kyoko",
                language: "ja-JP"
            )
        ])
        let coordinator = AVSpeechOutputService.makePreviewCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            preferredLanguageProvider: { "en-US" }
        )
        let service = AVSpeechOutputService(coordinator: coordinator)
        let controller = VoicePreferencesViewController(speechSynthesizer: service)
        _ = controller.view
        controller.reload()
        await controller.voiceSpeechLoadTask?.value

        XCTAssertEqual(controller.voiceSpeechAvailableVoices.map(\.identifier), [
            "com.apple.voice.compact.ja-JP.Kyoko",
            "com.apple.voice.compact.en-US.Samantha"
        ])
        XCTAssertEqual(controller.voiceSpeechVoicePopup.numberOfItems, 3)
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsVoiceIdentifierKey))

        // Preview works even when global speech playback is disabled, without affecting shared HUD playback.
        VoicePreferences.isSpeechSynthesisEnabled = false
        controller.voiceSpeechPreviewButtonTapped()
        await controller.voiceSpeechPreviewTask?.value
        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls[0].voiceIdentifier, "com.apple.voice.compact.en-US.Samantha")
        XCTAssertTrue(service.isSpeaking)
        XCTAssertFalse(VoiceSpeechController.shared.isSpeaking)

        // Switching away cancels/stops the preview coordinator cleanly.
        controller.retireLiveOperations()
        await controller.voiceSpeechStopTask?.value
        XCTAssertFalse(service.isSpeaking)
        XCTAssertGreaterThanOrEqual(backend.stopCount, 1)
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechPreviewButton).title,
            LocalizationManager.shared.s("prefs.voice.speech.preview")
        )
    }

    func testCoordinatorBackedPreviewFailsClosedOnThirdPartyIdentifier() async {
        let backend = PreferencesFakeSpeechBackend(voices: [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US"
            ),
            SynthesisVoiceCandidate(
                identifier: "com.thirdparty.audiounit.voice.Alice",
                name: "Alice ThirdParty",
                language: "en-US",
                isThirdPartyAudioUnitExtension: true
            )
        ])
        let coordinator = AVSpeechOutputService.makePreviewCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            preferredLanguageProvider: { "en-US" }
        )
        let service = AVSpeechOutputService(coordinator: coordinator)

        do {
            _ = try await service.speak(
                "Sample phrase",
                configuration: SpeechOutputConfiguration(
                    voiceIdentifier: "com.thirdparty.audiounit.voice.Alice"
                )
            )
            XCTFail("Expected voiceNotPermitted failure")
        } catch let failure as SpeechSynthesisFailure {
            XCTAssertEqual(failure, .voiceNotPermitted)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(backend.spokenCalls.isEmpty)
        XCTAssertFalse(service.isSpeaking)
    }

    func testSpeechOutputControlsHaveExplicitAccessibilityLabels() throws {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.voice")
        )
        XCTAssertEqual(
            controller.voiceSpeechRateSlider.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.rate")
        )
        XCTAssertEqual(
            controller.voiceSpeechPitchSlider.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.pitch")
        )
        XCTAssertEqual(
            controller.voiceSpeechVolumeSlider.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.volume")
        )
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechPreviewButton).accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.preview")
        )
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechResetButton).accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.reset")
        )
    }

    func testSpeechOutputLocalizationKeysExistAcrossEnglishJapaneseAndKorean() {
        let expectedKeys = [
            "prefs.tab.voice.subtitle",
            "prefs.voice.speech.card",
            "prefs.voice.speech.hint",
            "prefs.voice.speech.voice",
            "prefs.voice.speech.voice.systemDefault",
            "prefs.voice.speech.rate",
            "prefs.voice.speech.pitch",
            "prefs.voice.speech.volume",
            "prefs.voice.speech.preview",
            "prefs.voice.speech.stopPreview",
            "prefs.voice.speech.reset",
            "prefs.voice.speech.samplePhrase"
        ]

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in expectedKeys {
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
