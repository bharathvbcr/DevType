import XCTest
@preconcurrency import AVFAudio
@testable import ExpanderEngine

// MARK: - Test Doubles

private final class MockPlaybackBackend: AudioPlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _outputFormat: AVAudioFormat
    private var _isRunning = false
    private var _outputVolume: Float = 1.0
    private var _onConfigChange: (@Sendable () -> Void)?

    var startCount = 0
    var teardownCount = 0
    var stopAndResetCount = 0
    var volumeHistory: [Float] = []
    var scheduledBuffers: [AVAudioPCMBuffer] = []
    var pendingCompletions: [@Sendable () -> Void] = []
    var autoCompleteBuffers = true
    var failStartAttemptsRemaining = 0

    init(outputFormat: AVAudioFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!) {
        self._outputFormat = outputFormat
    }

    var outputFormat: AVAudioFormat {
        lock.withLock { _outputFormat }
    }

    func setOutputFormat(_ format: AVAudioFormat) {
        lock.withLock { _outputFormat = format }
    }

    var isRunning: Bool {
        lock.withLock { _isRunning }
    }

    var outputVolume: Float {
        get { lock.withLock { _outputVolume } }
        set {
            lock.withLock {
                _outputVolume = newValue
                volumeHistory.append(newValue)
            }
        }
    }

    func setOnConfigurationChange(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { _onConfigChange = handler }
    }

    func triggerConfigurationChange() {
        let handler = lock.withLock { () -> (@Sendable () -> Void)? in
            _isRunning = false
            return _onConfigChange
        }
        handler?()
    }

    func start() throws {
        try lock.withLock {
            if failStartAttemptsRemaining > 0 {
                failStartAttemptsRemaining -= 1
                throw NSError(domain: "com.apple.coreaudio.avfaudio", code: -10868, userInfo: nil)
            }
            startCount += 1
            _isRunning = true
        }
    }

    func scheduleBuffer(
        _ buffer: AVAudioPCMBuffer,
        completionHandler: @escaping @Sendable () -> Void
    ) {
        let shouldAutoComplete: Bool = lock.withLock {
            scheduledBuffers.append(buffer)
            if autoCompleteBuffers {
                return true
            }
            pendingCompletions.append(completionHandler)
            return false
        }
        if shouldAutoComplete {
            DispatchQueue.global(qos: .userInitiated).async {
                completionHandler()
            }
        }
    }

    func flushPendingCompletions() {
        let completions = lock.withLock { () -> [@Sendable () -> Void] in
            let current = pendingCompletions
            pendingCompletions.removeAll()
            return current
        }
        for completion in completions {
            completion()
        }
    }

    func play() {}

    func stopAndResetPlayer() {
        lock.withLock {
            stopAndResetCount += 1
            pendingCompletions.removeAll()
        }
    }

    func teardown() {
        lock.withLock {
            teardownCount += 1
            _isRunning = false
            _onConfigChange = nil
            pendingCompletions.removeAll()
        }
    }
}

private final class MockSpeechSynthesizer: SpeechBufferSynthesizing, @unchecked Sendable {
    private let lock = NSLock()
    var synthesizeCallCount = 0
    var cancelledGenerations: [SessionGeneration] = []
    var lastRequest: SpeechSynthesisRequest?
    var lastGeneration: SessionGeneration?
    var capturedOnBuffer: (@Sendable (AVAudioPCMBuffer, SessionGeneration) -> Void)?
    var capturedOnComplete: (@Sendable (SessionGeneration, SpeechSynthesisError?) -> Void)?

    func validateAndResolveVoice(for request: SpeechSynthesisRequest) throws -> (identifier: String, displayName: String) {
        guard request.privacyRoute.permits(request.providerDescriptor.privacyRoute) else {
            throw SpeechSynthesisError.disallowedPrivacyRoute
        }
        if let requested = request.voiceIdentifier, !requested.isEmpty {
            if request.privacyRoute == .onDeviceOnly,
               !SynthesisProviderDescriptor.isAllowedOnDeviceVoiceIdentifier(requested) {
                throw SpeechSynthesisError.disallowedVoice(identifier: requested)
            }
            return (requested, "Test Voice")
        }
        return ("com.apple.voice.compact.en-US.Samantha", "Samantha")
    }

