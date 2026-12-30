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

    // MARK: - Helpers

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
