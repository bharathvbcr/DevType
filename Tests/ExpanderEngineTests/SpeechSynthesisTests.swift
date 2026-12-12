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

    // MARK: - AVSpeechOutputService OnDeviceVoiceFilter Enforcement

    func testAVSpeechOutputServiceAvailableVoicesFiltersThirdPartyAndSortsAdmitted() {
        let candidates = [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US",
                isThirdPartyAudioUnitExtension: false
            ),
            SynthesisVoiceCandidate(
                identifier: "com.example.neuraltts.voice.alice",
                name: "Alice Cloud",
                language: "en-US",
                isThirdPartyAudioUnitExtension: false
            ),
            SynthesisVoiceCandidate(
                identifier: "com.apple.spoofed.audiounit.voice",
                name: "Aaron Spoofed",
                language: "en-US",
                isThirdPartyAudioUnitExtension: true
            ),
            SynthesisVoiceCandidate(
                identifier: "com.apple.",
                name: "Malformed",
                language: "en-US",
                isThirdPartyAudioUnitExtension: false
            ),
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.ja-JP.Kyoko",
                name: "Kyoko",
                language: "ja-JP",
                isThirdPartyAudioUnitExtension: false
            )
        ]

        let service = AVSpeechOutputService(candidateVoicesProvider: { candidates })
        let voices = service.availableVoices()

        XCTAssertEqual(
            voices,
            [
                SpeechVoiceDescriptor(
                    identifier: "com.apple.voice.compact.ja-JP.Kyoko",
                    name: "Kyoko",
                    language: "ja-JP"
                ),
                SpeechVoiceDescriptor(
                    identifier: "com.apple.voice.compact.en-US.Samantha",
                    name: "Samantha",
                    language: "en-US"
                )
            ]
        )
    }

    func testAVSpeechOutputServiceSpeakRefusesThirdPartyAndMalformedIdentifiersFailClosed() {
        let candidates = [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US",
                isThirdPartyAudioUnitExtension: false
            ),
            SynthesisVoiceCandidate(
                identifier: "com.example.neuraltts.voice.alice",
                name: "Alice Cloud",
                language: "en-US",
                isThirdPartyAudioUnitExtension: false
            ),
            SynthesisVoiceCandidate(
                identifier: "com.apple.spoofed.audiounit.voice",
                name: "Spoofed AU",
                language: "en-US",
                isThirdPartyAudioUnitExtension: true
            )
        ]

        var speakInvocations = 0
        let service = AVSpeechOutputService(
            candidateVoicesProvider: { candidates },
            preferredLanguageProvider: { "en-US" },
            speakHandler: { _, _, _ in
                speakInvocations += 1
                return true
            }
        )

        let disallowedIdentifiers = [
            "com.example.neuraltts.voice.alice",
            "com.apple.spoofed.audiounit.voice",
            "com.apple.",
            "com.apple.voice/traversal"
        ]

        for identifier in disallowedIdentifiers {
            let started = service.speak(
                "Preview phrase",
                configuration: SpeechOutputConfiguration(voiceIdentifier: identifier)
            )
            XCTAssertFalse(started, "Expected fail-closed refusal for \(identifier)")
            XCTAssertFalse(service.isSpeaking)
        }
        XCTAssertEqual(speakInvocations, 0)
    }

    func testAVSpeechOutputServiceSpeakResolvesSystemDefaultToAdmittedAppleVoice() {
        let candidates = [
            SynthesisVoiceCandidate(
                identifier: "com.example.neuraltts.voice.alice",
                name: "Alice Cloud",
                language: "en-US",
                isThirdPartyAudioUnitExtension: false
            ),
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.ja-JP.Kyoko",
                name: "Kyoko",
                language: "ja-JP",
                isThirdPartyAudioUnitExtension: false
            ),
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US",
                isThirdPartyAudioUnitExtension: false
            )
        ]

        var spokenVoices: [SynthesisVoiceCandidate] = []
        let service = AVSpeechOutputService(
            candidateVoicesProvider: { candidates },
            preferredLanguageProvider: { "en-US" },
            speakHandler: { _, resolvedVoice, _ in
                spokenVoices.append(resolvedVoice)
                return true
            }
        )

        let started = service.speak(
            "Preview phrase",
            configuration: SpeechOutputConfiguration(voiceIdentifier: nil)
        )
        XCTAssertTrue(started)
        XCTAssertTrue(service.isSpeaking)
        XCTAssertEqual(spokenVoices.count, 1)
        XCTAssertEqual(spokenVoices[0].identifier, "com.apple.voice.compact.en-US.Samantha")

        // When only third-party voices exist, System Default must fail closed.
        var thirdPartyOnlyInvocations = 0
        let thirdPartyOnlyService = AVSpeechOutputService(
            candidateVoicesProvider: {
                [
                    SynthesisVoiceCandidate(
                        identifier: "com.example.neuraltts.voice.alice",
                        name: "Alice Cloud",
                        language: "en-US",
                        isThirdPartyAudioUnitExtension: true
                    )
                ]
            },
            preferredLanguageProvider: { "en-US" },
            speakHandler: { _, _, _ in
                thirdPartyOnlyInvocations += 1
                return true
            }
        )

        XCTAssertFalse(
            thirdPartyOnlyService.speak(
                "Preview phrase",
                configuration: SpeechOutputConfiguration(voiceIdentifier: nil)
            )
        )
        XCTAssertEqual(thirdPartyOnlyInvocations, 0)
    }

    func testCoordinatorSpeaksWithDefaultAppleVoiceAfterLegacyThirdPartyPreferenceSanitization() async throws {
        UserDefaults.standard.set(
            "com.example.legacy.audiounit.Alice",
            forKey: VoicePreferences.ttsVoiceIdentifierKey
        )

        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        _ = try await coordinator.speak("Hello after upgrade")
        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls[0].voiceIdentifier, "com.apple.voice.compact.en-US.Samantha")
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsVoiceIdentifierKey))
    }
}
