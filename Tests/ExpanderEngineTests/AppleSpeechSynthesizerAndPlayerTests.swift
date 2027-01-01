import AVFAudio
import Foundation
import XCTest
@testable import ExpanderEngine

final class AppleSpeechSynthesizerAndPlayerTests: XCTestCase {
    private static let samanthaVoice = SynthesisVoiceCandidate(
        identifier: "com.apple.voice.compact.en-US.Samantha",
        name: "Samantha",
        language: "en-US",
        quality: 1
    )

    private static let enhancedVoice = SynthesisVoiceCandidate(
        identifier: "com.apple.voice.enhanced.en-US.Ava",
        name: "Ava",
        language: "en-US",
        quality: 2
    )

    private static let thirdPartyVoice = SynthesisVoiceCandidate(
        identifier: "com.thirdparty.tts.ExtensionVoice",
        name: "Third Party",
        language: "en-US",
        quality: 3,
        isThirdPartyAudioUnitExtension: true
    )

    func testUtteranceRateMapsSpeedAroundDefaultAndClampsBounds() {
        let defaultRate = AVSpeechUtteranceDefaultSpeechRate
        let minRate = AVSpeechUtteranceMinimumSpeechRate
        let maxRate = AVSpeechUtteranceMaximumSpeechRate

        XCTAssertEqual(
            AppleSpeechSynthesizerAdapter.utteranceRate(forSpeed: 1.0),
            defaultRate,
            accuracy: 0.0_001
        )
        XCTAssertEqual(
            AppleSpeechSynthesizerAdapter.utteranceRate(forSpeed: 0.5),
            max(minRate, defaultRate * 0.5),
            accuracy: 0.0_001
        )
        XCTAssertEqual(
            AppleSpeechSynthesizerAdapter.utteranceRate(forSpeed: 1.5),
            min(maxRate, defaultRate * 1.5),
            accuracy: 0.0_001
        )
        XCTAssertEqual(
            AppleSpeechSynthesizerAdapter.utteranceRate(forSpeed: 10.0),
            maxRate,
            accuracy: 0.0_001
        )

        for invalidSpeed in [0.0, -0.5, -10.0, Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertEqual(
                AppleSpeechSynthesizerAdapter.utteranceRate(forSpeed: invalidSpeed),
                defaultRate,
                accuracy: 0.0_001,
                "Expected default rate fallback for speed \(invalidSpeed)"
            )
        }
    }

    func testAvailableVoicesAndProbeEnforceOnDeviceVoiceFilter() async {
        let malformedEmptySuffix = SynthesisVoiceCandidate(
            identifier: "com.apple.",
            name: "Malformed Empty",
            language: "en-US"
        )
        let malformedWhitespace = SynthesisVoiceCandidate(
            identifier: "com.apple.bad voice",
            name: "Malformed Space",
            language: "en-US"
        )
        let malformedSlash = SynthesisVoiceCandidate(
            identifier: "com.apple.bad/voice",
            name: "Malformed Slash",
            language: "en-US"
        )
        let spoofedExtension = SynthesisVoiceCandidate(
            identifier: "com.apple.spoofed.Extension",
            name: "Spoofed",
            language: "en-US",
            isThirdPartyAudioUnitExtension: true
        )

        let adapter = AppleSpeechSynthesizerAdapter(
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            voiceCatalogProvider: { [Self.samanthaVoice, Self.thirdPartyVoice, malformedEmptySuffix, malformedWhitespace, malformedSlash, spoofedExtension] },
            bufferRenderer: { _, _, _, _ in nil }
        )

        let voices = await adapter.availableVoices()
        XCTAssertEqual(voices.map(\.id), [Self.samanthaVoice.identifier])

        let readiness = await adapter.probe()
        XCTAssertTrue(readiness.isReady)

        let disallowedOnlyAdapter = AppleSpeechSynthesizerAdapter(
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            voiceCatalogProvider: { [Self.thirdPartyVoice, malformedEmptySuffix, malformedWhitespace] },
            bufferRenderer: { _, _, _, _ in nil }
        )
        let disallowedVoices = await disallowedOnlyAdapter.availableVoices()
        XCTAssertTrue(disallowedVoices.isEmpty)
        let disallowedReadiness = await disallowedOnlyAdapter.probe()
        XCTAssertEqual(disallowedReadiness, .incompatible(reason: .modelNotFound))
    }

