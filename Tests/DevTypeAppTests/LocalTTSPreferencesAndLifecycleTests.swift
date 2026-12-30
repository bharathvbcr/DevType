import AppKit
import CoreAudio
import Foundation
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class LocalTTSPreferencesAndLifecycleTests: XCTestCase {
    override func tearDown() {
        VoicePreferences.resetAllForTesting()
        super.tearDown()
    }

    func testPreferencesEndpointValidationAcceptsLoopbackAndRejectsRemoteOrCredentials() {
        // Valid loopback spellings
        let valid = [
            "http://127.0.0.1:8880/v1/audio/speech",
            "http://localhost:8880/v1/audio/speech",
            "http://[::1]:8880/v1/audio/speech",
            "https://127.0.0.1:8443/v1/audio/speech"
        ]
        for raw in valid {
            let saved = VoicePreferencesViewController.validateAndSaveLocalTTSEndpoint(raw)
            XCTAssertEqual(saved?.absoluteString, raw, "Loopback URL \(raw) should be accepted")
            XCTAssertEqual(VoicePreferences.localTTSEndpoint.absoluteString, raw)
        }

        let lastGood = VoicePreferences.localTTSEndpoint

        // Rejected endpoints must not overwrite the saved loopback URL
        let rejected = [
            "",
            "   ",
            "https://api.openai.com/v1/audio/speech",
            "http://192.168.1.25:8880/v1/audio/speech",
            "http://user:pass@127.0.0.1:8880/v1/audio/speech",
            "file:///tmp/speech.wav"
        ]
        for raw in rejected {
            XCTAssertNil(
                VoicePreferencesViewController.validateAndSaveLocalTTSEndpoint(raw),
                "Non-loopback or credentialed URL \(raw) must be rejected"
            )
            XCTAssertEqual(VoicePreferences.localTTSEndpoint, lastGood)
        }
    }

    func testReadinessDisplayStatesResolveAndLocalizeInAllLanguages() {
        XCTAssertEqual(LocalTTSReadinessDisplayState.resolve(nil), .idle)
        XCTAssertEqual(
            LocalTTSReadinessDisplayState.resolve(.ready(ProviderEvidence(
                providerID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
                modelVersion: "kokoro"
            ))),
            .ready
        )
        XCTAssertEqual(
            LocalTTSReadinessDisplayState.resolve(.requiresConfiguration(.invalidEndpointFormat)),
            .invalidEndpoint
        )
        XCTAssertEqual(
            LocalTTSReadinessDisplayState.resolve(
                .temporarilyUnavailable(retryAfterSeconds: 5.0, reason: .endpointUnreachable)
            ),
            .unreachable
        )

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for state in LocalTTSReadinessDisplayState.allCases {
                XCTAssertNotNil(
                    table[state.statusKey],
                    "Missing key \(state.statusKey) in \(language.rawValue)"
                )
            }
            for key in [
                "prefs.voice.speech.provider",
                "prefs.voice.speech.provider.appleSpeech",
                "prefs.voice.speech.provider.localNeuralTTS",
                "prefs.voice.localTTS.card",
                "prefs.voice.localTTS.useForReadAloud",
                "prefs.voice.localTTS.hint",
                "prefs.voice.localTTS.endpointLabel",
                "prefs.voice.localTTS.modelLabel",
                "prefs.voice.localTTS.voiceLabel",
                "prefs.voice.localTTS.checkReadiness",
                "prefs.voice.localTTS.endpointInvalid.title",
                "prefs.voice.localTTS.endpointInvalid.message",
                "prefs.voice.localTTS.privacyNote",
                "voice.error.localTTSUnavailable"
            ] {
                XCTAssertNotNil(table[key], "Missing key \(key) in \(language.rawValue)")
            }
        }
    }

    func testStartingDictationImmediatelyCancelsInFlightSynthesis() async {
        VoicePreferences.speechSynthesisProvider = .localNeuralTTS
        let cancelled = expectation(description: "In-flight synthesis cancelled when dictation started")
        let synthStarted = expectation(description: "Synthesis started")

        let slowSynthesizer = HangingSynthesizer(
            onStart: { synthStarted.fulfill() },
            onCancel: { cancelled.fulfill() }
        )
        let registry = SynthesisProviderRegistry(providers: [slowSynthesizer])
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: registry,
            player: NoOpSynthesisPlayer(),
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let router = ProviderRoutingSpeechSynthesisBackend(
            localNeuralBackend: localBackend
        )
        let arbitrator = makeLocalTTSTestingArbitrator()
        let synthesisCoordinator = SpeechSynthesisCoordinator(
            backend: router,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            isEnabledProvider: { true }
        )
        let speechController = VoiceSpeechController(
            coordinator: synthesisCoordinator,
            hudProvider: { nil },
            isEnabledProvider: { true },
            privacyRouteProvider: { .localNetworkOnly }
        )
        let dictationController = VoiceDictationController(
            audioArbitrator: arbitrator,
            speechHandoff: {
                await speechController.stopForDictationHandoff()
            }
        )

        let readTask = speechController.speak("Read this snippet aloud")
        await readTask.value
        await fulfillment(of: [synthStarted], timeout: 10)

        // Starting dictation immediately cancels in-flight synthesis before recording.
        await dictationController.performSpeechHandoff()

        await fulfillment(of: [cancelled], timeout: 10)
        let finalState = await synthesisCoordinator.currentState
        XCTAssertEqual(finalState, .idle)
    }

    @MainActor
    func testLocalTTSCardScalesTypographyWrapsEndpointRowAndLinksTitleUIElements() throws {
        _ = NSApplication.shared
        let previousTextScale = DevTypeAccessibility.textScaleOverride
        defer {
            DevTypeAccessibility.textScaleOverride = previousTextScale
            ThemeEngine.shared.resetSimulation()
        }

        DevTypeAccessibility.textScaleOverride = 1.0
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let controller = VoicePreferencesViewController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        let contentView = try XCTUnwrap(window.contentView)
        contentView.layoutSubtreeIfNeeded()

        let expected1x = ThemeSnapshot(textScale: 1.0).font(for: .footnote)
        XCTAssertEqual(controller.localTTSEndpointField.font?.pointSize, expected1x.pointSize)
        XCTAssertEqual(controller.localTTSModelField.font?.pointSize, expected1x.pointSize)
        XCTAssertEqual(controller.localTTSVoiceField.font?.pointSize, expected1x.pointSize)

        XCTAssertNotNil(controller.localTTSEndpointField.accessibilityTitleUIElement() as? NSTextField)
        XCTAssertNotNil(controller.localTTSModelField.accessibilityTitleUIElement() as? NSTextField)
        XCTAssertNotNil(controller.localTTSVoiceField.accessibilityTitleUIElement() as? NSTextField)

        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        window.setContentSize(NSSize(width: 520, height: 600))
        contentView.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let expected15x = ThemeSnapshot(textScale: 1.5).font(for: .footnote)
        XCTAssertEqual(controller.localTTSEndpointField.font?.pointSize, expected15x.pointSize)
        XCTAssertEqual(controller.localTTSModelField.font?.pointSize, expected15x.pointSize)
        XCTAssertEqual(controller.localTTSVoiceField.font?.pointSize, expected15x.pointSize)

        let endpointRow = try XCTUnwrap(controller.localTTSEndpointRowForTesting)
        endpointRow.layoutSubtreeIfNeeded()
        for subview in endpointRow.arrangedViews where !subview.isHidden {
            XCTAssertLessThanOrEqual(
                subview.frame.maxX,
                endpointRow.bounds.maxX + 0.5,
                "AdaptiveFlowRow subview must not clip horizontally at 1.5x text scale"
            )
        }
    }

    @MainActor
    func testLocalTTSValidationErrorAndProbeCompletionAnnounceWithoutIdleSpam() {
        _ = NSApplication.shared
        #if DEBUG
        let previousPresenter = DevTypeAlert.presenterOverride
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            handler?(0)
        }
        defer { DevTypeAlert.presenterOverride = previousPresenter }
        #endif

        let controller = VoicePreferencesViewController()
        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        controller.statusAnnouncer = PreferencesStatusAnnouncer { message, priority in
            announcements.append((message, priority))
        }

        _ = controller.view
        controller.reload()
        XCTAssertTrue(announcements.isEmpty, "Initial load and reload must not announce transient .idle state")

        controller.invalidateLocalTTSReadiness(resetPresentation: true)
        XCTAssertTrue(announcements.isEmpty, "Programmatic .idle reset must not announce")

        let loc = LocalizationManager.shared
        controller.localTTSEndpointField.stringValue = "https://example.com/v1/audio/speech"
        XCTAssertFalse(controller.commitLocalTTSEndpointField())
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements.last?.message, loc.s(LocalTTSReadinessDisplayState.invalidEndpoint.statusKey))
        XCTAssertEqual(announcements.last?.priority, .medium)

        controller.localTTSEndpointField.stringValue = "http://127.0.0.1:8880/v1/audio/speech"
        XCTAssertTrue(controller.commitLocalTTSEndpointField())
        XCTAssertEqual(announcements.count, 1, "Valid endpoint commit resetting to .idle must not announce")

        controller.applyLocalTTSReadinessResult(
            .ready(ProviderEvidence(
                providerID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
                modelVersion: "kokoro"
            ))
        )
        XCTAssertEqual(announcements.count, 2)
        XCTAssertEqual(announcements.last?.message, loc.s(LocalTTSReadinessDisplayState.ready.statusKey))
        XCTAssertEqual(announcements.last?.priority, .medium)

        controller.applyLocalTTSReadinessResult(
            .temporarilyUnavailable(retryAfterSeconds: 5.0, reason: .endpointUnreachable)
        )
        XCTAssertEqual(announcements.count, 3)
        XCTAssertEqual(announcements.last?.message, loc.s(LocalTTSReadinessDisplayState.unreachable.statusKey))
        XCTAssertEqual(announcements.last?.priority, .medium)
    }

    @MainActor
    func testLocalTTSFieldsWireDelegateAndPersistOnFocusLoss() throws {
        let controller = VoicePreferencesViewController()
        defer { controller.retireLiveOperations() }
        _ = controller.view
        controller.reload()

        XCTAssertTrue(controller.localTTSEndpointField.delegate === controller)
        XCTAssertTrue(controller.localTTSModelField.delegate === controller)
        XCTAssertTrue(controller.localTTSVoiceField.delegate === controller)

        let updatedEndpoint = "http://127.0.0.1:9911/v1/audio/speech"
        controller.localTTSEndpointField.stringValue = "  \(updatedEndpoint)  "
        controller.controlTextDidEndEditing(
            Notification(
                name: NSControl.textDidEndEditingNotification,
                object: controller.localTTSEndpointField
            )
        )
        XCTAssertEqual(VoicePreferences.localTTSEndpoint.absoluteString, updatedEndpoint)
        XCTAssertEqual(controller.localTTSEndpointField.stringValue, updatedEndpoint)

        controller.localTTSModelField.stringValue = "  piper  "
        controller.controlTextDidEndEditing(
            Notification(
                name: NSControl.textDidEndEditingNotification,
                object: controller.localTTSModelField
            )
        )
        XCTAssertEqual(VoicePreferences.localTTSModel, "piper")
        XCTAssertEqual(controller.localTTSModelField.stringValue, "piper")

        controller.localTTSVoiceField.stringValue = "  en_US-lessac-medium  "
        controller.controlTextDidEndEditing(
            Notification(
                name: NSControl.textDidEndEditingNotification,
                object: controller.localTTSVoiceField
            )
        )
        XCTAssertEqual(VoicePreferences.localTTSVoice, "en_US-lessac-medium")
        XCTAssertEqual(controller.localTTSVoiceField.stringValue, "en_US-lessac-medium")

        // Clearing model or voice to whitespace restores defaults on focus loss.
        controller.localTTSModelField.stringValue = "   "
        controller.controlTextDidEndEditing(
            Notification(
                name: NSControl.textDidEndEditingNotification,
                object: controller.localTTSModelField
            )
        )
        XCTAssertEqual(VoicePreferences.localTTSModel, VoicePreferences.defaultLocalTTSModel)
        XCTAssertEqual(controller.localTTSModelField.stringValue, VoicePreferences.defaultLocalTTSModel)

        controller.localTTSVoiceField.stringValue = "   "
        controller.controlTextDidEndEditing(
            Notification(
                name: NSControl.textDidEndEditingNotification,
                object: controller.localTTSVoiceField
            )
        )
        XCTAssertEqual(VoicePreferences.localTTSVoice, VoicePreferences.defaultLocalTTSVoice)
        XCTAssertEqual(controller.localTTSVoiceField.stringValue, VoicePreferences.defaultLocalTTSVoice)

        // Invalid endpoint followed by back-to-back action and end-editing shows only one alert.
        var alertCount = 0
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            alertCount += 1
        }
        controller.localTTSEndpointField.stringValue = "https://api.openai.com/v1/audio/speech"
        controller.controlTextDidEndEditing(
            Notification(
                name: NSControl.textDidEndEditingNotification,
                object: controller.localTTSEndpointField
            )
        )
        let action = try XCTUnwrap(controller.localTTSEndpointField.action)
        XCTAssertTrue(
            controller.localTTSEndpointField.sendAction(
                action,
                to: controller.localTTSEndpointField.target
            )
        )
        XCTAssertEqual(alertCount, 1)
        XCTAssertEqual(VoicePreferences.localTTSEndpoint.absoluteString, updatedEndpoint)
        XCTAssertEqual(controller.localTTSEndpointField.stringValue, updatedEndpoint)
        XCTAssertEqual(controller.localTTSReadinessDisplayState, .invalidEndpoint)
    }

    @MainActor
    func testCheckLocalTTSReadinessCommitsAllThreeFields() throws {
        let controller = VoicePreferencesViewController()
        defer { controller.retireLiveOperations() }
        _ = controller.view
        controller.reload()

        let endpoint = "http://127.0.0.1:9922/v1/audio/speech"
        controller.localTTSEndpointField.stringValue = endpoint
        controller.localTTSModelField.stringValue = "piper"
        controller.localTTSVoiceField.stringValue = "en_US-amy-medium"

        let probeButton = try XCTUnwrap(controller.localTTSProbeButton)
        probeButton.performClick(nil)

        XCTAssertEqual(VoicePreferences.localTTSEndpoint.absoluteString, endpoint)
        XCTAssertEqual(VoicePreferences.localTTSModel, "piper")
        XCTAssertEqual(VoicePreferences.localTTSVoice, "en_US-amy-medium")
        XCTAssertEqual(controller.localTTSEndpointField.stringValue, endpoint)
        XCTAssertEqual(controller.localTTSModelField.stringValue, "piper")
        XCTAssertEqual(controller.localTTSVoiceField.stringValue, "en_US-amy-medium")
    }

    @MainActor
    func testReloadRefreshesNonEmptyIdleLocalTTSFieldsAndSkipsActiveEditor() throws {
        let controller = VoicePreferencesViewController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        defer {
            controller.retireLiveOperations()
            window.contentViewController = nil
            window.close()
        }

        _ = controller.view
        controller.reload()

        XCTAssertFalse(controller.localTTSEndpointField.stringValue.isEmpty)
        XCTAssertFalse(controller.localTTSModelField.stringValue.isEmpty)
        XCTAssertFalse(controller.localTTSVoiceField.stringValue.isEmpty)

        let updatedEndpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:9933/v1/audio/speech"))
        XCTAssertTrue(VoicePreferences.setLocalTTSEndpoint(updatedEndpoint))
        VoicePreferences.localTTSModel = "piper"
        VoicePreferences.localTTSVoice = "en_US-lessac-high"

        controller.reload()

        XCTAssertEqual(controller.localTTSEndpointField.stringValue, updatedEndpoint.absoluteString)
        XCTAssertEqual(controller.localTTSModelField.stringValue, "piper")
        XCTAssertEqual(controller.localTTSVoiceField.stringValue, "en_US-lessac-high")

        // When a field has an active field editor, reload() must not overwrite in-progress typing.
        XCTAssertTrue(window.makeFirstResponder(controller.localTTSModelField))
        let editor = try XCTUnwrap(controller.localTTSModelField.currentEditor())
        editor.string = "in-progress-model"

        let nextEndpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:9944/v1/audio/speech"))
        XCTAssertTrue(VoicePreferences.setLocalTTSEndpoint(nextEndpoint))
        VoicePreferences.localTTSModel = "kokoro-v2"
        VoicePreferences.localTTSVoice = "af_sky"

        controller.reload()

        XCTAssertEqual(controller.localTTSModelField.currentEditor()?.string, "in-progress-model")
        XCTAssertEqual(controller.localTTSEndpointField.stringValue, nextEndpoint.absoluteString)
        XCTAssertEqual(controller.localTTSVoiceField.stringValue, "af_sky")
    }

    @MainActor
    func testLocalTTSCardIsGroupedAdjacentToSpeechOutputCard() throws {
        let controller = VoicePreferencesViewController()
        defer { controller.retireLiveOperations() }
        _ = controller.view

        let scrollView = try XCTUnwrap(controller.view as? NSScrollView)
        let documentView = try XCTUnwrap(scrollView.documentView)
        let cardStack = try XCTUnwrap(documentView.subviews.compactMap { $0 as? NSStackView }.first)
        let cardLabels = cardStack.arrangedSubviews
            .compactMap { ($0 as? GlassCardView)?.accessibilityLabel() }

        let speechIndex = try XCTUnwrap(
            cardLabels.firstIndex(of: LocalizationManager.shared.s("prefs.voice.speech.card"))
        )
        let localTTSIndex = try XCTUnwrap(
            cardLabels.firstIndex(of: LocalizationManager.shared.s("prefs.voice.localTTS.card"))
        )
        XCTAssertEqual(abs(localTTSIndex - speechIndex), 1)
    }

    func testHoldAndHandsFreeDictationPreemptInFlightSynthesisThroughUnifiedHandoff() async {
        for mode in ["hold", "handsFree"] {
            let cancelled = expectation(description: "In-flight synthesis cancelled by \(mode) dictation")
            let synthStarted = expectation(description: "Synthesis started for \(mode)")

            let slowSynthesizer = HangingSynthesizer(
                onStart: { synthStarted.fulfill() },
                onCancel: { cancelled.fulfill() }
            )
            let registry = SynthesisProviderRegistry(providers: [slowSynthesizer])
            let outputCoordinator = SpeechOutputCoordinator(
                audioArbitrator: VoiceAudioArbitrator()
            )
            let synthesisCoordinator = VoiceSynthesisCoordinator(
                registry: registry,
                player: NoOpSynthesisPlayer(),
                safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
                outputCoordinator: outputCoordinator
            )

            let controller = VoiceDictationController(
                speechOutputCoordinator: outputCoordinator,
                speechHandoff: {},
                synthesisCoordinator: synthesisCoordinator,
                skipsHardwareDictationStartForTesting: true
            )
            let readTask = controller.readAloud(
                text: "Preempt me via \(mode) dictation",
                privacyRoute: .localNetworkOnly,
                preferredProviderID: slowSynthesizer.descriptor.id
            )

            await fulfillment(of: [synthStarted], timeout: 10)

            if mode == "hold" {
                controller.startHoldDictation(sourceApp: nil)
            } else {
                controller.startHandsFreeDictation(sourceApp: nil)
            }

            await fulfillment(of: [cancelled], timeout: 10)
            await readTask.value
            controller.cancelDictation()
        }
    }

    func testBackToBackReadAloudCallsExecuteDeterministicallyWithoutRacingCancelTasks() async {
        let synthesizer = OrderedRecordingSynthesizer()
        let registry = SynthesisProviderRegistry(providers: [synthesizer])
        let outputCoordinator = SpeechOutputCoordinator(
            audioArbitrator: VoiceAudioArbitrator()
        )
        let player = CountingSynthesisPlayer()
        let synthesisCoordinator = VoiceSynthesisCoordinator(
            registry: registry,
            player: player,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            outputCoordinator: outputCoordinator
        )
        let controller = VoiceDictationController(
            speechOutputCoordinator: outputCoordinator,
            speechHandoff: {},
            synthesisCoordinator: synthesisCoordinator,
            skipsHardwareDictationStartForTesting: true
        )

        let first = controller.readAloud(
            text: "Utterance one",
            privacyRoute: .localNetworkOnly,
            preferredProviderID: synthesizer.descriptor.id
        )
        let second = controller.readAloud(
            text: "Utterance two",
            privacyRoute: .localNetworkOnly,
            preferredProviderID: synthesizer.descriptor.id
        )
        let final = controller.readAloud(
            text: "Utterance three",
            privacyRoute: .localNetworkOnly,
            preferredProviderID: synthesizer.descriptor.id
        )

        await first.value
        await second.value
        await final.value

        XCTAssertEqual(
            synthesizer.completedTexts.last,
            "Utterance three",
            "Final back-to-back readAloud call must complete without being cancelled by a racing task"
        )
        XCTAssertGreaterThanOrEqual(player.playCount, 1)
    }

    @MainActor
    func testVoicePreferencesProviderSelectorPersistsAndSyncsBothControls() {
        VoicePreferences.resetAllForTesting()
        let vc = VoicePreferencesViewController()
        vc.loadView()
        vc.reload()

        XCTAssertEqual(VoicePreferences.speechSynthesisProvider, .appleSpeech)
        XCTAssertEqual(vc.voiceSpeechProviderControl.selectedSegment, 0)
        XCTAssertEqual(vc.localTTSUseProviderSwitch.state, .off)

        vc.voiceSpeechProviderControl.selectedSegment = 1
        vc.voiceSpeechProviderControlChanged(vc.voiceSpeechProviderControl)
        XCTAssertEqual(VoicePreferences.speechSynthesisProvider, .localNeuralTTS)
        XCTAssertEqual(vc.localTTSUseProviderSwitch.state, .on)

        vc.localTTSUseProviderSwitch.state = .off
        vc.localTTSUseProviderSwitchChanged(vc.localTTSUseProviderSwitch)
        XCTAssertEqual(VoicePreferences.speechSynthesisProvider, .appleSpeech)
        XCTAssertEqual(vc.voiceSpeechProviderControl.selectedSegment, 0)
    }

    @MainActor
    func testProviderTogglesHideAndDisableAppleOnlySpeechControls() throws {
        _ = NSApplication.shared
        VoicePreferences.resetAllForTesting()
        let controller = VoicePreferencesViewController()
        defer { controller.retireLiveOperations() }
        _ = controller.view
        controller.reload()

        let pitchRow = try XCTUnwrap(controller.voiceSpeechPitchSliderRow)
        XCTAssertTrue(controller.appleSpeechControlsContainer.detachesHiddenViews)

        func assertAppleControls(visibleAndEnabled expected: Bool, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(controller.appleSpeechControlsContainer.isHidden, !expected, file: file, line: line)
            XCTAssertEqual(pitchRow.isHidden, !expected, file: file, line: line)
            XCTAssertEqual(controller.voiceSpeechVoicePopup.isEnabled, expected, file: file, line: line)
            XCTAssertEqual(controller.voiceSpeechScopeControl.isEnabled, expected, file: file, line: line)
            XCTAssertEqual(controller.voiceSpeechUseLocalDefaultButton?.isEnabled, expected, file: file, line: line)
            XCTAssertEqual(controller.voiceSpeechSwitchAllMacsDefaultButton?.isEnabled, expected, file: file, line: line)
            XCTAssertEqual(controller.voiceSpeechUnavailableFollowSyncedButton?.isEnabled, expected, file: file, line: line)
            XCTAssertEqual(controller.voiceSpeechClearLocalOverrideButton?.isEnabled, expected, file: file, line: line)
            XCTAssertEqual(controller.voiceSpeechAutoDetectLanguageSwitch.isEnabled, expected, file: file, line: line)
            XCTAssertEqual(controller.voiceSpeechPitchSlider.isEnabled, expected, file: file, line: line)
            XCTAssertTrue(controller.voiceSpeechRatePresetsControl.isEnabled, file: file, line: line)
            XCTAssertTrue(controller.voiceSpeechRateSlider.isEnabled, file: file, line: line)
            XCTAssertTrue(controller.voiceSpeechVolumeSlider.isEnabled, file: file, line: line)
        }

        assertAppleControls(visibleAndEnabled: true)

        // Toggle via Speech Output segmented control
        controller.voiceSpeechProviderControl.selectedSegment = 1
        controller.voiceSpeechProviderControlChanged(controller.voiceSpeechProviderControl)
        assertAppleControls(visibleAndEnabled: false)

        // Toggle back via Local TTS card switch
        controller.localTTSUseProviderSwitch.state = .off
        controller.localTTSUseProviderSwitchChanged(controller.localTTSUseProviderSwitch)
        assertAppleControls(visibleAndEnabled: true)

        // Toggle to Local Neural TTS via Local TTS card switch
        controller.localTTSUseProviderSwitch.state = .on
        controller.localTTSUseProviderSwitchChanged(controller.localTTSUseProviderSwitch)
        assertAppleControls(visibleAndEnabled: false)

        // Toggle back via Speech Output segmented control
        controller.voiceSpeechProviderControl.selectedSegment = 0
        controller.voiceSpeechProviderControlChanged(controller.voiceSpeechProviderControl)
        assertAppleControls(visibleAndEnabled: true)
    }

    @MainActor
    func testStartSpeechPreviewCommitsPendingLocalTTSFieldsAndAbortsOnInvalidEndpoint() {
        _ = NSApplication.shared
        VoicePreferences.resetAllForTesting()
        #if DEBUG
        let previousPresenter = DevTypeAlert.presenterOverride
        var alertCount = 0
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            alertCount += 1
            handler?(0)
        }
        defer { DevTypeAlert.presenterOverride = previousPresenter }
        #endif

        VoicePreferences.speechSynthesisProvider = .localNeuralTTS
        let mock = LocalTTSPreviewMockSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        defer { controller.retireLiveOperations() }
        _ = controller.view
        controller.reload()

        let updatedEndpoint = "http://127.0.0.1:9955/v1/audio/speech"
        controller.localTTSEndpointField.stringValue = "  \(updatedEndpoint)  "
        controller.localTTSModelField.stringValue = "  piper  "
        controller.localTTSVoiceField.stringValue = "  en_US-amy-medium  "

        controller.startSpeechPreview()

        XCTAssertEqual(VoicePreferences.localTTSEndpoint.absoluteString, updatedEndpoint)
        XCTAssertEqual(VoicePreferences.localTTSModel, "piper")
        XCTAssertEqual(VoicePreferences.localTTSVoice, "en_US-amy-medium")
        XCTAssertEqual(mock.spokenUtterances.count, 1)
        XCTAssertEqual(mock.spokenUtterances.last?.configuration.voiceIdentifier, "en_US-amy-medium")
        XCTAssertTrue(mock.isSpeaking)

        // Invalid endpoint stops active preview and does not synthesize against stale URL.
        controller.localTTSEndpointField.stringValue = "https://api.openai.com/v1/audio/speech"
        controller.startSpeechPreview()

        #if DEBUG
        XCTAssertEqual(alertCount, 1)
        #endif
        XCTAssertEqual(mock.spokenUtterances.count, 1)
        XCTAssertFalse(mock.isSpeaking)
        XCTAssertEqual(VoicePreferences.localTTSEndpoint.absoluteString, updatedEndpoint)
        XCTAssertEqual(controller.localTTSReadinessDisplayState, .invalidEndpoint)

        // Headless startSpeechPreview() before view load preserves saved Local TTS preferences.
        let headlessMock = LocalTTSPreviewMockSynthesizer()
        let headlessController = VoicePreferencesViewController(speechSynthesizer: headlessMock)
        defer { headlessController.retireLiveOperations() }
        XCTAssertFalse(headlessController.isViewLoaded)

        headlessController.startSpeechPreview()

        XCTAssertEqual(VoicePreferences.localTTSEndpoint.absoluteString, updatedEndpoint)
        XCTAssertEqual(VoicePreferences.localTTSModel, "piper")
        XCTAssertEqual(VoicePreferences.localTTSVoice, "en_US-amy-medium")
        XCTAssertEqual(headlessMock.spokenUtterances.count, 1)
        XCTAssertEqual(headlessMock.spokenUtterances.last?.configuration.voiceIdentifier, "en_US-amy-medium")
    }

    @MainActor
    func testStopForTerminationCancelsInFlightLocalNeuralTTS() async {
        VoicePreferences.speechSynthesisProvider = .localNeuralTTS
        let cancelled = expectation(description: "In-flight synthesis cancelled on termination")
        let synthStarted = expectation(description: "Synthesis started")

        let slowSynthesizer = HangingSynthesizer(
            onStart: { synthStarted.fulfill() },
            onCancel: { cancelled.fulfill() }
        )
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [slowSynthesizer]),
            player: NoOpSynthesisPlayer(),
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let synthesisCoordinator = SpeechSynthesisCoordinator(
            backend: ProviderRoutingSpeechSynthesisBackend(localNeuralBackend: localBackend),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeLocalTTSTestingArbitrator(),
            isEnabledProvider: { true }
        )
        let speechController = VoiceSpeechController(
            coordinator: synthesisCoordinator,
            hudProvider: { nil },
            isEnabledProvider: { true },
            privacyRouteProvider: { .localNetworkOnly }
        )

        let readTask = speechController.speak("Terminate while fetching")
        await readTask.value
        await fulfillment(of: [synthStarted], timeout: 10)

        let completed = speechController.stopForTermination(timeout: 2.0)
        XCTAssertTrue(completed)
        await fulfillment(of: [cancelled], timeout: 10)
    }
}

