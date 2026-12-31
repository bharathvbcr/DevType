import ApplicationServices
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
    private var eventHandler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?
    private var generationSequences: [SessionGeneration: UInt64] = [:]
    private var spokenCallsStorage: [SpokenCall] = []
    private var pauseCountStorage = 0
    private var resumeCountStorage = 0
    private var stopCountStorage = 0
    private var routeResetCountStorage = 0
    private var operationsStorage: [String] = []
    var speakShouldSucceed = true
    var pauseShouldSucceed = true
    var resumeShouldSucceed = true
    var requiresAppleVoiceResolution = true
    var customVoiceDisplayName: String?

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

    var operations: [String] {
        lock.withLock { operationsStorage }
    }

    func setEventHandler(_ handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) {
        lock.withLock {
            eventHandler = handler
        }
    }

    func emit(
        _ event: SpeechSynthesisDelegateEvent,
        generation: SessionGeneration,
        sequence: UInt64? = nil
    ) {
        let resolved: (UInt64, (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) = lock.withLock {
            let nextSeq: UInt64
            if let sequence {
                nextSeq = sequence
                if sequence > (generationSequences[generation] ?? 0) {
                    generationSequences[generation] = sequence
                }
            } else {
                nextSeq = (generationSequences[generation] ?? 0) &+ 1
                generationSequences[generation] = nextSeq
            }
            return (nextSeq, eventHandler)
        }
        resolved.1?(generation, resolved.0, event)
    }

    func availableVoices() -> [SynthesisVoiceCandidate] {
        lock.withLock { voices }
    }

    func activeVoiceDisplayName(explicitVoiceIdentifier: String?) -> String {
        if let customVoiceDisplayName {
            return customVoiceDisplayName
        }
        return explicitVoiceIdentifier ?? ""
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
            operationsStorage.append("speak")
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
            operationsStorage.append("resetForRouteChange")
            routeResetCountStorage += 1
            stopCountStorage += 1
        }
    }
}