    func testSynthesizeRejectsExplicitThirdPartyAndMalformedVoiceIDs() async {
        let renderCalls = AdapterLockedInt()
        let adapter = AppleSpeechSynthesizerAdapter(
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            voiceCatalogProvider: { [Self.samanthaVoice, Self.thirdPartyVoice] },
            bufferRenderer: { _, _, _, _ in
                renderCalls.increment()
                return {}
            }
        )

        let forbiddenVoiceIDs = [
            "com.thirdparty.tts.ExtensionVoice",
            "org.example.tts.Voice",
            "com.apple.",
            "com.apple.bad voice",
            "com.apple.bad/voice",
            "evil/voice"
        ]

        for voiceID in forbiddenVoiceIDs {
            let request = SynthesisRequest(
                text: "Hello world",
                voiceID: voiceID,
                locale: Locale(identifier: "en_US"),
                privacyRoute: .onDeviceOnly
            )
            do {
                _ = try await adapter.synthesize(request)
                XCTFail("Expected voice ID \(voiceID) to fail closed")
            } catch let failure as VoiceFailure {
                XCTAssertEqual(failure.stage, .synthesis)
                XCTAssertEqual(
                    failure.code,
                    .synthesisVoiceNotPermitted,
                    "Expected .synthesisVoiceNotPermitted for \(voiceID)"
                )
            } catch {
                XCTFail("Expected VoiceFailure for \(voiceID), got \(error)")
            }
        }
        XCTAssertEqual(renderCalls.value, 0)
    }

    func testSynthesizeAppliesSpeedAndAllowsNeuralFallbackVoiceID() async throws {
        let recorded = AdapterRecordedRender()
        let adapter = AppleSpeechSynthesizerAdapter(
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            voiceCatalogProvider: { [Self.samanthaVoice, Self.enhancedVoice, Self.thirdPartyVoice] },
            bufferRenderer: { text, voiceID, rate, onBuffer in
                recorded.record(text: text, voiceID: voiceID, rate: rate)
                if let chunk = Self.makeFloatPCMBuffer(samples: [0.25, -0.25, 0.5, -0.5], sampleRate: 24_000, channels: 1),
                   let terminal = Self.makeFloatPCMBuffer(samples: [], sampleRate: 24_000, channels: 1) {
                    onBuffer(chunk)
                    onBuffer(terminal)
                }
                return {}
            }
        )

        let fallbackRequest = SynthesisRequest(
            text: "Fallback speech",
            voiceID: "af_heart",
            locale: Locale(identifier: "en_US"),
            speed: 1.5,
            privacyRoute: .onDeviceOnly
        )
        let audio = try await adapter.synthesize(fallbackRequest)

        XCTAssertEqual(audio.voiceID, Self.enhancedVoice.identifier)
        XCTAssertEqual(audio.frameCount, 4)
        XCTAssertEqual(audio.sampleRate, 24_000)
        XCTAssertEqual(recorded.lastText, "Fallback speech")
        XCTAssertEqual(recorded.lastVoiceID, Self.enhancedVoice.identifier)
        XCTAssertEqual(
            recorded.lastRate ?? -1,
            AppleSpeechSynthesizerAdapter.utteranceRate(forSpeed: 1.5),
            accuracy: 0.0_001
        )
    }

    func testSynthesizeThrowsCancellationErrorForPreCancelledTask() async {
        let renderCalls = AdapterLockedInt()
        let adapter = AppleSpeechSynthesizerAdapter(
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            voiceCatalogProvider: { [Self.samanthaVoice] },
            bufferRenderer: { _, _, _, _ in
                renderCalls.increment()
                return {}
            }
        )

        let task = Task<SynthesizedAudio, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await adapter.synthesize(SynthesisRequest(
                text: "Never render",
                voiceID: Self.samanthaVoice.identifier,
                locale: Locale(identifier: "en_US"),
                privacyRoute: .onDeviceOnly
            ))
        }

