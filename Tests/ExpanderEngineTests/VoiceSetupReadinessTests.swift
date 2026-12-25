import XCTest
@testable import ExpanderEngine

final class VoiceSetupReadinessTests: XCTestCase {
    private func resolve(
        engine: TranscriptionEngine = .appleSpeech,
        microphone: DurableVoiceCapture.MicrophonePermissionStatus = .authorized,
        speech: SpeechAuthorization.Status = .authorized,
        live: Bool = false,
        asset: VoiceSetupReadiness.EngineAsset = .ready,
        shortcut: VoiceSetupReadiness.ShortcutState = .ok,
        canDeliverText: Bool = true
    ) -> VoiceSetupReadiness {
        VoiceSetupReadiness.resolve(
            engine: engine,
            microphone: microphone,
            speech: speech,
            liveRecognitionRequested: live,
            engineAsset: asset,
            shortcutState: shortcut,
            canDeliverText: canDeliverText
        )
    }

    func testEverythingInPlaceIsReadyForEveryEngine() {
        for engine in TranscriptionEngine.allCases {
            XCTAssertEqual(resolve(engine: engine).overall, .ready, engine.rawValue)
        }
    }

    func testMicrophoneIsRequiredByEveryEngine() {
        for engine in TranscriptionEngine.allCases {
            for status in [DurableVoiceCapture.MicrophonePermissionStatus.notDetermined, .denied] {
                let readiness = resolve(engine: engine, microphone: status)
                XCTAssertEqual(readiness.state(of: .microphone), .missing)
                XCTAssertEqual(readiness.overall, .needsAction)
            }
            XCTAssertEqual(resolve(engine: engine, microphone: .restricted).overall, .blocked)
        }
    }

    /// Only the Apple engines cannot work without it. Elsewhere it buys the live preview, and
    /// without one it is not part of set-up at all.
    func testSpeechRecognitionMattersOnlyWhereItIsUsed() {
        for engine in TranscriptionEngine.allCases {
            let withoutPreview = resolve(engine: engine, speech: .denied, live: false)
            let withPreview = resolve(engine: engine, speech: .denied, live: true)
            if engine.usesAppleSpeechForFinalTranscript {
                XCTAssertEqual(withoutPreview.overall, .needsAction, engine.rawValue)
                XCTAssertEqual(withPreview.state(of: .speechRecognition), .missing, engine.rawValue)
                XCTAssertEqual(resolve(engine: engine, speech: .restricted).overall, .blocked)
            } else {
                XCTAssertNil(withoutPreview.state(of: .speechRecognition), engine.rawValue)
                XCTAssertEqual(withoutPreview.overall, .ready, engine.rawValue)
                XCTAssertEqual(withPreview.state(of: .speechRecognition), .optional, engine.rawValue)
                XCTAssertEqual(withPreview.overall, .ready, engine.rawValue)
                XCTAssertEqual(resolve(engine: engine, speech: .restricted, live: true).overall, .ready)
            }
        }
    }

    func testEngineAssetDecidesTheEngineItem() {
        for asset in VoiceSetupReadiness.EngineAsset.allCases {
            let expected: VoiceSetupReadiness.Overall
            switch asset {
            case .ready: expected = .ready
            case .checking, .downloading: expected = .checking
            case .needsModel, .needsMultilingualModel, .needsDownload, .needsKey, .needsConsent,
                 .keychainUnavailable, .temporarilyUnavailable, .unavailable:
                expected = .needsAction
            }
            XCTAssertEqual(resolve(asset: asset).overall, expected, asset.rawValue)
        }
    }

    /// A shortcut the user removed or switched off is a choice: the menu still starts a dictation.
    func testShortcutStates() {
        XCTAssertEqual(resolve(shortcut: .unbound).overall, .ready)
        XCTAssertEqual(resolve(shortcut: .disabledGlobally).overall, .ready)
        XCTAssertEqual(resolve(shortcut: .disabledGlobally).state(of: .shortcut), .optional)
        XCTAssertEqual(resolve(shortcut: .needsEventTap).overall, .needsAction)
        XCTAssertEqual(resolve(canDeliverText: false).state(of: .textDelivery), .missing)
        XCTAssertEqual(resolve(canDeliverText: false).overall, .needsAction)
    }

    func testBlockedBeatsMissingBeatsChecking() {
        XCTAssertEqual(resolve(microphone: .restricted, asset: .needsModel).overall, .blocked)
        XCTAssertEqual(resolve(microphone: .denied, asset: .checking).overall, .needsAction)
    }

    func testShortcutStateResolution() {
        typealias State = VoiceSetupReadiness.ShortcutState
        func state(_ has: Bool, _ modifierOnly: Bool, _ disabled: Bool, _ tap: Bool) -> State {
            State.resolve(
                hasShortcut: has,
                isModifierOnly: modifierOnly,
                shortcutsDisabled: disabled,
                isEventTapRunning: tap
            )
        }
        XCTAssertEqual(state(true, false, false, true), .ok)
        XCTAssertEqual(state(true, false, false, false), .ok, "A chord is a Carbon hotkey and needs no tap")
        XCTAssertEqual(state(true, true, false, true), .ok)
        XCTAssertEqual(state(true, true, false, false), .needsEventTap)
        XCTAssertEqual(state(false, false, false, false), .unbound)
        XCTAssertEqual(state(false, false, true, true), .disabledGlobally, "Choosing a shortcut would not help yet")
        XCTAssertEqual(state(true, true, true, false), .disabledGlobally)
    }

    func testRecommendedWhisperModelFollowsTheDictationLanguage() {
        let english = Locale(identifier: "en_GB")
        let korean = Locale(identifier: "ko_KR")
        let cases: [(language: DictationLanguage, system: Locale, expected: String)] = [
            (.locale("en-US"), korean, "base.en"),
            (.locale("ja-JP"), english, "base"),
            (.system, english, "base.en"),
            (.system, korean, "base"),
            (.auto, english, "base")
        ]
        for (language, system, expected) in cases {
            let model = WhisperModelCatalog.recommendedModelID(for: language, systemLocale: system)
            XCTAssertEqual(model, expected, "\(language.rawValue) on \(system.identifier)")
            XCTAssertNotNil(WhisperModelCatalog.descriptor(for: model))
        }
    }
}