    func synthesize(
        request: SpeechSynthesisRequest,
        generation: SessionGeneration,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, SessionGeneration) -> Void,
        onComplete: @escaping @Sendable (SessionGeneration, SpeechSynthesisError?) -> Void
    ) throws {
        lock.withLock {
            synthesizeCallCount += 1
            lastRequest = request
            lastGeneration = generation
            capturedOnBuffer = onBuffer
            capturedOnComplete = onComplete
        }
    }

    func cancel(generation: SessionGeneration) {
        lock.withLock {
            cancelledGenerations.append(generation)
        }
    }
}

private actor StubCaptureEngineForTTS: VoiceCaptureEngine {
    var startCount = 0
    func setOnPCMBuffer(_ handler: (@Sendable (AVAudioPCMBuffer) -> Void)?) {}
    func setOnAudioLevelUpdate(_ handler: (@Sendable (Float) -> Void)?) {}
    func setOnInterruption(_ handler: (@Sendable (CaptureInterruption) -> Void)?) {}
    func startCapture(sessionDirectory: URL) async throws {
        startCount += 1
    }
    func stopCapture() async throws -> AudioArtifact {
        AudioArtifact(
            fileURL: URL(fileURLWithPath: "/tmp/stub.caf"),
            frameCount: 1600,
            durationSeconds: 0.1,
            byteCount: 3200
        )
    }
    func cancelCapture() {}
}

// MARK: - Helpers

private func makeSinePCMBuffer(
    sampleRate: Double = 22_050,
    channels: AVAudioChannelCount = 1,
    frameCount: AVAudioFrameCount = 1024,
    amplitude: Float = 0.25
) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(frameCount, 1))!
    buffer.frameLength = frameCount
    if frameCount > 0, let channelData = buffer.floatChannelData {
        for ch in 0..<Int(channels) {
            let ptr = channelData[ch]
            for i in 0..<Int(frameCount) {
                ptr[i] = amplitude * sin(Float(i) * 0.1)
            }
        }
    }
    return buffer
}

// MARK: - Tests