        do {
            _ = try await task.value
            XCTFail("Expected pre-cancelled task to throw CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertEqual(renderCalls.value, 0)
    }

    func testSynthesizeTaskCancellationStopsRendererAndResumesWithoutZeroFrame() async {
        let started = expectation(description: "Renderer started")
        let stopped = expectation(description: "Renderer stopped")
        let lateCallbackHolder = AdapterLateBufferHolder()

        let adapter = AppleSpeechSynthesizerAdapter(
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            voiceCatalogProvider: { [Self.samanthaVoice] },
            bufferRenderer: { _, _, _, onBuffer in
                lateCallbackHolder.set(onBuffer)
                if let partial = Self.makeFloatPCMBuffer(samples: [0.1, 0.2], sampleRate: 24_000, channels: 1) {
                    onBuffer(partial)
                }
                started.fulfill()
                return {
                    stopped.fulfill()
                }
            }
        )

        let task = Task<SynthesizedAudio, Error> {
            try await adapter.synthesize(SynthesisRequest(
                text: "Cancel mid-synthesis",
                voiceID: Self.samanthaVoice.identifier,
                locale: Locale(identifier: "en_US"),
                privacyRoute: .onDeviceOnly
            ))
        }

        await fulfillment(of: [started], timeout: 10)
        task.cancel()
        await fulfillment(of: [stopped], timeout: 10)

        do {
            _ = try await task.value
            XCTFail("Expected cancelled synthesis task to throw CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        // Delivering a late 0-frame callback after cancellation must be a safe no-op.
        if let terminal = Self.makeFloatPCMBuffer(samples: [], sampleRate: 24_000, channels: 1) {
            lateCallbackHolder.deliver(terminal)
        }
    }

    func testCancelSessionIDStopsRendererAndRejectsLateZeroFramePartialAudio() async {
        let started = expectation(description: "Renderer started")
        let stopped = expectation(description: "Renderer stopped")
        let sessionID = VoiceSessionID()

        let adapter = AppleSpeechSynthesizerAdapter(
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            voiceCatalogProvider: { [Self.samanthaVoice] },
            bufferRenderer: { _, _, _, onBuffer in
                if let partial = Self.makeFloatPCMBuffer(samples: [0.25, -0.25], sampleRate: 24_000, channels: 1) {
                    onBuffer(partial)
                }
                started.fulfill()
                return {
                    stopped.fulfill()
                    // Simulate AVSpeechSynthesizer emitting a terminal 0-frame callback after stopSpeaking.
                    if let terminal = Self.makeFloatPCMBuffer(samples: [], sampleRate: 24_000, channels: 1) {
                        onBuffer(terminal)
                    }
                }
            }
        )

        let task = Task<SynthesizedAudio, Error> {
            try await adapter.synthesize(SynthesisRequest(
                sessionID: sessionID,
                text: "Cancel via session ID",
                voiceID: Self.samanthaVoice.identifier,
                locale: Locale(identifier: "en_US"),
                privacyRoute: .onDeviceOnly
            ))
        }

        await fulfillment(of: [started], timeout: 10)
        await adapter.cancel(sessionID: sessionID)
        await fulfillment(of: [stopped], timeout: 10)

        do {
            _ = try await task.value
            XCTFail("Expected cancel(sessionID:) to reject partial audio with CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testPlayRejectsPreCancelledTaskWithCancellationError() async throws {
        let pcm = Data(repeating: 0, count: 64)
        let wav = WavTestData.createWavData(fromPCM: pcm, sampleRate: 24_000, channels: 1, bitsPerSample: 16)
        let layout = try SynthesisAudioValidator.validate(data: wav, format: .wav)
        let audio = SynthesizedAudio(
            data: wav,
            format: .wav,
            sampleRate: layout.sampleRate,
            channelCount: layout.channelCount,
            bitsPerSample: layout.bitsPerSample,
            isFloatPCM: layout.isFloatPCM,
            pcmDataRange: layout.pcmDataRange,
            frameCount: layout.frameCount,
            providerID: SynthesisProviderRegistry.ProviderID.appleSpeechSynthesis,
            modelVersion: "system",
            voiceID: Self.samanthaVoice.identifier
        )

        let player = AVAudioSynthesisPlayer()
        let task = Task<Void, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            try await player.play(audio)
        }

        do {
            try await task.value
            XCTFail("Expected pre-cancelled playback task to throw CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testMakePCMBufferDecodes2ByteAlignedFloat32AndInt32WAV() throws {
        // 1. 32-bit IEEE float WAV with an odd-sized JUNK chunk so the data payload starts at a 2-byte boundary.
        let floatSamples: [Float] = [0.25, -0.5, 0.75, -1.0]
        var floatPayload = Data()
        for sample in floatSamples {
            var bits = sample.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { floatPayload.append(contentsOf: $0) }
        }
        let floatWAV = Self.createTwoByteAlignedWAV(
            pcmData: floatPayload,
            audioFormat: 3,
            sampleRate: 24_000,
            channels: 2,
            bitsPerSample: 32
        )
        let floatLayout = try SynthesisAudioValidator.validate(data: floatWAV, format: .wav)
        XCTAssertEqual(floatLayout.pcmDataRange.lowerBound % 4, 2)

        let floatAudio = SynthesizedAudio(
            data: floatWAV,
            format: .wav,
            sampleRate: floatLayout.sampleRate,
            channelCount: floatLayout.channelCount,
            bitsPerSample: floatLayout.bitsPerSample,
            isFloatPCM: floatLayout.isFloatPCM,
            pcmDataRange: floatLayout.pcmDataRange,
            frameCount: floatLayout.frameCount,
            providerID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
            modelVersion: "test",
            voiceID: "af_heart"
        )
        let floatBuffer = try AVAudioSynthesisPlayer.makePCMBuffer(from: floatAudio)
        XCTAssertEqual(Int(floatBuffer.frameLength), 2)
        guard let floatChannels = floatBuffer.floatChannelData else {
            XCTFail("Expected floatChannelData for 32-bit float WAV")
            return
        }
        XCTAssertEqual(floatChannels[0][0], 0.25, accuracy: 0.0_001)
        XCTAssertEqual(floatChannels[1][0], -0.5, accuracy: 0.0_001)
        XCTAssertEqual(floatChannels[0][1], 0.75, accuracy: 0.0_001)
        XCTAssertEqual(floatChannels[1][1], -1.0, accuracy: 0.0_001)

        // 2. 32-bit signed integer PCM WAV at a 2-byte-aligned data offset.
        let int32Samples: [Int32] = [100_000, -200_000, Int32.max, Int32.min]
        var int32Payload = Data()
        for sample in int32Samples {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { int32Payload.append(contentsOf: $0) }
        }
        let int32WAV = Self.createTwoByteAlignedWAV(
            pcmData: int32Payload,
            audioFormat: 1,
            sampleRate: 24_000,
            channels: 2,
            bitsPerSample: 32
        )
        let int32Layout = try SynthesisAudioValidator.validate(data: int32WAV, format: .wav)
        XCTAssertEqual(int32Layout.pcmDataRange.lowerBound % 4, 2)

        let int32Audio = SynthesizedAudio(
            data: int32WAV,
            format: .wav,
            sampleRate: int32Layout.sampleRate,
            channelCount: int32Layout.channelCount,
            bitsPerSample: int32Layout.bitsPerSample,
            isFloatPCM: int32Layout.isFloatPCM,
            pcmDataRange: int32Layout.pcmDataRange,
            frameCount: int32Layout.frameCount,
            providerID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
            modelVersion: "test",
            voiceID: "af_heart"
        )
        let int32Buffer = try AVAudioSynthesisPlayer.makePCMBuffer(from: int32Audio)
        XCTAssertEqual(Int(int32Buffer.frameLength), 2)
        guard let int32Channels = int32Buffer.int32ChannelData else {
            XCTFail("Expected int32ChannelData for 32-bit Int32 WAV")
            return
        }
        XCTAssertEqual(int32Channels[0][0], 100_000)
        XCTAssertEqual(int32Channels[1][0], -200_000)
        XCTAssertEqual(int32Channels[0][1], Int32.max)
        XCTAssertEqual(int32Channels[1][1], Int32.min)
    }

    func testConvertPCMBufferHandlesSampleRateAndChannelCountChanges() throws {
        let sourceBuffer = try XCTUnwrap(Self.makeFloatPCMBuffer(
            samples: [0.1, 0.2, 0.3, 0.4, -0.1, -0.2, -0.3, -0.4],
            sampleRate: 24_000,
            channels: 1
        ))

        // 1. Matching format returns the original buffer directly without copying
        let identical = try AVAudioSynthesisPlayer.convertPCMBuffer(sourceBuffer, to: sourceBuffer.format)
        XCTAssertTrue(identical === sourceBuffer)

        // 2. Different sample rate (24 kHz -> 48 kHz mono) converts cleanly in memory
        let higherRateFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let resampled = try AVAudioSynthesisPlayer.convertPCMBuffer(sourceBuffer, to: higherRateFormat)
        XCTAssertEqual(resampled.format.sampleRate, 48_000)
        XCTAssertEqual(resampled.format.channelCount, 1)
        XCTAssertGreaterThan(resampled.frameLength, 0)

        // 3. Different channel count (mono -> stereo) converts cleanly in memory
        let stereoFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 2,
            interleaved: false
        ))
        let stereo = try AVAudioSynthesisPlayer.convertPCMBuffer(sourceBuffer, to: stereoFormat)
        XCTAssertEqual(stereo.format.sampleRate, 24_000)
        XCTAssertEqual(stereo.format.channelCount, 2)
        XCTAssertGreaterThan(stereo.frameLength, 0)
    }

    func testStaleTaskCancellationDoesNotStopReplacementUtterance() async throws {
        let audio = try Self.makeTestSynthesizedAudio()

        for _ in 0..<50 {
            let tracker = MockPlaybackSessionTracker()
            let firstScheduled = expectation(description: "First utterance scheduled")
            let secondScheduled = expectation(description: "Second utterance scheduled")

            let player = AVAudioSynthesisPlayer { _, _ in
                let index = tracker.nextIndex()
                let session = MockSynthesisAudioPlaybackSession(
                    stopTriggersCompletionSynchronously: true,
                    onScheduled: {
                        if index == 0 {
                            firstScheduled.fulfill()
                        } else if index == 1 {
                            secondScheduled.fulfill()
                        }
                    }
                )
                tracker.append(session)
                return session
            }

            let firstTask = Task<Void, Error> {
                try await player.play(audio)
            }
            await fulfillment(of: [firstScheduled], timeout: 10)

            let secondTask = Task<Void, Error> {
                try await player.play(audio)
            }
            // Cancel the superseded task concurrently with the replacement utterance starting.
            firstTask.cancel()
            await fulfillment(of: [secondScheduled], timeout: 10)

            // Cancel again after the replacement is active; must not affect the second utterance.
            firstTask.cancel()

            guard let secondSession = tracker.session(at: 1) else {
                XCTFail("Expected second playback session to be created")
                return
            }
            XCTAssertEqual(secondSession.stopCount, 0, "Stale cancellation must not stop replacement utterance")

            secondSession.triggerCompletion()
            try await secondTask.value

            do {
                try await firstTask.value
                XCTFail("Expected superseded first utterance to throw CancellationError")
            } catch is CancellationError {
                // Expected
            }
            XCTAssertEqual(tracker.totalPlayWhileStoppedCount, 0)
            XCTAssertEqual(tracker.totalConcurrentAccessCount, 0)
        }
    }

    func testStopImmediatelyWithSynchronousBufferCompletionDoesNotDeadlock() async throws {
        let audio = try Self.makeTestSynthesizedAudio()
        let scheduled = expectation(description: "Playback scheduled")
        let completionCalled = expectation(description: "onCompletion invoked")
        let completionCount = AdapterLockedInt()
        let completionWasCancellation = AdapterLockedBool()

        let session = MockSynthesisAudioPlaybackSession(
            stopTriggersCompletionSynchronously: true,
            onScheduled: { scheduled.fulfill() }
        )
        let player = AVAudioSynthesisPlayer { _, _ in session }

        let task = Task<Void, Error> {
            try await player.play(audio, volume: 0.75) { error in
                completionCount.increment()
                if error is CancellationError {
                    completionWasCancellation.set(true)
                }
                completionCalled.fulfill()
            }
        }

        await fulfillment(of: [scheduled], timeout: 10)
        player.stopImmediately()
        await fulfillment(of: [completionCalled], timeout: 10)

        do {
            try await task.value
            XCTFail("Expected stopImmediately() to cancel active playback")
        } catch is CancellationError {
            // Expected
        }

        XCTAssertEqual(completionCount.value, 1)
        XCTAssertTrue(completionWasCancellation.value)
        XCTAssertEqual(session.stopCount, 1)
        XCTAssertEqual(session.playWhileStoppedCount, 0)
        XCTAssertEqual(session.concurrentAccessCount, 0)
    }

    func testSynchronousCompletionDuringScheduleDoesNotDeadlock() async throws {
        let audio = try Self.makeTestSynthesizedAudio()
        let completionCount = AdapterLockedInt()
        let session = MockSynthesisAudioPlaybackSession(
            scheduleTriggersCompletionSynchronously: true
        )
        let player = AVAudioSynthesisPlayer { _, _ in session }

        try await player.play(audio, volume: 1.0) { error in
            XCTAssertNil(error)
            completionCount.increment()
        }

        XCTAssertEqual(completionCount.value, 1)
        XCTAssertEqual(session.stopCount, 1)
        XCTAssertEqual(session.playWhileStoppedCount, 0)
        XCTAssertEqual(session.concurrentAccessCount, 0)
    }

    func testPauseAndResumeLifecycleAndStoppedEngineSafety() async throws {
        let audio = try Self.makeTestSynthesizedAudio()
        let scheduled = expectation(description: "Playback scheduled")
        let session = MockSynthesisAudioPlaybackSession(
            stopTriggersCompletionSynchronously: true,
            onScheduled: { scheduled.fulfill() }
        )
        let player = AVAudioSynthesisPlayer { _, _ in session }

        let task = Task<Void, Error> {
            try await player.play(audio)
        }
        await fulfillment(of: [scheduled], timeout: 10)

        XCTAssertTrue(player.pause())
        XCTAssertFalse(player.pause(), "Pausing an already paused player should return false")
        XCTAssertEqual(session.pauseCount, 1)

        session.setShouldFailResume(true)
        XCTAssertFalse(player.resume(), "Failed engine restart during resume should return false")

        session.setShouldFailResume(false)
        XCTAssertTrue(player.resume(), "Resume should succeed after prior failure rolled back to paused")
        XCTAssertEqual(session.resumeCount, 1)

        XCTAssertTrue(player.pause())
        player.stopImmediately()
        XCTAssertFalse(player.resume(), "Resume after stopImmediately() must not touch a stopped engine")

        do {
            try await task.value
            XCTFail("Expected stopped playback to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }

        XCTAssertEqual(session.playWhileStoppedCount, 0)
        XCTAssertEqual(session.concurrentAccessCount, 0)
    }

    func testConcurrentPlayStopPauseResumeRaceSerializesEngineLifecycle() async throws {
        let audio = try Self.makeTestSynthesizedAudio()
        let tracker = MockPlaybackSessionTracker()
        let player = AVAudioSynthesisPlayer { _, _ in
            let session = MockSynthesisAudioPlaybackSession(
                stopTriggersCompletionSynchronously: true,
                lifecycleDelayMicroseconds: 50
            )
            tracker.append(session)
            return session
        }

        for _ in 0..<100 {
            let playTask = Task<Void, Error> {
                try await player.play(audio, volume: 0.9, onCompletion: nil)
            }

            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    _ = player.pause()
                    _ = player.resume()
                }
                group.addTask {
                    player.setVolume(0.5)
                    player.stopImmediately()
                }
                group.addTask {
                    playTask.cancel()
                }
                await group.waitForAll()
            }

            player.stopImmediately()
            _ = try? await playTask.value
        }

        player.stopImmediately()
        XCTAssertEqual(
            tracker.totalPlayWhileStoppedCount,
            0,
            "AVAudioPlayerNode.play() must never execute on a stopped engine"
        )
        XCTAssertEqual(
            tracker.totalConcurrentAccessCount,
            0,
            "Engine lifecycle calls must be serialized"
        )
    }

    func testPauseBeforeFirstBufferIsRememberedUntilResume() async throws {
        let audio = try Self.makeTestSynthesizedAudio()
        let scheduled = expectation(description: "First chunk scheduled after resume")
        let session = MockSynthesisAudioPlaybackSession(onScheduled: { scheduled.fulfill() })
        let player = AVAudioSynthesisPlayer { _, _ in session }

        try player.beginQueuedSession(volume: 1.0)
        XCTAssertTrue(player.pause(), "A session without buffers must still accept a pause")
        XCTAssertFalse(player.pause())

        let started = AdapterLockedInt()
        let task = Task<Void, Error> {
            try await player.enqueueChunk(audio, volume: 1.0) { started.increment() }
            try await player.finishQueuedSession()
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(session.scheduleCount, 0, "Nothing may play while paused")
        XCTAssertEqual(started.value, 0)

        XCTAssertTrue(player.resume())
        await fulfillment(of: [scheduled], timeout: 10)
        session.triggerCompletion()
        try await task.value
        XCTAssertEqual(started.value, 1)
        XCTAssertEqual(session.stopCount, 1)
    }

    func testQueuedChunksShareOneSessionAndStartInOrder() async throws {
        let audio = try Self.makeTestSynthesizedAudio()
        let tracker = MockPlaybackSessionTracker()
        let player = AVAudioSynthesisPlayer { _, _ in
            let session = MockSynthesisAudioPlaybackSession(
                stopTriggersCompletionSynchronously: true,
                scheduleTriggersCompletionSynchronously: true
            )
            tracker.append(session)
            return session
        }
        let started = AdapterLockedInt()

        try player.beginQueuedSession(volume: 1.0)
        for index in 0..<5 {
            try await player.enqueueChunk(audio, volume: 1.0) {
                XCTAssertEqual(started.value, index)
                started.increment()
            }
        }
        try await player.finishQueuedSession()

        XCTAssertEqual(started.value, 5)
        XCTAssertNil(tracker.session(at: 1), "One utterance must use one engine session")
        XCTAssertEqual(tracker.session(at: 0)?.scheduleCount, 5)
        XCTAssertEqual(tracker.session(at: 0)?.stopCount, 1)
        XCTAssertEqual(tracker.totalPlayWhileStoppedCount, 0)
        XCTAssertEqual(tracker.totalConcurrentAccessCount, 0)
    }

    func testStopReleasesCallerWaitingForQueueCapacity() async throws {
        let audio = try Self.makeTestSynthesizedAudio()
        let bothScheduled = expectation(description: "Queue is full")
        bothScheduled.expectedFulfillmentCount = 2
        let session = MockSynthesisAudioPlaybackSession(
            stopTriggersCompletionSynchronously: true,
            onScheduled: { bothScheduled.fulfill() }
        )
        let player = AVAudioSynthesisPlayer { _, _ in session }

        try player.beginQueuedSession(volume: 1.0)
        let task = Task<Void, Error> {
            for _ in 0..<3 {
                try await player.enqueueChunk(audio, volume: 1.0, onPlaybackStarted: nil)
            }
        }
        await fulfillment(of: [bothScheduled], timeout: 10)
        player.stopImmediately()

        do {
            try await task.value
            XCTFail("Expected the waiting chunk to be cancelled")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertEqual(session.scheduleCount, 2)
        XCTAssertEqual(session.stopCount, 1)
        XCTAssertEqual(session.playWhileStoppedCount, 0)
    }

    func testCancelledCallerCannotTouchReplacementSession() async throws {
        let audio = try Self.makeTestSynthesizedAudio()
        let session = MockSynthesisAudioPlaybackSession()
        let player = AVAudioSynthesisPlayer { _, _ in session }

        let staleTask = Task<Bool, Never> {
            // Cancelled only after the replacement session is open.
            while !Task.isCancelled {
                await Task.yield()
            }
            var wasRefused = true
            do {
                try player.beginQueuedSession(volume: 1.0)
                wasRefused = false
            } catch {}
            do {
                try await player.enqueueChunk(audio, volume: 1.0, onPlaybackStarted: nil)
                wasRefused = false
            } catch {}
            return wasRefused
        }
        try player.beginQueuedSession(volume: 1.0)
        staleTask.cancel()
        let staleCallsRefused = await staleTask.value
        XCTAssertTrue(staleCallsRefused)
        XCTAssertEqual(session.scheduleCount, 0)

        try await player.enqueueChunk(audio, volume: 1.0, onPlaybackStarted: nil)
        XCTAssertEqual(session.scheduleCount, 1)
        XCTAssertEqual(session.stopCount, 0, "The replacement session must still be open")
        player.stopImmediately()
    }

    // MARK: - Helpers

    private static func makeTestSynthesizedAudio() throws -> SynthesizedAudio {
        let pcm = Data(repeating: 0, count: 64)
        let wav = WavTestData.createWavData(fromPCM: pcm, sampleRate: 24_000, channels: 1, bitsPerSample: 16)
        let layout = try SynthesisAudioValidator.validate(data: wav, format: .wav)
        return SynthesizedAudio(
            data: wav,
            format: .wav,
            sampleRate: layout.sampleRate,
            channelCount: layout.channelCount,
            bitsPerSample: layout.bitsPerSample,
            isFloatPCM: layout.isFloatPCM,
            pcmDataRange: layout.pcmDataRange,
            frameCount: layout.frameCount,
            providerID: SynthesisProviderRegistry.ProviderID.appleSpeechSynthesis,
            modelVersion: "system",
            voiceID: Self.samanthaVoice.identifier
        )
    }

    private static func makeFloatPCMBuffer(
        samples: [Float],
        sampleRate: Double,
        channels: AVAudioChannelCount
    ) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        ) else {
            return nil
        }
        let frameCount = AVAudioFrameCount(samples.count / max(1, Int(channels)))
        let capacity = max(1, frameCount)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            return nil
        }
        buffer.frameLength = frameCount
        if frameCount > 0, let channelData = buffer.floatChannelData {
            let channelInt = Int(channels)
            for frame in 0..<Int(frameCount) {
                for ch in 0..<channelInt {
                    channelData[ch][frame] = samples[frame * channelInt + ch]
                }
            }
        }
        return buffer
    }

    /// Builds a valid RIFF/WAVE file containing a 1-byte `JUNK` chunk padded to 2 bytes so the
    /// subsequent `data` chunk payload starts at offset 54 (`54 % 4 == 2`, 2-byte aligned).
    private static func createTwoByteAlignedWAV(
        pcmData: Data,
        audioFormat: UInt16,
        sampleRate: UInt32,
        channels: UInt16,
        bitsPerSample: UInt16
    ) -> Data {
        var wav = Data()
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let junkChunkBytes: UInt32 = 10 // "JUNK" (4) + size (4) + 1 byte + 1 pad byte
        let riffSize = 4 + 24 + junkChunkBytes + 8 + UInt32(pcmData.count)

        wav.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize, to: &wav)
        wav.append(contentsOf: "WAVE".utf8)

        // "fmt " chunk (24 bytes)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16), to: &wav)
        appendLE(audioFormat, to: &wav)
        appendLE(channels, to: &wav)
        appendLE(sampleRate, to: &wav)
        appendLE(byteRate, to: &wav)
        appendLE(blockAlign, to: &wav)
        appendLE(bitsPerSample, to: &wav)

        // Odd-length "JUNK" chunk padded to 2-byte RIFF word alignment (10 bytes)
        wav.append(contentsOf: "JUNK".utf8)
        appendLE(UInt32(1), to: &wav)
        wav.append(contentsOf: [0x00, 0x00])

        // "data" chunk header starts at byte 46; payload starts at byte 54 (54 % 4 == 2)
        wav.append(contentsOf: "data".utf8)
        appendLE(UInt32(pcmData.count), to: &wav)
        wav.append(pcmData)
        return wav
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
}

private final class AdapterLockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }
}

private final class AdapterRecordedRender: @unchecked Sendable {
    private let lock = NSLock()
    private var textStorage: String?
    private var voiceIDStorage: String?
    private var rateStorage: Float?

