import CoreAudio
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
    private var routeResetCountStorage = 0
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

    var routeResetCount: Int {
        lock.withLock { routeResetCountStorage }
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

    func resetForRouteChange() {
        lock.withLock {
            routeResetCountStorage += 1
            stopCountStorage += 1
        }
    }
}

private final class SynthesisMockOutputDeviceInspector: OutputDeviceInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var route: AudioDeviceRoute
    private var onChange: (@Sendable (AudioDeviceRoute) -> Void)?

    init(route: AudioDeviceRoute) {
        self.route = route
    }

    func defaultOutputDevice() -> AudioObjectID? {
        lock.withLock { route.deviceID }
    }

    func transportType(of device: AudioObjectID) -> UInt32? {
        lock.withLock { route.deviceID == device ? route.transportType : nil }
    }

    func currentOutputRoute() -> AudioDeviceRoute {
        lock.withLock { route }
    }

    func startObservingDefaultOutputChanges(_ onChange: @escaping @Sendable (AudioDeviceRoute) -> Void) {
        lock.withLock { self.onChange = onChange }
    }

    func stopObservingDefaultOutputChanges() {
        lock.withLock { self.onChange = nil }
    }

    func emitRouteChange(_ newRoute: AudioDeviceRoute) {
        let callback: (@Sendable (AudioDeviceRoute) -> Void)? = lock.withLock {
            route = newRoute
            return onChange
        }
        callback?(newRoute)
    }
}

private struct SynthesisNoOpCuePlayer: VoiceSoundCuePlaying {
    func play(_ cue: VoiceSoundCue) async {
        _ = cue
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

    // MARK: - Coordinator-Backed AVSpeechOutputService

    func testAVSpeechOutputServiceFiltersThirdPartyVoicesAndRoutesThroughCoordinator() async {
        let appleVoice = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US"
        )
        let thirdPartyVoice = SynthesisVoiceCandidate(
            identifier: "com.thirdparty.voice.CloudVoice",
            name: "CloudVoice",
            language: "en-US",
            isThirdPartyAudioUnitExtension: true
        )
        let backend = FakeSpeechSynthesizerBackend(voices: [appleVoice, thirdPartyVoice])
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let service = AVSpeechOutputService(
            coordinator: coordinator,
            availableVoicesProvider: { [appleVoice, thirdPartyVoice] }
        )

        let listed = service.availableVoices()
        XCTAssertEqual(listed.map(\.identifier), [appleVoice.identifier])

        let config = SpeechOutputConfiguration(
            voiceIdentifier: appleVoice.identifier,
            rate: 0.65,
            pitch: 1.2,
            volume: 0.8
        )
        XCTAssertTrue(service.speak("Hello coordinator preview", configuration: config))
        XCTAssertTrue(service.isSpeaking)

        // Allow async coordinator task to start playback.
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls[0].text, "Hello coordinator preview")
        XCTAssertEqual(backend.spokenCalls[0].voiceIdentifier, appleVoice.identifier)
        XCTAssertEqual(backend.spokenCalls[0].rate, 0.65, accuracy: 0.001)
        XCTAssertEqual(backend.spokenCalls[0].pitchMultiplier, 1.2, accuracy: 0.001)
        XCTAssertEqual(backend.spokenCalls[0].volume, 0.8, accuracy: 0.001)