private final class SynthesisMockOutputDeviceInspector: OutputDeviceInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var route: AudioDeviceRoute
    private var onChange: (@Sendable (AudioDeviceRoute) -> Void)?
    private var onCurrentOutputRoute: (@Sendable () -> Void)?

    init(route: AudioDeviceRoute) {
        self.route = route
    }

    func setOnCurrentOutputRoute(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { self.onCurrentOutputRoute = handler }
    }

    func defaultOutputDevice() -> AudioObjectID? {
        lock.withLock { route.deviceID }
    }

    func transportType(of device: AudioObjectID) -> UInt32? {
        lock.withLock { route.deviceID == device ? route.transportType : nil }
    }

    func currentOutputRoute() -> AudioDeviceRoute {
        let (currentRoute, hook): (AudioDeviceRoute, (@Sendable () -> Void)?) = lock.withLock {
            (route, onCurrentOutputRoute)
        }
        hook?()
        return currentRoute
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

    func emitRouteChange(_ deliveredRoute: AudioDeviceRoute, liveRoute: AudioDeviceRoute) {
        let callback: (@Sendable (AudioDeviceRoute) -> Void)? = lock.withLock {
            route = liveRoute
            return onChange
        }
        callback?(deliveredRoute)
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
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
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
        let pausingState = await coordinator.currentState
        XCTAssertEqual(
            pausingState,
            .pausing(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: 13)
            )
        )

        await coordinator.handleDelegateEvent(.didPause, generation: gen)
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
        let resumingState = await coordinator.currentState
        XCTAssertEqual(
            resumingState,
            .resuming(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: 13)
            )
        )

        await coordinator.handleDelegateEvent(.didContinue, generation: gen)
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
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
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
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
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
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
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
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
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
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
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

    func testAdmissionGateRefusesConcealedSelectionEvenWhenSecureContextIsFalse() {
        let gate = SpeechSynthesisAdmissionGate(isSecureContext: { false })
        let concealed = SelectionReader.Result(
            text: "hunter2",
            bundleID: "com.example.vault",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.concealed, .transient]
        )
        XCTAssertEqual(gate.validate(selection: concealed), .failure(.secretRefused))

        let transientOnly = SelectionReader.Result(
            text: "Hello from custom editor",
            bundleID: "com.example.editor",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.transient, .autoGenerated]
        )
        XCTAssertEqual(gate.validate(selection: transientOnly), .success("Hello from custom editor"))
    }

    func testLiveSpeechSecureContextPolicyChecksSecureInputFirstAndRefusesUntrustedOrNilFocus() {
        var focusedChecks = 0
        XCTAssertTrue(
            SpeechSynthesisAdmissionGate.isLiveSecureContext(
                secureEventInputEnabled: { true },
                focusedElementSecure: {
                    focusedChecks += 1
                    return false
                }
            ),
            "Active Secure Event Input must block speech immediately"
        )
        XCTAssertEqual(
            focusedChecks,
            0,
            "Focused element check must not run when OS Secure Event Input is already active"
        )

        XCTAssertFalse(
            SpeechSynthesisAdmissionGate.isLiveSecureContext(
                secureEventInputEnabled: { false },
                focusedElementSecure: {
                    focusedChecks += 1
                    return false
                }
            )
        )
        XCTAssertEqual(focusedChecks, 1)

        XCTAssertTrue(
            SpeechSynthesisAdmissionGate.isLiveSecureContext(
                secureEventInputEnabled: { false },
                focusedElementSecure: {
                    focusedChecks += 1
                    return true
                }
            )
        )
        XCTAssertEqual(focusedChecks, 2)

        // Owner policy: speech admission stays fail-closed like main's isFocusedElementSecure.
        // Untrusted Accessibility and nil focus refuse (true), whatever the role says.
        XCTAssertTrue(
            AXContextChecker.isFocusedElementSecureForSpeechPolicy(
                axTrusted: false,
                focusedElementAvailable: false,
                role: nil,
                subrole: nil
            )
        )
        XCTAssertTrue(
            AXContextChecker.isFocusedElementSecureForSpeechPolicy(
                axTrusted: false,
                focusedElementAvailable: true,
                role: "AXTextField",
                subrole: nil
            )
        )
        XCTAssertTrue(
            AXContextChecker.isFocusedElementSecureForSpeechPolicy(
                axTrusted: true,
                focusedElementAvailable: false,
                role: nil,
                subrole: nil
            )
        )

        // Focused secure fields (AXSecureTextField / AXSecureTextArea) by role or subrole return true.
        XCTAssertTrue(
            AXContextChecker.isFocusedElementSecureForSpeechPolicy(
                axTrusted: true,
                focusedElementAvailable: true,
                role: "AXSecureTextField",
                subrole: nil
            )
        )
        XCTAssertTrue(
            AXContextChecker.isFocusedElementSecureForSpeechPolicy(
                axTrusted: true,
                focusedElementAvailable: true,
                role: "AXSecureTextArea",
                subrole: nil
            )
        )
        XCTAssertTrue(
            AXContextChecker.isFocusedElementSecureForSpeechPolicy(
                axTrusted: true,
                focusedElementAvailable: true,
                role: "AXTextField",
                subrole: "AXSecureTextField"
            )
        )
        XCTAssertTrue(
            AXContextChecker.isFocusedElementSecureForSpeechPolicy(
                axTrusted: true,
                focusedElementAvailable: true,
                role: "AXTextArea",
                subrole: "AXSecureTextArea"
            )
        )

        // Non-secure roles return false.
        XCTAssertFalse(
            AXContextChecker.isFocusedElementSecureForSpeechPolicy(
                axTrusted: true,
                focusedElementAvailable: true,
                role: "AXTextField",
                subrole: nil
            )
        )
        XCTAssertFalse(
            AXContextChecker.isFocusedElementSecureForSpeechPolicy(
                axTrusted: true,
                focusedElementAvailable: true,
                role: nil,
                subrole: nil
            )
        )

        // Text expansion policy remains fail-closed when AX is untrusted or focus is unavailable.
        XCTAssertTrue(
            AXContextChecker.mustRefuseExpandWhenFocusedUnknown(
                axTrusted: false,
                focusedElementAvailable: false
            )
        )
        XCTAssertTrue(
            AXContextChecker.mustRefuseExpandWhenFocusedUnknown(
                axTrusted: true,
                focusedElementAvailable: false
            )
        )
    }

    func testSelectionSecureContextPolicyOnlyChecksFocusedElementForLiveSelections() {
        var focusedChecks = 0

        // OS Secure Event Input short-circuits every selection source without querying AX focus.
        for source in [SelectionReader.Source.live, .clipboard, .cached] {
            XCTAssertTrue(
                SpeechSynthesisAdmissionGate.isSelectionSecureContext(
                    source: source,
                    secureEventInputEnabled: { true },
                    focusedElementSecure: {
                        focusedChecks += 1
                        return false
                    }
                ),
                "Active Secure Event Input must block \(source.rawValue) selections"
            )
        }
        XCTAssertEqual(focusedChecks, 0)

        // Clipboard fallback and cached selections bypass the AX focused-element check.
        for source in [SelectionReader.Source.clipboard, .cached] {
            XCTAssertFalse(
                SpeechSynthesisAdmissionGate.isSelectionSecureContext(
                    source: source,
                    secureEventInputEnabled: { false },
                    focusedElementSecure: {
                        focusedChecks += 1
                        return true
                    }
                ),
                "\(source.rawValue) selections must not require live AX focus when Secure Event Input is off"
            )
        }
        XCTAssertEqual(focusedChecks, 0)

        // Live selections consult focusedElementSecure and fail closed when it reports true.
        XCTAssertTrue(
            SpeechSynthesisAdmissionGate.isSelectionSecureContext(
                source: .live,
                secureEventInputEnabled: { false },
                focusedElementSecure: {
                    focusedChecks += 1
                    return true
                }
            )
        )
        XCTAssertEqual(focusedChecks, 1)

        XCTAssertFalse(
            SpeechSynthesisAdmissionGate.isSelectionSecureContext(
                source: .live,
                secureEventInputEnabled: { false },
                focusedElementSecure: {
                    focusedChecks += 1
                    return false
                }
            )
        )
        XCTAssertEqual(focusedChecks, 2)
    }

    func testLiveSpeechAdmissionGatePolicyIsSourceAwareAcrossLocalClipboardCachedAndLiveInputs() {
        func makePolicyGate(
            secureEventInput: Bool,
            axTrusted: Bool,
            focusedElementAvailable: Bool,
            role: String? = nil,
            subrole: String? = nil,
            onFocusedCheck: (@Sendable () -> Void)? = nil
        ) -> SpeechSynthesisAdmissionGate {
            SpeechSynthesisAdmissionGate(
                isSecureEventInputEnabled: { secureEventInput },
                isFocusedElementSecure: { _ in
                    onFocusedCheck?()
                    return AXContextChecker.isFocusedElementSecureForSpeechPolicy(
                        axTrusted: axTrusted,
                        focusedElementAvailable: focusedElementAvailable,
                        role: role,
                        subrole: subrole
                    )
                }
            )
        }

        let normalSnippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "Hello team"
        )
        let secretSnippet = SnippetModel(
            title: "API Key",
            triggerKeyword: ";key",
            replacementText: "sk-live-secret",
            isSecret: true
        )
        let secretModel = SecretModel(title: "Prod Password")
        let liveSelection = SelectionReader.Result(
            text: "Live AX selection",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live,
            via: .selectedText
        )
        let clipboardFallback = SelectionReader.Result(
            text: "Clipboard fallback utterance",
            bundleID: "com.example.custom",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.transient]
        )
        let cachedSelection = SelectionReader.Result(
            text: "Cached selection utterance",
            bundleID: "com.example.editor",
            isWeakAX: false,
            source: .cached,
            via: .selectedText
        )
        let concealedSelection = SelectionReader.Result(
            text: "concealed-secret",
            bundleID: "com.example.vault",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.concealed]
        )

        // 1. OS Secure Event Input blocks every speech entry point without touching AX focus.
        let secureInputFocusCounter = UnfairLock()
        var secureInputFocusChecks = 0
        let secureInputGate = makePolicyGate(
            secureEventInput: true,
            axTrusted: false,
            focusedElementAvailable: false,
            onFocusedCheck: {
                secureInputFocusCounter.withLock { secureInputFocusChecks += 1 }
            }
        )
        XCTAssertEqual(secureInputGate.validate(text: "Hello"), .failure(.secureInputActive))
        XCTAssertEqual(secureInputGate.validate(snippet: normalSnippet), .failure(.secureInputActive))
        XCTAssertEqual(secureInputGate.validate(selection: liveSelection), .failure(.secureInputActive))
        XCTAssertEqual(secureInputGate.validate(selection: clipboardFallback), .failure(.secureInputActive))
        XCTAssertEqual(secureInputGate.validate(selection: cachedSelection), .failure(.secureInputActive))
        XCTAssertEqual(secureInputGate.validate(selection: concealedSelection), .failure(.secretRefused))
        XCTAssertEqual(secureInputFocusCounter.withLock { secureInputFocusChecks }, 0)

        // 2. Focused AXSecureTextField and AXSecureTextArea block live selections even when
        //    Secure Event Input is off, while local playback and non-AX sources remain allowed.
        let secureFieldGates = [
            makePolicyGate(secureEventInput: false, axTrusted: true, focusedElementAvailable: true, role: "AXSecureTextField"),
            makePolicyGate(secureEventInput: false, axTrusted: true, focusedElementAvailable: true, role: "AXSecureTextArea"),
            makePolicyGate(secureEventInput: false, axTrusted: true, focusedElementAvailable: true, role: "AXTextField", subrole: "AXSecureTextField"),
            makePolicyGate(secureEventInput: false, axTrusted: true, focusedElementAvailable: true, role: "AXTextArea", subrole: "AXSecureTextArea")
        ]
        for gate in secureFieldGates {
            XCTAssertEqual(gate.validate(selection: liveSelection), .failure(.secureInputActive))
            XCTAssertEqual(gate.validate(text: "Voice preview sample"), .success("Voice preview sample"))
            XCTAssertEqual(gate.validate(snippet: normalSnippet), .success("Hello team"))
            XCTAssertEqual(gate.validate(selection: clipboardFallback), .success("Clipboard fallback utterance"))
            XCTAssertEqual(gate.validate(selection: cachedSelection), .success("Cached selection utterance"))
        }

        // 3. Untrusted Accessibility and nil focus fail closed for `.live` selections, while
        //    admitting local previews, snippets, `.clipboard` fallback, and `.cached` captures.
        let nonLiveFocusCounter = UnfairLock()
        var nonLiveFocusChecks = 0
        let unknownContextGates = [
            makePolicyGate(
                secureEventInput: false,
                axTrusted: false,
                focusedElementAvailable: false,
                onFocusedCheck: { nonLiveFocusCounter.withLock { nonLiveFocusChecks += 1 } }
            ),
            makePolicyGate(
                secureEventInput: false,
                axTrusted: true,
                focusedElementAvailable: false,
                onFocusedCheck: { nonLiveFocusCounter.withLock { nonLiveFocusChecks += 1 } }
            ),
            makePolicyGate(
                secureEventInput: false,
                axTrusted: false,
                focusedElementAvailable: true,
                role: "AXTextArea",
                onFocusedCheck: { nonLiveFocusCounter.withLock { nonLiveFocusChecks += 1 } }
            )
        ]
        for gate in unknownContextGates {
            XCTAssertEqual(gate.validate(text: "Voice preview sample"), .success("Voice preview sample"))
            XCTAssertEqual(gate.validate(snippet: normalSnippet), .success("Hello team"))
            XCTAssertEqual(gate.validate(selection: clipboardFallback), .success("Clipboard fallback utterance"))
            XCTAssertEqual(gate.validate(selection: cachedSelection), .success("Cached selection utterance"))
            XCTAssertEqual(gate.validate(selection: concealedSelection), .failure(.secretRefused))
            XCTAssertEqual(gate.validate(snippet: secretSnippet), .failure(.secretRefused))
        }
        XCTAssertEqual(
            nonLiveFocusCounter.withLock { nonLiveFocusChecks },
            0,
            "Local playback, clipboard fallback, and cached selections must not query AX focus"
        )
        for gate in unknownContextGates {
            XCTAssertEqual(gate.validate(selection: liveSelection), .failure(.secureInputActive))
        }
        XCTAssertEqual(nonLiveFocusCounter.withLock { nonLiveFocusChecks }, unknownContextGates.count)

        // 4. A trusted, focused, non-secure field admits all non-secret sources, while still
        //    refusing SecretModel, secret snippets, and concealed clipboard markers.
        let permissiveContextGates = [
            makePolicyGate(secureEventInput: false, axTrusted: true, focusedElementAvailable: true, role: "AXTextArea"),
            makePolicyGate(secureEventInput: false, axTrusted: true, focusedElementAvailable: true, role: "AXTextField", subrole: "AXSearchField")
        ]
        for gate in permissiveContextGates {
            XCTAssertEqual(gate.validate(text: "Voice preview sample"), .success("Voice preview sample"))
            XCTAssertEqual(gate.validate(snippet: normalSnippet), .success("Hello team"))
            XCTAssertEqual(gate.validate(selection: liveSelection), .success("Live AX selection"))
            XCTAssertEqual(gate.validate(selection: clipboardFallback), .success("Clipboard fallback utterance"))
            XCTAssertEqual(gate.validate(selection: cachedSelection), .success("Cached selection utterance"))

            if case .failure(.secretRefused) = gate.validate(secret: secretModel) {
                // Expected fail-closed secret refusal.
            } else {
                XCTFail("SecretModel must always be refused")
            }
            XCTAssertEqual(gate.validate(snippet: secretSnippet), .failure(.secretRefused))
            XCTAssertEqual(gate.validate(selection: concealedSelection), .failure(.secretRefused))
        }
    }

    func testSplitLocalAdmissionSucceedsWhenAccessibilityUntrustedAndEnforcesLocalGuardrails() {
        let axQueries = LockedSynthesisArray<Int>()
        let localAllowedGate = SpeechSynthesisAdmissionGate(
            maximumUTF8Bytes: 64,
            isSecureEventInputEnabled: { false },
            externalAXFocusStatus: { _ in
                axQueries.append(1)
                return .accessibilityUntrusted
            }
        )

        let normalSnippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "Hello team"
        )
        let secretSnippet = SnippetModel(
            title: "API Key",
            triggerKeyword: ";key",
            replacementText: "sk-live-secret",
            isSecret: true
        )
        let imageSnippet = SnippetModel(
            title: "Diagram",
            triggerKeyword: ";img",
            replacementText: "",
            imagePath: "diagram.png"
        )
        let secretModel = SecretModel(title: "Prod Password")

        XCTAssertEqual(
            localAllowedGate.validateLocal(text: "Voice preview sample", source: .voicePreview),
            .success("Voice preview sample")
        )
        XCTAssertEqual(
            localAllowedGate.validateLocal(snippet: normalSnippet, source: .snippetPlayback),
            .success("Hello team")
        )
        if case .failure(.secretRefused) = localAllowedGate.validateLocal(secret: secretModel) {
            // Expected fail-closed secret refusal.
        } else {
            XCTFail("SecretModel must always be refused on local admission")
        }
        XCTAssertEqual(
            localAllowedGate.validateLocal(snippet: secretSnippet, source: .snippetPlayback),
            .failure(.secretRefused)
        )
        XCTAssertEqual(
            localAllowedGate.validateLocal(snippet: imageSnippet, source: .snippetPlayback),
            .failure(.emptyText)
        )
        XCTAssertEqual(
            localAllowedGate.validateLocal(text: "   \n  ", source: .utterance),
            .failure(.emptyText)
        )
        let oversized = String(repeating: "a", count: 65)
        XCTAssertEqual(
            localAllowedGate.validateLocal(text: oversized, source: .utterance),
            .failure(.exceedsByteLimit(byteCount: 65, limit: 64))
        )
        XCTAssertEqual(
            axQueries.values.count,
            0,
            "Local admission must never query Accessibility focus"
        )

        // Active OS Secure Event Input still blocks every local utterance.
        let secureInputGate = SpeechSynthesisAdmissionGate(
            isSecureEventInputEnabled: { true },
            externalAXFocusStatus: { _ in
                axQueries.append(1)
                return .allowed
            }
        )
        XCTAssertEqual(
            secureInputGate.validateLocal(text: "Voice preview sample", source: .voicePreview),
            .failure(.secureInputActive)
        )
        XCTAssertEqual(
            secureInputGate.validateLocal(snippet: normalSnippet, source: .snippetPlayback),
            .failure(.secureInputActive)
        )
        XCTAssertEqual(axQueries.values.count, 0)
    }

    func testSplitExternalSelectionAdmissionEnforcesLiveAXAndSkipsAXForClipboardAndCached() {
        let axQueries = LockedSynthesisArray<Int>()
        let untrustedGate = SpeechSynthesisAdmissionGate(
            isSecureEventInputEnabled: { false },
            externalAXFocusStatus: { _ in
                axQueries.append(1)
                return .accessibilityUntrusted
            }
        )

        let liveSelection = SelectionReader.Result(
            text: "Selected text from AX app",
            bundleID: "com.example.editor",
            isWeakAX: false,
            source: .live,
            via: .selectedText
        )
        let clipboardFallback = SelectionReader.Result(
            text: "Clipboard fallback utterance",
            bundleID: "com.example.custom",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.transient]
        )
        let cachedSelection = SelectionReader.Result(
            text: "Cached selection utterance",
            bundleID: "com.example.editor",
            isWeakAX: false,
            source: .cached,
            via: .cache
        )
        let concealedClipboard = SelectionReader.Result(
            text: "concealed-secret",
            bundleID: "com.example.vault",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.concealed]
        )

        // Clipboard fallback and cached captures skip AX focus checks when Secure Event Input is off.
        XCTAssertEqual(
            untrustedGate.validateExternal(selection: clipboardFallback),
            .success("Clipboard fallback utterance")
        )
        XCTAssertEqual(
            untrustedGate.validateExternal(selection: cachedSelection),
            .success("Cached selection utterance")
        )
        XCTAssertEqual(
            untrustedGate.validateExternal(selection: concealedClipboard),
            .failure(.secretRefused)
        )
        XCTAssertEqual(
            axQueries.values.count,
            0,
            "External clipboard and cached selections must not query AX focus"
        )

        // Live AX capture checks AX trust and reports .accessibilityUntrusted distinctly.
        XCTAssertEqual(
            untrustedGate.validateExternal(selection: liveSelection),
            .failure(.accessibilityUntrusted)
        )
        XCTAssertEqual(axQueries.values.count, 1)

        // Live AX capture refuses secure fields and missing focus as .secureInputActive.
        let secureFieldGate = SpeechSynthesisAdmissionGate(
            isSecureEventInputEnabled: { false },
            externalAXFocusStatus: { _ in .secureField }
        )
        XCTAssertEqual(
            secureFieldGate.validateExternal(selection: liveSelection),
            .failure(.secureInputActive)
        )
        let missingFocusGate = SpeechSynthesisAdmissionGate(
            isSecureEventInputEnabled: { false },
            externalAXFocusStatus: { _ in .focusedElementUnavailable }
        )
        XCTAssertEqual(
            missingFocusGate.validateExternal(selection: liveSelection),
            .failure(.secureInputActive)
        )
        let allowedLiveGate = SpeechSynthesisAdmissionGate(
            isSecureEventInputEnabled: { false },
            externalAXFocusStatus: { _ in .allowed }
        )
        XCTAssertEqual(
            allowedLiveGate.validateExternal(selection: liveSelection),
            .success("Selected text from AX app")
        )

        // Active OS Secure Event Input blocks live, clipboard, and cached selections alike.
        let secureInputGate = SpeechSynthesisAdmissionGate(
            isSecureEventInputEnabled: { true },
            externalAXFocusStatus: { _ in
                axQueries.append(1)
                return .allowed
            }
        )
        XCTAssertEqual(
            secureInputGate.validateExternal(selection: liveSelection),
            .failure(.secureInputActive)
        )
        XCTAssertEqual(
            secureInputGate.validateExternal(selection: clipboardFallback),
            .failure(.secureInputActive)
        )
        XCTAssertEqual(
            secureInputGate.validateExternal(selection: cachedSelection),
            .failure(.secureInputActive)
        )
        XCTAssertEqual(axQueries.values.count, 1)
    }

    func testAccessibilityUntrustedFailureClassificationAndStructuredFocusPolicy() {
        XCTAssertEqual(
            AXContextChecker.evaluateFocusedElementForSpeechPolicy(
                axTrusted: false,
                focusedElementAvailable: true,
                role: "AXTextField",
                subrole: nil
            ),
            .accessibilityUntrusted
        )
        XCTAssertEqual(
            AXContextChecker.evaluateFocusedElementForSpeechPolicy(
                axTrusted: true,
                focusedElementAvailable: false,
                role: nil,
                subrole: nil
            ),
            .focusedElementUnavailable
        )
        XCTAssertEqual(
            AXContextChecker.evaluateFocusedElementForSpeechPolicy(
                axTrusted: true,
                focusedElementAvailable: true,
                role: "AXSecureTextField",
                subrole: nil
            ),
            .secureField
        )
        XCTAssertEqual(
            AXContextChecker.evaluateFocusedElementForSpeechPolicy(
                axTrusted: true,
                focusedElementAvailable: true,
                role: "AXTextArea",
                subrole: "AXSecureTextArea"
            ),
            .secureField
        )
        XCTAssertEqual(
            AXContextChecker.evaluateFocusedElementForSpeechPolicy(
                axTrusted: true,
                focusedElementAvailable: true,
                role: "AXTextArea",
                subrole: nil
            ),
            .allowed
        )

        let failure = SpeechSynthesisFailure.accessibilityUntrusted
        XCTAssertEqual(failure.failureCode, .accessibilityPermissionDenied)
        XCTAssertEqual(failure.recoverability, .userActionRequired)
        XCTAssertEqual(failure.localizationKey, "ai.selection.fail.axUntrusted")
        XCTAssertEqual(failure.diagnosticLabel, "accessibilityUntrusted")
        XCTAssertNotEqual(
            failure.localizationKey,
            SpeechSynthesisFailure.secureInputActive.localizationKey
        )
    }

    func testCoordinatorRecordsContentFreeAdmissionDiagnosticsWithoutSpokenText() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let recorder = makeIsolatedRecorder()
        let priorTracing = recorder.isEnabled
        recorder.isEnabled = true
        defer { recorder.isEnabled = priorTracing }

        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(
                isSecureEventInputEnabled: { false },
                externalAXFocusStatus: { _ in .accessibilityUntrusted }
            ),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let previewText = "Confidential preview phrase 8149"
        _ = try await coordinator.speak(previewText, source: .voicePreview)

        let clipboardSelection = SelectionReader.Result(
            text: "Clipboard rescued sentence 9271",
            bundleID: "com.example.custom",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.transient]
        )
        _ = try await coordinator.speak(selection: clipboardSelection)

        let liveSelection = SelectionReader.Result(
            text: "Untrusted AX live sentence 5510",
            bundleID: "com.example.editor",
            isWeakAX: false,
            source: .live,
            via: .selectedText
        )
        do {
            _ = try await coordinator.speak(selection: liveSelection)
            XCTFail("Expected accessibilityUntrusted failure for live AX capture")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .accessibilityUntrusted)
        }

        let trace = recorder.read() ?? ""
        XCTAssertTrue(trace.contains("synthesis.admission"))
        XCTAssertTrue(trace.contains("context=local.voicePreview outcome=admitted"))
        XCTAssertTrue(trace.contains("context=external.clipboard outcome=admitted"))
        XCTAssertTrue(trace.contains("context=external.live outcome=refused reason=accessibilityUntrusted"))
        XCTAssertFalse(trace.contains(previewText))
        XCTAssertFalse(trace.contains(clipboardSelection.text))
        XCTAssertFalse(trace.contains(liveSelection.text))
    }

    func testAdmissionGateForwardsCapturedElementOnlyForLiveSelections() {
        let lock = UnfairLock()
        var observedElements: [AXUIElement?] = []
        let gate = SpeechSynthesisAdmissionGate(
            isSecureEventInputEnabled: { false },
            isFocusedElementSecure: { element in
                lock.withLock { observedElements.append(element) }
                return false
            }
        )

        let capturedElement = AXUIElementCreateSystemWide()
        let liveWithElement = SelectionReader.Result(
            text: "Live with element",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live,
            via: .selectedText,
            element: capturedElement
        )
        let liveWithoutElement = SelectionReader.Result(
            text: "Live without element",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live,
            via: .selectedText,
            element: nil
        )
        let clipboardResult = SelectionReader.Result(
            text: "Clipboard result",
            bundleID: "com.example.java",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            element: capturedElement
        )
        let cachedResult = SelectionReader.Result(
            text: "Cached result",
            bundleID: "com.example.editor",
            isWeakAX: false,
            source: .cached,
            via: .selectedText,
            element: capturedElement
        )

        XCTAssertEqual(gate.validate(selection: clipboardResult), .success("Clipboard result"))
        XCTAssertEqual(gate.validate(selection: cachedResult), .success("Cached result"))
        XCTAssertTrue(lock.withLock { observedElements.isEmpty })

        XCTAssertEqual(gate.validate(selection: liveWithElement), .success("Live with element"))
        XCTAssertEqual(gate.validate(selection: liveWithoutElement), .success("Live without element"))

        let recorded = lock.withLock { observedElements }
        XCTAssertEqual(recorded.count, 2)
        XCTAssertTrue(recorded[0].map { CFEqual($0, capturedElement) } ?? false)
        XCTAssertNil(recorded[1])
    }

    func testCoordinatorAllowsLocalAndClipboardFallbackPlaybackWithoutAccessibilityTrust() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let gate = SpeechSynthesisAdmissionGate(
            isSecureEventInputEnabled: { false },
            isFocusedElementSecure: { _ in
                AXContextChecker.isFocusedElementSecureForSpeechPolicy(
                    axTrusted: false,
                    focusedElementAvailable: false,
                    role: nil,
                    subrole: nil
                )
            }
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: gate,
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let snippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "Hello without AX trust"
        )
        let clipboardFallback = SelectionReader.Result(
            text: "Rescued clipboard text",
            bundleID: "com.example.custom",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.transient]
        )
        let cachedSelection = SelectionReader.Result(
            text: "Cached selection text",
            bundleID: "com.example.custom",
            isWeakAX: false,
            source: .cached,
            via: .selectedText
        )
        let liveSelection = SelectionReader.Result(
            text: "Live selection text",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live,
            via: .selectedText
        )

        _ = try await coordinator.speak("Voice preview without AX")
        _ = try await coordinator.speak(snippet: snippet)
        _ = try await coordinator.speak(selection: clipboardFallback)
        _ = try await coordinator.speak(selection: cachedSelection)

        XCTAssertEqual(
            backend.spokenCalls.map(\.text),
            [
                "Voice preview without AX",
                "Hello without AX trust",
                "Rescued clipboard text",
                "Cached selection text"
            ]
        )

        do {
            _ = try await coordinator.speak(selection: liveSelection)
            XCTFail("Expected live selection without AX trust to fail closed")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .secureInputActive)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(backend.spokenCalls.count, 4)
    }

    func testCoordinatorSpeakSelectionRefusesConcealedSelectionAndRecordsDiagnostic() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let recorder = makeIsolatedRecorder()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let concealed = SelectionReader.Result(
            text: "sk-live-secret-clipboard",
            bundleID: "com.example.vault",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.concealed]
        )
        do {
            _ = try await coordinator.speak(selection: concealed)
            XCTFail("Expected concealed selection to be refused")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .secretRefused)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(backend.spokenCalls.isEmpty, "Audio backend must never receive concealed selection text")
        let diagnostics = recorder.recentTerminalDiagnostics()
        XCTAssertEqual(diagnostics.count, 1)
        XCTAssertEqual(diagnostics.first?.stage, .synthesis)
        XCTAssertEqual(diagnostics.first?.code, .failure(.synthesisSecretRefused))

        let allowed = SelectionReader.Result(
            text: "Read this aloud",
            bundleID: "com.example.editor",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.transient]
        )
        _ = try await coordinator.speak(selection: allowed)
        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls[0].text, "Read this aloud")
    }

    func testSnippetPastTheMacroWorkLimitIsReportedAsTooLargeNotEmpty() {
        // More than MacroDocument.maximumOperations (4096) tokens: text and cursor tokens alternate.
        let overWorkLimit = String(repeating: "word %| ", count: 3_000)
        let renderer = SnippetSpeechRenderer()
        XCTAssertNil(renderer.renderWithinLimits(content: overWorkLimit))
        XCTAssertEqual(renderer.render(content: overWorkLimit), "", "render keeps its empty-string contract")

        let gate = SpeechSynthesisAdmissionGate(isSecureContext: { false })
        let snippet = SnippetModel(title: "Huge", triggerKeyword: ";huge", replacementText: overWorkLimit)
        XCTAssertEqual(
            gate.validate(snippet: snippet),
            .failure(.exceedsByteLimit(byteCount: overWorkLimit.utf8.count, limit: gate.maximumUTF8Bytes)),
            "A snippet the macro renderer refuses must be reported as too large, not dropped as empty text"
        )
        XCTAssertEqual(
            SpeechSynthesisFailure.exceedsByteLimit(byteCount: 0, limit: 0).localizationKey,
            "voice.error.synthesisInputTooLarge"
        )

        // Within the limits, a snippet whose macros leave nothing speakable is still empty text.
        let cursorOnly = SnippetModel(title: "Cursor", triggerKeyword: ";cur", replacementText: "%|")
        XCTAssertEqual(gate.validate(snippet: cursorOnly), .failure(.emptyText))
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
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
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

        // Allow async coordinator task to start playback (bounded, so a loaded host cannot
        // turn a slow start into an out-of-range crash that takes down the whole test process).
        let playbackDeadline = Date().addingTimeInterval(10)
        while backend.spokenCalls.isEmpty && Date() < playbackDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(backend.spokenCalls.count, 1)
        guard backend.spokenCalls.count == 1 else { return }
        XCTAssertEqual(backend.spokenCalls[0].text, "Hello coordinator preview")
        XCTAssertEqual(backend.spokenCalls[0].voiceIdentifier, appleVoice.identifier)
        XCTAssertEqual(backend.spokenCalls[0].rate, 0.65, accuracy: 0.001)
        XCTAssertEqual(backend.spokenCalls[0].pitchMultiplier, 1.2, accuracy: 0.001)
        XCTAssertEqual(backend.spokenCalls[0].volume, 0.8, accuracy: 0.001)

        service.stop()
        XCTAssertFalse(service.isSpeaking)
        let state = await waitForCoordinatorState(coordinator) { $0 == .idle }
        XCTAssertEqual(state, .idle)
    }

    func testAVSpeechOutputServiceStopNeverCutsOffSpeechAnotherSurfaceStartedOnTheSharedCoordinator() async throws {
        let appleVoice = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US"
        )
        let backend = FakeSpeechSynthesizerBackend(voices: [appleVoice])
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let service = AVSpeechOutputService(
            coordinator: coordinator,
            availableVoicesProvider: { [appleVoice] }
        )

        XCTAssertTrue(service.speak("Preview sample", configuration: SpeechOutputConfiguration()))
        let deadline = Date().addingTimeInterval(10)
        while backend.spokenCalls.isEmpty && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(backend.spokenCalls.count, 1)

        // Live speech from another surface takes over the shared coordinator.
        let liveGeneration = try await coordinator.speak("Live speech from the hotkey")
        let preemptDeadline = Date().addingTimeInterval(10)
        while service.isSpeaking && Date() < preemptDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(
            service.isSpeaking,
            "The superseded preview must transition to preempted immediately without waiting for idle"
        )

        service.stop()
        try await Task.sleep(nanoseconds: 200_000_000)

        let generation = await coordinator.currentGeneration
        let state = await coordinator.currentState
        XCTAssertEqual(generation, liveGeneration)
        XCTAssertNotEqual(state, .idle, "Stopping the preview must not stop live speech it no longer owns")

        await coordinator.stop()
    }

    private func waitForCoordinatorState(
        _ coordinator: SpeechSynthesisCoordinator,
        timeout: TimeInterval = 10,
        until predicate: (SpeechSynthesisState) -> Bool
    ) async -> SpeechSynthesisState {
        let deadline = Date().addingTimeInterval(timeout)
        var state = await coordinator.currentState
        while !predicate(state) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
            state = await coordinator.currentState
        }
        return state
    }

    func testAVSpeechOutputServiceResetsSpeakingStateWhenAdmissionGateRefuses() async {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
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
        await fulfillment(of: [refusalExpectation], timeout: 10)

        XCTAssertFalse(service.isSpeaking)
        XCTAssertTrue(backend.spokenCalls.isEmpty)
    }

    func testAVSpeechOutputServiceForwardsFullLifecycleStatesOnMainThread() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let service = AVSpeechOutputService(
            coordinator: coordinator,
            availableVoicesProvider: { backend.availableVoices() }
        )

        let lock = UnfairLock()
        var observedStates: [SpeechUtteranceLifecycleState] = []
        var allMainThread = true

        let speakingExpectation = expectation(description: "reaches speaking")
        let preemptedExpectation = expectation(description: "reaches preempted")
        service.onLifecycleStateChanged = { state in
            let onMain = Thread.isMainThread
            lock.withLock {
                if !onMain {
                    allMainThread = false
                }
                observedStates.append(state)
            }
            if state == .speaking {
                speakingExpectation.fulfill()
            } else if state == .preempted {
                preemptedExpectation.fulfill()
            }
        }

        XCTAssertTrue(service.speak("Preview utterance", configuration: .defaults))
        await fulfillment(of: [speakingExpectation], timeout: 10)

        _ = try await coordinator.speak("Replacement utterance")
        await fulfillment(of: [preemptedExpectation], timeout: 10)

        let statesAfterPreempt = lock.withLock { observedStates }
        XCTAssertEqual(statesAfterPreempt.first, .pending)
        XCTAssertTrue(statesAfterPreempt.contains(.speaking))
        XCTAssertEqual(statesAfterPreempt.last, .preempted)
        XCTAssertFalse(service.isSpeaking)

        // Verify .failed(failure) is forwarded without collapsing.
        let failingCoordinator = SpeechSynthesisCoordinator(
            backend: FakeSpeechSynthesizerBackend(),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let failingService = AVSpeechOutputService(
            coordinator: failingCoordinator,
            availableVoicesProvider: { backend.availableVoices() }
        )

        var failureStates: [SpeechUtteranceLifecycleState] = []
        let failedExpectation = expectation(description: "reaches failed")
        failingService.onLifecycleStateChanged = { state in
            let onMain = Thread.isMainThread
            lock.withLock {
                if !onMain {
                    allMainThread = false
                }
                failureStates.append(state)
            }
            if case .failed = state {
                failedExpectation.fulfill()
            }
        }

        XCTAssertTrue(failingService.speak("Blocked preview", configuration: .defaults))
        await fulfillment(of: [failedExpectation], timeout: 10)

        let recordedFailures = lock.withLock { failureStates }
        XCTAssertEqual(recordedFailures.first, .pending)
        XCTAssertEqual(recordedFailures.last, .failed(.secureInputActive))
        XCTAssertTrue(lock.withLock { allMainThread })
        XCTAssertFalse(failingService.isSpeaking)
    }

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
            routeRecoveryDebounceNanoseconds: 500_000_000,
            maximumRouteRecoveryAttempts: 3
        )

        let text = "Hello world from DevType speech"
        let gen1 = try await coordinator.speak(text)
        let leaseActiveAfterStart = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(leaseActiveAfterStart)

        // Advance progress to the word "world" (UTF-16 location 6, length 5).
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 5), generation: gen1)

        // Emit rapid Bluetooth/USB route burst well inside the 500 ms debounce window.
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeUSB))
        try await Task.sleep(nanoseconds: 10_000_000)
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBluetooth))
        try await Task.sleep(nanoseconds: 10_000_000)
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBluetoothLE))

        let deadline = Date().addingTimeInterval(10)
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

        let deadline = Date().addingTimeInterval(10)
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
            let deadline = Date().addingTimeInterval(10)
            while backend.spokenCalls.count < (1 + attempt) && Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(backend.spokenCalls.count, 1 + attempt)
        }

        // Third route change exceeds retry limit (2) and stops cleanly.
        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 99, transportType: kAudioDeviceTransportTypeBluetooth)
        )
        let deadline = Date().addingTimeInterval(10)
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

    func testPausedRouteChangeDefersRecoveryUntilResume() async throws {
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

        let text = "Hello world from DevType speech"
        let gen1 = try await coordinator.speak(text)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 5), generation: gen1)

        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        XCTAssertEqual(backend.pauseCount, 1)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth))

        let deadline = Date().addingTimeInterval(10)
        while backend.routeResetCount < 1 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(backend.routeResetCount, 1)
        XCTAssertEqual(backend.spokenCalls.count, 1, "Paused route change must not restart synthesis before resume()")
        XCTAssertEqual(backend.pauseCount, 1, "Paused route change must not invoke backend.pause()")

        let stateWhilePaused = await coordinator.currentState
        guard case .paused(let gen2, _) = stateWhilePaused else {
            return XCTFail("Expected paused state after route change, got \(stateWhilePaused)")
        }
        XCTAssertGreaterThan(gen2, gen1)

        // Late didCancel from the reset paused synthesizer must be discarded.
        await coordinator.handleDelegateEvent(.didCancel, generation: gen1)
        let stateAfterLateCancel = await coordinator.currentState
        XCTAssertEqual(stateAfterLateCancel, stateWhilePaused)

        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)
        XCTAssertEqual(backend.resumeCount, 0, "Deferred recovery resumes via backend.speak on the reset synthesizer")
        XCTAssertEqual(backend.spokenCalls.count, 2)
        XCTAssertEqual(backend.spokenCalls[1].text, "world from DevType speech")
        XCTAssertEqual(backend.spokenCalls[1].generation, gen2)

        let resumedState = await coordinator.currentState
        XCTAssertEqual(
            resumedState,
            .speaking(
                generation: gen2,
                progress: SpeechSynthesisProgress(
                    utf16Location: 6,
                    utf16Length: 0,
                    totalUTF16Length: text.utf16.count
                )
            )
        )

        let trace = recorder.read() ?? ""
        XCTAssertTrue(trace.contains("synthesis.routeRecovered"))
        XCTAssertFalse(trace.contains(text), "Diagnostics trace must remain content-free")
    }

    func testStopAfterPausedRouteChangeClearsStateWithoutSpeaking() async throws {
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

        let gen1 = try await coordinator.speak("Hello world from DevType speech")
        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeUSB))
        let deadline = Date().addingTimeInterval(10)
        while backend.routeResetCount < 1 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        await coordinator.stop()

        let finalState = await coordinator.currentState
        let leaseActive = await arbitrator.isOutputLeaseActive
        let retainsUtterance = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(finalState, .idle)
        XCTAssertFalse(leaseActive)
        XCTAssertFalse(retainsUtterance)
        XCTAssertEqual(backend.spokenCalls.count, 1, "Stopping after a paused route change must emit zero extra speak calls")
    }

    /// Route recovery advances the generation without claiming a new output session, so a stop
    /// scoped to the utterance must still release the lease that session holds.
    func testScopedStopAfterRouteRecoveryReleasesTheOutputLease() async throws {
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
        let utteranceID = UUID()

        let gen1 = try await coordinator.speak("Hello world from DevType speech", utteranceID: utteranceID)
        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeUSB))
        let deadline = Date().addingTimeInterval(10)
        while backend.routeResetCount < 1 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let recoveredGeneration = await coordinator.currentGeneration
        XCTAssertGreaterThan(recoveredGeneration, gen1)

        let stopped = await coordinator.stop(utteranceID: utteranceID)

        XCTAssertTrue(stopped)
        let leaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseActive)
    }

    func testRepeatedPausedRouteChangesConsumeSingleRetryAttemptOnResume() async throws {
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
            maximumRouteRecoveryAttempts: 1
        )

        let gen1 = try await coordinator.speak("Alpha beta gamma delta")
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 4), generation: gen1)
        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1)

        // Emit three distinct route changes while paused, letting each debounce settle.
        for switchIndex in 1...3 {
            inspector.emitRouteChange(
                AudioDeviceRoute(
                    deviceID: AudioObjectID(20 + switchIndex),
                    transportType: kAudioDeviceTransportTypeBluetooth
                )
            )
            let deadline = Date().addingTimeInterval(10)
            while backend.routeResetCount < switchIndex && Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(backend.routeResetCount, switchIndex)
        }

        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.pauseCount, 1)

        // Coalesced paused switches consume only 1 retry attempt on resume, succeeding within limit=1.
        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)
        XCTAssertEqual(backend.spokenCalls.count, 2)
        XCTAssertEqual(backend.spokenCalls[1].text, "beta gamma delta")
        let stateAfterResume = await coordinator.currentState
        guard case .speaking = stateAfterResume else {
            return XCTFail("Expected speaking state after resuming coalesced paused route changes, got \(stateAfterResume)")
        }

        // A subsequent route change while speaking now exhausts maximumRouteRecoveryAttempts (1).
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 99, transportType: kAudioDeviceTransportTypeUSB))
        let deadline = Date().addingTimeInterval(10)
        while await coordinator.currentState != .idle && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let finalState = await coordinator.currentState
        let leaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertEqual(finalState, .idle)
        XCTAssertFalse(leaseActive)
        XCTAssertEqual(recorder.recentTerminalDiagnostics().first?.code, .failure(.deviceChangeInterrupted))
        XCTAssertEqual(recorder.recentTerminalDiagnostics().first?.recoverability, .notRecoverable)
    }

    func testPausedRouteChangeWithMissingOutputDeviceAbortsImmediately() async throws {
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

        let privateText = "Confidential paused speech text"
        let gen1 = try await coordinator.speak(privateText)
        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: nil, transportType: nil))

        let deadline = Date().addingTimeInterval(10)
        while await coordinator.currentState != .idle && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let state = await coordinator.currentState
        let leaseAfterDrop = await arbitrator.isOutputLeaseActive
        let retainsUtterance = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(state, .idle)
        XCTAssertFalse(leaseAfterDrop)
        XCTAssertFalse(retainsUtterance)
        XCTAssertEqual(backend.spokenCalls.count, 1)

        let diagnostics = recorder.recentTerminalDiagnostics()
        XCTAssertEqual(diagnostics.count, 1)
        XCTAssertEqual(diagnostics.first?.code, .failure(.deviceChangeInterrupted))
        XCTAssertEqual(diagnostics.first?.recoverability, .userActionRequired)

        let trace = recorder.read() ?? ""
        XCTAssertFalse(trace.contains(privateText), "Diagnostics trace must remain content-free")
    }

    func testPausedDeferredResumeFailureAbortsAndReturnsFalse() async throws {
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

        let gen1 = try await coordinator.speak("Hello world from DevType speech")
        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth))
        let deadline = Date().addingTimeInterval(10)
        while backend.routeResetCount < 1 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        backend.speakShouldSucceed = false
        let resumed = await coordinator.resume()
        XCTAssertFalse(resumed)

        let finalState = await coordinator.currentState
        let leaseActive = await arbitrator.isOutputLeaseActive
        let retainsUtterance = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(finalState, .idle)
        XCTAssertFalse(leaseActive)
        XCTAssertFalse(retainsUtterance)
        XCTAssertEqual(recorder.recentTerminalDiagnostics().first?.code, .failure(.synthesisFailed))
    }

    func testResumptionSliceAlignsToWordBoundaryForJapaneseChineseThaiAndMixedScript() throws {
        // Japanese paragraph without spaces: mid-paragraph location must not rewind to offset 0.
        let japanese = "今日はとても良い天気です。公園を散歩しましょう。"
        let japaneseTarget = try XCTUnwrap(japanese.range(of: "散歩"))
        let japaneseMidUTF16 = japanese.utf16.distance(
            from: japanese.startIndex,
            to: japanese.index(after: japaneseTarget.lowerBound)
        )
        let japaneseSlice = try XCTUnwrap(
            SpeechSynthesisCoordinator.resumptionSlice(in: japanese, fromUTF16Location: japaneseMidUTF16)
        )
        XCTAssertGreaterThan(japaneseSlice.utf16Offset, 0, "Japanese mid-paragraph slice must not rewind to offset 0")
        XCTAssertLessThanOrEqual(japaneseSlice.utf16Offset, japaneseMidUTF16)
        XCTAssertTrue(japaneseSlice.remainingText.hasPrefix("散歩"))
        XCTAssertTrue(japaneseSlice.remainingText.hasSuffix("ましょう。"))

        // Chinese paragraph without spaces: mid-paragraph location must not rewind to offset 0.
        let chinese = "今天天气非常好，我们去公园散步吧。"
        let chineseTarget = try XCTUnwrap(chinese.range(of: "散步"))
        let chineseMidUTF16 = chinese.utf16.distance(
            from: chinese.startIndex,
            to: chinese.index(after: chineseTarget.lowerBound)
        )
        let chineseSlice = try XCTUnwrap(
            SpeechSynthesisCoordinator.resumptionSlice(in: chinese, fromUTF16Location: chineseMidUTF16)
        )
        XCTAssertGreaterThan(chineseSlice.utf16Offset, 0, "Chinese mid-paragraph slice must not rewind to offset 0")
        XCTAssertLessThanOrEqual(chineseSlice.utf16Offset, chineseMidUTF16)
        XCTAssertTrue(chineseSlice.remainingText.hasPrefix("散步"))
        XCTAssertTrue(chineseSlice.remainingText.hasSuffix("吧。"))

        // Thai paragraph without spaces: mid-paragraph location must not rewind to offset 0.
        let thai = "วันนี้อากาศดีมากเราไปเดินเล่นที่สวนสาธารณะกันเถอะ"
        let thaiTarget = try XCTUnwrap(thai.range(of: "สวนสาธารณะ"))
        let thaiMidUTF16 = thai.utf16.distance(
            from: thai.startIndex,
            to: thai.index(thaiTarget.lowerBound, offsetBy: 2)
        )
        let thaiSlice = try XCTUnwrap(
            SpeechSynthesisCoordinator.resumptionSlice(in: thai, fromUTF16Location: thaiMidUTF16)
        )
        XCTAssertGreaterThan(thaiSlice.utf16Offset, 0, "Thai mid-paragraph slice must not rewind to offset 0")
        XCTAssertLessThanOrEqual(thaiSlice.utf16Offset, thaiMidUTF16)
        XCTAssertTrue(thaiSlice.remainingText.hasSuffix("กันเถอะ"))

        // Mixed-script text: aligns to containing English or Japanese word boundary.
        let mixed = "DevTypeは日本語とEnglishを混在して読み上げます"
        let englishRange = try XCTUnwrap(mixed.range(of: "English"))
        let englishMidUTF16 = mixed.utf16.distance(
            from: mixed.startIndex,
            to: mixed.index(englishRange.lowerBound, offsetBy: 3)
        )
        let mixedSlice = try XCTUnwrap(
            SpeechSynthesisCoordinator.resumptionSlice(in: mixed, fromUTF16Location: englishMidUTF16)
        )
        let expectedEnglishOffset = mixed.utf16.distance(from: mixed.startIndex, to: englishRange.lowerBound)
        XCTAssertEqual(mixedSlice.utf16Offset, expectedEnglishOffset)
        XCTAssertTrue(mixedSlice.remainingText.hasPrefix("English"))

        // UTF-16 surrogate pair safety (emoji mid-pair index).
        let emojiText = "Hello 😀 world"
        let emojiRange = try XCTUnwrap(emojiText.range(of: "😀"))
        let emojiStartUTF16 = emojiText.utf16.distance(from: emojiText.startIndex, to: emojiRange.lowerBound)
        let emojiSlice = try XCTUnwrap(
            SpeechSynthesisCoordinator.resumptionSlice(in: emojiText, fromUTF16Location: emojiStartUTF16 + 1)
        )
        XCTAssertEqual(emojiSlice.utf16Offset, emojiStartUTF16)
        XCTAssertEqual(emojiSlice.remainingText, "😀 world")
    }

    private final class LockedSynthesisArray<Element: Sendable>: @unchecked Sendable {
        private let lock = UnfairLock()
        private var storage: [Element] = []

        func append(_ element: Element) {
            lock.withLock { storage.append(element) }
        }

        var values: [Element] {
            lock.withLock { storage }
        }
    }

    func testMissingOutputDeviceFiresPlaybackFailureBeforeIdleAndTerminalDiagnostic() async throws {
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

        let playbackFailures = LockedSynthesisArray<SpeechSynthesisFailure>()
        let terminalDiagnostics = LockedSynthesisArray<VoiceTerminalDiagnostic>()
        let timeline = LockedSynthesisArray<String>()
        await coordinator.setOnPlaybackFailure { failure in
            playbackFailures.append(failure)
            timeline.append("failure")
        }
        await coordinator.setOnTerminalDiagnostic { diagnostic in
            terminalDiagnostics.append(diagnostic)
            timeline.append("diagnostic")
        }
        _ = await coordinator.addStateChangeObserver { state, _ in
            if state == .idle {
                timeline.append("idle")
            }
        }

        _ = try await coordinator.speak("Audio route disconnect test")
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: nil, transportType: nil))

        let deadline = Date().addingTimeInterval(10)
        while await coordinator.currentState != .idle && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(playbackFailures.values, [.outputDeviceUnavailable])
        XCTAssertEqual(terminalDiagnostics.values.count, 1)
        XCTAssertEqual(terminalDiagnostics.values.first?.stage, .synthesis)
        XCTAssertEqual(terminalDiagnostics.values.first?.code, .failure(.deviceChangeInterrupted))
        XCTAssertEqual(terminalDiagnostics.values.first?.recoverability, .userActionRequired)
        XCTAssertEqual(
            timeline.values,
            ["failure", "diagnostic", "idle"],
            "Mid-utterance failure and terminal diagnostic must fire before transitioning to .idle"
        )
        XCTAssertEqual(
            SpeechSynthesisFailure.outputDeviceUnavailable.localizationKey,
            "voice.error.synthesisOutputInterrupted"
        )
    }

    func testExhaustedRouteRecoveryFiresPlaybackFailureBeforeIdleAndTerminalDiagnostic() async throws {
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
            maximumRouteRecoveryAttempts: 1
        )

        let playbackFailures = LockedSynthesisArray<SpeechSynthesisFailure>()
        let terminalDiagnostics = LockedSynthesisArray<VoiceTerminalDiagnostic>()
        let timeline = LockedSynthesisArray<String>()
        await coordinator.setOnPlaybackFailure { failure in
            playbackFailures.append(failure)
            timeline.append("failure")
        }
        await coordinator.setOnTerminalDiagnostic { diagnostic in
            terminalDiagnostics.append(diagnostic)
            timeline.append("diagnostic")
        }
        _ = await coordinator.addStateChangeObserver { state, _ in
            if state == .idle {
                timeline.append("idle")
            }
        }

        _ = try await coordinator.speak("Retry exhaustion test utterance")

        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeUSB)
        )
        let recoveryDeadline = Date().addingTimeInterval(10)
        while backend.spokenCalls.count < 2 && Date() < recoveryDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(backend.spokenCalls.count, 2)

        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 21, transportType: kAudioDeviceTransportTypeBluetooth)
        )
        let abortDeadline = Date().addingTimeInterval(10)
        while await coordinator.currentState != .idle && Date() < abortDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(playbackFailures.values, [.routeRecoveryExhausted])
        XCTAssertEqual(terminalDiagnostics.values.count, 1)
        XCTAssertEqual(terminalDiagnostics.values.first?.stage, .synthesis)
        XCTAssertEqual(terminalDiagnostics.values.first?.code, .failure(.deviceChangeInterrupted))
        XCTAssertEqual(terminalDiagnostics.values.first?.recoverability, .notRecoverable)
        XCTAssertEqual(timeline.values, ["failure", "diagnostic", "idle"])
        XCTAssertEqual(
            SpeechSynthesisFailure.routeRecoveryExhausted.localizationKey,
            "voice.error.synthesisOutputInterrupted"
        )
    }

    func testRecoverySpeakFailureFiresPlaybackFailureBeforeIdleAndTerminalDiagnostic() async throws {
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

        let playbackFailures = LockedSynthesisArray<SpeechSynthesisFailure>()
        let terminalDiagnostics = LockedSynthesisArray<VoiceTerminalDiagnostic>()
        let timeline = LockedSynthesisArray<String>()
        await coordinator.setOnPlaybackFailure { failure in
            playbackFailures.append(failure)
            timeline.append("failure")
        }
        await coordinator.setOnTerminalDiagnostic { diagnostic in
            terminalDiagnostics.append(diagnostic)
            timeline.append("diagnostic")
        }
        _ = await coordinator.addStateChangeObserver { state, _ in
            if state == .idle {
                timeline.append("idle")
            }
        }

        _ = try await coordinator.speak("Speak failure during route recovery")
        backend.speakShouldSucceed = false
        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 25, transportType: kAudioDeviceTransportTypeUSB)
        )

        let deadline = Date().addingTimeInterval(10)
        while await coordinator.currentState != .idle && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let state = await coordinator.currentState
        let leaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertEqual(state, .idle)
        XCTAssertFalse(leaseActive)
        XCTAssertEqual(playbackFailures.values, [.synthesizerUnavailable])
        XCTAssertEqual(terminalDiagnostics.values.count, 1)
        XCTAssertEqual(terminalDiagnostics.values.first?.stage, .synthesis)
        XCTAssertEqual(terminalDiagnostics.values.first?.code, .failure(.synthesisFailed))
        XCTAssertEqual(terminalDiagnostics.values.first?.recoverability, .notRecoverable)
        XCTAssertEqual(timeline.values, ["failure", "diagnostic", "idle"])
        XCTAssertEqual(
            SpeechSynthesisFailure.synthesizerUnavailable.localizationKey,
            "voice.error.synthesisFailed"
        )
    }

    func testStartTimeFailuresPublishTerminalDiagnosticWithoutFiringPlaybackFailure() async {
        let recorder = makeIsolatedRecorder()
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: recorder,
            isEnabledProvider: { false },
            preferredLanguageProvider: { "en-US" }
        )

        let playbackFailures = LockedSynthesisArray<SpeechSynthesisFailure>()
        let terminalDiagnostics = LockedSynthesisArray<VoiceTerminalDiagnostic>()
        await coordinator.setOnPlaybackFailure { playbackFailures.append($0) }
        await coordinator.setOnTerminalDiagnostic { terminalDiagnostics.append($0) }

        do {
            _ = try await coordinator.speak("Disabled speech")
            XCTFail("Expected disabled failure")
        } catch let failure as SpeechSynthesisFailure {
            XCTAssertEqual(failure, .disabled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await coordinator.speak(secret: SecretModel(title: "API Token"))
            XCTFail("Expected secretRefused failure")
        } catch let failure as SpeechSynthesisFailure {
            XCTAssertEqual(failure, .secretRefused)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(
            playbackFailures.values.isEmpty,
            "Start-time thrown failures must not trigger the mid-utterance playback failure callback"
        )
        XCTAssertEqual(
            terminalDiagnostics.values.map(\.code),
            [.failure(.synthesisDisabled), .failure(.synthesisSecretRefused)]
        )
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

    func testStaleArbitratorPreemptionIsIgnoredDuringPreparingAndSpeaking() async throws {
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

        // Start and stop an initial utterance to establish a superseded generation.
        let staleGen = try await coordinator.speak("Initial utterance")
        await coordinator.stop()
        let stopCountAfterInitialStop = backend.stopCount

        // Hold capture so the next speak() suspends in `.preparing` with `activeOutputLease == nil`.
        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 10),
            playStartCue: false
        )
        let speakTask = Task {
            try await coordinator.speak("Replacement utterance")
        }

        let preparingDeadline = Date().addingTimeInterval(10)
        var preparingGen: SessionGeneration?
        while Date() < preparingDeadline {
            if case .preparing(let gen) = await coordinator.currentState {
                preparingGen = gen
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let activePreparingGen = try XCTUnwrap(preparingGen, "Expected coordinator to enter .preparing")
        XCTAssertNotEqual(activePreparingGen, staleGen)

        // Stale preemption during `.preparing` must be ignored so the replacement utterance proceeds.
        await coordinator.handleArbitratorPreemptionForTesting(for: staleGen)
        let stateAfterStalePreparingPreempt = await coordinator.currentState
        XCTAssertEqual(stateAfterStalePreparingPreempt, .preparing(generation: activePreparingGen))
        XCTAssertEqual(backend.stopCount, stopCountAfterInitialStop)

        // Release capture and verify the replacement utterance completes startup normally.
        await arbitrator.releaseCaptureLease(captureLease)
        let spokenGen = try await speakTask.value
        XCTAssertEqual(spokenGen, activePreparingGen)
        XCTAssertEqual(backend.spokenCalls.count, 2)
        let outputActive = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(outputActive)

        // Stale preemption during `.speaking` must also be ignored.
        await coordinator.handleArbitratorPreemptionForTesting(for: staleGen)
        let stateAfterStaleSpeakingPreempt = await coordinator.currentState
        if case .speaking(let currentSpeakingGen, _) = stateAfterStaleSpeakingPreempt {
            XCTAssertEqual(currentSpeakingGen, spokenGen)
        } else {
            XCTFail("Expected coordinator to remain .speaking, got \(stateAfterStaleSpeakingPreempt)")
        }
        let outputStillActive = await arbitrator.isOutputLeaseActive
        let retainsUtterance = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertTrue(outputStillActive)
        XCTAssertTrue(retainsUtterance)
        XCTAssertEqual(backend.stopCount, stopCountAfterInitialStop)

        await coordinator.stop()
    }

    func testMatchingArbitratorPreemptionCancelsPreparingUtterance() async throws {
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

        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )
        let speakTask = Task {
            try await coordinator.speak("Interrupted while preparing")
        }

        let preparingDeadline = Date().addingTimeInterval(10)
        var preparingGen: SessionGeneration?
        while Date() < preparingDeadline {
            if case .preparing(let gen) = await coordinator.currentState {
                preparingGen = gen
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let activePreparingGen = try XCTUnwrap(preparingGen, "Expected coordinator to enter .preparing")

        // Matching preemption during `.preparing` must cancel the pending utterance cleanly.
        await coordinator.handleArbitratorPreemptionForTesting(for: activePreparingGen)

        do {
            _ = try await speakTask.value
            XCTFail("Expected CancellationError when preempted during .preparing")
        } catch is CancellationError {
            // Expected.
        }

        let stateAfterPreempt = await coordinator.currentState
        let retainsUtterance = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(stateAfterPreempt, .idle)
        XCTAssertFalse(retainsUtterance)
        XCTAssertTrue(backend.spokenCalls.isEmpty)

        await arbitrator.releaseCaptureLease(captureLease)
    }

    func testMatchingArbitratorPreemptionStillStopsSpeakingAndPostRouteRecovery() async throws {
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

        // Matching preemption while actively speaking stops playback cleanly.
        _ = try await coordinator.speak("First active speaking utterance")
        let captureLease1 = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )
        let stateAfterFirstPreempt = await coordinator.currentState
        let outputActiveAfterFirstPreempt = await arbitrator.isOutputLeaseActive
        XCTAssertEqual(stateAfterFirstPreempt, .idle)
        XCTAssertFalse(outputActiveAfterFirstPreempt)
        await arbitrator.releaseCaptureLease(captureLease1)

        // Start a new utterance and trigger route recovery, which advances generation while
        // preserving `activeOutputLease.generation == initialGen`.
        let initialGen = try await coordinator.speak("Hello world after route recovery test")
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 0, utf16Length: 5), generation: initialGen)
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth))

        let recoveryDeadline = Date().addingTimeInterval(10)
        var recoveredGen: SessionGeneration?
        while Date() < recoveryDeadline {
            if case .speaking(let gen, _) = await coordinator.currentState, gen != initialGen {
                recoveredGen = gen
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let activeRecoveredGen = try XCTUnwrap(recoveredGen, "Expected performRouteRecovery to advance generation")
        XCTAssertNotEqual(activeRecoveredGen, initialGen)

        // Stale preemption callback for a non-matching generation is ignored after route recovery.
        let staleGen = SessionGeneration(rawValue: 0)
        await coordinator.handleArbitratorPreemptionForTesting(for: staleGen)
        let stateAfterStalePostRecovery = await coordinator.currentState
        if case .speaking(let gen, _) = stateAfterStalePostRecovery {
            XCTAssertEqual(gen, activeRecoveredGen)
        } else {
            XCTFail("Expected coordinator to remain .speaking after stale preemption, got \(stateAfterStalePostRecovery)")
        }

        // Arbitrator capture preemption uses the original leased generation (`initialGen`) and must
        // still stop the post-route-recovery utterance cleanly.
        let captureLease2 = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 2),
            playStartCue: false
        )
        let stateAfterRecoveryPreempt = await coordinator.currentState
        let outputActiveAfterRecoveryPreempt = await arbitrator.isOutputLeaseActive
        let retainsUtteranceAfterRecoveryPreempt = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(stateAfterRecoveryPreempt, .idle)
        XCTAssertFalse(outputActiveAfterRecoveryPreempt)
        XCTAssertFalse(retainsUtteranceAfterRecoveryPreempt)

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
        let startDeadline = Date().addingTimeInterval(10)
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
        let stopDeadline = Date().addingTimeInterval(10)
        while previewService.isSpeaking && Date() < stopDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(previewService.isSpeaking)
        let coordState = await coordinator.currentState
        XCTAssertEqual(coordState, .idle)
        let outputActiveAfterPreempt = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(outputActiveAfterPreempt)

        await arbitrator.releaseCaptureLease(captureLease)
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
        let deadline = Date().addingTimeInterval(10)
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
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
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
        let deadline = Date().addingTimeInterval(10)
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
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        _ = try await coordinator.speak("Hello after upgrade")
        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls[0].voiceIdentifier, "com.apple.voice.compact.en-US.Samantha")
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsVoiceIdentifierKey))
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

    func testCoordinatorFallsBackFromRemovedAppleVoiceWithoutClearingTheSyncedPreference() async throws {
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
        let recorder = makeIsolatedRecorder()
        let priorTracing = recorder.isEnabled
        recorder.isEnabled = true
        defer { recorder.isEnabled = priorTracing }
        let policy = VoiceResolutionPolicy(languageDetector: StubLanguageDetector(result: nil))
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: recorder,
            voiceResolutionPolicy: policy,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            autoDetectLanguageProvider: { false }
        )

        let savedSyncedVoice = VoicePreferences.speechSynthesisVoiceIdentifier
        let savedLocalOverride = VoicePreferences.localSpeechVoiceOverride
        defer {
            VoicePreferences.speechSynthesisVoiceIdentifier = savedSyncedVoice
            VoicePreferences.localSpeechVoiceOverride = savedLocalOverride
        }
        VoicePreferences.localSpeechVoiceOverride = nil
        VoicePreferences.speechSynthesisVoiceIdentifier = "com.apple.voice.enhanced.en-US.RemovedVoice"

        struct ObservedUtteranceEvent: Sendable {
            let state: SpeechSynthesisState
            let voiceName: String
            let fallback: SpeechVoiceFallbackInfo?
        }

        let observedUtteranceStates = LockedSynthesisArray<ObservedUtteranceEvent>()
        let observedLegacyVoiceNames = LockedSynthesisArray<String>()
        _ = await coordinator.addUtteranceStateObserver { state, voiceName, _, fallback in
            observedUtteranceStates.append(
                ObservedUtteranceEvent(state: state, voiceName: voiceName, fallback: fallback)
            )
        }
        _ = await coordinator.addStateChangeObserver { _, voiceName in
            observedLegacyVoiceNames.append(voiceName)
        }

        let expectedFallback = SpeechVoiceFallbackInfo(
            removedVoiceIdentifier: "com.apple.voice.enhanced.en-US.RemovedVoice",
            fallbackVoiceName: "Ava",
            source: .synced
        )

        _ = try await coordinator.speak("Hello fallback world")

        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls[0].voiceIdentifier, premium.identifier)
        let activeVoice = await coordinator.currentVoiceName
        XCTAssertEqual(activeVoice, "Ava")
        let activeFallback = await coordinator.currentVoiceFallback
        XCTAssertEqual(activeFallback, expectedFallback)
        XCTAssertEqual(activeFallback?.missingVoiceDisplayName, "RemovedVoice")

        XCTAssertTrue(
            observedUtteranceStates.values.contains { event in
                if case .speaking = event.state {
                    return event.voiceName == "Ava" && event.fallback == expectedFallback
                }
                return false
            },
            "Utterance state observer must receive fallback metadata during speaking"
        )
        XCTAssertTrue(observedLegacyVoiceNames.values.contains("Ava"))

        let trace = recorder.read() ?? ""
        XCTAssertTrue(trace.contains("synthesis.voiceFallback"))
        XCTAssertTrue(trace.contains("source=synced"))

        // The voice identifier is a synced preference (#359). A Mac that lacks the voice falls back
        // for this utterance only; clearing the key would sync the empty value to every Mac.
        XCTAssertEqual(
            VoicePreferences.speechSynthesisVoiceIdentifier,
            "com.apple.voice.enhanced.en-US.RemovedVoice",
            "Speaking on a Mac without the voice must leave the synced identifier in place"
        )
        let syncDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("speech-voice-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: syncDirectory) }
        let snapshot = SyncedPreferencesStore(defaults: .standard, localDirectory: syncDirectory).currentSnapshot()
        XCTAssertEqual(snapshot.speechVoiceIdentifier, "com.apple.voice.enhanced.en-US.RemovedVoice")

        await coordinator.stop()
        let fallbackAfterStop = await coordinator.currentVoiceFallback
        XCTAssertNil(fallbackAfterStop)
        XCTAssertTrue(
            observedUtteranceStates.values.contains { event in
                event.state == .idle && event.fallback == nil
            },
            "Stopping must clear fallback metadata before broadcasting .idle"
        )
    }

    func testCoordinatorOmitsFallbackMetadataForCallerExplicitPreviewAndNonAppleBackend() async throws {
        let standard = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            quality: 1
        )
        let savedSyncedVoice = VoicePreferences.speechSynthesisVoiceIdentifier
        let savedLocalOverride = VoicePreferences.localSpeechVoiceOverride
        defer {
            VoicePreferences.speechSynthesisVoiceIdentifier = savedSyncedVoice
            VoicePreferences.localSpeechVoiceOverride = savedLocalOverride
        }
        VoicePreferences.localSpeechVoiceOverride = nil
        VoicePreferences.speechSynthesisVoiceIdentifier = "com.apple.voice.enhanced.en-US.RemovedVoice"

        // Caller-explicit preview must emit nil fallback metadata even if the requested ID is missing.
        let appleBackend = FakeSpeechSynthesizerBackend(voices: [standard])
        let appleCoordinator = SpeechSynthesisCoordinator(
            backend: appleBackend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: makeIsolatedRecorder(),
            voiceResolutionPolicy: VoiceResolutionPolicy(languageDetector: StubLanguageDetector(result: nil)),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            autoDetectLanguageProvider: { false }
        )
        _ = try await appleCoordinator.speak(
            "Explicit preview",
            voiceIdentifier: "com.apple.voice.enhanced.en-US.RemovedPreview"
        )
        let previewFallback = await appleCoordinator.currentVoiceFallback
        XCTAssertNil(previewFallback)
        await appleCoordinator.stop()

        // Non-Apple backends bypass Apple voice resolution and must emit nil fallback metadata.
        let nonAppleBackend = FakeSpeechSynthesizerBackend(voices: [standard])
        nonAppleBackend.requiresAppleVoiceResolution = false
        nonAppleBackend.customVoiceDisplayName = "Kokoro"
        let nonAppleCoordinator = SpeechSynthesisCoordinator(
            backend: nonAppleBackend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: makeIsolatedRecorder(),
            voiceResolutionPolicy: VoiceResolutionPolicy(languageDetector: StubLanguageDetector(result: nil)),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            autoDetectLanguageProvider: { false }
        )
        _ = try await nonAppleCoordinator.speak("Neural utterance")
        let nonAppleVoiceName = await nonAppleCoordinator.currentVoiceName
        let nonAppleFallback = await nonAppleCoordinator.currentVoiceFallback
        XCTAssertEqual(nonAppleVoiceName, "Kokoro")
        XCTAssertNil(nonAppleFallback)
        await nonAppleCoordinator.stop()
    }

    func testCoordinatorAppliesLocalVoiceOverrideAheadOfSyncedVoiceAndRestoresOnClear() async throws {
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
        let japanese = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            language: "ja-JP",
            quality: 1
        )
        let backend = FakeSpeechSynthesizerBackend(voices: [standard, premium, japanese])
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

        defer { VoicePreferences.resetSpeechOutputDefaults() }

        // 1. Local .systemDefault overrides an installed synced voice without modifying the synced key.
        VoicePreferences.speechSynthesisVoiceIdentifier = japanese.identifier
        VoicePreferences.localSpeechVoiceOverride = .systemDefault

        _ = try await coordinator.speak("Hello local system default")
        XCTAssertEqual(backend.spokenCalls.last?.voiceIdentifier, premium.identifier)
        XCTAssertEqual(VoicePreferences.speechSynthesisVoiceIdentifier, japanese.identifier)

        // 2. Local .voice(...) overrides a synced voice (and stays pinned when synced voice changes).
        VoicePreferences.localSpeechVoiceOverride = .voice(standard.identifier)
        VoicePreferences.speechSynthesisVoiceIdentifier = premium.identifier

        _ = try await coordinator.speak("Hello local pinned voice")
        XCTAssertEqual(backend.spokenCalls.last?.voiceIdentifier, standard.identifier)
        XCTAssertEqual(VoicePreferences.speechSynthesisVoiceIdentifier, premium.identifier)

        // 3. Clearing the local override restores resolution against the synced voice immediately.
        VoicePreferences.localSpeechVoiceOverride = nil
        _ = try await coordinator.speak("Hello synced voice restored")
        XCTAssertEqual(backend.spokenCalls.last?.voiceIdentifier, premium.identifier)

        // 4. Shared resolveConfiguredVoice enforces strict Apple-only admission on local overrides too.
        let rejected = policy.resolveConfiguredVoice(
            localOverride: .voice("com.example.thirdparty.Voice"),
            syncedVoiceIdentifier: premium.identifier,
            candidates: [standard, premium],
            preferredLanguage: "en-US",
            autoDetectLanguage: false
        )
        if case .failure(let failure) = rejected {
            XCTAssertEqual(failure, .voiceNotPermitted)
        } else {
            XCTFail("Expected .voiceNotPermitted for non-Apple local override, got \(rejected)")
        }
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
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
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

    func testExplicitVoiceIdentifierIsNeverOverriddenByLanguageAutoDetect() async throws {
        let englishVoice = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.premium.en-US.Ava",
            name: "Ava",
            language: "en-US",
            quality: 3
        )
        let japaneseVoice = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.enhanced.ja-JP.Otoya",
            name: "Otoya",
            language: "ja-JP",
            quality: 2
        )
        let backend = FakeSpeechSynthesizerBackend(voices: [englishVoice, japaneseVoice])
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: makeIsolatedRecorder(),
            voiceResolutionPolicy: VoiceResolutionPolicy(
                languageDetector: StubLanguageDetector(
                    result: DetectedLanguageResult(languageCode: "ja", confidence: 0.96)
                )
            ),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            autoDetectLanguageProvider: { true }
        )

        _ = try await coordinator.speak(
            "こんにちは世界、テスト読み上げです。",
            voiceIdentifier: englishVoice.identifier
        )
        XCTAssertEqual(
            backend.spokenCalls.last?.voiceIdentifier,
            englishVoice.identifier,
            "A voice the caller names must be spoken even when the text is in another language"
        )

        await coordinator.stop()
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
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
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

        // #155 makes the VoicePreferences setter and getter refuse third-party and malformed
        // identifiers, so a bad identifier can no longer be persisted. The fail-closed contract is
        // asserted on an explicit request instead, and a valid persisted voice must survive it.
        VoicePreferences.speechSynthesisVoiceIdentifier = appleBuiltIn.identifier
        for badIdentifier in disallowedIdentifiers {
            do {
                _ = try await coordinator.speak("Should fail closed", voiceIdentifier: badIdentifier)
                XCTFail("Expected .voiceNotPermitted for \(badIdentifier)")
            } catch let error as SpeechSynthesisFailure {
                XCTAssertEqual(error, .voiceNotPermitted, "Unexpected failure for \(badIdentifier)")
            } catch {
                XCTFail("Unexpected error for \(badIdentifier): \(error)")
            }
            XCTAssertEqual(
                VoicePreferences.speechSynthesisVoiceIdentifier,
                appleBuiltIn.identifier,
                "Policy violation must never clear the persisted voice (\(badIdentifier))"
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
            availableVoicesProvider: { [standard, thirdParty, enhanced, premium] }
        )
        let voices = service.availableVoices()
        XCTAssertEqual(voices.map(\.identifier), [premium.identifier, enhanced.identifier, standard.identifier])
        XCTAssertEqual(voices.map(\.qualityTier), [.premium, .enhanced, .standard])
    }

    func testVoiceResolutionPolicyPrefersInjectedDefaultVoiceAndDeprioritizesNoveltyVoices() {
        let albert = SynthesisVoiceCandidate(
            identifier: "com.apple.speech.synthesis.voice.Albert",
            name: "Albert",
            language: "en-US",
            quality: 2,
            isNoveltyVoice: true
        )
        let badNews = SynthesisVoiceCandidate(
            identifier: "com.apple.speech.synthesis.voice.BadNews",
            name: "Bad News",
            language: "en-US",
            quality: 1,
            isNoveltyVoice: true
        )
        let aaron = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Aaron",
            name: "Aaron",
            language: "en-US",
            quality: 1,
            isNoveltyVoice: false
        )
        let samantha = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            quality: 1,
            isNoveltyVoice: false
        )

        let policy = VoiceResolutionPolicy(
            languageDetector: StubLanguageDetector(result: nil),
            defaultVoiceIdentifierProvider: { language in
                language.lowercased() == "en-us" ? samantha.identifier : nil
            }
        )

        // Non-novelty voices always rank ahead of novelty voices regardless of quality or order.
        let ranked = policy.admittedVoices(from: [albert, badNews, aaron, samantha])
        XCTAssertEqual(ranked, [aaron, samantha, albert, badNews])

        // System Default prefers the injected macOS default voice over earlier regular or novelty voices.
        let defaultResult = policy.resolveVoice(
            preferredIdentifier: nil,
            candidates: [albert, badNews, aaron, samantha],
            preferredLanguage: "en-US",
            autoDetectLanguage: false
        )
        switch defaultResult {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, samantha)
            XCTAssertEqual(outcome.reason, .languageRouted)
        case .failure(let failure):
            XCTFail("Expected success, got \(failure)")
        }

        // Even if the default voice provider returns a novelty voice, System Default picks a regular voice.
        let noveltyDefaultPolicy = VoiceResolutionPolicy(
            languageDetector: StubLanguageDetector(result: nil),
            defaultVoiceIdentifierProvider: { _ in albert.identifier }
        )
        let nonNoveltyFallback = noveltyDefaultPolicy.resolveVoice(
            preferredIdentifier: nil,
            candidates: [albert, badNews, aaron],
            preferredLanguage: "en-US",
            autoDetectLanguage: false
        )
        switch nonNoveltyFallback {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, aaron)
        case .failure(let failure):
            XCTFail("Expected success, got \(failure)")
        }

        // Explicitly pinning a novelty voice is still honored.
        let pinnedNovelty = policy.resolveVoice(
            preferredIdentifier: albert.identifier,
            candidates: [albert, aaron, samantha],
            preferredLanguage: "en-US",
            autoDetectLanguage: false
        )
        switch pinnedNovelty {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, albert)
            XCTAssertEqual(outcome.reason, .explicit)
        case .failure(let failure):
            XCTFail("Expected success, got \(failure)")
        }

        // When only novelty voices exist, System Default falls back to an admitted novelty voice.
        let noveltyOnly = policy.resolveVoice(
            preferredIdentifier: nil,
            candidates: [badNews, albert],
            preferredLanguage: "en-US",
            autoDetectLanguage: false
        )
        switch noveltyOnly {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, albert)
        case .failure(let failure):
            XCTFail("Expected success, got \(failure)")
        }
    }

    func testVoiceResolutionPolicyRoutesChineseScriptsAndSeparatesDialects() {
        let sinjiHK = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.zh-HK.Sinji",
            name: "Sinji",
            language: "zh-HK",
            quality: 1
        )
        let meijiaTW = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.zh-TW.Meijia",
            name: "Meijia",
            language: "zh-TW",
            quality: 1
        )
        let tingtingCN = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.zh-CN.Tingting",
            name: "Tingting",
            language: "zh-CN",
            quality: 1
        )
        let candidates = [sinjiHK, meijiaTW, tingtingCN]

        let simplifiedPolicy = VoiceResolutionPolicy(
            languageDetector: StubLanguageDetector(
                result: DetectedLanguageResult(languageCode: "zh-Hans", confidence: 0.98)
            ),
            defaultVoiceIdentifierProvider: { _ in nil }
        )

        // zh-Hans selects zh-CN under System Default.
        let simplifiedDefault = simplifiedPolicy.resolveVoice(
            preferredIdentifier: nil,
            text: "这是一段简体中文测试文本。",
            candidates: candidates,
            preferredLanguage: "en-US",
            autoDetectLanguage: true
        )
        switch simplifiedDefault {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, tingtingCN)
            XCTAssertEqual(outcome.reason, .languageRouted)
        case .failure(let failure):
            XCTFail("Expected zh-CN for zh-Hans, got \(failure)")
        }

        // Auto-detect switches away from a pinned zh-HK (Cantonese) voice for zh-Hans text.
        let switchFromHK = simplifiedPolicy.resolveVoice(
            preferredIdentifier: sinjiHK.identifier,
            text: "这是一段简体中文测试文本。",
            candidates: candidates,
            preferredLanguage: "zh-HK",
            autoDetectLanguage: true
        )
        switch switchFromHK {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, tingtingCN)
            XCTAssertEqual(outcome.reason, .languageRouted)
        case .failure(let failure):
            XCTFail("Expected auto-detect switch from zh-HK to zh-CN, got \(failure)")
        }

        // Pinned zh-CN stays explicit for zh-Hans text.
        let keepCN = simplifiedPolicy.resolveVoice(
            preferredIdentifier: tingtingCN.identifier,
            text: "这是一段简体中文测试文本。",
            candidates: candidates,
            preferredLanguage: "zh-CN",
            autoDetectLanguage: true
        )
        switch keepCN {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, tingtingCN)
            XCTAssertEqual(outcome.reason, .explicit)
        case .failure(let failure):
            XCTFail("Expected pinned zh-CN to stay explicit for zh-Hans, got \(failure)")
        }

        // zh-Hant selects zh-TW over zh-HK, and switches away from a pinned zh-HK Cantonese voice.
        let traditionalPolicy = VoiceResolutionPolicy(
            languageDetector: StubLanguageDetector(
                result: DetectedLanguageResult(languageCode: "zh-Hant", confidence: 0.98)
            ),
            defaultVoiceIdentifierProvider: { _ in nil }
        )
        let traditionalDefault = traditionalPolicy.resolveVoice(
            preferredIdentifier: nil,
            text: "這是一段繁體中文測試文字。",
            candidates: candidates,
            preferredLanguage: "en-US",
            autoDetectLanguage: true
        )
        switch traditionalDefault {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, meijiaTW)
            XCTAssertEqual(outcome.reason, .languageRouted)
        case .failure(let failure):
            XCTFail("Expected zh-TW for zh-Hant, got \(failure)")
        }

        let switchFromHKToTW = traditionalPolicy.resolveVoice(
            preferredIdentifier: sinjiHK.identifier,
            text: "這是一段繁體中文測試文字。",
            candidates: candidates,
            preferredLanguage: "zh-HK",
            autoDetectLanguage: true
        )
        switch switchFromHKToTW {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, meijiaTW)
            XCTAssertEqual(outcome.reason, .languageRouted)
        case .failure(let failure):
            XCTFail("Expected auto-detect switch from zh-HK to zh-TW, got \(failure)")
        }
    }

    func testVoiceResolutionPolicyNormalizesICULocaleModifiersAndRegionOverrides() {
        let samanthaUS = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            quality: 1
        )
        let danielGB = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-GB.Daniel",
            name: "Daniel",
            language: "en-GB",
            quality: 1
        )
        let candidates = [samanthaUS, danielGB]
        let policy = VoiceResolutionPolicy(
            languageDetector: StubLanguageDetector(result: nil),
            defaultVoiceIdentifierProvider: { _ in nil }
        )

        let hourCycleResult = policy.resolveVoice(
            preferredIdentifier: nil,
            candidates: candidates,
            preferredLanguage: "en_GB@hc=h23",
            autoDetectLanguage: false
        )
        switch hourCycleResult {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, danielGB)
        case .failure(let failure):
            XCTFail("Expected en-GB for en_GB@hc=h23, got \(failure)")
        }

        let regionOverrideResult = policy.resolveVoice(
            preferredIdentifier: nil,
            candidates: candidates,
            preferredLanguage: "en@rg=gbzzzz",
            autoDetectLanguage: false
        )
        switch regionOverrideResult {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, danielGB)
        case .failure(let failure):
            XCTFail("Expected en-GB for en@rg=gbzzzz, got \(failure)")
        }

        // An existing region subtag on the base locale is not overwritten by @rg=...
        let explicitRegionPreserved = policy.resolveVoice(
            preferredIdentifier: nil,
            candidates: candidates,
            preferredLanguage: "en_US@rg=gbzzzz",
            autoDetectLanguage: false
        )
        switch explicitRegionPreserved {
        case .success(let outcome):
            XCTAssertEqual(outcome.voice, samanthaUS)
        case .failure(let failure):
            XCTFail("Expected en-US for en_US@rg=gbzzzz, got \(failure)")
        }
    }

    // MARK: - Speech Macro, Markdown & Snippet Rendering Pipeline

    func testSpeechMacroRendererDropsShellAndScriptMacrosWithoutSpeakingTheirCommands() {
        let renderer = SpeechMacroRenderer(labels: SpeechMacroRenderer.Labels())
        let spoken = renderer.render("Before %shell:echo secret-token% middle %script:say hi% after")
        XCTAssertEqual(spoken, "Before  middle  after")
        XCTAssertFalse(spoken.contains("secret-token"))
        XCTAssertFalse(spoken.contains("say hi"))
    }

    func testSpeechMacroRendererCoversEveryMacroTokenCaseWithoutSideEffects() throws {
        let suiteName = "devtype.tests.speechMacro.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let counterStore = MacroCounterStore(defaults: defaults, defaultsKey: "counters")
        counterStore.set("ticket", to: 42)

        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14 UTC
        let renderer = SpeechMacroRenderer(
            labels: SpeechMacroRenderer.Labels(
                clipboard: "clipboard text",
                uuid: "unique identifier",
                random: "random number"
            ),
            counterStore: counterStore,
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        )

        let template = [
            "%filltext:name=Greeting:default=Hello% %filltext:name=Customer%,",
            "area %fillarea:name=Summary:default=ready% and %fillarea:name=Notes%.",
            "popup %fillpopup:name=Priority:Low:High:default=High% / %fillpopup:name=Tier:Pro:Basic% / %fillpopup:name=Status%.",
            "%fillpart:name=Include:default=yes%included%fillpartend%",
            "%fillpart:name=Skip:default=no%skipped%fillpartend%",
            "nested %snippet:sig% clip %clipboard id %uuid% rand %random:1-100%",
            "date %date:yyyy-MM-dd% ticket %counter:ticket% %case:upper%loud%caseend%%|%key:enter%"
        ].joined(separator: " ")

        let rendered = renderer.render(template, now: fixedDate)
        XCTAssertEqual(
            rendered,
            "Hello Customer, area ready and Notes. popup High / Pro / Status. included  nested sig clip clipboard text id unique identifier rand random number date 2023-11-14 ticket 42 LOUD"
        )
        XCTAssertFalse(rendered.contains("%"))
        XCTAssertFalse(rendered.contains("("))
        XCTAssertFalse(rendered.contains(")"))
        XCTAssertFalse(rendered.contains("["))
        XCTAssertFalse(rendered.contains("]"))
        XCTAssertEqual(
            counterStore.value(for: "ticket"),
            42,
            "SpeechMacroRenderer must peek counters without advancing them"
        )

        let localized = SpeechMacroRenderer.Labels.localized()
        XCTAssertFalse(localized.clipboard.isEmpty)
        XCTAssertFalse(localized.uuid.isEmpty)
        XCTAssertFalse(localized.random.isEmpty)
    }

    func testSpeechMarkdownRendererStripsFormattingAndPreservesBlockPauses() {
        let renderer = SpeechMarkdownRenderer()
        let markdown = """
        # Project Update

        Intro with **bold**, *italic*, _underline_, ~~removed~~, `swift test`, and [DevType Docs](https://devtype.app/docs).
        ![App Icon](https://devtype.app/icon.png)

        ---

        > Quoted **note**

        - First item
        * Second item
        + Third item
        • Fourth item
        - [x] Completed task

        | Name | Role |
        | --- | --- |
        | Alice | **Engineer** |

        ```swift
        let snake_case_value = 2 * 3 * 4
        ```
        """

        let rendered = renderer.render(markdown)
        let expected = [
            "Project Update",
            "Intro with bold, italic, underline, removed, swift test, and DevType Docs.",
            "App Icon",
            "Quoted note",
            "First item",
            "Second item",
            "Third item",
            "Fourth item",
            "Completed task",
            "Name, Role",
            "Alice, Engineer",
            "let snake_case_value = 2 * 3 * 4"
        ].joined(separator: "\n")

        XCTAssertEqual(rendered, expected)
        XCTAssertFalse(rendered.contains("https://"))
        XCTAssertFalse(rendered.contains("---"))
        XCTAssertFalse(rendered.contains("# "))
        XCTAssertFalse(rendered.contains("**"))
        XCTAssertFalse(rendered.contains("```"))

        XCTAssertEqual(renderer.render("---"), "")
        XCTAssertEqual(renderer.render("***\n___\n#   \n-   "), "")
    }

    func testSpeechMarkdownRendererPreservesInlineCodeAndEscapesInSinglePass() {
        let renderer = SpeechMarkdownRenderer()

        XCTAssertEqual(
            renderer.render("Use `*flag*` and `[a](b)`"),
            "Use *flag* and [a](b)"
        )
        XCTAssertEqual(renderer.render("`# heading`"), "# heading")
        XCTAssertEqual(renderer.render("`- item`"), "- item")
        XCTAssertEqual(renderer.render("`---`"), "---")
        XCTAssertEqual(
            renderer.render("`` ``` ``\n**after**"),
            "```\nafter"
        )

        XCTAssertEqual(renderer.render(##"\# literal heading"##), "# literal heading")
        XCTAssertEqual(renderer.render(#"\- literal bullet"#), "- literal bullet")
        XCTAssertEqual(renderer.render(#"Version 1\.0"#), "Version 1.0")
        XCTAssertEqual(
            renderer.render(#"\*not italic\* and \[link\](url)"#),
            "*not italic* and [link](url)"
        )

        XCTAssertEqual(renderer.render("> ---"), "")
        XCTAssertEqual(
            renderer.render("> ```swift\nlet value = 1\n```"),
            "let value = 1"
        )
    }

    func testSpeechMarkdownRendererStripsCJKEmphasisAndProtectsIdentifiers() {
        let renderer = SpeechMarkdownRenderer()

        XCTAssertEqual(renderer.render("日本語の**重要**なメモ"), "日本語の重要なメモ")
        XCTAssertEqual(renderer.render("「*斜体*」と（**太字**）"), "「斜体」と（太字）")
        XCTAssertEqual(renderer.render("한국어**강조**테스트"), "한국어강조테스트")
        XCTAssertEqual(renderer.render("한국어_기울임_테스트"), "한국어기울임테스트")
        XCTAssertEqual(renderer.render("한국어__굵게__테스트"), "한국어굵게테스트")

        XCTAssertEqual(renderer.render("foo_bar_baz"), "foo_bar_baz")
        XCTAssertEqual(renderer.render("foo__bar__baz"), "foo__bar__baz")
        XCTAssertEqual(renderer.render("__init__"), "__init__")
    }

    func testSnippetSpeechRendererResolvesNestedSnippetsAndGuardsCycles() {
        let renderer = SnippetSpeechRenderer(
            macroRenderer: SpeechMacroRenderer(
                labels: SpeechMacroRenderer.Labels(clipboard: "clipboard", uuid: "UUID", random: "random value")
            )
        )
        let lookup: (String) -> String? = { abbrev in
            switch abbrev {
            case "sig":
                return "Best regards, **Team**"
            case "cycleA":
                return "%snippet:cycleB%"
            case "cycleB":
                return "%snippet:cycleA%"
            default:
                return nil
            }
        }

        let rendered = renderer.render(
            content: "# Hi %filltext:name=Customer%\n\n- Check %clipboard\n\n%snippet:sig%%|",
            isMarkdownFormatted: true,
            snippetLookup: lookup
        )
        XCTAssertEqual(rendered, "Hi Customer\nCheck clipboard\nBest regards, Team")

        // Cyclic references must terminate under MacroParser.resolveNested's recursion guard.
        let cyclic = renderer.render(content: "%snippet:cycleA%", isMarkdownFormatted: false, snippetLookup: lookup)
        XCTAssertFalse(cyclic.isEmpty)
    }

    func testSnippetSpeechRendererLookupExcludesDisabledRegexSecretAndImageSnippets() {
        var secret = SnippetModel(
            title: "Secret",
            triggerKeyword: ";sec",
            replacementText: "ignored-by-init",
            isSecret: true
        )
        // Populate after init so a regression omitting `!isSecret` would leak a non-empty value.
        secret.replacementText = "top-secret-token"

        let disabled = SnippetModel(
            title: "Disabled",
            triggerKeyword: ";dis",
            replacementText: "disabled body",
            enabled: false
        )
        let regex = SnippetModel(
            title: "Regex",
            triggerKeyword: ";rx\\d+",
            replacementText: "regex body",
            isRegexTrigger: true
        )
        let image = SnippetModel(
            title: "Image",
            triggerKeyword: ";img",
            replacementText: "image caption",
            imagePath: "diagram.png"
        )

        let snippets = [disabled, regex, secret, image]

        XCTAssertNil(SnippetSpeechRenderer.lookupSnippet(abbreviation: ";dis", in: snippets))
        XCTAssertNil(SnippetSpeechRenderer.lookupSnippet(abbreviation: ";DIS", in: snippets))
        XCTAssertNil(SnippetSpeechRenderer.lookupSnippet(abbreviation: ";rx\\d+", in: snippets))
        XCTAssertNil(SnippetSpeechRenderer.lookupSnippet(abbreviation: ";sec", in: snippets))
        XCTAssertNil(SnippetSpeechRenderer.lookupSnippet(abbreviation: ";img", in: snippets))
    }

    func testSnippetSpeechRendererLookupIneligibleSnippetsDoNotShadowLaterEligibleMatches() {
        var secret = SnippetModel(
            title: "Secret",
            triggerKeyword: ";sig",
            replacementText: "",
            isSecret: true
        )
        secret.replacementText = "secret-sig"

        let snippets = [
            SnippetModel(
                title: "Disabled",
                triggerKeyword: ";sig",
                replacementText: "disabled-sig",
                enabled: false
            ),
            SnippetModel(
                title: "Regex",
                triggerKeyword: ";sig",
                replacementText: "regex-sig",
                isRegexTrigger: true
            ),
            secret,
            SnippetModel(
                title: "Image",
                triggerKeyword: ";sig",
                replacementText: "image-sig",
                imagePath: "sig.png"
            ),
            SnippetModel(
                title: "Enabled",
                triggerKeyword: ";sig",
                replacementText: "Best regards, Team"
            )
        ]

        XCTAssertEqual(
            SnippetSpeechRenderer.lookupSnippet(abbreviation: ";sig", in: snippets),
            "Best regards, Team"
        )
        XCTAssertEqual(
            SnippetSpeechRenderer.lookupSnippet(abbreviation: ";SIG", in: snippets),
            "Best regards, Team"
        )
    }

    func testSnippetSpeechRendererLookupCaseFoldingAndExactPrecedence() {
        let snippets = [
            SnippetModel(
                title: "Case-sensitive",
                triggerKeyword: ";CaseOnly",
                replacementText: "strict match",
                isCaseSensitive: true
            ),
            SnippetModel(
                title: "Folded first",
                triggerKeyword: ";sig",
                replacementText: "folded first"
            ),
            SnippetModel(
                title: "Folded second",
                triggerKeyword: ";sIg",
                replacementText: "folded second"
            ),
            SnippetModel(
                title: "Exact uppercase",
                triggerKeyword: ";SIG",
                replacementText: "exact uppercase"
            )
        ]

        // Case-sensitive snippets require exact casing, reject mismatched casing, and do not shadow
        // a later eligible case-insensitive match.
        XCTAssertEqual(
            SnippetSpeechRenderer.lookupSnippet(abbreviation: ";CaseOnly", in: snippets),
            "strict match"
        )
        XCTAssertNil(
            SnippetSpeechRenderer.lookupSnippet(abbreviation: ";caseonly", in: snippets)
        )
        let mixedCaseShadowing = [
            SnippetModel(
                title: "Case-sensitive",
                triggerKeyword: ";Mix",
                replacementText: "strict mix",
                isCaseSensitive: true
            ),
            SnippetModel(
                title: "Case-insensitive",
                triggerKeyword: ";mix",
                replacementText: "folded mix"
            )
        ]
        XCTAssertEqual(
            SnippetSpeechRenderer.lookupSnippet(abbreviation: ";Mix", in: mixedCaseShadowing),
            "strict mix"
        )
        XCTAssertEqual(
            SnippetSpeechRenderer.lookupSnippet(abbreviation: ";MIX", in: mixedCaseShadowing),
            "folded mix"
        )

        // Exact match wins deterministically over an earlier case-insensitive folded fallback.
        XCTAssertEqual(
            SnippetSpeechRenderer.lookupSnippet(abbreviation: ";SIG", in: snippets),
            "exact uppercase"
        )

        // When no exact match exists, the first eligible case-insensitive snippet in library order wins.
        XCTAssertEqual(
            SnippetSpeechRenderer.lookupSnippet(abbreviation: ";Sig", in: snippets),
            "folded first"
        )

        // End-to-end rendering resolves case-folded nested references instead of speaking raw triggers.
        let renderer = SnippetSpeechRenderer()
        let spoken = renderer.render(
            content: "Regards, %snippet:;Sig% and {{snippet:;SIG}}",
            isMarkdownFormatted: false,
            snippetLookup: { SnippetSpeechRenderer.lookupSnippet(abbreviation: $0, in: snippets) }
        )
        XCTAssertEqual(spoken, "Regards, folded first and exact uppercase")
    }

    func testMustacheTagParserClassifiesAllSupportedTags() {
        XCTAssertEqual(MustacheTagParser.parse(body: "cursor"), .cursor)
        XCTAssertEqual(MustacheTagParser.parse(body: "cursor", captureNames: ["cursor"]), .cursor)
        XCTAssertEqual(MustacheTagParser.parse(body: "clipboard"), .clipboard)
        XCTAssertEqual(MustacheTagParser.parse(body: "date"), .date(spec: nil))
        XCTAssertEqual(MustacheTagParser.parse(body: "date:yyyy-MM-dd"), .date(spec: "yyyy-MM-dd"))
        XCTAssertEqual(MustacheTagParser.parse(body: "time"), .time)
        XCTAssertEqual(MustacheTagParser.parse(body: "calc:2+2"), .calc(expression: "2+2"))
        XCTAssertEqual(MustacheTagParser.parse(body: "uuid"), .uuid(spec: nil))
        XCTAssertEqual(MustacheTagParser.parse(body: "uuid:short"), .uuid(spec: "short"))
        XCTAssertEqual(MustacheTagParser.parse(body: "random:1-10"), .random(spec: "1-10"))
        XCTAssertEqual(MustacheTagParser.parse(body: "counter:ticket:+5"), .counter(name: "ticket", step: 5))
        XCTAssertEqual(
            MustacheTagParser.parse(body: "upper:hello", bodyRange: NSRange(location: 2, length: 11)),
            .transform(.upper, innerRange: NSRange(location: 8, length: 5))
        )
        XCTAssertEqual(MustacheTagParser.parse(body: "shell:echo hi"), .shell(command: "echo hi"))
        XCTAssertEqual(MustacheTagParser.parse(body: "script:say hi"), .script(command: "say hi"))
        XCTAssertEqual(MustacheTagParser.parse(body: "snippet:sig"), .snippet(abbreviation: "sig"))
        XCTAssertEqual(MustacheTagParser.parse(body: "id", captureNames: ["id"]), .capture(name: "id"))
        XCTAssertEqual(MustacheTagParser.parse(body: "unknownTag"), .unknown(name: "unknownTag", spec: nil))
        XCTAssertEqual(MustacheTagParser.parse(body: "snippet:"), .unknown(name: "snippet", spec: ""))
    }

    func testSpeechMacroRendererDropsMustacheShellAndScriptWithoutSpeakingCommands() {
        let renderer = SpeechMacroRenderer(labels: SpeechMacroRenderer.Labels())
        let spoken = renderer.render(
            "Before {{shell:echo secret-token}} middle {{script:osascript -e 'secret'}} and {{upper:keep {{shell:rm -rf /}} safe}} after"
        )
        XCTAssertEqual(spoken, "Before  middle  and KEEP  SAFE after")
        XCTAssertFalse(spoken.contains("secret-token"))
        XCTAssertFalse(spoken.contains("osascript"))
        XCTAssertFalse(spoken.contains("rm -rf"))
        XCTAssertFalse(spoken.contains("{{"))
        XCTAssertFalse(spoken.contains("}}"))
        XCTAssertEqual(renderer.render("{{shell}}{{script}}"), "")
    }

    func testSpeechMacroRendererRendersMustacheMacrosWithoutSideEffects() throws {
        let suiteName = "devtype.tests.speechMustache.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let counterStore = MacroCounterStore(defaults: defaults, defaultsKey: "counters")
        counterStore.set("ticket", to: 42)

        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let locale = Locale(identifier: "en_US_POSIX")
        let timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let expectedMediumDate = DateFormatLibrary.formatter(
            dateStyle: .medium,
            timeStyle: .none,
            locale: locale,
            timeZone: timeZone
        ).string(from: fixedDate)
        let expectedMediumTime = DateFormatLibrary.formatter(
            dateStyle: .none,
            timeStyle: .medium,
            locale: locale,
            timeZone: timeZone
        ).string(from: fixedDate)

        let renderer = SpeechMacroRenderer(
            labels: SpeechMacroRenderer.Labels(
                clipboard: "clipboard text",
                uuid: "unique identifier",
                random: "random number"
            ),
            counterStore: counterStore,
            locale: locale,
            timeZone: timeZone
        )

        let template = [
            "Hi {{title:%filltext:name=User:default=alice%}},",
            "clip {{clipboard}}",
            "date {{date}} / {{date:yyyy-MM-dd}}",
            "time {{time}}",
            "calc {{calc:6*7}}",
            "id {{uuid}}",
            "rand {{random:1-100}}",
            "ticket {{counter:ticket:+5}}",
            "{{upper:loud}} {{lower:QUIET}} {{title:hello world}}",
            "{{upper:total {{calc:2+3}}}}",
            "ref {{snippet:sig}}{{cursor}}"
        ].joined(separator: " ")

        let rendered = renderer.render(template, now: fixedDate)
        let expected = [
            "Hi Alice,",
            "clip clipboard text",
            "date \(expectedMediumDate) / 2023-11-14",
            "time \(expectedMediumTime)",
            "calc 42",
            "id unique identifier",
            "rand random number",
            "ticket 42",
            "LOUD quiet Hello World",
            "TOTAL 5",
            "ref sig"
        ].joined(separator: " ")

        XCTAssertEqual(rendered, expected)
        XCTAssertFalse(rendered.contains("{{"))
        XCTAssertFalse(rendered.contains("}}"))
        XCTAssertEqual(
            counterStore.value(for: "ticket"),
            42,
            "SpeechMacroRenderer must peek Mustache counters without advancing them"
        )
    }

    func testSpeechMacroRendererPreservesLiteralProvenanceFromFillInDefaults() {
        let renderer = SpeechMacroRenderer(labels: SpeechMacroRenderer.Labels())

        let literalCalc = renderer.render("%filltext:name=Expr:default={{calc:2+2}}%")
        XCTAssertEqual(literalCalc, "{{calc:2+2}}")

        let literalScript = renderer.render("%filltext:name=Cmd:default={{shell:echo hi}}%")
        XCTAssertEqual(literalScript, "{{shell:echo hi}}")

        let injectedCommandName = renderer.render("{{%filltext:name=Tag:default=calc:2+2%}}")
        XCTAssertEqual(injectedCommandName, "{{calc:2+2}}")

        let transformedLiteral = renderer.render("{{upper:%filltext:name=Name:default=alice {{calc:1+1}}%}}")
        XCTAssertEqual(transformedLiteral, "ALICE {{CALC:1+1}}")
    }

    func testSnippetSpeechRendererResolvesMustacheNestedSnippetsAndGuardsCycles() {
        let renderer = SnippetSpeechRenderer(
            macroRenderer: SpeechMacroRenderer(
                labels: SpeechMacroRenderer.Labels(clipboard: "clipboard", uuid: "UUID", random: "random value")
            )
        )
        var lookupCount = 0
        let lookup: (String) -> String? = { abbrev in
            lookupCount += 1
            switch abbrev {
            case "sig":
                return "Best regards, **{{upper:team}}**"
            case "outer":
                return "Hello {{snippet:inner}}"
            case "inner":
                return "World"
            case "mCycleA":
                return "{{snippet:mCycleB}}"
            case "mCycleB":
                return "{{snippet:mCycleA}}"
            case "mixA":
                return "{{snippet:mixB}}"
            case "mixB":
                return "%snippet:mixA%"
            default:
                return nil
            }
        }

        let rendered = renderer.render(
            content: "# Update\n\n{{snippet:sig}} — %snippet:outer% — {{snippet:missing}}{{cursor}}",
            isMarkdownFormatted: true,
            snippetLookup: lookup
        )
        XCTAssertEqual(rendered, "Update\nBest regards, TEAM — Hello World — missing")

        let mustacheCycle = renderer.render(
            content: "{{snippet:mCycleA}}",
            isMarkdownFormatted: false,
            snippetLookup: lookup
        )
        XCTAssertTrue(mustacheCycle == "mCycleA" || mustacheCycle == "mCycleB")
        XCTAssertFalse(mustacheCycle.contains("{{"))

        let mixedCycle = renderer.render(
            content: "%snippet:mixA%",
            isMarkdownFormatted: false,
            snippetLookup: lookup
        )
        XCTAssertTrue(mixedCycle == "mixA" || mixedCycle == "mixB")
        XCTAssertFalse(mixedCycle.contains("{{"))
        XCTAssertFalse(mixedCycle.contains("%"))

        let countBeforeFailClosed = lookupCount
        let secret = SnippetModel(
            title: "Secret",
            triggerKeyword: ";sec",
            replacementText: "{{snippet:sig}}",
            isSecret: true
        )
        let image = SnippetModel(
            title: "Image",
            triggerKeyword: ";img",
            replacementText: "{{snippet:sig}}",
            imagePath: "diagram.png"
        )
        XCTAssertEqual(renderer.render(snippet: secret, snippetLookup: lookup), "")
        XCTAssertEqual(renderer.render(snippet: image, snippetLookup: lookup), "")
        XCTAssertEqual(lookupCount, countBeforeFailClosed)
    }

    func testCoordinatorSpeakSnippetRendersMacrosMarkdownAndNestedSnippets() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let renderer = SnippetSpeechRenderer(
            macroRenderer: SpeechMacroRenderer(
                labels: SpeechMacroRenderer.Labels(clipboard: "clipboard", uuid: "UUID", random: "random value")
            )
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            speechRenderer: renderer,
            snippetLookup: { abbrev in
                abbrev == "sig" ? "Thanks, **Support**" : nil
            },
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let snippet = SnippetModel(
            title: "Reply",
            triggerKeyword: ";reply",
            replacementText: "## Hello %filltext:name=Customer%\n\n- Paste %clipboard\n- See [Guide](https://example.com)\n\n%snippet:sig%%|",
            isPlainText: false,
            contentFormat: .markdown
        )

        let expected = "Hello Customer\nPaste clipboard\nSee Guide\nThanks, Support"
        let gen = try await coordinator.speak(snippet: snippet)

        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls[0].text, expected)
        XCTAssertEqual(backend.spokenCalls[0].generation, gen)

        let state = await coordinator.currentState
        XCTAssertEqual(
            state,
            .speaking(
                generation: gen,
                progress: SpeechSynthesisProgress(
                    utf16Location: 0,
                    utf16Length: 0,
                    totalUTF16Length: expected.utf16.count
                )
            )
        )
    }

    func testAdmissionGateAndCoordinatorRefuseSecretsImagesEmptyRenderedAndOversizedSnippets() async {
        let lookupCallsLock = UnfairLock()
        var lookupCallsStorage = 0
        let lookup: @Sendable (String) -> String? = { _ in
            lookupCallsLock.withLock { lookupCallsStorage += 1 }
            return "expanded"
        }

        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(
                maximumUTF8Bytes: 32,
                isSecureContext: { false }
            ),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            snippetLookup: lookup,
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true }
        )

        // Secret snippet must be refused before rendering or lookup runs.
        let secretSnippet = SnippetModel(
            title: "Secret",
            triggerKeyword: ";sec",
            replacementText: "%snippet:any%",
            isSecret: true
        )
        do {
            _ = try await coordinator.speak(snippet: secretSnippet)
            XCTFail("Expected secretRefused")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .secretRefused)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Image snippet must be refused before rendering or lookup runs.
        let imageSnippet = SnippetModel(
            title: "Diagram",
            triggerKeyword: ";img",
            replacementText: "%snippet:any%",
            imagePath: "diagram.png"
        )
        do {
            _ = try await coordinator.speak(snippet: imageSnippet)
            XCTFail("Expected emptyText for image snippet")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .emptyText)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let lookupCalls = lookupCallsLock.withLock { lookupCallsStorage }
        XCTAssertEqual(lookupCalls, 0, "Secret and image snippets must never invoke nested snippet lookup")

        // Formatting-only Markdown and cursor-only plain snippets must render to empty and be refused.
        let ruleOnlySnippet = SnippetModel(
            title: "Rule",
            triggerKeyword: ";hr",
            replacementText: "---",
            isPlainText: false,
            contentFormat: .markdown
        )
        do {
            _ = try await coordinator.speak(snippet: ruleOnlySnippet)
            XCTFail("Expected emptyText for formatting-only Markdown snippet")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .emptyText)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let cursorOnlySnippet = SnippetModel(
            title: "Cursor",
            triggerKeyword: ";cur",
            replacementText: "%|%key:enter%"
        )
        do {
            _ = try await coordinator.speak(snippet: cursorOnlySnippet)
            XCTFail("Expected emptyText for non-spoken macro snippet")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .emptyText)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Rendered output exceeding byte limit must be refused.
        let oversizedSnippet = SnippetModel(
            title: "Long",
            triggerKeyword: ";long",
            replacementText: String(repeating: "a", count: 40)
        )
        do {
            _ = try await coordinator.speak(snippet: oversizedSnippet)
            XCTFail("Expected exceedsByteLimit")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .exceedsByteLimit(byteCount: 40, limit: 32))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(backend.spokenCalls.isEmpty)
    }

    func testResumeWhileDisabledStopsReleasesLeaseAndTransitionsToIdle() async throws {
        final class EnabledFlag: @unchecked Sendable {
            private let lock = UnfairLock()
            private var value = true
            var isEnabled: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }

        let enabledFlag = EnabledFlag()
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
            isEnabledProvider: { enabledFlag.isEnabled },
            preferredLanguageProvider: { "en-US" }
        )

        let gen = try await coordinator.speak("Paused utterance before disabling Read Aloud")
        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: gen)
        let leaseActiveWhilePaused = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(leaseActiveWhilePaused)

        enabledFlag.isEnabled = false

        let resumed = await coordinator.resume()
        XCTAssertFalse(resumed)
        XCTAssertEqual(backend.resumeCount, 0, "Disabled resume() must never call backend.resume()")
        XCTAssertEqual(backend.stopCount, 1)
        let state = await coordinator.currentState
        let leaseActiveAfterResume = await arbitrator.isOutputLeaseActive
        let retainsUtterance = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(state, .idle)
        XCTAssertFalse(leaseActiveAfterResume)
        XCTAssertFalse(retainsUtterance)
    }

    func testRouteRecoveryWhileDisabledAbortsReleasesLeaseAndDoesNotRestartBackend() async throws {
        final class EnabledFlag: @unchecked Sendable {
            private let lock = UnfairLock()
            private var value = true
            var isEnabled: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }

        let enabledFlag = EnabledFlag()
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
            isEnabledProvider: { enabledFlag.isEnabled },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 20_000_000,
            maximumRouteRecoveryAttempts: 3
        )

        _ = try await coordinator.speak("Route change while Read Aloud turns off")
        let leaseActiveBeforeRoute = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(leaseActiveBeforeRoute)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth))
        enabledFlag.isEnabled = false

        let deadline = Date().addingTimeInterval(10)
        while await coordinator.currentState != .idle && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(backend.routeResetCount, 0, "Disabled route recovery must not reset or restart backend")
        XCTAssertEqual(backend.spokenCalls.count, 1, "Disabled route recovery must not call backend.speak(...) again")
        XCTAssertEqual(backend.stopCount, 1)
        let state = await coordinator.currentState
        let leaseActiveAfterRecovery = await arbitrator.isOutputLeaseActive
        let retainsUtterance = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(state, .idle)
        XCTAssertFalse(leaseActiveAfterRecovery)
        XCTAssertFalse(retainsUtterance)
    }

    // MARK: - Unified Utterance Handle & Preemption Ordering

    func testPreemptionAdvancesGenerationBeforeStoppingAndDiscardsStaleDidCancelWithoutIdle() async throws {
        final class AsyncCancelBackend: SpeechSynthesizingBackend, @unchecked Sendable {
            private let lock = UnfairLock()
            private var eventHandler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?
            private var lastGeneration: SessionGeneration?
            private var spokenTextsStorage: [String] = []
            private var stopCountStorage = 0

            var spokenTexts: [String] { lock.withLock { spokenTextsStorage } }
            var stopCount: Int { lock.withLock { stopCountStorage } }

            func setEventHandler(_ handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) {
                lock.withLock { eventHandler = handler }
            }

            func availableVoices() -> [SynthesisVoiceCandidate] {
                [
                    SynthesisVoiceCandidate(
                        identifier: "com.apple.voice.compact.en-US.Samantha",
                        name: "Samantha",
                        language: "en-US"
                    )
                ]
            }

            func speak(
                text: String,
                voiceIdentifier: String,
                rate: Float,
                pitchMultiplier: Float,
                volume: Float,
                generation: SessionGeneration
            ) -> Bool {
                _ = (voiceIdentifier, rate, pitchMultiplier, volume)
                lock.withLock {
                    spokenTextsStorage.append(text)
                    lastGeneration = generation
                }
                return true
            }

            func pause() -> Bool { true }
            func resume() -> Bool { true }

            @discardableResult
            func stopImmediately() -> Bool {
                let (gen, handler) = lock.withLock {
                    () -> (SessionGeneration?, (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) in
                    stopCountStorage += 1
                    return (lastGeneration, eventHandler)
                }
                // Simulate AVSpeechSynthesizer emitting an async `didCancel` for the superseded
                // generation right as stopImmediately() runs during preemption.
                if let gen, let handler {
                    handler(gen, 1, .didCancel)
                }
                return true
            }
        }

        let backend = AsyncCancelBackend()
        let recorder = makeIsolatedRecorder()
        let inspector = SynthesisMockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let statesLock = UnfairLock()
        var observedStates: [SpeechSynthesisState] = []
        let observerID = await coordinator.addStateChangeObserver { state, _ in
            statesLock.withLock { observedStates.append(state) }
        }
        defer {
            Task { await coordinator.removeStateChangeObserver(observerID) }
        }

        let firstGen = try await coordinator.speak("First utterance")
        let secondGen = try await coordinator.speak("Second replacement utterance")
        // Allow any queued async didCancel Task from stopImmediately() to drain.
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertGreaterThan(secondGen, firstGen)
        let currentGen = await coordinator.currentGeneration
        let currentState = await coordinator.currentState
        XCTAssertEqual(currentGen, secondGen)
        XCTAssertTrue(currentState.isActive, "Stale didCancel must never cancel the replacement utterance")

        let recordedStates = statesLock.withLock { observedStates }
        XCTAssertFalse(
            recordedStates.contains(.idle),
            "Preemption must transition directly to the next utterance without emitting a spurious .idle"
        )
        XCTAssertEqual(backend.spokenTexts, ["First utterance", "Second replacement utterance"])

        await coordinator.stop()
    }

    func testAVSpeechOutputServiceDeinitAfterPreemptionNeverStopsReplacementPlayback() async throws {
        let appleVoice = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US"
        )
        let backend = FakeSpeechSynthesizerBackend(voices: [appleVoice])
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        var service: AVSpeechOutputService? = AVSpeechOutputService(
            coordinator: coordinator,
            availableVoicesProvider: { [appleVoice] }
        )
        XCTAssertTrue(service?.speak("Preview before live speech", configuration: .defaults) == true)
        let startDeadline = Date().addingTimeInterval(10)
        while backend.spokenCalls.isEmpty && Date() < startDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(backend.spokenCalls.count, 1)

        // Replacement playback preempts the output service.
        let replacementGen = try await coordinator.speak("Unrelated live speech")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(service?.isSpeaking, false)

        // Deallocating the preempted output service must never stop unrelated playback.
        service = nil
        try await Task.sleep(nanoseconds: 150_000_000)

        let currentGen = await coordinator.currentGeneration
        let currentState = await coordinator.currentState
        XCTAssertEqual(currentGen, replacementGen)
        XCTAssertTrue(currentState.isActive, "Deallocating a preempted AVSpeechOutputService must not stop active speech")

        await coordinator.stop()
    }

    // MARK: - Persistent Idle Route Observer & Eager Backend Reset

    func testIdleOutputRouteChangeResetsBackendAfterDebounceWithoutLeavingIdle() async throws {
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
            routeRecoveryDebounceNanoseconds: 25_000_000,
            maximumRouteRecoveryAttempts: 3
        )

        // Complete an initial utterance so the coordinator is wired and back in .idle.
        let gen1 = try await coordinator.speak("Initial utterance")
        await coordinator.handleDelegateEvent(.didFinish, generation: gen1)
        let idleBefore = await coordinator.currentState
        let leaseBefore = await arbitrator.isOutputLeaseActive
        XCTAssertEqual(idleBefore, .idle)
        XCTAssertFalse(leaseBefore)
        XCTAssertEqual(backend.routeResetCount, 0)

        let observedStates = LockedSynthesisArray<SpeechSynthesisState>()
        let observerID = await coordinator.addStateChangeObserver { state, _ in
            observedStates.append(state)
        }
        defer {
            Task { await coordinator.removeStateChangeObserver(observerID) }
        }

        // Switching to Bluetooth headphones while idle must reset the backend after debounce.
        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 42, transportType: kAudioDeviceTransportTypeBluetooth)
        )

        let deadline = Date().addingTimeInterval(10)
        while backend.routeResetCount < 1 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(backend.routeResetCount, 1)
        let stateAfterReset = await coordinator.currentState
        XCTAssertEqual(stateAfterReset, .idle)
        XCTAssertTrue(observedStates.values.isEmpty, "Idle route reset must not change state from .idle")

        // Next utterance starts without paying another backend reset on the speak path.
        _ = try await coordinator.speak("After idle headphone switch")
        XCTAssertEqual(backend.routeResetCount, 1)
        XCTAssertEqual(backend.spokenCalls.count, 2)
        await coordinator.stop()
    }

    // MARK: - Delegate-Authoritative Transition States & Event Sequences

    func testOutOfOrderAndDuplicateSequenceEventsAreRejected() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let text = "Alpha beta gamma delta"
        let gen = try await coordinator.speak(text)

        // Sequence 5 advances progress to "beta" (offset 6).
        await coordinator.handleDelegateEvent(
            .willSpeak(utf16Location: 6, utf16Length: 4),
            generation: gen,
            sequence: 5
        )
        let afterSeq5 = await coordinator.currentState
        XCTAssertEqual(
            afterSeq5,
            .speaking(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 4, totalUTF16Length: text.utf16.count)
            )
        )

        // Older sequence (3) and duplicate sequence (5) must be dropped, including terminal events.
        await coordinator.handleDelegateEvent(
            .willSpeak(utf16Location: 11, utf16Length: 5),
            generation: gen,
            sequence: 3
        )
        await coordinator.handleDelegateEvent(.didFinish, generation: gen, sequence: 5)
        await coordinator.handleDelegateEvent(.didCancel, generation: gen, sequence: 0)

        let afterStale = await coordinator.currentState
        XCTAssertEqual(afterStale, afterSeq5)

        // Strictly newer sequence (6) is accepted.
        await coordinator.handleDelegateEvent(
            .willSpeak(utf16Location: 11, utf16Length: 5),
            generation: gen,
            sequence: 6
        )
        let afterSeq6 = await coordinator.currentState
        XCTAssertEqual(
            afterSeq6,
            .speaking(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 11, utf16Length: 5, totalUTF16Length: text.utf16.count)
            )
        )

        await coordinator.stop()
    }

    func testRapidIdleOutputRouteChangesCoalesceIntoSingleBackendReset() async throws {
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
            routeRecoveryDebounceNanoseconds: 500_000_000,
            maximumRouteRecoveryAttempts: 3
        )

        let gen1 = try await coordinator.speak("Warm up")
        await coordinator.handleDelegateEvent(.didFinish, generation: gen1)
        let idleState = await coordinator.currentState
        XCTAssertEqual(idleState, .idle)

        // Emit rapid Bluetooth settling events well inside the 500 ms debounce window.
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeUSB))
        try await Task.sleep(nanoseconds: 10_000_000)
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBluetooth))
        try await Task.sleep(nanoseconds: 10_000_000)
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBluetoothLE))

        let deadline = Date().addingTimeInterval(10)
        while backend.routeResetCount < 1 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Wait past another debounce interval to ensure no duplicate resets fire.
        try await Task.sleep(nanoseconds: 800_000_000)

        XCTAssertEqual(backend.routeResetCount, 1, "Rapid idle route changes must coalesce into one reset")
        let finalState = await coordinator.currentState
        XCTAssertEqual(finalState, .idle)
    }

    func testSpeakBeforeIdleDebounceFinishesCancelsPendingTaskAndResetsSynchronouslyBeforeSpeaking() async throws {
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
            routeRecoveryDebounceNanoseconds: 300_000_000,
            maximumRouteRecoveryAttempts: 3
        )

        let gen1 = try await coordinator.speak("First utterance")
        await coordinator.handleDelegateEvent(.didFinish, generation: gen1)
        XCTAssertEqual(backend.operations, ["speak"])

        // Trigger an idle route change with a long (300 ms) debounce window.
        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 55, transportType: kAudioDeviceTransportTypeBluetooth)
        )
        // Give the arbitrator Task a brief moment to deliver the event to the coordinator.
        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertEqual(backend.routeResetCount, 0, "Idle reset must still be debouncing")

        // Speak before the debounce elapses: must cancel pending task and reset synchronously before speak.
        _ = try await coordinator.speak("Speak immediately on new route")
        XCTAssertEqual(backend.routeResetCount, 1)
        XCTAssertEqual(backend.operations, ["speak", "resetForRouteChange", "speak"])

        // Wait past the original 300 ms debounce window to confirm the cancelled idle task never fires.
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(backend.routeResetCount, 1, "Cancelled idle reset task must not run while active")

        await coordinator.stop()
    }

    func testSpeakFailsWithOutputDeviceUnavailableAndReleasesLeaseWhenNoOutputDevice() async throws {
        let recorder = makeIsolatedRecorder()
        let inspector = SynthesisMockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: nil, transportType: nil)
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

        do {
            _ = try await coordinator.speak("Should fail without output device")
            XCTFail("Expected outputDeviceUnavailable failure")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .outputDeviceUnavailable)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(backend.spokenCalls.isEmpty, "backend.speak must not be invoked when no output device exists")
        let leaseActive = await arbitrator.isOutputLeaseActive
        let currentState = await coordinator.currentState
        XCTAssertFalse(leaseActive, "OutputLease must be released on outputDeviceUnavailable")
        XCTAssertEqual(currentState, .idle)

        let diagnostics = recorder.recentTerminalDiagnostics()
        XCTAssertEqual(diagnostics.count, 1)
        XCTAssertEqual(diagnostics.first?.stage, .synthesis)
        XCTAssertEqual(diagnostics.first?.code, .failure(.deviceChangeInterrupted))
        XCTAssertEqual(diagnostics.first?.recoverability, .userActionRequired)
    }

    func testIdleDisconnectToNilOutputDeviceEmitsNoFailureOrTerminalDiagnosticUntilSpeak() async throws {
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
            routeRecoveryDebounceNanoseconds: 20_000_000,
            maximumRouteRecoveryAttempts: 3
        )

        let playbackFailures = LockedSynthesisArray<SpeechSynthesisFailure>()
        let terminalDiagnostics = LockedSynthesisArray<VoiceTerminalDiagnostic>()
        await coordinator.setOnPlaybackFailure { playbackFailures.append($0) }
        await coordinator.setOnTerminalDiagnostic { terminalDiagnostics.append($0) }

        let gen1 = try await coordinator.speak("Before disconnect")
        await coordinator.handleDelegateEvent(.didFinish, generation: gen1)

        // Unplug the only output device while idle.
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: nil, transportType: nil))
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertTrue(playbackFailures.values.isEmpty, "Idle disconnect must not emit onPlaybackFailure")
        XCTAssertTrue(terminalDiagnostics.values.isEmpty, "Idle disconnect must not emit terminal diagnostics")
        XCTAssertTrue(recorder.recentTerminalDiagnostics().isEmpty)
        XCTAssertEqual(backend.routeResetCount, 0)

        // Attempting to speak now must fail with outputDeviceUnavailable and record the diagnostic.
        do {
            _ = try await coordinator.speak("After idle disconnect")
            XCTFail("Expected outputDeviceUnavailable failure")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .outputDeviceUnavailable)
        }

        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(terminalDiagnostics.values.count, 1)
        XCTAssertEqual(recorder.recentTerminalDiagnostics().count, 1)
        let leaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseActive)
    }

    func testEphemeralCoordinatorDeallocatesCleanlyAfterRegisteringPersistentRouteObserver() async throws {
        let recorder = makeIsolatedRecorder()
        let inspector = SynthesisMockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
        let backend = FakeSpeechSynthesizerBackend()

        weak var weakCoordinator: SpeechSynthesisCoordinator?
        do {
            let ephemeral = SpeechSynthesisCoordinator(
                backend: backend,
                admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
                audioArbitrator: arbitrator,
                diagnosticsRecorder: recorder,
                isEnabledProvider: { true },
                preferredLanguageProvider: { "en-US" }
            )
            weakCoordinator = ephemeral
            let gen = try await ephemeral.speak("Ephemeral utterance")
            await ephemeral.handleDelegateEvent(.didFinish, generation: gen)
        }

        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(weakCoordinator, "Persistent route observer must not retain SpeechSynthesisCoordinator")

        // Emitting a route change after deallocation must be a safe no-op.
        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 77, transportType: kAudioDeviceTransportTypeBluetooth)
        )
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(backend.routeResetCount, 0)
    }

    func testPostLeaseDisablementFinishesUtteranceObserverAndResetsOutputService() async throws {
        final class EnabledFlag: @unchecked Sendable {
            private let lock = UnfairLock()
            private var value = true
            var isEnabled: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }

        final class LifecycleRecorder: @unchecked Sendable {
            private let lock = UnfairLock()
            private var storage: [SpeechUtteranceLifecycleState] = []
            var states: [SpeechUtteranceLifecycleState] { lock.withLock { storage } }
            func record(_ state: SpeechUtteranceLifecycleState) {
                lock.withLock { storage.append(state) }
            }
        }

        // Direct coordinator path: per-utterance observer receives `.failed(.disabled)` and is removed.
        let enabledFlag = EnabledFlag()
        let lifecycleRecorder = LifecycleRecorder()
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
            isEnabledProvider: { enabledFlag.isEnabled },
            preferredLanguageProvider: { "en-US" }
        )

        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )

        let utteranceID = UUID()
        await coordinator.registerUtteranceObserver(for: utteranceID) { state in
            lifecycleRecorder.record(state)
        }

        let speakTask = Task {
            try await coordinator.speak("Disabled while waiting for lease", utteranceID: utteranceID)
        }

        let prepareDeadline = Date().addingTimeInterval(10)
        while Date() < prepareDeadline {
            if case .preparing = await coordinator.currentState {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let observerCountWhilePreparing = await coordinator.registeredUtteranceObserverCountForTesting
        XCTAssertEqual(observerCountWhilePreparing, 1)

        enabledFlag.isEnabled = false
        await arbitrator.releaseCaptureLease(captureLease)

        do {
            _ = try await speakTask.value
            XCTFail("Expected disabled failure after lease acquisition")
        } catch let failure as SpeechSynthesisFailure {
            XCTAssertEqual(failure, .disabled)
        }

        XCTAssertEqual(lifecycleRecorder.states, [.failed(.disabled)])
        let observerCountAfterDisable = await coordinator.registeredUtteranceObserverCountForTesting
        let stateAfterDisable = await coordinator.currentState
        let leaseActiveAfterDisable = await arbitrator.isOutputLeaseActive
        let retainsUtteranceAfterDisable = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(observerCountAfterDisable, 0)
        XCTAssertEqual(stateAfterDisable, .idle)
        XCTAssertFalse(leaseActiveAfterDisable)
        XCTAssertFalse(retainsUtteranceAfterDisable)
        XCTAssertTrue(backend.spokenCalls.isEmpty)

        // AVSpeechOutputService path: `isSpeaking` resets to `false` and coordinator observer is cleaned up.
        enabledFlag.isEnabled = true
        let appleVoice = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US"
        )
        let service = AVSpeechOutputService(
            coordinator: coordinator,
            availableVoicesProvider: { [appleVoice] }
        )
        let captureLease2 = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 2),
            playStartCue: false
        )

        XCTAssertTrue(service.speak("Service disabled after lease", configuration: .defaults))
        let servicePrepareDeadline = Date().addingTimeInterval(10)
        while Date() < servicePrepareDeadline {
            if case .preparing = await coordinator.currentState {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let serviceObserverCountWhilePreparing = await coordinator.registeredUtteranceObserverCountForTesting
        XCTAssertEqual(serviceObserverCountWhilePreparing, 1)

        enabledFlag.isEnabled = false
        await arbitrator.releaseCaptureLease(captureLease2)

        let serviceStopDeadline = Date().addingTimeInterval(10)
        while Date() < serviceStopDeadline {
            let coordinatorState = await coordinator.currentState
            if !service.isSpeaking && coordinatorState == .idle { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertFalse(service.isSpeaking)
        let serviceObserverCountAfterDisable = await coordinator.registeredUtteranceObserverCountForTesting
        let serviceStateAfterDisable = await coordinator.currentState
        let serviceLeaseAfterDisable = await arbitrator.isOutputLeaseActive
        XCTAssertEqual(serviceObserverCountAfterDisable, 0)
        XCTAssertEqual(serviceStateAfterDisable, .idle)
        XCTAssertFalse(serviceLeaseAfterDisable)
        XCTAssertTrue(backend.spokenCalls.isEmpty)
    }

    func testDeferredRouteRecoveryWithNilSliceFinishesObserverAndResetsOutputService() async throws {
        final class LifecycleRecorder: @unchecked Sendable {
            private let lock = UnfairLock()
            private var storage: [SpeechUtteranceLifecycleState] = []
            var states: [SpeechUtteranceLifecycleState] { lock.withLock { storage } }
            func record(_ state: SpeechUtteranceLifecycleState) {
                lock.withLock { storage.append(state) }
            }
        }

        // Direct coordinator path: deferred recovery with nil slice finishes and removes observer.
        let lifecycleRecorder = LifecycleRecorder()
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

        let utteranceID = UUID()
        await coordinator.registerUtteranceObserver(for: utteranceID) { state in
            lifecycleRecorder.record(state)
        }

        let text = "Short utterance"
        let gen1 = try await coordinator.speak(text, utteranceID: utteranceID)
        await coordinator.handleDelegateEvent(
            .willSpeak(utf16Location: text.utf16.count, utf16Length: 0),
            generation: gen1
        )
        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth))
        let resetDeadline = Date().addingTimeInterval(10)
        while backend.routeResetCount < 1 && Date() < resetDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(backend.routeResetCount, 1)

        let resumed = await coordinator.resume()
        XCTAssertFalse(resumed)
        XCTAssertEqual(lifecycleRecorder.states, [.speaking, .paused, .finished])
        let observerCount = await coordinator.registeredUtteranceObserverCountForTesting
        let state = await coordinator.currentState
        let leaseActive = await arbitrator.isOutputLeaseActive
        let retainsUtterance = await coordinator.hasRetainedUtteranceForTesting
        XCTAssertEqual(observerCount, 0)
        XCTAssertEqual(state, .idle)
        XCTAssertFalse(leaseActive)
        XCTAssertFalse(retainsUtterance)

        // AVSpeechOutputService path: `isSpeaking` resets to `false` instead of stranding at `true`.
        let serviceRecorder = makeIsolatedRecorder()
        let serviceInspector = SynthesisMockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let serviceArbitrator = makeArbitrator(inspector: serviceInspector, recorder: serviceRecorder)
        let appleVoice = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US"
        )
        let serviceBackend = FakeSpeechSynthesizerBackend(voices: [appleVoice])
        let serviceCoordinator = SpeechSynthesisCoordinator(
            backend: serviceBackend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: serviceArbitrator,
            diagnosticsRecorder: serviceRecorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 10_000_000,
            maximumRouteRecoveryAttempts: 3
        )
        let service = AVSpeechOutputService(
            coordinator: serviceCoordinator,
            availableVoicesProvider: { [appleVoice] }
        )

        let previewText = "Short preview"
        XCTAssertTrue(service.speak(previewText, configuration: .defaults))
        let startDeadline = Date().addingTimeInterval(10)
        while serviceBackend.spokenCalls.isEmpty && Date() < startDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(serviceBackend.spokenCalls.count, 1)

        let serviceGen = await serviceCoordinator.currentGeneration
        await serviceCoordinator.handleDelegateEvent(
            .willSpeak(utf16Location: previewText.utf16.count, utf16Length: 0),
            generation: serviceGen
        )
        let servicePaused = await serviceCoordinator.pause()
        XCTAssertTrue(servicePaused)
        await serviceCoordinator.handleDelegateEvent(.didPause, generation: serviceGen)

        serviceInspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth))
        let serviceResetDeadline = Date().addingTimeInterval(10)
        while serviceBackend.routeResetCount < 1 && Date() < serviceResetDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(serviceBackend.routeResetCount, 1)

        let serviceResumed = await serviceCoordinator.resume()
        XCTAssertFalse(serviceResumed)

        let serviceStopDeadline = Date().addingTimeInterval(10)
        while service.isSpeaking && Date() < serviceStopDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(service.isSpeaking)
        let serviceObserverCount = await serviceCoordinator.registeredUtteranceObserverCountForTesting
        let serviceState = await serviceCoordinator.currentState
        let serviceLeaseActive = await serviceArbitrator.isOutputLeaseActive
        XCTAssertEqual(serviceObserverCount, 0)
        XCTAssertEqual(serviceState, .idle)
        XCTAssertFalse(serviceLeaseActive)
    }

    func testDeferredRouteRecoveryRestartNotifiesUtteranceObserverSpeaking() async throws {
        final class LifecycleRecorder: @unchecked Sendable {
            private let lock = UnfairLock()
            private var storage: [SpeechUtteranceLifecycleState] = []
            var states: [SpeechUtteranceLifecycleState] { lock.withLock { storage } }
            func record(_ state: SpeechUtteranceLifecycleState) {
                lock.withLock { storage.append(state) }
            }
        }

        let lifecycleRecorder = LifecycleRecorder()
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

        let utteranceID = UUID()
        await coordinator.registerUtteranceObserver(for: utteranceID) { state in
            lifecycleRecorder.record(state)
        }

        let text = "Hello world from DevType speech"
        let gen1 = try await coordinator.speak(text, utteranceID: utteranceID)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 5), generation: gen1)

        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1)
        XCTAssertEqual(lifecycleRecorder.states, [.speaking, .paused])

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth))
        let resetDeadline = Date().addingTimeInterval(10)
        while backend.routeResetCount < 1 && Date() < resetDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(backend.routeResetCount, 1)

        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)
        XCTAssertEqual(lifecycleRecorder.states, [.speaking, .paused, .speaking])
        let observerCountWhileSpeaking = await coordinator.registeredUtteranceObserverCountForTesting
        XCTAssertEqual(observerCountWhileSpeaking, 1)

        await coordinator.stop()
        XCTAssertEqual(lifecycleRecorder.states, [.speaking, .paused, .speaking, .finished])
        let observerCountAfterStop = await coordinator.registeredUtteranceObserverCountForTesting
        XCTAssertEqual(observerCountAfterStop, 0)
    }

    func testRouteRecoveryDuringResumingWithQueuedPauseDefersToPausedWithoutSpeaking() async throws {
        let lifecycleStates = LockedSynthesisArray<SpeechUtteranceLifecycleState>()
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
            maximumRouteRecoveryAttempts: 3,
            transitionTimeoutNanoseconds: 5_000_000_000
        )

        let utteranceID = UUID()
        await coordinator.registerUtteranceObserver(for: utteranceID) { state in
            lifecycleStates.append(state)
        }

        let text = "Hello world from DevType speech"
        let gen1 = try await coordinator.speak(text, utteranceID: utteranceID)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 5), generation: gen1)

        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1)
        XCTAssertEqual(lifecycleStates.values, [.speaking, .paused])

        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)
        let stateAfterResume = await coordinator.currentState
        guard case .resuming(let resumingGen, _) = stateAfterResume else {
            return XCTFail("Expected .resuming, got \(stateAfterResume)")
        }
        XCTAssertEqual(resumingGen, gen1)

        // Queue `.pause` intent while `.resuming` before the output route changes.
        let queuedPause = await coordinator.pause()
        XCTAssertTrue(queuedPause)
        XCTAssertEqual(backend.pauseCount, 1)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth))
        let resetDeadline = Date().addingTimeInterval(10)
        while backend.routeResetCount < 1 && Date() < resetDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(backend.routeResetCount, 1)
        XCTAssertEqual(
            backend.spokenCalls.count,
            1,
            "Route recovery during .resuming with a queued .pause intent must not call backend.speak"
        )
        let stateAfterRecovery = await coordinator.currentState
        guard case .paused(let deferredGen, let deferredProgress) = stateAfterRecovery else {
            return XCTFail("Expected deferred .paused state, got \(stateAfterRecovery)")
        }
        XCTAssertNotEqual(deferredGen, gen1)
        XCTAssertEqual(
            deferredProgress,
            SpeechSynthesisProgress(utf16Location: 6, utf16Length: 5, totalUTF16Length: text.utf16.count)
        )
        XCTAssertEqual(
            lifecycleStates.values,
            [.speaking, .paused],
            "Deferring .resuming back to .paused must not emit a duplicate .paused or spurious .speaking"
        )

        // A later resume must execute the deferred route recovery and notify `.speaking`.
        let resumedAfterDeferral = await coordinator.resume()
        XCTAssertTrue(resumedAfterDeferral)
        XCTAssertEqual(backend.spokenCalls.count, 2)
        XCTAssertEqual(backend.spokenCalls[1].text, "world from DevType speech")
        XCTAssertEqual(lifecycleStates.values, [.speaking, .paused, .speaking])

        await coordinator.stop()
        XCTAssertEqual(lifecycleStates.values, [.speaking, .paused, .speaking, .finished])
    }

    func testDeferredPauseRouteRecoveryResetsSequenceTrackingSoResumedUtteranceCompletesCleanly() async throws {
        let lifecycleStates = LockedSynthesisArray<SpeechUtteranceLifecycleState>()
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
            maximumRouteRecoveryAttempts: 3,
            transitionTimeoutNanoseconds: 5_000_000_000
        )

        let utteranceID = UUID()
        await coordinator.registerUtteranceObserver(for: utteranceID) { state in
            lifecycleStates.append(state)
        }

        let text = "Hello world from DevType speech"
        let gen1 = try await coordinator.speak(text, utteranceID: utteranceID)
        await coordinator.handleDelegateEvent(.didStart, generation: gen1, sequence: 1)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 5), generation: gen1, sequence: 2)

        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1, sequence: 3)

        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)
        let queuedPause = await coordinator.pause()
        XCTAssertTrue(queuedPause)

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth))
        let resetDeadline = Date().addingTimeInterval(10)
        while backend.routeResetCount < 1 && Date() < resetDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let stateAfterRecovery = await coordinator.currentState
        guard case .paused(let deferredGen, _) = stateAfterRecovery else {
            return XCTFail("Expected deferred .paused state, got \(stateAfterRecovery)")
        }
        XCTAssertNotEqual(deferredGen, gen1)
        XCTAssertEqual(backend.spokenCalls.count, 1)

        let resumedAfterDeferral = await coordinator.resume()
        XCTAssertTrue(resumedAfterDeferral)
        XCTAssertEqual(backend.spokenCalls.count, 2)

        // Resumed playback restarts backend sequence numbers at 1; completion must not be dropped.
        await coordinator.handleDelegateEvent(.didStart, generation: deferredGen, sequence: 1)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 0, utf16Length: 5), generation: deferredGen, sequence: 2)
        await coordinator.handleDelegateEvent(.didFinish, generation: deferredGen, sequence: 3)

        let finalState = await coordinator.currentState
        XCTAssertEqual(finalState, .idle)
        let leaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseActive)
        XCTAssertEqual(lifecycleStates.values, [.speaking, .paused, .speaking, .finished])
    }

    func testConcurrentStopDuringDeferredPauseRouteRecoveryAwaitDoesNotClobberIdleState() async throws {
        let builtIn = AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        let bluetooth = AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth)

        for iteration in 0..<10 {
            let recorder = makeIsolatedRecorder()
            let inspector = SynthesisMockOutputDeviceInspector(route: builtIn)
            let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
            let backend = FakeSpeechSynthesizerBackend()
            let coordinator = SpeechSynthesisCoordinator(
                backend: backend,
                admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
                audioArbitrator: arbitrator,
                diagnosticsRecorder: recorder,
                isEnabledProvider: { true },
                preferredLanguageProvider: { "en-US" },
                routeRecoveryDebounceNanoseconds: 0,
                maximumRouteRecoveryAttempts: 3,
                transitionTimeoutNanoseconds: 5_000_000_000
            )

            let gen1 = try await coordinator.speak("Hello world from DevType speech")
            await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 5), generation: gen1)

            let paused = await coordinator.pause()
            XCTAssertTrue(paused)
            await coordinator.handleDelegateEvent(.didPause, generation: gen1)

            let resumed = await coordinator.resume()
            XCTAssertTrue(resumed)
            let queuedPause = await coordinator.pause()
            XCTAssertTrue(queuedPause)

            let stopCompleted = expectation(description: "Concurrent stop completed (\(iteration))")
            inspector.setOnCurrentOutputRoute {
                inspector.setOnCurrentOutputRoute(nil)
                Task {
                    await coordinator.stop()
                    stopCompleted.fulfill()
                }
            }

            inspector.emitRouteChange(bluetooth)
            await fulfillment(of: [stopCompleted], timeout: 10)
            try await Task.sleep(nanoseconds: 10_000_000)

            let finalState = await coordinator.currentState
            let retainedUtterance = await coordinator.hasRetainedUtteranceForTesting
            let leaseActive = await arbitrator.isOutputLeaseActive
            XCTAssertEqual(finalState, .idle, "Iteration \(iteration) clobbered .idle to \(finalState)")
            XCTAssertFalse(retainedUtterance)
            XCTAssertFalse(leaseActive)
        }
    }

    func testRouteRecoveryDuringResumingNotifiesUtteranceObserverSpeaking() async throws {
        let lifecycleStates = LockedSynthesisArray<SpeechUtteranceLifecycleState>()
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
            maximumRouteRecoveryAttempts: 3,
            transitionTimeoutNanoseconds: 5_000_000_000
        )

        let utteranceID = UUID()
        await coordinator.registerUtteranceObserver(for: utteranceID) { state in
            lifecycleStates.append(state)
        }

        let text = "Hello world from DevType speech"
        let gen1 = try await coordinator.speak(text, utteranceID: utteranceID)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 5), generation: gen1)

        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1)
        XCTAssertEqual(lifecycleStates.values, [.speaking, .paused])

        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)
        let stateAfterResume = await coordinator.currentState
        guard case .resuming = stateAfterResume else {
            return XCTFail("Expected .resuming, got \(stateAfterResume)")
        }

        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth))
        let recoveryDeadline = Date().addingTimeInterval(10)
        while backend.spokenCalls.count < 2 && Date() < recoveryDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(backend.routeResetCount, 1)
        XCTAssertEqual(backend.spokenCalls.count, 2)
        XCTAssertEqual(backend.spokenCalls[1].text, "world from DevType speech")
        let stateAfterRecovery = await coordinator.currentState
        guard case .speaking(let recoveredGen, _) = stateAfterRecovery else {
            return XCTFail("Expected .speaking after route recovery from .resuming, got \(stateAfterRecovery)")
        }
        XCTAssertNotEqual(recoveredGen, gen1)
        XCTAssertEqual(
            lifecycleStates.values,
            [.speaking, .paused, .speaking],
            "Recovering from .resuming into active playback must notify per-utterance observers of .speaking"
        )

        // A subsequent route recovery while already `.speaking` must not emit a duplicate `.speaking`.
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBuiltIn))
        let secondRecoveryDeadline = Date().addingTimeInterval(10)
        while backend.spokenCalls.count < 3 && Date() < secondRecoveryDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(backend.spokenCalls.count, 3)
        let stateAfterSecondRecovery = await coordinator.currentState
        guard case .speaking = stateAfterSecondRecovery else {
            return XCTFail("Expected .speaking after second route recovery, got \(stateAfterSecondRecovery)")
        }
        XCTAssertEqual(lifecycleStates.values, [.speaking, .paused, .speaking])

        await coordinator.stop()
        XCTAssertEqual(lifecycleStates.values, [.speaking, .paused, .speaking, .finished])
    }

    func testWillSpeakDuringResumingForwardsProgressToObservers() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            transitionTimeoutNanoseconds: 5_000_000_000
        )

        let lock = UnfairLock()
        var globalEvents: [(UUID, SpeechSynthesisProgress)] = []
        var perUtteranceEvents: [SpeechSynthesisProgress] = []

        let globalToken = await coordinator.addUtteranceProgressObserver { id, progress in
            lock.withLock { globalEvents.append((id, progress)) }
        }
        defer {
            Task { await coordinator.removeUtteranceProgressObserver(globalToken) }
        }

        let utteranceID = UUID()
        await coordinator.registerUtteranceProgressObserver(for: utteranceID) { progress in
            lock.withLock { perUtteranceEvents.append(progress) }
        }

        let text = "Hello DevType world"
        let gen = try await coordinator.speak(text, utteranceID: utteranceID)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 0, utf16Length: 5), generation: gen)

        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: gen)

        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)

        // Forward `.willSpeak` during `.resuming` must notify progress observers.
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 7), generation: gen)
        // Non-monotonic backward `.willSpeak` during `.resuming` must still be rejected.
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 2, utf16Length: 3), generation: gen)

        let expectedResumingProgress = SpeechSynthesisProgress(
            utf16Location: 6,
            utf16Length: 7,
            totalUTF16Length: text.utf16.count
        )
        let stateWhileResuming = await coordinator.currentState
        XCTAssertEqual(stateWhileResuming, .resuming(generation: gen, progress: expectedResumingProgress))

        let recordedPerUtterance = lock.withLock { perUtteranceEvents }
        let recordedGlobal = lock.withLock { globalEvents }
        let expectedEvents = [
            SpeechSynthesisProgress(utf16Location: 0, utf16Length: 0, totalUTF16Length: text.utf16.count),
            SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: text.utf16.count),
            expectedResumingProgress
        ]
        XCTAssertEqual(recordedPerUtterance, expectedEvents)
        XCTAssertEqual(recordedGlobal.count, expectedEvents.count)
        XCTAssertTrue(recordedGlobal.allSatisfy { $0.0 == utteranceID })
        XCTAssertEqual(recordedGlobal.map(\.1), expectedEvents)

        await coordinator.stop()
    }

    func testLateDidPauseIgnoredWhileSpeakingAndMonotonicWillSpeakEnforced() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let text = "One two three four five"
        let gen = try await coordinator.speak(text)

        await coordinator.handleDelegateEvent(
            .willSpeak(utf16Location: 8, utf16Length: 5),
            generation: gen,
            sequence: 1
        )

        // Backward willSpeak location must be rejected even with a newer sequence number.
        await coordinator.handleDelegateEvent(
            .willSpeak(utf16Location: 4, utf16Length: 3),
            generation: gen,
            sequence: 2
        )
        let stateAfterBackward = await coordinator.currentState
        XCTAssertEqual(
            stateAfterBackward,
            .speaking(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 8, utf16Length: 5, totalUTF16Length: text.utf16.count)
            )
        )

        // A late `.didPause` while `.speaking` must never revert coordinator state to `.paused`.
        await coordinator.handleDelegateEvent(.didPause, generation: gen, sequence: 3)
        let stateAfterLatePause = await coordinator.currentState
        XCTAssertEqual(stateAfterLatePause, stateAfterBackward)

        await coordinator.stop()
    }

    func testRapidPauseResumeTogglingReconcilesIntentInOrder() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            transitionTimeoutNanoseconds: 5_000_000_000
        )

        let gen = try await coordinator.speak("Rapid toggle test phrase")

        // First press: speaking -> pausing.
        let didPause = await coordinator.pause()
        XCTAssertTrue(didPause)
        XCTAssertEqual(backend.pauseCount, 1)
        XCTAssertEqual(backend.resumeCount, 0)
        let stateAfterPause = await coordinator.currentState
        guard case .pausing(let pausingGen, _) = stateAfterPause else {
            return XCTFail("Expected .pausing, got \(stateAfterPause)")
        }
        XCTAssertEqual(pausingGen, gen)

        // Second press while still pausing: queues resume without calling backend.resume() prematurely.
        let queuedResume = await coordinator.resume()
        XCTAssertTrue(queuedResume)
        XCTAssertEqual(backend.resumeCount, 0)

        // When `.didPause` arrives, coordinator commits `.paused` and immediately starts `.resuming`.
        await coordinator.handleDelegateEvent(.didPause, generation: gen, sequence: 1)
        XCTAssertEqual(backend.resumeCount, 1)
        let stateAfterDidPause = await coordinator.currentState
        guard case .resuming(let resumingGen, _) = stateAfterDidPause else {
            return XCTFail("Expected .resuming after queued resume reconciled, got \(stateAfterDidPause)")
        }
        XCTAssertEqual(resumingGen, gen)

        // Press pause again while resuming: queues pause until `.didContinue` confirms.
        let queuedPause = await coordinator.pause()
        XCTAssertTrue(queuedPause)
        XCTAssertEqual(backend.pauseCount, 1)

        // `.didContinue` commits `.speaking` and immediately invokes the queued pause.
        await coordinator.handleDelegateEvent(.didContinue, generation: gen, sequence: 2)
        XCTAssertEqual(backend.pauseCount, 2)
        let stateAfterDidContinue = await coordinator.currentState
        guard case .pausing = stateAfterDidContinue else {
            return XCTFail("Expected .pausing after queued pause reconciled, got \(stateAfterDidContinue)")
        }

        // Confirm final pause.
        await coordinator.handleDelegateEvent(.didPause, generation: gen, sequence: 3)
        let finalPaused = await coordinator.currentState
        guard case .paused = finalPaused else {
            return XCTFail("Expected .paused, got \(finalPaused)")
        }

        await coordinator.stop()
    }

    func testMissingDidPauseAndDidContinueCallbacksRecoverViaBoundedWatchdogTimeout() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            transitionTimeoutNanoseconds: 30_000_000
        )

        _ = try await coordinator.speak("Watchdog recovery phrase")

        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        let immediatePauseState = await coordinator.currentState
        guard case .pausing = immediatePauseState else {
            return XCTFail("Expected .pausing immediately after pause(), got \(immediatePauseState)")
        }

        // Without `.didPause`, the bounded watchdog must resolve `.pausing` -> `.paused`.
        let resolvedPaused = await waitForCoordinatorState(coordinator) { state in
            if case .paused = state { return true }
            return false
        }
        guard case .paused = resolvedPaused else {
            return XCTFail("Expected watchdog to resolve .paused, got \(resolvedPaused)")
        }

        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)
        let immediateResumeState = await coordinator.currentState
        guard case .resuming = immediateResumeState else {
            return XCTFail("Expected .resuming immediately after resume(), got \(immediateResumeState)")
        }

        // Without `.didContinue`, the bounded watchdog must resolve `.resuming` -> `.speaking`.
        let resolvedSpeaking = await waitForCoordinatorState(coordinator) { state in
            if case .speaking = state { return true }
            return false
        }
        guard case .speaking = resolvedSpeaking else {
            return XCTFail("Expected watchdog to resolve .speaking, got \(resolvedSpeaking)")
        }

        await coordinator.stop()
    }

    func testBackendEventHandlerDeliversEventsInFIFOOrderThroughAsyncStream() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            transitionTimeoutNanoseconds: 5_000_000_000
        )

        let text = "First second third fourth"
        let gen = try await coordinator.speak(text)

        // Emit rapid sequence of events through the backend event handler (FIFO AsyncStream).
        backend.emit(.willSpeak(utf16Location: 0, utf16Length: 5), generation: gen)
        backend.emit(.willSpeak(utf16Location: 6, utf16Length: 6), generation: gen)
        backend.emit(.willSpeak(utf16Location: 13, utf16Length: 5), generation: gen)
        // Out-of-order lower sequence must be rejected by the coordinator.
        backend.emit(.willSpeak(utf16Location: 19, utf16Length: 6), generation: gen, sequence: 2)

        let settled = await waitForCoordinatorState(coordinator) { state in
            if case .speaking(_, let progress) = state {
                return progress.utf16Location == 13
            }
            return false
        }
        XCTAssertEqual(
            settled,
            .speaking(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 13, utf16Length: 5, totalUTF16Length: text.utf16.count)
            )
        )

        await coordinator.stop()
    }

    func testCoordinatorForwardsUTF16ProgressRangesToObserversAndCleansUpOnFinish() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let lock = UnfairLock()
        var globalEvents: [(UUID, SpeechSynthesisProgress)] = []
        var perUtteranceEvents: [SpeechSynthesisProgress] = []

        let globalToken = await coordinator.addUtteranceProgressObserver { id, progress in
            lock.withLock { globalEvents.append((id, progress)) }
        }
        defer {
            Task { await coordinator.removeUtteranceProgressObserver(globalToken) }
        }

        let utteranceID = UUID()
        await coordinator.registerUtteranceProgressObserver(for: utteranceID) { progress in
            lock.withLock { perUtteranceEvents.append(progress) }
        }

        let gen = try await coordinator.speak("Hello DevType world", utteranceID: utteranceID)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 0, utf16Length: 5), generation: gen)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 7), generation: gen)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 14, utf16Length: 5), generation: gen)
        await coordinator.handleDelegateEvent(.didFinish, generation: gen)

        // Stale event after completion must be ignored.
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 0, utf16Length: 5), generation: gen)

        let recordedPerUtterance = lock.withLock { perUtteranceEvents }
        let recordedGlobal = lock.withLock { globalEvents }

        XCTAssertEqual(
            recordedPerUtterance,
            [
                SpeechSynthesisProgress(utf16Location: 0, utf16Length: 0, totalUTF16Length: 19),
                SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: 19),
                SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: 19),
                SpeechSynthesisProgress(utf16Location: 14, utf16Length: 5, totalUTF16Length: 19)
            ]
        )
        XCTAssertEqual(recordedGlobal.count, 4)
        XCTAssertTrue(recordedGlobal.allSatisfy { $0.0 == utteranceID })
    }

    func testAVSpeechOutputServiceRapidRestartsKeepLatestUtteranceActiveAndStoppable() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let service = AVSpeechOutputService(
            coordinator: coordinator,
            availableVoicesProvider: { backend.availableVoices() }
        )

        let lock = UnfairLock()
        var speakingStates: [Bool] = []
        service.onSpeakingStateChanged = { isSpeaking in
            lock.withLock { speakingStates.append(isSpeaking) }
        }

        let phrases = (1...8).map { "Rapid preview utterance \($0)" }
        for phrase in phrases {
            XCTAssertTrue(service.speak(phrase, configuration: .defaults))
        }

        let expectedFinal = phrases.last ?? ""
        let startDeadline = Date().addingTimeInterval(10)
        while backend.spokenCalls.last?.text != expectedFinal && Date() < startDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Allow any cancelled or delayed earlier tasks to drain and confirm they cannot preempt the final utterance.
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(backend.spokenCalls.last?.text, expectedFinal)
        XCTAssertTrue(service.isSpeaking, "Latest rapid restart must remain active and stoppable")
        let activeState = await coordinator.currentState
        XCTAssertTrue(activeState.isActive)
        let observedBeforeStop = lock.withLock { speakingStates }
        XCTAssertFalse(
            observedBeforeStop.contains(false),
            "Superseding prior handles must not emit a spurious false speaking callback"
        )

        service.stop()
        XCTAssertFalse(service.isSpeaking)
        let settledState = await waitForCoordinatorState(coordinator) { $0 == .idle }
        XCTAssertEqual(settledState, .idle)
        XCTAssertGreaterThanOrEqual(backend.stopCount, 1)
    }

    /// Deterministic form of the rapid-restart race: a superseded start Task that was already
    /// cancelled reaches the coordinator after a newer utterance became active. It must not take
    /// over (preempt the newer utterance, stop the backend, or return the coordinator to idle).
    func testCoordinatorIgnoresCancelledCallerReachingItAfterNewerUtteranceStarted() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let lock = UnfairLock()
        var currentUtteranceStates: [SpeechUtteranceLifecycleState] = []
        let currentID = UUID()
        await coordinator.registerUtteranceObserver(for: currentID) { state in
            lock.withLock { currentUtteranceStates.append(state) }
        }
        _ = try await coordinator.speak("Current utterance", utteranceID: currentID)
        XCTAssertEqual(backend.spokenCalls.map(\.text), ["Current utterance"])

        // The caller is cancelled before it ever reaches the coordinator; no sleeps or timing.
        let staleStart = Task { () -> SessionGeneration in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await coordinator.speak("Stale utterance", utteranceID: UUID())
        }
        let staleResult = await staleStart.result
        XCTAssertThrowsError(try staleResult.get()) { error in
            XCTAssertTrue(error is CancellationError, "A cancelled caller must fail with CancellationError, got \(error)")
        }

        XCTAssertEqual(backend.spokenCalls.map(\.text), ["Current utterance"])
        XCTAssertEqual(backend.stopCount, 0, "A cancelled caller must not stop the active utterance")
        let state = await coordinator.currentState
        XCTAssertTrue(state.isActive, "A cancelled caller must not return the coordinator to idle")
        let observed = lock.withLock { currentUtteranceStates }
        XCTAssertFalse(
            observed.contains(where: { $0 == .preempted || $0 == .finished }),
            "The current utterance must not be preempted or finished by a cancelled caller: \(observed)"
        )
        let stopped = await coordinator.stop(utteranceID: currentID)
        XCTAssertTrue(stopped, "The current utterance must still own the coordinator")
    }

    /// Pre-cancelled calls across all four public `speak(...)` overloads must exit immediately with
    /// `CancellationError`, remove their registered per-utterance lifecycle and progress observers,
    /// and emit no admission logs or terminal diagnostics even when admission would otherwise fail.
    func testPreCancelledSpeakOverloadsExitWithoutAdmissionDiagnosticsOrObserverLeaks() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let recorder = makeIsolatedRecorder()
        let priorTracing = recorder.isEnabled
        recorder.isEnabled = true
        defer { recorder.isEnabled = priorTracing }

        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let terminalDiagnostics = LockedSynthesisArray<VoiceTerminalDiagnostic>()
        await coordinator.setOnTerminalDiagnostic { diagnostic in
            terminalDiagnostics.append(diagnostic)
        }

        let lifecycleEvents = LockedSynthesisArray<SpeechUtteranceLifecycleState>()
        let progressEvents = LockedSynthesisArray<SpeechSynthesisProgress>()

        let secretID = UUID()
        let snippetID = UUID()
        let selectionID = UUID()
        let textID = UUID()
        for id in [secretID, snippetID, selectionID, textID] {
            await coordinator.registerUtteranceObserver(for: id) { state in
                lifecycleEvents.append(state)
            }
            await coordinator.registerUtteranceProgressObserver(for: id) { progress in
                progressEvents.append(progress)
            }
        }

        let initialObserverCount = await coordinator.registeredUtteranceObserverCountForTesting
        let initialProgressObserverCount = await coordinator.registeredUtteranceProgressObserverCountForTesting
        XCTAssertEqual(initialObserverCount, 4)
        XCTAssertEqual(initialProgressObserverCount, 4)

        let cancelledSecret = Task { () -> SessionGeneration in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await coordinator.speak(secret: SecretModel(title: "AWS Key"), utteranceID: secretID)
        }
        let secretResult = await cancelledSecret.result
        XCTAssertThrowsError(try secretResult.get()) { error in
            XCTAssertTrue(error is CancellationError, "Pre-cancelled speak(secret:) must throw CancellationError, got \(error)")
        }

        let cancelledSnippet = Task { () -> SessionGeneration in
            withUnsafeCurrentTask { $0?.cancel() }
            let secretSnippet = SnippetModel(
                title: "Production Token",
                triggerKeyword: ";tok",
                replacementText: "sk-live-secret-value",
                isSecret: true
            )
            return try await coordinator.speak(snippet: secretSnippet, utteranceID: snippetID)
        }
        let snippetResult = await cancelledSnippet.result
        XCTAssertThrowsError(try snippetResult.get()) { error in
            XCTAssertTrue(error is CancellationError, "Pre-cancelled speak(snippet:) must throw CancellationError, got \(error)")
        }

        let cancelledSelection = Task { () -> SessionGeneration in
            withUnsafeCurrentTask { $0?.cancel() }
            let concealed = SelectionReader.Result(
                text: "hunter2",
                bundleID: "com.example.vault",
                isWeakAX: true,
                source: .clipboard,
                via: .clipboardCopy,
                clipboardPrivacyMarkers: [.concealed, .transient]
            )
            return try await coordinator.speak(selection: concealed, utteranceID: selectionID)
        }
        let selectionResult = await cancelledSelection.result
        XCTAssertThrowsError(try selectionResult.get()) { error in
            XCTAssertTrue(error is CancellationError, "Pre-cancelled speak(selection:) must throw CancellationError, got \(error)")
        }

        let cancelledText = Task { () -> SessionGeneration in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await coordinator.speak("Sensitive field text", utteranceID: textID)
        }
        let textResult = await cancelledText.result
        XCTAssertThrowsError(try textResult.get()) { error in
            XCTAssertTrue(error is CancellationError, "Pre-cancelled speak(_:) must throw CancellationError, got \(error)")
        }

        let remainingObservers = await coordinator.registeredUtteranceObserverCountForTesting
        let remainingProgressObservers = await coordinator.registeredUtteranceProgressObserverCountForTesting
        XCTAssertEqual(remainingObservers, 0, "Pre-cancelled speak calls must remove per-utterance lifecycle observers")
        XCTAssertEqual(remainingProgressObservers, 0, "Pre-cancelled speak calls must remove per-utterance progress observers")
        XCTAssertTrue(lifecycleEvents.values.isEmpty, "Pre-cancelled speak calls must not notify lifecycle observers")
        XCTAssertTrue(progressEvents.values.isEmpty, "Pre-cancelled speak calls must not notify progress observers")
        XCTAssertTrue(backend.spokenCalls.isEmpty, "Pre-cancelled speak calls must not invoke the backend")
        XCTAssertTrue(recorder.recentTerminalDiagnostics().isEmpty, "Pre-cancelled speak calls must not record terminal diagnostics")
        XCTAssertTrue(terminalDiagnostics.values.isEmpty, "Pre-cancelled speak calls must not fire onTerminalDiagnostic")
        let trace = recorder.read() ?? ""
        XCTAssertFalse(trace.contains("synthesis.admission"), "Pre-cancelled speak calls must not log admission events")
    }

    /// Pre-cancelled `speak(...)` calls while another utterance is active must remove observers for
    /// distinct cancelled IDs without disturbing active playback, and must not strip live observers
    /// if a cancelled call reuses the active utterance's ID.
    func testPreCancelledSpeakCleansOnlyInactiveObserversAndPreservesActivePlayback() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let recorder = makeIsolatedRecorder()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let terminalDiagnostics = LockedSynthesisArray<VoiceTerminalDiagnostic>()
        await coordinator.setOnTerminalDiagnostic { diagnostic in
            terminalDiagnostics.append(diagnostic)
        }

        let activeLifecycle = LockedSynthesisArray<SpeechUtteranceLifecycleState>()
        let activeProgress = LockedSynthesisArray<SpeechSynthesisProgress>()
        let currentID = UUID()
        await coordinator.registerUtteranceObserver(for: currentID) { state in
            activeLifecycle.append(state)
        }
        await coordinator.registerUtteranceProgressObserver(for: currentID) { progress in
            activeProgress.append(progress)
        }

        _ = try await coordinator.speak("Current utterance", utteranceID: currentID)
        XCTAssertEqual(backend.spokenCalls.map(\.text), ["Current utterance"])

        let staleID = UUID()
        let staleLifecycle = LockedSynthesisArray<SpeechUtteranceLifecycleState>()
        let staleProgress = LockedSynthesisArray<SpeechSynthesisProgress>()
        await coordinator.registerUtteranceObserver(for: staleID) { state in
            staleLifecycle.append(state)
        }
        await coordinator.registerUtteranceProgressObserver(for: staleID) { progress in
            staleProgress.append(progress)
        }

        let observerCountBeforeCancelled = await coordinator.registeredUtteranceObserverCountForTesting
        let progressCountBeforeCancelled = await coordinator.registeredUtteranceProgressObserverCountForTesting
        XCTAssertEqual(observerCountBeforeCancelled, 2)
        XCTAssertEqual(progressCountBeforeCancelled, 2)

        let distinctCancelled = Task { () -> SessionGeneration in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await coordinator.speak("Stale utterance", utteranceID: staleID)
        }
        let distinctResult = await distinctCancelled.result
        XCTAssertThrowsError(try distinctResult.get()) { error in
            XCTAssertTrue(error is CancellationError)
        }

        let observerCountAfterDistinct = await coordinator.registeredUtteranceObserverCountForTesting
        let progressCountAfterDistinct = await coordinator.registeredUtteranceProgressObserverCountForTesting
        XCTAssertEqual(observerCountAfterDistinct, 1, "Cancelled distinct utterance must remove only its own lifecycle observer")
        XCTAssertEqual(progressCountAfterDistinct, 1, "Cancelled distinct utterance must remove only its own progress observer")
        XCTAssertTrue(staleLifecycle.values.isEmpty)
        XCTAssertTrue(staleProgress.values.isEmpty)

        // A cancelled call reusing the active utterance ID must not strip the active utterance's observers.
        let reusedIDCancelled = Task { () -> SessionGeneration in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await coordinator.speak(secret: SecretModel(title: "Reused ID Secret"), utteranceID: currentID)
        }
        let reusedResult = await reusedIDCancelled.result
        XCTAssertThrowsError(try reusedResult.get()) { error in
            XCTAssertTrue(error is CancellationError)
        }

        let observerCountAfterReused = await coordinator.registeredUtteranceObserverCountForTesting
        let progressCountAfterReused = await coordinator.registeredUtteranceProgressObserverCountForTesting
        XCTAssertEqual(observerCountAfterReused, 1, "Cancelled call reusing active ID must not strip active lifecycle observer")
        XCTAssertEqual(progressCountAfterReused, 1, "Cancelled call reusing active ID must not strip active progress observer")

        XCTAssertEqual(backend.spokenCalls.map(\.text), ["Current utterance"])
        XCTAssertEqual(backend.stopCount, 0)
        let state = await coordinator.currentState
        XCTAssertTrue(state.isActive)
        XCTAssertTrue(recorder.recentTerminalDiagnostics().isEmpty)
        XCTAssertTrue(terminalDiagnostics.values.isEmpty)

        let stopped = await coordinator.stop(utteranceID: currentID)
        XCTAssertTrue(stopped, "The active utterance must still own the coordinator")
        XCTAssertTrue(activeLifecycle.values.contains(.finished), "Active lifecycle observer must remain intact until stopped")
        let finalObserverCount = await coordinator.registeredUtteranceObserverCountForTesting
        let finalProgressCount = await coordinator.registeredUtteranceProgressObserverCountForTesting
        XCTAssertEqual(finalObserverCount, 0)
        XCTAssertEqual(finalProgressCount, 0)
    }

    func testAVSpeechOutputServiceStopImmediatelyAfterRapidRestartsSilencesCoordinator() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let service = AVSpeechOutputService(
            coordinator: coordinator,
            availableVoicesProvider: { backend.availableVoices() }
        )

        for index in 1...6 {
            XCTAssertTrue(service.speak("Burst utterance \(index)", configuration: .defaults))
        }
        service.stop()

        XCTAssertFalse(service.isSpeaking)
        try await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertFalse(service.isSpeaking)
        let finalState = await waitForCoordinatorState(coordinator) { $0 == .idle }
        XCTAssertEqual(finalState, .idle)
    }

    func testRapidDisconnectToFallbackDuringActiveSpeechRecoversInsteadOfAborting() async throws {
        let builtIn = AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        let bluetooth = AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBluetooth)
        let nilRoute = AudioDeviceRoute(deviceID: nil, transportType: nil)

        let recorder = makeIsolatedRecorder()
        let inspector = SynthesisMockOutputDeviceInspector(route: bluetooth)
        let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 300_000_000,
            maximumRouteRecoveryAttempts: 3
        )

        let playbackFailures = LockedSynthesisArray<SpeechSynthesisFailure>()
        let terminalDiagnostics = LockedSynthesisArray<VoiceTerminalDiagnostic>()
        await coordinator.setOnPlaybackFailure { playbackFailures.append($0) }
        await coordinator.setOnTerminalDiagnostic { terminalDiagnostics.append($0) }

        let text = "Hello world from DevType speech"
        let gen1 = try await coordinator.speak(text)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 5), generation: gen1)

        // Rapid disconnect-to-fallback burst during active speech must recover instead of aborting.
        inspector.emitRouteChange(nilRoute)
        inspector.emitRouteChange(builtIn)

        let deadline = Date().addingTimeInterval(10)
        while backend.spokenCalls.count < 2 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertTrue(playbackFailures.values.isEmpty, "Rapid disconnect-to-fallback must not abort speech")
        XCTAssertTrue(terminalDiagnostics.values.isEmpty)
        XCTAssertEqual(backend.routeResetCount, 1)
        XCTAssertEqual(backend.spokenCalls.count, 2)
        XCTAssertEqual(backend.spokenCalls[1].text, "world from DevType speech")
        let stateAfterBurst = await coordinator.currentState
        let leaseAfterBurst = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(stateAfterBurst.isActive)
        XCTAssertTrue(leaseAfterBurst)

        // Even if a stale nil-device route is delivered while a live fallback device already exists,
        // performRouteRecovery() must query the live route and recover rather than abort.
        inspector.emitRouteChange(nilRoute, liveRoute: builtIn)

        let staleDeadline = Date().addingTimeInterval(10)
        while backend.spokenCalls.count < 3 && Date() < staleDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertTrue(playbackFailures.values.isEmpty, "Stale nil route with live fallback must not abort speech")
        XCTAssertTrue(terminalDiagnostics.values.isEmpty)
        XCTAssertEqual(backend.routeResetCount, 2)
        XCTAssertEqual(backend.spokenCalls.count, 3)

        await coordinator.stop()
    }

    func testRapidDisconnectToFallbackWhileIdlePreservesBackendResetBeforeNextSpeak() async throws {
        let builtIn = AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        let bluetooth = AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBluetooth)
        let nilRoute = AudioDeviceRoute(deviceID: nil, transportType: nil)

        let recorder = makeIsolatedRecorder()
        let inspector = SynthesisMockOutputDeviceInspector(route: bluetooth)
        let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 300_000_000,
            maximumRouteRecoveryAttempts: 3
        )

        let gen1 = try await coordinator.speak("First utterance")
        await coordinator.handleDelegateEvent(.didFinish, generation: gen1)
        XCTAssertEqual(backend.operations, ["speak"])

        // Rapid disconnect-to-fallback burst while idle followed by an out-of-order stale nil event
        // must keep needsBackendResetBeforeNextSpeak set while a live fallback device exists.
        inspector.emitRouteChange(nilRoute)
        inspector.emitRouteChange(builtIn)
        inspector.emitRouteChange(nilRoute, liveRoute: builtIn)

        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(backend.routeResetCount, 0, "Idle reset must still be debouncing")

        let gen2 = try await coordinator.speak("Speak immediately on fallback")
        XCTAssertEqual(backend.routeResetCount, 1)
        XCTAssertEqual(backend.operations, ["speak", "resetForRouteChange", "speak"])

        await coordinator.handleDelegateEvent(.didFinish, generation: gen2)
        let finalState = await coordinator.currentState
        XCTAssertEqual(finalState, .idle)
    }

    func testTerminalDelegateEventsInterleavedWithReplacementSpeakPreserveLeaseAndPreemption() async throws {
        let builtIn = AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        let bluetooth = AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBluetooth)
        let terminalEvents: [SpeechSynthesisDelegateEvent] = [
            .didFinish,
            .didCancel,
            .didFail(.synthesizerUnavailable)
        ]

        for event in terminalEvents {
            for afterRouteRecovery in [false, true] {
                let recorder = makeIsolatedRecorder()
                let inspector = SynthesisMockOutputDeviceInspector(route: bluetooth)
                let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
                let outputCoordinator = SpeechOutputCoordinator(audioArbitrator: arbitrator)
                let backend = FakeSpeechSynthesizerBackend()
                let coordinator = SpeechSynthesisCoordinator(
                    backend: backend,
                    admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
                    audioArbitrator: arbitrator,
                    outputCoordinator: outputCoordinator,
                    diagnosticsRecorder: recorder,
                    isEnabledProvider: { true },
                    preferredLanguageProvider: { "en-US" },
                    routeRecoveryDebounceNanoseconds: 0,
                    maximumRouteRecoveryAttempts: 3
                )

                // 1. Deterministic mid-suspension check: a newer claim and lease exist on
                //    outputCoordinator while coordinator still holds the prior session generation.
                let gen1 = try await coordinator.speak("First utterance for cleanup test")
                var activeGen = gen1
                if afterRouteRecovery {
                    await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 9), generation: gen1)
                    inspector.emitRouteChange(builtIn)
                    let deadline = Date().addingTimeInterval(10)
                    while backend.spokenCalls.count < 2 && Date() < deadline {
                        try await Task.sleep(nanoseconds: 10_000_000)
                    }
                    activeGen = await coordinator.currentGeneration
                    XCTAssertGreaterThan(activeGen, gen1)
                }

                let newerClaim = await outputCoordinator.claimGeneration(for: coordinator)
                if let previousLease = newerClaim.previousLease {
                    await outputCoordinator.releaseOutputLease(previousLease)
                }
                let newerLease = try await outputCoordinator.acquireOutputLease(
                    for: newerClaim.generation,
                    engine: coordinator
                )

                await coordinator.handleDelegateEvent(event, generation: activeGen)

                let generationAfterEvent = await outputCoordinator.currentGeneration
                let hasLeaseAfterEvent = await outputCoordinator.hasActiveLease(for: coordinator)
                let arbitratorLeaseAfterEvent = await arbitrator.isOutputLeaseActive
                let activeLeaseGenAfterEvent = await outputCoordinator.activeLeaseGeneration
                XCTAssertEqual(generationAfterEvent, newerClaim.generation)
                XCTAssertTrue(hasLeaseAfterEvent)
                XCTAssertTrue(arbitratorLeaseAfterEvent)
                XCTAssertEqual(activeLeaseGenAfterEvent, newerLease.generation)

                await outputCoordinator.preemptForDictation()
                let leaseAfterCleanupPreempt = await arbitrator.isOutputLeaseActive
                XCTAssertFalse(leaseAfterCleanupPreempt)

                // 2. Concurrent replacement speak(...) interleaved with the terminal delegate event.
                let initialGen = try await coordinator.speak("Initial utterance before replacement")
                var targetGen = initialGen
                if afterRouteRecovery {
                    let countBeforeRecovery = backend.spokenCalls.count
                    await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 8, utf16Length: 9), generation: initialGen)
                    inspector.emitRouteChange(bluetooth)
                    let deadline = Date().addingTimeInterval(10)
                    while backend.spokenCalls.count <= countBeforeRecovery && Date() < deadline {
                        try await Task.sleep(nanoseconds: 10_000_000)
                    }
                    targetGen = await coordinator.currentGeneration
                    XCTAssertGreaterThan(targetGen, initialGen)
                }

                let replacementTask = Task {
                    try await coordinator.speak("Replacement utterance")
                }
                let eventTask = Task {
                    await coordinator.handleDelegateEvent(event, generation: targetGen)
                }

                let replacementGen = try await replacementTask.value
                await eventTask.value

                XCTAssertGreaterThan(replacementGen, targetGen)
                XCTAssertEqual(backend.spokenCalls.last?.text, "Replacement utterance")
                let stateAfterReplacement = await coordinator.currentState
                let hasLeaseAfterReplacement = await outputCoordinator.hasActiveLease(for: coordinator)
                let arbitratorLeaseAfterReplacement = await arbitrator.isOutputLeaseActive
                let activeLeaseGenAfterReplacement = await outputCoordinator.activeLeaseGeneration
                XCTAssertTrue(stateAfterReplacement.isActive)
                XCTAssertEqual(stateAfterReplacement.generation, replacementGen)
                XCTAssertTrue(hasLeaseAfterReplacement)
                XCTAssertTrue(arbitratorLeaseAfterReplacement)
                XCTAssertEqual(activeLeaseGenAfterReplacement, replacementGen)

                let stopsBeforePreempt = backend.stopCount
                await outputCoordinator.preemptForDictation()
                let stateAfterPreempt = await coordinator.currentState
                let leaseAfterPreempt = await arbitrator.isOutputLeaseActive
                XCTAssertEqual(stateAfterPreempt, .idle)
                XCTAssertFalse(leaseAfterPreempt)
                XCTAssertGreaterThan(backend.stopCount, stopsBeforePreempt)
            }
        }
    }

    func testEmptySliceCompletionInterleavedWithReplacementSpeakPreservesLeaseAndPreemption() async throws {
        let builtIn = AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        let bluetooth = AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBluetooth)

        // Part A: resume() empty-slice completion after deferred paused route recovery (advanceGeneration).
        do {
            let recorder = makeIsolatedRecorder()
            let inspector = SynthesisMockOutputDeviceInspector(route: bluetooth)
            let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
            let outputCoordinator = SpeechOutputCoordinator(audioArbitrator: arbitrator)
            let backend = FakeSpeechSynthesizerBackend()
            let coordinator = SpeechSynthesisCoordinator(
                backend: backend,
                admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
                audioArbitrator: arbitrator,
                outputCoordinator: outputCoordinator,
                diagnosticsRecorder: recorder,
                isEnabledProvider: { true },
                preferredLanguageProvider: { "en-US" },
                routeRecoveryDebounceNanoseconds: 0,
                maximumRouteRecoveryAttempts: 3
            )

            let gen1 = try await coordinator.speak("Hello")
            await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 5, utf16Length: 0), generation: gen1)
            let paused = await coordinator.pause()
            XCTAssertTrue(paused)
            await coordinator.handleDelegateEvent(.didPause, generation: gen1)

            inspector.emitRouteChange(builtIn)
            let deferredState = await waitForCoordinatorState(coordinator) { state in
                if case .paused(let gen, _) = state {
                    return gen > gen1
                }
                return false
            }
            XCTAssertGreaterThan(deferredState.generation ?? gen1, gen1)

            let newerClaim = await outputCoordinator.claimGeneration(for: coordinator)
            if let previousLease = newerClaim.previousLease {
                await outputCoordinator.releaseOutputLease(previousLease)
            }
            let newerLease = try await outputCoordinator.acquireOutputLease(
                for: newerClaim.generation,
                engine: coordinator
            )

            let resumed = await coordinator.resume()
            XCTAssertFalse(resumed)

            let generationAfterResume = await outputCoordinator.currentGeneration
            let hasLeaseAfterResume = await outputCoordinator.hasActiveLease(for: coordinator)
            let arbitratorLeaseAfterResume = await arbitrator.isOutputLeaseActive
            let activeLeaseGenAfterResume = await outputCoordinator.activeLeaseGeneration
            XCTAssertEqual(generationAfterResume, newerClaim.generation)
            XCTAssertTrue(hasLeaseAfterResume)
            XCTAssertTrue(arbitratorLeaseAfterResume)
            XCTAssertEqual(activeLeaseGenAfterResume, newerLease.generation)

            await outputCoordinator.preemptForDictation()

            // Concurrent replacement speak(...) interleaved with resume() empty-slice completion.
            let gen2 = try await coordinator.speak("Hello")
            await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 5, utf16Length: 0), generation: gen2)
            let pausedAgain = await coordinator.pause()
            XCTAssertTrue(pausedAgain)
            await coordinator.handleDelegateEvent(.didPause, generation: gen2)

            inspector.emitRouteChange(bluetooth)
            _ = await waitForCoordinatorState(coordinator) { state in
                if case .paused(let gen, _) = state {
                    return gen > gen2
                }
                return false
            }

            let replacementTask = Task {
                try await coordinator.speak("Replacement after resume empty slice")
            }
            let resumeTask = Task {
                await coordinator.resume()
            }

            let replacementGen = try await replacementTask.value
            _ = await resumeTask.value

            XCTAssertEqual(backend.spokenCalls.last?.text, "Replacement after resume empty slice")
            let stateAfterReplacement = await coordinator.currentState
            let hasLeaseAfterReplacement = await outputCoordinator.hasActiveLease(for: coordinator)
            let arbitratorLeaseAfterReplacement = await arbitrator.isOutputLeaseActive
            let activeLeaseGenAfterReplacement = await outputCoordinator.activeLeaseGeneration
            XCTAssertTrue(stateAfterReplacement.isActive)
            XCTAssertTrue(hasLeaseAfterReplacement)
            XCTAssertTrue(arbitratorLeaseAfterReplacement)
            XCTAssertEqual(activeLeaseGenAfterReplacement, replacementGen)

            await outputCoordinator.preemptForDictation()
            let finalState = await coordinator.currentState
            let finalLeaseActive = await arbitrator.isOutputLeaseActive
            XCTAssertEqual(finalState, .idle)
            XCTAssertFalse(finalLeaseActive)
        }

        // Part B: performRouteRecovery() empty-slice completion.
        do {
            let recorder = makeIsolatedRecorder()
            let inspector = SynthesisMockOutputDeviceInspector(route: bluetooth)
            let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
            let outputCoordinator = SpeechOutputCoordinator(audioArbitrator: arbitrator)
            let backend = FakeSpeechSynthesizerBackend()
            let coordinator = SpeechSynthesisCoordinator(
                backend: backend,
                admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
                audioArbitrator: arbitrator,
                outputCoordinator: outputCoordinator,
                diagnosticsRecorder: recorder,
                isEnabledProvider: { true },
                preferredLanguageProvider: { "en-US" },
                routeRecoveryDebounceNanoseconds: 0,
                maximumRouteRecoveryAttempts: 3
            )

            let gen1 = try await coordinator.speak("Hello")
            await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 5, utf16Length: 0), generation: gen1)

            let newerClaim = await outputCoordinator.claimGeneration(for: coordinator)
            if let previousLease = newerClaim.previousLease {
                await outputCoordinator.releaseOutputLease(previousLease)
            }
            let newerLease = try await outputCoordinator.acquireOutputLease(
                for: newerClaim.generation,
                engine: coordinator
            )

            inspector.emitRouteChange(builtIn)
            let idleState = await waitForCoordinatorState(coordinator) { $0 == .idle }
            XCTAssertEqual(idleState, .idle)

            let generationAfterEmptySlice = await outputCoordinator.currentGeneration
            let hasLeaseAfterEmptySlice = await outputCoordinator.hasActiveLease(for: coordinator)
            let arbitratorLeaseAfterEmptySlice = await arbitrator.isOutputLeaseActive
            let activeLeaseGenAfterEmptySlice = await outputCoordinator.activeLeaseGeneration
            XCTAssertEqual(generationAfterEmptySlice, newerClaim.generation)
            XCTAssertTrue(hasLeaseAfterEmptySlice)
            XCTAssertTrue(arbitratorLeaseAfterEmptySlice)
            XCTAssertEqual(activeLeaseGenAfterEmptySlice, newerLease.generation)

            await outputCoordinator.preemptForDictation()

            // Concurrent replacement speak(...) interleaved with performRouteRecovery() empty-slice completion.
            let gen2 = try await coordinator.speak("Hello")
            await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 5, utf16Length: 0), generation: gen2)

            inspector.emitRouteChange(bluetooth)
            let replacementGen = try await coordinator.speak("Replacement after route empty slice")

            XCTAssertEqual(backend.spokenCalls.last?.text, "Replacement after route empty slice")
            let stateAfterReplacement = await coordinator.currentState
            let hasLeaseAfterReplacement = await outputCoordinator.hasActiveLease(for: coordinator)
            let arbitratorLeaseAfterReplacement = await arbitrator.isOutputLeaseActive
            let activeLeaseGenAfterReplacement = await outputCoordinator.activeLeaseGeneration
            XCTAssertTrue(stateAfterReplacement.isActive)
            XCTAssertTrue(hasLeaseAfterReplacement)
            XCTAssertTrue(arbitratorLeaseAfterReplacement)
            XCTAssertEqual(activeLeaseGenAfterReplacement, replacementGen)

            await outputCoordinator.preemptForDictation()
            let finalState = await coordinator.currentState
            let finalLeaseActive = await arbitrator.isOutputLeaseActive
            XCTAssertEqual(finalState, .idle)
            XCTAssertFalse(finalLeaseActive)
        }
    }

    func testAbortForRouteFailureAfterRouteRecoveryInterleavedWithReplacementSpeakPreservesLease() async throws {
        let builtIn = AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        let bluetooth = AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBluetooth)

        let recorder = makeIsolatedRecorder()
        let inspector = SynthesisMockOutputDeviceInspector(route: bluetooth)
        let arbitrator = makeArbitrator(inspector: inspector, recorder: recorder)
        let outputCoordinator = SpeechOutputCoordinator(audioArbitrator: arbitrator)
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            outputCoordinator: outputCoordinator,
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 0,
            maximumRouteRecoveryAttempts: 1
        )

        // 1. Perform one route recovery (advancing generation via advanceGeneration(for:)),
        //    then verify abortForRouteFailure(.routeRecoveryExhausted) preserves a newer claim.
        let gen1 = try await coordinator.speak("Hello world from DevType speech")
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 5), generation: gen1)
        inspector.emitRouteChange(builtIn)

        let recoveryDeadline = Date().addingTimeInterval(10)
        while backend.spokenCalls.count < 2 && Date() < recoveryDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let recoveredGen = await coordinator.currentGeneration
        XCTAssertGreaterThan(recoveredGen, gen1)

        let newerClaim = await outputCoordinator.claimGeneration(for: coordinator)
        if let previousLease = newerClaim.previousLease {
            await outputCoordinator.releaseOutputLease(previousLease)
        }
        let newerLease = try await outputCoordinator.acquireOutputLease(
            for: newerClaim.generation,
            engine: coordinator
        )

        // Second route change exhausts maximumRouteRecoveryAttempts (1) and calls abortForRouteFailure.
        inspector.emitRouteChange(bluetooth)
        let abortedState = await waitForCoordinatorState(coordinator) { $0 == .idle }
        XCTAssertEqual(abortedState, .idle)

        let generationAfterAbort = await outputCoordinator.currentGeneration
        let hasLeaseAfterAbort = await outputCoordinator.hasActiveLease(for: coordinator)
        let arbitratorLeaseAfterAbort = await arbitrator.isOutputLeaseActive
        let activeLeaseGenAfterAbort = await outputCoordinator.activeLeaseGeneration
        XCTAssertEqual(generationAfterAbort, newerClaim.generation)
        XCTAssertTrue(hasLeaseAfterAbort)
        XCTAssertTrue(arbitratorLeaseAfterAbort)
        XCTAssertEqual(activeLeaseGenAfterAbort, newerLease.generation)

        await outputCoordinator.preemptForDictation()

        // 2. Concurrent replacement speak(...) interleaved with abortForRouteFailure after route recovery.
        let gen2 = try await coordinator.speak("Hello world from DevType speech")
        let callsAfterGen2 = backend.spokenCalls.count
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 5), generation: gen2)
        inspector.emitRouteChange(builtIn)

        let secondRecoveryDeadline = Date().addingTimeInterval(10)
        while backend.spokenCalls.count <= callsAfterGen2 && Date() < secondRecoveryDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        inspector.emitRouteChange(bluetooth)
        let replacementGen = try await coordinator.speak("Replacement after route failure")

        XCTAssertEqual(backend.spokenCalls.last?.text, "Replacement after route failure")
        let stateAfterReplacement = await coordinator.currentState
        let hasLeaseAfterReplacement = await outputCoordinator.hasActiveLease(for: coordinator)
        let arbitratorLeaseAfterReplacement = await arbitrator.isOutputLeaseActive
        let activeLeaseGenAfterReplacement = await outputCoordinator.activeLeaseGeneration
        XCTAssertTrue(stateAfterReplacement.isActive)
        XCTAssertTrue(hasLeaseAfterReplacement)
        XCTAssertTrue(arbitratorLeaseAfterReplacement)
        XCTAssertEqual(activeLeaseGenAfterReplacement, replacementGen)

        let stopsBeforePreempt = backend.stopCount
        await outputCoordinator.preemptForDictation()
        let finalState = await coordinator.currentState
        let finalLeaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertEqual(finalState, .idle)
        XCTAssertFalse(finalLeaseActive)
        XCTAssertGreaterThan(backend.stopCount, stopsBeforePreempt)
    }
}