    var lastText: String? {
        lock.lock()
        defer { lock.unlock() }
        return textStorage
    }

    var lastVoiceID: String? {
        lock.lock()
        defer { lock.unlock() }
        return voiceIDStorage
    }

    var lastRate: Float? {
        lock.lock()
        defer { lock.unlock() }
        return rateStorage
    }

    func record(text: String, voiceID: String, rate: Float) {
        lock.lock()
        textStorage = text
        voiceIDStorage = voiceID
        rateStorage = rate
        lock.unlock()
    }
}

private final class AdapterLateBufferHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (AVAudioBuffer) -> Void)?

    func set(_ handler: @escaping @Sendable (AVAudioBuffer) -> Void) {
        lock.lock()
        callback = handler
        lock.unlock()
    }

    func deliver(_ buffer: AVAudioBuffer) {
        let handler: (@Sendable (AVAudioBuffer) -> Void)? = {
            lock.lock()
            defer { lock.unlock() }
            return callback
        }()
        handler?(buffer)
    }
}

private final class AdapterLockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ newValue: Bool) {
        lock.lock()
        storage = newValue
        lock.unlock()
    }
}

private final class MockPlaybackSessionTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var nextSessionIndex = 0
    private var sessions: [MockSynthesisAudioPlaybackSession] = []

    func nextIndex() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let index = nextSessionIndex
        nextSessionIndex += 1
        return index
    }

    func append(_ session: MockSynthesisAudioPlaybackSession) {
        lock.lock()
        sessions.append(session)
        lock.unlock()
    }

    func session(at index: Int) -> MockSynthesisAudioPlaybackSession? {
        lock.lock()
        defer { lock.unlock() }
        guard sessions.indices.contains(index) else { return nil }
        return sessions[index]
    }

    var totalPlayWhileStoppedCount: Int {
        let snapshot: [MockSynthesisAudioPlaybackSession] = {
            lock.lock()
            defer { lock.unlock() }
            return sessions
        }()
        return snapshot.reduce(0) { $0 + $1.playWhileStoppedCount }
    }

    var totalConcurrentAccessCount: Int {
        let snapshot: [MockSynthesisAudioPlaybackSession] = {
            lock.lock()
            defer { lock.unlock() }
            return sessions
        }()
        return snapshot.reduce(0) { $0 + $1.concurrentAccessCount }
    }
}