        service.stop()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(service.isSpeaking)
        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
    }

    func testAVSpeechOutputServiceResetsSpeakingStateWhenAdmissionGateRefuses() async {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let service = AVSpeechOutputService(
            coordinator: coordinator,
            availableVoicesProvider: { backend.availableVoices() }
        )

        let refusalExpectation = expectation(description: "speaking state resets on refusal")
        service.onSpeakingStateChanged = { isSpeaking in
            if !isSpeaking {
                refusalExpectation.fulfill()
            }
        }

        XCTAssertTrue(service.speak("Blocked during secure input", configuration: .defaults))
        await fulfillment(of: [refusalExpectation], timeout: 2.0)

        XCTAssertFalse(service.isSpeaking)
        XCTAssertTrue(backend.spokenCalls.isEmpty)
    // MARK: - Output Lease Arbitration & Mid-Utterance Route Recovery

    private func makeArbitrator(
        inspector: SynthesisMockOutputDeviceInspector,
        recorder: VoiceDiagnosticsRecorder
    ) -> VoiceAudioArbitrator {
        VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: SynthesisNoOpCuePlayer(),
            diagnosticsRecorder: recorder,
            startCueSettlingNanoseconds: 0
        )
    }

    func testOutputHotSwapCoalescesRapidEventsAndResumesFromWordBoundary() async throws {
        let recorder = makeIsolatedRecorder()
        let inspector = SynthesisMockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 40_000_000,
            maximumRouteRecoveryAttempts: 3
        )

        let text = "Hello world from DevType speech"
        let gen1 = try await coordinator.speak(text)
        let leaseActiveAfterStart = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(leaseActiveAfterStart)

        // Advance progress to the word "world" (UTF-16 location 6, length 5).
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 5), generation: gen1)

        // Emit rapid Bluetooth/USB route burst inside the 40 ms debounce window.
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeUSB))
        try await Task.sleep(nanoseconds: 10_000_000)
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBluetooth))
        try await Task.sleep(nanoseconds: 10_000_000)
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBluetoothLE))

        let deadline = Date().addingTimeInterval(2)
        while backend.spokenCalls.count < 2 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(backend.routeResetCount, 1, "Rapid route burst must coalesce into a single recovery")
        XCTAssertEqual(backend.spokenCalls.count, 2)
        XCTAssertEqual(backend.spokenCalls[1].text, "world from DevType speech")
        let gen2 = backend.spokenCalls[1].generation
        XCTAssertGreaterThan(gen2, gen1)

        // Late didCancel from the old stalled utterance must be ignored.
        await coordinator.handleDelegateEvent(.didCancel, generation: gen1)
        let stateAfterLateCancel = await coordinator.currentState
        XCTAssertTrue(stateAfterLateCancel.isActive)

        // Progress on the resumed slice ("from" at offset 6 in slice => offset 12 in full text).
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 4), generation: gen2)
        let progressed = await coordinator.currentState
        XCTAssertEqual(
            progressed,
            .speaking(
                generation: gen2,
                progress: SpeechSynthesisProgress(
                    utf16Location: 12,
                    utf16Length: 4,
                    totalUTF16Length: text.utf16.count
                )
            )
        )

        // Completion transitions to idle, releases the output lease, and clears volatile text.
        await coordinator.handleDelegateEvent(.didFinish, generation: gen2)
        let finalState = await coordinator.currentState
        let leaseAfterFinish = await arbitrator.isOutputLeaseActive
        let retainsUtterance = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(finalState, .idle)
        XCTAssertFalse(leaseAfterFinish)
        XCTAssertFalse(retainsUtterance)
    }

    func testMissingOutputDeviceStopsReleasesLeaseAndRecordsContentFreeDiagnostic() async throws {
        VoicePreferences.isVoiceTracingEnabled = true
        let recorder = makeIsolatedRecorder()
        let inspector = SynthesisMockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 10_000_000,
            maximumRouteRecoveryAttempts: 3
        )

        let privateText = "Confidential spoken snippet payload"
        _ = try await coordinator.speak(privateText)
        let leaseActiveBeforeDrop = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(leaseActiveBeforeDrop)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: nil, transportType: nil))

        let deadline = Date().addingTimeInterval(2)
        while await coordinator.currentState != .idle && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let state = await coordinator.currentState
        let leaseAfterDrop = await arbitrator.isOutputLeaseActive
        let retainsUtterance = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(state, .idle)
        XCTAssertFalse(leaseAfterDrop)
        XCTAssertFalse(retainsUtterance)

        let diagnostics = recorder.recentTerminalDiagnostics()
        XCTAssertEqual(diagnostics.count, 1)
        XCTAssertEqual(diagnostics.first?.stage, .synthesis)
        XCTAssertEqual(diagnostics.first?.provider, .appleSpeechSynthesis)
        XCTAssertEqual(diagnostics.first?.code, .failure(.deviceChangeInterrupted))
        XCTAssertEqual(diagnostics.first?.recoverability, .userActionRequired)

        let trace = recorder.read() ?? ""
        XCTAssertFalse(trace.contains(privateText), "Diagnostics trace must remain content-free")
    }

    func testExceedingRouteRecoveryRetryLimitStopsReleasesLeaseAndRecordsDiagnostic() async throws {
        let recorder = makeIsolatedRecorder()
        let inspector = SynthesisMockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 10_000_000,
            maximumRouteRecoveryAttempts: 2
        )

        _ = try await coordinator.speak("One two three four five")

        // First two route changes recover.
        for attempt in 1...2 {
            inspector.emitRouteChange(
                AudioDeviceRoute(
                    deviceID: AudioObjectID(20 + attempt),
                    transportType: kAudioDeviceTransportTypeUSB
                )
            )
            let deadline = Date().addingTimeInterval(2)
            while backend.spokenCalls.count < (1 + attempt) && Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(backend.spokenCalls.count, 1 + attempt)
        }

        // Third route change exceeds retry limit (2) and stops cleanly.
        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 99, transportType: kAudioDeviceTransportTypeBluetooth)
        )
        let deadline = Date().addingTimeInterval(2)
        while await coordinator.currentState != .idle && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let finalState = await coordinator.currentState
        let leaseActive = await arbitrator.isOutputLeaseActive
        let retainsUtterance = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(finalState, .idle)
        XCTAssertFalse(leaseActive)
        XCTAssertFalse(retainsUtterance)
        XCTAssertEqual(backend.spokenCalls.count, 3)

        let diagnostics = recorder.recentTerminalDiagnostics()
        XCTAssertEqual(diagnostics.count, 1)
        XCTAssertEqual(diagnostics.first?.code, .failure(.deviceChangeInterrupted))
        XCTAssertEqual(diagnostics.first?.recoverability, .notRecoverable)
    }

    func testCoordinatorDefersBehindActiveCaptureAndStopsOnPreemption() async throws {
        let recorder = makeIsolatedRecorder()
        let inspector = SynthesisMockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let captureLease1 = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )

        let deferredSpeak = Task {
            try await coordinator.speak("Deferred until dictation ends")
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(backend.spokenCalls.isEmpty, "Speech must not start while capture holds the lease")

        await arbitrator.releaseCaptureLease(captureLease1)
        _ = try await deferredSpeak.value
        XCTAssertEqual(backend.spokenCalls.count, 1)
        let outputActive = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(outputActive)

        // Starting a new capture session must preempt active speech before granting capture.
        let captureLease2 = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 2),
            playStartCue: false
        )
        let stateAfterPreempt = await coordinator.currentState
        let outputActiveAfterPreempt = await arbitrator.isOutputLeaseActive
        let retainsUtterance = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(stateAfterPreempt, .idle)
        XCTAssertFalse(outputActiveAfterPreempt)
        XCTAssertFalse(retainsUtterance)
        XCTAssertEqual(backend.stopCount, 1)

        await arbitrator.releaseCaptureLease(captureLease2)
    }

    func testAVSpeechOutputServiceRoutesThroughCoordinatorAndPreemptsOnCapture() async throws {
        let recorder = makeIsolatedRecorder()
        let inspector = SynthesisMockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let previewService = AVSpeechOutputService(
            coordinator: coordinator,
            availableVoicesProvider: {
                [
                    SynthesisVoiceCandidate(
                        identifier: "com.apple.voice.compact.en-US.Samantha",
                        name: "Samantha",
                        language: "en-US"
                    )
                ]
            }
        )

        XCTAssertTrue(previewService.speak("Voice preference preview", configuration: .defaults))
        let startDeadline = Date().addingTimeInterval(2)
        while backend.spokenCalls.isEmpty && Date() < startDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(backend.spokenCalls.count, 1)
        let leaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(leaseActive)

        // Dictation acquiring capture preempts the preview cleanly.
        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )
        let stopDeadline = Date().addingTimeInterval(2)
        while previewService.isSpeaking && Date() < stopDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(previewService.isSpeaking)
        let coordState = await coordinator.currentState
        XCTAssertEqual(coordState, .idle)
        let outputActiveAfterPreempt = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(outputActiveAfterPreempt)

        await arbitrator.releaseCaptureLease(captureLease)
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

        // #150 made AVSpeechOutputService coordinator-backed; its voice list still flows through
        // OnDeviceVoiceFilter, so the #155 filtering contract is asserted on that service.
        let (service, _) = makeCoordinatorBackedOutputService(candidates: candidates)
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

    func testAVSpeechOutputServiceSpeakRefusesThirdPartyAndMalformedIdentifiersFailClosed() async throws {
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

        // The coordinator-backed service (#150) resolves the voice inside SpeechSynthesisCoordinator
        // through OnDeviceVoiceFilter.resolveVoice, so a refused identifier must never reach the backend
        // and the preview must settle back to not speaking.
        let (service, backend) = makeCoordinatorBackedOutputService(candidates: candidates)

        let disallowedIdentifiers = [
            "com.example.neuraltts.voice.alice",
            "com.apple.spoofed.audiounit.voice",
            "com.apple.",
            "com.apple.voice/traversal"
        ]

        for identifier in disallowedIdentifiers {
            _ = service.speak(
                "Preview phrase",
                configuration: SpeechOutputConfiguration(voiceIdentifier: identifier)
            )
            try await waitForOutputServiceToSettle(service)
            XCTAssertFalse(service.isSpeaking, "Expected fail-closed refusal for \(identifier)")
        }
        XCTAssertTrue(backend.spokenCalls.isEmpty)
    }

    func testAVSpeechOutputServiceSpeakResolvesSystemDefaultToAdmittedAppleVoice() async throws {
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

        let (service, backend) = makeCoordinatorBackedOutputService(candidates: candidates)

        let started = service.speak(
            "Preview phrase",
            configuration: SpeechOutputConfiguration(voiceIdentifier: nil)
        )
        XCTAssertTrue(started)
        let deadline = Date().addingTimeInterval(2)
        while backend.spokenCalls.isEmpty && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(service.isSpeaking)
        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls.first?.voiceIdentifier, "com.apple.voice.compact.en-US.Samantha")
        service.stop()

        // When only third-party voices exist, System Default must fail closed.
        let (thirdPartyOnlyService, thirdPartyOnlyBackend) = makeCoordinatorBackedOutputService(candidates: [
            SynthesisVoiceCandidate(
                identifier: "com.example.neuraltts.voice.alice",
                name: "Alice Cloud",
                language: "en-US",
                isThirdPartyAudioUnitExtension: true
            )
        ])

        _ = thirdPartyOnlyService.speak(
            "Preview phrase",
            configuration: SpeechOutputConfiguration(voiceIdentifier: nil)
        )
        try await waitForOutputServiceToSettle(thirdPartyOnlyService)
        XCTAssertFalse(thirdPartyOnlyService.isSpeaking)
        XCTAssertTrue(thirdPartyOnlyBackend.spokenCalls.isEmpty)
    }

    private func makeCoordinatorBackedOutputService(
        candidates: [SynthesisVoiceCandidate]
    ) -> (AVSpeechOutputService, FakeSpeechSynthesizerBackend) {
        let backend = FakeSpeechSynthesizerBackend(voices: candidates)
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let service = AVSpeechOutputService(
            coordinator: coordinator,
            availableVoicesProvider: { candidates }
        )
        return (service, backend)
    }

    private func waitForOutputServiceToSettle(_ service: AVSpeechOutputService) async throws {
        let deadline = Date().addingTimeInterval(2)
        while service.isSpeaking && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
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