private final class OrderedRecordingSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    let descriptor = SynthesisProviderDescriptor(
        id: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
        displayName: "Local Neural TTS",
        modelVersion: "kokoro",
        privacyRoute: .localNetworkOnly
    )
    private let lock = NSLock()
    private var completed: [String] = []

    var completedTexts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return completed
    }

    func probe() async -> ProviderReadiness {
        .ready(ProviderEvidence(providerID: descriptor.id, modelVersion: "kokoro"))
    }

    func availableVoices() async -> [SynthesisVoiceDescriptor] { [] }

    func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio {
        try await Task.sleep(nanoseconds: 20_000_000)
        try Task.checkCancellation()
        lock.lock()
        completed.append(request.text)
        lock.unlock()
        return SynthesizedAudio(
            data: Data([0, 0, 0, 0]),
            format: .pcm16(sampleRate: 24_000, channels: 1),
            sampleRate: 24_000,
            channelCount: 1,
            bitsPerSample: 16,
            isFloatPCM: false,
            pcmDataRange: 0..<4,
            frameCount: 2,
            providerID: descriptor.id,
            modelVersion: "kokoro",
            voiceID: request.voiceID
        )
    }

    func cancel(sessionID: VoiceSessionID) async {
        _ = sessionID
    }
}

private final class CountingSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var plays = 0

    var playCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return plays
    }

    func play(_ audio: SynthesizedAudio) async throws {
        _ = audio
        lock.lock()
        plays += 1
        lock.unlock()
    }

    func stop() async {}
}

