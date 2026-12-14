import XCTest
@testable import ExpanderEngine

/// Deterministic in-memory test double for `SpeechSynthesizingBackend`.
final class FakeSpeechSynthesizerBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    struct SpokenCall: Equatable, Sendable {
        let text: String
        let voiceIdentifier: String
        let rate: Float
        let pitchMultiplier: Float
        let volume: Float
        let generation: SessionGeneration
    }

    private let lock = UnfairLock()
    private var voices: [SynthesisVoiceCandidate]
    private var eventHandler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?
    private var spokenCallsStorage: [SpokenCall] = []
    private var pauseCountStorage = 0
    private var resumeCountStorage = 0
    private var stopCountStorage = 0
    var speakShouldSucceed = true
    var pauseShouldSucceed = true
    var resumeShouldSucceed = true

    init(voices: [SynthesisVoiceCandidate] = [
        SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US"
        )
    ]) {
        self.voices = voices
    }

    var spokenCalls: [SpokenCall] {
        lock.withLock { spokenCallsStorage }
    }

    var pauseCount: Int {
        lock.withLock { pauseCountStorage }
    }

    var resumeCount: Int {
        lock.withLock { resumeCountStorage }
    }

    var stopCount: Int {
        lock.withLock { stopCountStorage }
    }

    func setEventHandler(_ handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?) {
        lock.withLock {
            eventHandler = handler
        }
    }

    func availableVoices() -> [SynthesisVoiceCandidate] {
        lock.withLock { voices }
    }

    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        lock.withLock {
            spokenCallsStorage.append(SpokenCall(
                text: text,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitchMultiplier: pitchMultiplier,
                volume: volume,
                generation: generation
            ))
            return speakShouldSucceed
        }
    }

    func pause() -> Bool {
        lock.withLock {
            pauseCountStorage += 1
            return pauseShouldSucceed
        }
    }

    func resume() -> Bool {
        lock.withLock {
            resumeCountStorage += 1
            return resumeShouldSucceed
        }
    }

    @discardableResult
    func stopImmediately() -> Bool {
        lock.withLock {
            stopCountStorage += 1
            return true
        }
    }
}