final class SpeechSynthesisTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
        VoicePreferences.resetAllForTesting()
    }

    // MARK: - 1. Bounded PCM Buffer Queueing & Backpressure

    func testBoundedPCMBufferQueueCapsMemoryAndReleasesOnDequeue() {
        let buffer = makeSinePCMBuffer(sampleRate: 48_000, channels: 1, frameCount: 256)
        let oneBufferBytes = PCMBufferUtilities.byteCount(of: buffer)
        XCTAssertGreaterThan(oneBufferBytes, 0)

        let queue = BoundedPCMBufferQueue(maximumBytes: oneBufferBytes * 2)
        let gen = SessionGeneration(rawValue: 1)

        XCTAssertTrue(queue.tryEnqueue(buffer, generation: gen))
        XCTAssertTrue(queue.tryEnqueue(buffer, generation: gen))
        XCTAssertTrue(queue.isAtCapacity)
        XCTAssertEqual(queue.currentBytes, oneBufferBytes * 2)

        // Third buffer must be rejected without exceeding budget.
        XCTAssertFalse(queue.tryEnqueue(buffer, generation: gen))
        XCTAssertEqual(queue.count, 2)

        // Dequeue frees byte budget and allows enqueueing again.
        let popped = queue.dequeue()
        XCTAssertNotNil(popped)
        XCTAssertEqual(queue.currentBytes, oneBufferBytes)
        XCTAssertTrue(queue.tryEnqueue(buffer, generation: gen))
    }

    func testBoundedPCMBufferQueueBackpressureUnblocksWhenConsumerDequeues() {
        let buffer = makeSinePCMBuffer(sampleRate: 48_000, channels: 1, frameCount: 256)
        let oneBufferBytes = PCMBufferUtilities.byteCount(of: buffer)
        let queue = BoundedPCMBufferQueue(maximumBytes: oneBufferBytes)
        let gen = SessionGeneration(rawValue: 1)

        XCTAssertTrue(queue.tryEnqueue(buffer, generation: gen))

        let producerFinished = expectation(description: "Producer unblocked after dequeue")
        DispatchQueue.global().async {
            let accepted = queue.enqueueWaiting(buffer, generation: gen, timeout: 2.0)
            XCTAssertTrue(accepted)
            producerFinished.fulfill()
        }

        // Wait briefly then dequeue to relieve backpressure.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            _ = queue.dequeue()
        }

        wait(for: [producerFinished], timeout: 3.0)
        XCTAssertEqual(queue.count, 1)
    }

    // MARK: - 2. Sample-Rate & Channel Conversion

    func testPCMFormatConverterConvertsSampleRateAndChannels() throws {
        let converter = PCMFormatConverter()
        let source = makeSinePCMBuffer(sampleRate: 22_050, channels: 1, frameCount: 1024, amplitude: 0.4)
        let targetFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

        let converted = try converter.convert(source, to: targetFormat)
        XCTAssertEqual(converted.format.sampleRate, 48_000)
        XCTAssertEqual(converted.format.channelCount, 2)
        XCTAssertGreaterThan(converted.frameLength, 0)
        // Roughly 48000 / 22050 * 1024 ≈ 2229 frames.
        XCTAssertGreaterThan(converted.frameLength, 1500)
    }

    // MARK: - 3. Zero-Frame Completion & Generation Fencing

    func testZeroFrameTrailingBufferSignalsEndOfUtteranceOnce() {
        let engine = BufferSynthesisEngine(availableVoicesProvider: { [] })
        let gen = SessionGeneration(rawValue: 7)
        engine.setActiveGenerationForTesting(gen)

        var receivedBuffers = 0
        var completionCount = 0
        let nonEmpty = makeSinePCMBuffer(frameCount: 512)
        let zeroFrame = makeSinePCMBuffer(frameCount: 0)

        engine.handleSynthesizedBuffer(
            nonEmpty,
            generation: gen,
            onBuffer: { _, _ in receivedBuffers += 1 },
            onComplete: { _, _ in completionCount += 1 }
        )
        XCTAssertEqual(receivedBuffers, 1)
        XCTAssertEqual(completionCount, 0)

        // Trailing zero-frame buffer completes the utterance.
        engine.handleSynthesizedBuffer(
            zeroFrame,
            generation: gen,
            onBuffer: { _, _ in receivedBuffers += 1 },
            onComplete: { completedGen, error in
                XCTAssertEqual(completedGen, gen)
                XCTAssertNil(error)
                completionCount += 1
            }
        )
        // Duplicate zero-frame buffer must not fire completion twice.
        engine.handleSynthesizedBuffer(
            zeroFrame,
            generation: gen,
            onBuffer: { _, _ in receivedBuffers += 1 },
            onComplete: { _, _ in completionCount += 1 }
        )

        XCTAssertEqual(receivedBuffers, 1)
        XCTAssertEqual(completionCount, 1)
    }

    func testStaleGenerationBuffersAndCompletionsAreDropped() {
        let engine = BufferSynthesisEngine(availableVoicesProvider: { [] })
        let staleGen = SessionGeneration(rawValue: 1)
        let activeGen = SessionGeneration(rawValue: 2)
        engine.setActiveGenerationForTesting(activeGen)

        var forwardedCount = 0
        var completedCount = 0

        engine.handleSynthesizedBuffer(
            makeSinePCMBuffer(frameCount: 256),
            generation: staleGen,
            onBuffer: { _, _ in forwardedCount += 1 },
            onComplete: { _, _ in completedCount += 1 }
        )
        engine.handleSynthesizedBuffer(
            makeSinePCMBuffer(frameCount: 0),
            generation: staleGen,
            onBuffer: { _, _ in forwardedCount += 1 },
            onComplete: { _, _ in completedCount += 1 }
        )

        XCTAssertEqual(forwardedCount, 0)
        XCTAssertEqual(completedCount, 0)
    }

    // MARK: - 4. PrivacyRoute & On-Device Voice Allowlist

    func testPrivacyRouteOnDeviceOnlyBlocksNonAppleVoicesAndThirdPartyProviders() {
        let engine = BufferSynthesisEngine(availableVoicesProvider: {
            [
                BufferSynthesisEngine.AvailableVoice(
                    identifier: "com.apple.voice.compact.en-US.Samantha",
                    name: "Samantha",
                    language: "en-US"
                ),
                BufferSynthesisEngine.AvailableVoice(
                    identifier: "com.thirdparty.audiounit.NeuralVoice",
                    name: "Third Party Neural",
                    language: "en-US"
                )
            ]
        })

        let filtered = engine.allowedVoices(for: .onDeviceOnly)
        XCTAssertEqual(filtered.map(\.identifier), ["com.apple.voice.compact.en-US.Samantha"])

        // Direct request for a third-party voice identifier must fail closed.
        let thirdPartyRequest = SpeechSynthesisRequest(
            text: "Hello",
            voiceIdentifier: "com.thirdparty.audiounit.NeuralVoice",
            privacyRoute: .onDeviceOnly
        )
        XCTAssertThrowsError(try engine.validateAndResolveVoice(for: thirdPartyRequest)) { error in
            XCTAssertEqual(
                error as? SpeechSynthesisError,
                .disallowedVoice(identifier: "com.thirdparty.audiounit.NeuralVoice")
            )
        }

        // Cloud provider descriptor under .onDeviceOnly must fail closed.
        let cloudDescriptor = SynthesisProviderDescriptor(
            id: "cloud.tts",
            displayName: "Cloud TTS",
            modelVersion: "1.0",
            privacyRoute: .cloudPermitted
        )
        let cloudRequest = SpeechSynthesisRequest(
            text: "Hello",
            voiceIdentifier: "com.apple.voice.compact.en-US.Samantha",
            privacyRoute: .onDeviceOnly,
            providerDescriptor: cloudDescriptor
        )
        XCTAssertThrowsError(try engine.validateAndResolveVoice(for: cloudRequest)) { error in
            XCTAssertEqual(error as? SpeechSynthesisError, .disallowedPrivacyRoute)
        }
    }

    // MARK: - 5. Fail-Closed Secret & Secure Input Refusal

    func testSecretModelAndSecretSnippetRefusedBeforeSynthesisStarts() async {
        let mockSynth = MockSpeechSynthesizer()
        let backend = MockPlaybackBackend()
        let graph = AudioPlaybackGraph(fadeOutDuration: 0, startRetryDelays: [], backendFactory: { backend })
        let coordinator = SpeechSynthesisCoordinator(
            synthesizer: mockSynth,
            playbackGraph: graph,
            isSecureInputEnabled: { false }
        )

        let secret = SecretModel(title: "API Key")
        do {
            _ = try await coordinator.speak(secret: secret)
            XCTFail("SecretModel must always be refused")
        } catch let error as SpeechSynthesisError {
            XCTAssertEqual(error, .secretRefused)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let secretSnippet = SnippetModel(
            title: "Production Password",
            triggerKeyword: ";pw",
            replacementText: "",
            isSecret: true
        )
        do {
            _ = try await coordinator.speak(snippet: secretSnippet)
            XCTFail("SnippetModel with isSecret == true must be refused")
        } catch let error as SpeechSynthesisError {
            XCTAssertEqual(error, .secretRefused)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(mockSynth.synthesizeCallCount, 0, "Synthesizer must never be invoked for secrets")
        XCTAssertEqual(backend.startCount, 0, "Audio engine must never start for secrets")
    }

    func testSecureEventInputActiveRefusedBeforeSynthesisStarts() async {
        let mockSynth = MockSpeechSynthesizer()
        let backend = MockPlaybackBackend()
        let graph = AudioPlaybackGraph(fadeOutDuration: 0, startRetryDelays: [], backendFactory: { backend })
        let coordinator = SpeechSynthesisCoordinator(
            synthesizer: mockSynth,
            playbackGraph: graph,
            isSecureInputEnabled: { true }
        )

        do {
            _ = try await coordinator.speak(text: "Hello world")
            XCTFail("Synthesis must fail closed while Secure Event Input is active")
        } catch let error as SpeechSynthesisError {
            XCTAssertEqual(error, .secureInputActive)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(mockSynth.synthesizeCallCount, 0)
        XCTAssertEqual(backend.startCount, 0)
    }

    // MARK: - 6. AVAudioEngineConfigurationChange Recovery Integration Test

    func testAudioEngineConfigurationChangeTearsDownRebuildsAndResumesWithoutLeak() throws {
        let lock = NSLock()
        var createdBackends: [MockPlaybackBackend] = []
        let firstFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let secondFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

        let graph = AudioPlaybackGraph(
            throttleInterval: 0,
            maxInFlightBuffers: 4,
            fadeOutDuration: 0,
            startRetryDelays: [],
            backendFactory: {
                lock.withLock {
                    let index = createdBackends.count
                    let backend = MockPlaybackBackend(outputFormat: index == 0 ? firstFormat : secondFormat)
                    backend.autoCompleteBuffers = (index > 0)
                    createdBackends.append(backend)
                    return backend
                }
            }
        )

        let playbackCompleted = expectation(description: "Playback completed after device switch recovery")
        let gen = SessionGeneration(rawValue: 1)
        graph.setOnPlaybackComplete { completedGen in
            if completedGen == gen {
                playbackCompleted.fulfill()
            }
        }

        try graph.prepareSession(generation: gen, volume: 1.0)
        let firstBackend = lock.withLock { createdBackends[0] }
        XCTAssertEqual(firstBackend.startCount, 1)

        // Enqueue a buffer on the first hardware format (kept in-flight because autoCompleteBuffers == false).
        let buf = makeSinePCMBuffer(sampleRate: 22_050, channels: 1, frameCount: 512, amplitude: 0.3)
        XCTAssertTrue(graph.enqueueSynthesizedBuffer(buf, generation: gen))
        graph.markSynthesisComplete(generation: gen)

        // Give the control queue a moment to schedule the first buffer, then simulate Bluetooth switch.
        Thread.sleep(forTimeInterval: 0.05)
        firstBackend.triggerConfigurationChange()

        wait(for: [playbackCompleted], timeout: 3.0)

        let allBackends = lock.withLock { createdBackends }
        XCTAssertEqual(allBackends.count, 2, "Configuration change must rebuild a fresh playback backend")
        XCTAssertEqual(allBackends[0].teardownCount, 1, "Old backend must be torn down cleanly without leaked nodes")
        XCTAssertEqual(allBackends[1].startCount, 1, "Replacement backend must be started")
        XCTAssertEqual(graph.rebuildCount, 1)
        XCTAssertTrue(
            allBackends[1].scheduledBuffers.contains(where: { $0.format.sampleRate == 48_000 }),
            "Recovered audio must be re-converted to the new 48 kHz output format"
        )
    }

    // MARK: - 7. Click-Free Gain Ramp on Cancellation

    func testStopWithFadeOutRampsVolumeToZeroBeforeResettingPlayer() throws {
        let backend = MockPlaybackBackend()
        backend.autoCompleteBuffers = false
        let graph = AudioPlaybackGraph(
            fadeOutDuration: 0.01,
            startRetryDelays: [],
            backendFactory: { backend }
        )

        try graph.prepareSession(generation: SessionGeneration(rawValue: 1), volume: 0.8)
        graph.stop(fadeOut: true)

        XCTAssertEqual(backend.stopAndResetCount, 1)
        XCTAssertTrue(
            backend.volumeHistory.contains(0.0),
            "Fade-out stop must ramp mixer output volume down to 0 before resetting player node"
        )
    }

    // MARK: - 8. Exclusive Audio Ownership with VoiceSessionCoordinator

    func testDictationStartStopsActiveTTSAndTearsDownOutputGraph() async throws {
        let mockSynth = MockSpeechSynthesizer()
        let backend = MockPlaybackBackend()
        backend.autoCompleteBuffers = false
        let graph = AudioPlaybackGraph(
            fadeOutDuration: 0,
            startRetryDelays: [],
            backendFactory: { backend }
        )
        let ttsCoordinator = SpeechSynthesisCoordinator(
            synthesizer: mockSynth,
            playbackGraph: graph,
            isSecureInputEnabled: { false }
        )

        _ = try await ttsCoordinator.speak(text: "Reading snippet aloud")
        let isSpeakingBefore = await ttsCoordinator.isSpeaking
        XCTAssertTrue(isSpeakingBefore)

        let captureStub = StubCaptureEngineForTTS()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-tts-excl-\(UUID().uuidString)", isDirectory: true)
        let store = VoiceSessionStore(baseDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dictationCoordinator = VoiceSessionCoordinator(
            capture: captureStub,
            store: store,
            beforeStartAudio: {
                await ttsCoordinator.stopForDictation()
            }
        )

        let snapshot = VoiceSessionSnapshot(
            generation: SessionGeneration(rawValue: 1),
            speechProvider: SpeechProviderDescriptor(
                id: "apple.speech.legacy",
                displayName: "Apple Speech",
                modelVersion: "1.0",
                privacyRoute: .onDeviceOnly
            ),
            correctionProvider: CorrectionProviderDescriptor(
                id: "deterministic",
                displayName: "Deterministic",
                modelVersion: "1.0",
                privacyRoute: .onDeviceOnly
            ),
            privacyRoute: .onDeviceOnly,
            targetLease: TargetLease(
                bundleIdentifier: "com.apple.TextEdit",
                processIdentifier: 1,
                targetElementDescription: "Test"
            )
        )

        try await dictationCoordinator.startSession(snapshot: snapshot, mode: .handsFree, enableLiveRecognition: false)

        let isSpeakingAfter = await ttsCoordinator.isSpeaking
        XCTAssertFalse(isSpeakingAfter, "Dictation start must stop active TTS playback")
        XCTAssertGreaterThanOrEqual(backend.teardownCount, 1, "Dictation start must tear down the TTS output graph")

        _ = await dictationCoordinator.cancelSession()
    }

    // MARK: - 9. TTS Preferences Persistence (`devtype.voice.tts.*`)

    func testTTSPreferencesPersistAndClampUnderDevtypeVoiceTTSKeys() {
        VoicePreferences.resetAllForTesting()

        XCTAssertNil(VoicePreferences.ttsVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.ttsRate, VoicePreferences.defaultTTSRate)
        XCTAssertEqual(VoicePreferences.ttsPitch, VoicePreferences.defaultTTSPitch)
        XCTAssertEqual(VoicePreferences.ttsVolume, VoicePreferences.defaultTTSVolume)

        VoicePreferences.ttsVoiceIdentifier = "com.apple.voice.compact.en-US.Samantha"
        VoicePreferences.ttsRate = 0.65
        VoicePreferences.ttsPitch = 1.25
        VoicePreferences.ttsVolume = 0.8

        XCTAssertEqual(
            UserDefaults.standard.string(forKey: "devtype.voice.tts.voiceIdentifier"),
            "com.apple.voice.compact.en-US.Samantha"
        )
        XCTAssertEqual(VoicePreferences.ttsRate, 0.65, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.ttsPitch, 1.25, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.ttsVolume, 0.8, accuracy: 0.001)

        // Clamping guardrails
        VoicePreferences.ttsRate = 5.0
        VoicePreferences.ttsPitch = 0.1
        VoicePreferences.ttsVolume = -2.0
        XCTAssertEqual(VoicePreferences.ttsRate, 1.0, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.ttsPitch, 0.5, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.ttsVolume, 0.0, accuracy: 0.001)

        VoicePreferences.resetAllForTesting()
        XCTAssertNil(VoicePreferences.ttsVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.ttsRate, VoicePreferences.defaultTTSRate)
    }
}