private final class LocalTTSTestingOutputInspector: OutputDeviceInspecting, @unchecked Sendable {
    func defaultOutputDevice() -> AudioObjectID? { 10 }
    func transportType(of device: AudioObjectID) -> UInt32? {
        _ = device
        return kAudioDeviceTransportTypeBuiltIn
    }

    func currentOutputRoute() -> AudioDeviceRoute {
        AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
    }

    func startObservingDefaultOutputChanges(_ onChange: @escaping @Sendable (AudioDeviceRoute) -> Void) {
        _ = onChange
    }

    func stopObservingDefaultOutputChanges() {}
}

private struct LocalTTSTestingCuePlayer: VoiceSoundCuePlaying {
    func play(_ cue: VoiceSoundCue) async {
        _ = cue
    }
}

private func makeLocalTTSTestingArbitrator() -> VoiceAudioArbitrator {
    VoiceAudioArbitrator(
        outputInspector: LocalTTSTestingOutputInspector(),
        readInputRoute: {
            AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
        },
        soundPlayer: LocalTTSTestingCuePlayer(),
        startCueSettlingNanoseconds: 0
    )
}

private final class HangingSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    let descriptor = SynthesisProviderDescriptor(
        id: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
        displayName: "Local Neural TTS",
        modelVersion: "kokoro",
        privacyRoute: .localNetworkOnly
    )
    private let onStart: @Sendable () -> Void
    private let onCancel: @Sendable () -> Void

    init(
        onStart: @escaping @Sendable () -> Void,
        onCancel: @escaping @Sendable () -> Void
    ) {
        self.onStart = onStart
        self.onCancel = onCancel
    }

    func probe() async -> ProviderReadiness {
        .ready(ProviderEvidence(providerID: descriptor.id, modelVersion: "kokoro"))
    }

    func availableVoices() async -> [SynthesisVoiceDescriptor] { [] }

    func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio {
        onStart()
        do {
            try await Task.sleep(nanoseconds: 5_000_000_000)
        } catch {
            onCancel()
            throw CancellationError()
        }
        throw CancellationError()
    }

    func cancel(sessionID: VoiceSessionID) async {}
}

private final class NoOpSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    func play(_ audio: SynthesizedAudio) async throws {}
    func stop() async {}
}

private final class LocalTTSPreviewMockSynthesizer: SpeechSynthesizing {
    private(set) var isSpeaking = false
    var onSpeakingStateChanged: ((Bool) -> Void)?
    var onLifecycleStateChanged: ((SpeechUtteranceLifecycleState) -> Void)?
    private(set) var spokenUtterances: [(text: String, configuration: SpeechOutputConfiguration)] = []

    func availableVoices() -> [SpeechVoiceDescriptor] { [] }

    @discardableResult
    func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool {
        spokenUtterances.append((text: text, configuration: configuration))
        isSpeaking = true
        onSpeakingStateChanged?(true)
        onLifecycleStateChanged?(.speaking)
        return true
    }

    func stop() {
        let wasSpeaking = isSpeaking
        isSpeaking = false
        if wasSpeaking {
            onSpeakingStateChanged?(false)
            onLifecycleStateChanged?(.finished)
        }
    }
}