final class SpeechSynthesisTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
        VoicePreferences.resetAllForTesting()
    }

    private func makeIsolatedRecorder() -> VoiceDiagnosticsRecorder {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-tts-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return VoiceDiagnosticsRecorder(
            traceURL: dir.appendingPathComponent("voice-trace.jsonl"),
            terminalManifestURL: dir.appendingPathComponent("voice-terminal-manifest.json")
        )
    }

    // MARK: - State Machine & Generation Tagging

    func testCoordinatorTransitionsCleanlyAcrossIdleSpeakingPausedAndIdle() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let initial = await coordinator.currentState
        XCTAssertEqual(initial, .idle)

        let gen = try await coordinator.speak("Hello DevType")
        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls[0].generation, gen)

        let speakingState = await coordinator.currentState
        XCTAssertEqual(
            speakingState,
            .speaking(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 0, totalUTF16Length: 13)
            )
        )

        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 7), generation: gen)
        let progressedState = await coordinator.currentState
        XCTAssertEqual(
            progressedState,
            .speaking(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: 13)
            )
        )

        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        XCTAssertEqual(backend.pauseCount, 1)
        let pausedState = await coordinator.currentState
        XCTAssertEqual(
            pausedState,
            .paused(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: 13)
            )
        )

        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)
        XCTAssertEqual(backend.resumeCount, 1)
        let resumedState = await coordinator.currentState
        XCTAssertEqual(
            resumedState,
            .speaking(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: 13)
            )
        )

        await coordinator.handleDelegateEvent(.didFinish, generation: gen)
        let finalState = await coordinator.currentState
        XCTAssertEqual(finalState, .idle)
    }

    func testCoordinatorDiscardsStaleDelegateCallbacksFromOlderGenerations() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let gen1 = try await coordinator.speak("First utterance")
        let gen2 = try await coordinator.speak("Second utterance")
        XCTAssertGreaterThan(gen2, gen1)
        XCTAssertEqual(backend.stopCount, 1, "Starting a second utterance must stop the first")

        // Stale callbacks from gen1 must be completely ignored.
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 0, utf16Length: 5), generation: gen1)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1)
        await coordinator.handleDelegateEvent(.didFinish, generation: gen1)
        await coordinator.handleDelegateEvent(.didCancel, generation: gen1)

        let stateAfterStale = await coordinator.currentState
        XCTAssertEqual(
            stateAfterStale,
            .speaking(
                generation: gen2,
                progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 0, totalUTF16Length: 16)
            )
        )

        // Stopping advances generation so even late callbacks from gen2 are discarded.
        await coordinator.stop()
        let stoppedState = await coordinator.currentState
        XCTAssertEqual(stoppedState, .idle)

        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 0, utf16Length: 6), generation: gen2)
        let afterLateCancelProgress = await coordinator.currentState
        XCTAssertEqual(afterLateCancelProgress, .idle)
    }

    // MARK: - On-Device Voice Filter & PrivacyRoute

    func testVoiceFilterRejectsNonAppleIdentifiersAndThirdPartyAudioUnitExtensions() {
        let appleBuiltIn = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            isThirdPartyAudioUnitExtension: false
        )
        let appleEnhanced = SynthesisVoiceCandidate(
            identifier: "com.apple.ttsbundle.siri_Nicky_en-US_compact",
            name: "Nicky",
            language: "en-US",
            isThirdPartyAudioUnitExtension: false
        )
        let thirdPartyBundle = SynthesisVoiceCandidate(
            identifier: "com.example.neuraltts.voice.alice",
            name: "Alice Cloud",
            language: "en-US",
            isThirdPartyAudioUnitExtension: false
        )
        let spoofedThirdPartyAU = SynthesisVoiceCandidate(
            identifier: "com.apple.spoofed.audiounit.voice",
            name: "Spoofed Extension",
            language: "en-US",
            isThirdPartyAudioUnitExtension: true
        )
        let emptySuffix = SynthesisVoiceCandidate(
            identifier: "com.apple.",
            name: "Malformed",
            language: "en-US",
            isThirdPartyAudioUnitExtension: false
        )

        let admitted = OnDeviceVoiceFilter.admittedVoices(
            from: [appleBuiltIn, appleEnhanced, thirdPartyBundle, spoofedThirdPartyAU, emptySuffix],
            privacyRoute: .onDeviceOnly
        )
        XCTAssertEqual(admitted, [appleBuiltIn, appleEnhanced])

        // Requesting a third-party voice identifier must fail closed rather than falling back.
        let resolved = OnDeviceVoiceFilter.resolveVoice(
            preferredIdentifier: thirdPartyBundle.identifier,
            candidates: [appleBuiltIn, thirdPartyBundle],
            privacyRoute: .onDeviceOnly
        )
        XCTAssertEqual(resolved, .failure(.voiceNotPermitted))
    }

    func testSynthesisProviderDescriptorEnforcesPrivacyRoutePermits() async {
        let cloudDescriptor = SynthesisProviderDescriptor(
            id: "thirdparty.cloud.tts",
            displayName: "Cloud TTS",
            modelVersion: "1.0",
            privacyRoute: .cloudPermitted
        )
        XCTAssertFalse(PrivacyRoute.onDeviceOnly.permits(cloudDescriptor.privacyRoute))
        XCTAssertTrue(PrivacyRoute.onDeviceOnly.permits(OnDeviceVoiceFilter.providerDescriptor.privacyRoute))

        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            providerDescriptor: cloudDescriptor,
            isEnabledProvider: { true }
        )

        do {
            _ = try await coordinator.speak("Should not speak", privacyRoute: .onDeviceOnly)
            XCTFail("Expected privacyRouteDenied failure")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .privacyRouteDenied)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertTrue(backend.spokenCalls.isEmpty)
    }

    // MARK: - Secret Isolation, Secure Input & Utterance Bounds

    func testSecretSnippetAndSecretModelAreRefusedBeforeSynthesizerRuns() async {
        let backend = FakeSpeechSynthesizerBackend()
        let recorder = makeIsolatedRecorder()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true }
        )

        let secretSnippet = SnippetModel(
            title: "Production Token",
            triggerKeyword: ";tok",
            replacementText: "sk-live-secret-value",
            isSecret: true
        )
        do {
            _ = try await coordinator.speak(snippet: secretSnippet)
            XCTFail("Expected secret snippet to be refused")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .secretRefused)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let secretModel = SecretModel(title: "AWS Key")
        do {
            _ = try await coordinator.speak(secret: secretModel)
            XCTFail("Expected SecretModel to be refused")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .secretRefused)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(backend.spokenCalls.isEmpty, "Synthesizer must never receive secret records")
        let diagnostics = recorder.recentTerminalDiagnostics()
        XCTAssertEqual(diagnostics.count, 2)
        XCTAssertTrue(diagnostics.allSatisfy {
            $0.stage == .synthesis
                && $0.provider == .appleSpeechSynthesis
                && $0.locality == .onDevice
                && $0.code == .failure(.synthesisSecretRefused)
        })
    }

    func testSecureInputActiveRefusesSynthesisBeforeSynthesizerRuns() async {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true }
        )

        do {
            _ = try await coordinator.speak("Sensitive field text")
            XCTFail("Expected secureInputActive failure")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .secureInputActive)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(backend.spokenCalls.isEmpty)
    }

    func testOversizedUtteranceExceedingByteLimitIsRefused() async {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(
                maximumUTF8Bytes: 64,
                isSecureContext: { false }
            ),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true }
        )

        let oversized = String(repeating: "a", count: 65)
        do {
            _ = try await coordinator.speak(oversized)
            XCTFail("Expected exceedsByteLimit failure")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .exceedsByteLimit(byteCount: 65, limit: 64))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(backend.spokenCalls.isEmpty)
    }

    // MARK: - TTS Preferences

    func testSpeechSynthesisPreferencesDefaultsClampingAndReset() {
        VoicePreferences.resetAllForTesting()

        XCTAssertTrue(VoicePreferences.isSpeechSynthesisEnabled)
        XCTAssertNil(VoicePreferences.speechSynthesisVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.speechSynthesisRate, VoicePreferences.defaultSpeechSynthesisRate, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechSynthesisPitch, VoicePreferences.defaultSpeechSynthesisPitch, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechSynthesisVolume, VoicePreferences.defaultSpeechSynthesisVolume, accuracy: 0.001)

        VoicePreferences.isSpeechSynthesisEnabled = false
        VoicePreferences.speechSynthesisVoiceIdentifier = "com.apple.voice.compact.en-US.Samantha"
        VoicePreferences.speechSynthesisRate = 2.5
        VoicePreferences.speechSynthesisPitch = 0.1
        VoicePreferences.speechSynthesisVolume = -1.0

        XCTAssertFalse(VoicePreferences.isSpeechSynthesisEnabled)
        XCTAssertEqual(VoicePreferences.speechSynthesisVoiceIdentifier, "com.apple.voice.compact.en-US.Samantha")
        XCTAssertEqual(VoicePreferences.speechSynthesisRate, 1.0, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechSynthesisPitch, 0.5, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechSynthesisVolume, 0.0, accuracy: 0.001)

        XCTAssertEqual(UserDefaults.standard.string(forKey: "devtype.voice.tts.voiceIdentifier"), "com.apple.voice.compact.en-US.Samantha")

        VoicePreferences.resetAllForTesting()
        XCTAssertTrue(VoicePreferences.isSpeechSynthesisEnabled)
        XCTAssertNil(VoicePreferences.speechSynthesisVoiceIdentifier)
    }

    // MARK: - Unified VoiceResolutionPolicy, Quality Ranking, Language Auto-Switch & Self-Healing

    private struct StubLanguageDetector: SpokenTextLanguageDetecting {
        let result: DetectedLanguageResult?

        func detectLanguage(for text: String) -> DetectedLanguageResult? {
            result
        }
    }

    func testVoiceResolutionPolicyRanksAdmittedVoicesByQualityDescending() {
        let standard = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            quality: 1
        )
        let enhanced = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.enhanced.en-US.Zoe",
            name: "Zoe",
            language: "en-US",
            quality: 2
        )
        let premium = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.premium.en-US.Ava",
            name: "Ava",
            language: "en-US",
            quality: 3
        )
        let thirdParty = SynthesisVoiceCandidate(
            identifier: "com.example.tts.ultra",
            name: "Ultra Cloud",
            language: "en-US",
            quality: 3
        )

        let policy = VoiceResolutionPolicy(languageDetector: StubLanguageDetector(result: nil))
        let ranked = policy.admittedVoices(from: [standard, thirdParty, enhanced, premium])
        XCTAssertEqual(ranked, [premium, enhanced, standard])

        let outcomeResult = policy.resolveVoice(
            preferredIdentifier: nil,
            candidates: [standard, thirdParty, enhanced, premium],
            preferredLanguage: "en-US",
            autoDetectLanguage: false
        )
        switch outcomeResult {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, premium)
            XCTAssertEqual(outcome.reason, .languageRouted)
            XCTAssertFalse(outcome.shouldClearPersistedPreference)
        case .failure(let failure):
            XCTFail("Expected success, got \(failure)")
        }
    }

    func testCoordinatorSelfHealsRemovedAppleVoicePreferenceAndUpdatesHUDVoiceName() async throws {
        let standard = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            quality: 1
        )
        let premium = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.premium.en-US.Ava",
            name: "Ava",
            language: "en-US",
            quality: 3
        )
        let backend = FakeSpeechSynthesizerBackend(voices: [standard, premium])
        let policy = VoiceResolutionPolicy(languageDetector: StubLanguageDetector(result: nil))
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            voiceResolutionPolicy: policy,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            autoDetectLanguageProvider: { false }
        )

        VoicePreferences.speechSynthesisVoiceIdentifier = "com.apple.voice.enhanced.en-US.RemovedVoice"

        _ = try await coordinator.speak("Hello fallback world")

        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls[0].voiceIdentifier, premium.identifier)
        let activeVoice = await coordinator.currentVoiceName
        XCTAssertEqual(activeVoice, "Ava")
        XCTAssertNil(
            VoicePreferences.speechSynthesisVoiceIdentifier,
            "Stale removed com.apple. preference must self-heal to nil"
        )
    }

    func testLanguageAutoSwitchOverridesPinnedVoiceWhenEnabledAndPreservesWhenDisabled() async throws {
        let englishPinned = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.premium.en-US.Ava",
            name: "Ava",
            language: "en-US",
            quality: 3
        )
        let japaneseStandard = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            language: "ja-JP",
            quality: 1
        )
        let japaneseEnhanced = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.enhanced.ja-JP.Otoya",
            name: "Otoya",
            language: "ja-JP",
            quality: 2
        )

        let backend = FakeSpeechSynthesizerBackend(
            voices: [englishPinned, japaneseStandard, japaneseEnhanced]
        )
        let policy = VoiceResolutionPolicy(
            languageDetector: StubLanguageDetector(
                result: DetectedLanguageResult(languageCode: "ja", confidence: 0.96)
            )
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            voiceResolutionPolicy: policy,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        VoicePreferences.speechSynthesisVoiceIdentifier = englishPinned.identifier

        // Enabled (default): high-confidence foreign text overrides pinned English voice with
        // the highest-quality installed Apple voice for Japanese.
        VoicePreferences.isAutoDetectSpeechLanguageEnabled = true
        _ = try await coordinator.speak("こんにちは世界、テスト読み上げです。")
        XCTAssertEqual(backend.spokenCalls.last?.voiceIdentifier, japaneseEnhanced.identifier)
        XCTAssertEqual(
            VoicePreferences.speechSynthesisVoiceIdentifier,
            englishPinned.identifier,
            "Temporary language auto-switch must not overwrite the user's pinned voice"
        )

        // Disabled: preserves the pinned English voice.
        VoicePreferences.isAutoDetectSpeechLanguageEnabled = false
        _ = try await coordinator.speak("こんにちは世界、テスト読み上げです。")
        XCTAssertEqual(backend.spokenCalls.last?.voiceIdentifier, englishPinned.identifier)
    }

    func testThirdPartyAndMalformedIdentifiersFailClosedWithoutMutatingVoicePreferences() async {
        let appleBuiltIn = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            quality: 1
        )
        let spoofedExtension = SynthesisVoiceCandidate(
            identifier: "com.apple.spoofed.audiounit.voice",
            name: "Spoofed",
            language: "en-US",
            quality: 3,
            isThirdPartyAudioUnitExtension: true
        )
        let backend = FakeSpeechSynthesizerBackend(voices: [appleBuiltIn, spoofedExtension])
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let disallowedIdentifiers = [
            "com.example.neuraltts.voice.alice",
            "com.apple.",
            "com.apple.bad/voice",
            "com.apple.bad voice",
            spoofedExtension.identifier
        ]

        for badIdentifier in disallowedIdentifiers {
            VoicePreferences.speechSynthesisVoiceIdentifier = badIdentifier
            do {
                _ = try await coordinator.speak("Should fail closed")
                XCTFail("Expected .voiceNotPermitted for \(badIdentifier)")
            } catch let error as SpeechSynthesisFailure {
                XCTAssertEqual(error, .voiceNotPermitted, "Unexpected failure for \(badIdentifier)")
            } catch {
                XCTFail("Unexpected error for \(badIdentifier): \(error)")
            }
            XCTAssertEqual(
                VoicePreferences.speechSynthesisVoiceIdentifier,
                badIdentifier,
                "Policy violation must never clear persisted identifier \(badIdentifier)"
            )
        }

        XCTAssertTrue(backend.spokenCalls.isEmpty)
    }

    func testAVSpeechOutputServiceFiltersAndRanksVoicesThroughVoiceResolutionPolicy() {
        let standard = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            quality: 1
        )
        let enhanced = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.enhanced.en-US.Zoe",
            name: "Zoe",
            language: "en-US",
            quality: 2
        )
        let premium = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.premium.en-US.Ava",
            name: "Ava",
            language: "en-US",
            quality: 3
        )
        let thirdParty = SynthesisVoiceCandidate(
            identifier: "com.example.voice.Alice",
            name: "Alice",
            language: "en-US",
            quality: 3
        )

        let service = AVSpeechOutputService(
            voiceResolutionPolicy: .shared,
            candidatesProvider: { [standard, thirdParty, enhanced, premium] }
        )
        let voices = service.availableVoices()
        XCTAssertEqual(voices.map(\.identifier), [premium.identifier, enhanced.identifier, standard.identifier])
        XCTAssertEqual(voices.map(\.qualityTier), [.premium, .enhanced, .standard])
    }
}