private final class MockSynthesisAudioPlaybackSession: SynthesisAudioPlaybackSession, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var stopped = false
    private var inFlightLifecycleCalls = 0
    private var completionHandler: (@Sendable () -> Void)?

    private var scheduleCountStorage = 0
    private var pauseCountStorage = 0
    private var resumeCountStorage = 0
    private var stopCountStorage = 0
    private var playWhileStoppedCountStorage = 0
    private var concurrentAccessCountStorage = 0
    private var shouldFailResumeStorage = false

    let stopTriggersCompletionSynchronously: Bool
    let scheduleTriggersCompletionSynchronously: Bool
    let lifecycleDelayMicroseconds: UInt32
    let onScheduled: (@Sendable () -> Void)?

    init(
        stopTriggersCompletionSynchronously: Bool = false,
        scheduleTriggersCompletionSynchronously: Bool = false,
        lifecycleDelayMicroseconds: UInt32 = 0,
        onScheduled: (@Sendable () -> Void)? = nil
    ) {
        self.stopTriggersCompletionSynchronously = stopTriggersCompletionSynchronously
        self.scheduleTriggersCompletionSynchronously = scheduleTriggersCompletionSynchronously
        self.lifecycleDelayMicroseconds = lifecycleDelayMicroseconds
        self.onScheduled = onScheduled
    }

    var scheduleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return scheduleCountStorage
    }

    var pauseCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pauseCountStorage
    }

    var resumeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return resumeCountStorage
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopCountStorage
    }

    var playWhileStoppedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return playWhileStoppedCountStorage
    }

    var concurrentAccessCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return concurrentAccessCountStorage
    }

    func setShouldFailResume(_ shouldFail: Bool) {
        lock.lock()
        shouldFailResumeStorage = shouldFail
        lock.unlock()
    }

    func setVolume(_ volume: Float) {
        _ = volume
        enterLifecycle()
        exitLifecycle()
    }

    func start() throws {
        lock.lock()
        running = true
        stopped = false
        lock.unlock()
    }

    func scheduleAndPlay(
        buffer: AVAudioPCMBuffer,
        onComplete: @escaping @Sendable () -> Void
    ) {
        _ = buffer
        enterLifecycle()
        defer { exitLifecycle() }

        if lifecycleDelayMicroseconds > 0 {
            usleep(lifecycleDelayMicroseconds)
        }

        let triggerNow: Bool = {
            lock.lock()
            defer { lock.unlock() }
            if !running || stopped {
                playWhileStoppedCountStorage += 1
            }
            scheduleCountStorage += 1
            completionHandler = onComplete
            return scheduleTriggersCompletionSynchronously
        }()

        onScheduled?()
        if triggerNow {
            onComplete()
        }
    }

    func reconnect(format: AVAudioFormat) throws {
        _ = format
        enterLifecycle()
        exitLifecycle()
    }

    func pause() {
        enterLifecycle()
        defer { exitLifecycle() }

        lock.lock()
        pauseCountStorage += 1
        lock.unlock()
    }

    func resume() throws {
        enterLifecycle()
        defer { exitLifecycle() }

        if lifecycleDelayMicroseconds > 0 {
            usleep(lifecycleDelayMicroseconds)
        }

        lock.lock()
        defer { lock.unlock() }
        if shouldFailResumeStorage {
            throw NSError(domain: "MockSynthesisAudioPlaybackSession", code: 1)
        }
        if stopped || !running {
            playWhileStoppedCountStorage += 1
        }
        resumeCountStorage += 1
    }

    func stop() {
        enterLifecycle()
        defer { exitLifecycle() }

        let synchronousCompletion: (@Sendable () -> Void)? = {
            lock.lock()
            defer { lock.unlock() }
            running = false
            stopped = true
            stopCountStorage += 1
            guard stopTriggersCompletionSynchronously else { return nil }
            let handler = completionHandler
            completionHandler = nil
            return handler
        }()

        synchronousCompletion?()
    }

    func triggerCompletion() {
        let handler: (@Sendable () -> Void)? = {
            lock.lock()
            defer { lock.unlock() }
            let current = completionHandler
            completionHandler = nil
            return current
        }()
        handler?()
    }

    private func enterLifecycle() {
        lock.lock()
        inFlightLifecycleCalls += 1
        if inFlightLifecycleCalls > 1 {
            concurrentAccessCountStorage += 1
        }
        lock.unlock()
    }

    private func exitLifecycle() {
        lock.lock()
        inFlightLifecycleCalls -= 1
        lock.unlock()
    }
}
