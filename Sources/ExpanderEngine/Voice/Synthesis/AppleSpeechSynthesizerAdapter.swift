import AVFAudio
import Foundation

/// Optional on-device speech synthesis floor backed by macOS `AVSpeechSynthesizer`.
///
/// Advertises `privacyRoute: .onDeviceOnly` and restricts voice selection strictly to built-in
/// Apple system voices (`com.apple.*`), excluding third-party `AVSpeechSynthesisProviderAudioUnit`
/// extensions so text never leaves the Apple on-device voice boundary.
public final class AppleSpeechSynthesizerAdapter: SpeechSynthesizer, @unchecked Sendable {
    public let descriptor: SynthesisProviderDescriptor

    private let safetyGate: SynthesisSafetyGate
    private let maximumResponseBytes: Int
    private let lock = NSLock()
    private var activeSynthesizers: [VoiceSessionID: AVSpeechSynthesizer] = [:]

    public init(
        safetyGate: SynthesisSafetyGate = .live,
        maximumResponseBytes: Int = LocalEndpointSecurity.maximumSynthesisResponseBytes
    ) {
        self.safetyGate = safetyGate
        self.maximumResponseBytes = maximumResponseBytes
        self.descriptor = SynthesisProviderDescriptor(
            id: SynthesisProviderRegistry.ProviderID.appleSpeechSynthesis,
            displayName: "Apple Speech Synthesis",
            modelVersion: "system",
            privacyRoute: .onDeviceOnly,
            supportsVoiceCatalog: true,
            supportsStreaming: false
        )
    }

    /// Returns only built-in Apple voices, excluding third-party audio-unit synthesis extensions.
    public static func systemOnDeviceVoices() -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { voice in
            voice.identifier.hasPrefix("com.apple.")
        }
    }

    public func probe() async -> ProviderReadiness {
        let voices = Self.systemOnDeviceVoices()
        guard !voices.isEmpty else {
            return .incompatible(reason: .modelNotFound)
        }
        let evidence = ProviderEvidence(
            providerID: descriptor.id,
            modelVersion: descriptor.modelVersion,
            probeTimestamp: Date(),
            capabilities: ["onDeviceSynthesis"]
        )
        return .ready(evidence)
    }

    public func availableVoices() async -> [SynthesisVoiceDescriptor] {
        Self.systemOnDeviceVoices().map { voice in
            SynthesisVoiceDescriptor(
                id: voice.identifier,
                displayName: voice.name,
                localeIdentifier: voice.language,
                providerID: descriptor.id
            )
        }
    }

    public func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio {
        guard request.privacyRoute.permits(descriptor.privacyRoute) else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .noReadyProvider,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .retryWithOtherProvider,
                redactedDetail: "Active privacy route refuses on-device synthesis"
            )
        }

        try safetyGate.validate(text: request.text, providerID: descriptor.id)
        try Task.checkCancellation()

        let voices = Self.systemOnDeviceVoices()
        let selectedVoice = voices.first(where: { $0.identifier == request.voiceID })
            ?? voices.first(where: { $0.language == request.locale.identifier })
            ?? voices.first

        guard let voice = selectedVoice else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .modelNotFound,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                redactedDetail: "No built-in Apple on-device voice available"
            )
        }

        let startTime = Date()
        let utterance = AVSpeechUtterance(string: request.text)
        utterance.voice = voice
        let synthesizer = AVSpeechSynthesizer()
        register(synthesizer, for: request.sessionID)
        defer { unregister(for: request.sessionID) }

        let rendered: (data: Data, sampleRate: Double, channels: Int, isFloat: Bool, bitsPerSample: Int) =
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let stateLock = NSLock()
                    var accumulated = Data()
                    var sampleRate: Double = 0
                    var channels = 0
                    var isFloat = true
                    var bitsPerSample = 32
                    var resumed = false

                    func finish(_ result: Result<(Data, Double, Int, Bool, Int), Error>) {
                        stateLock.lock()
                        guard !resumed else {
                            stateLock.unlock()
                            return
                        }
                        resumed = true
                        stateLock.unlock()
                        continuation.resume(with: result)
                    }

                    synthesizer.write(utterance) { buffer in
                        guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                        let frameLength = Int(pcm.frameLength)
                        if frameLength == 0 {
                            stateLock.lock()
                            let finalData = accumulated
                            let sr = sampleRate
                            let ch = channels
                            let fl = isFloat
                            let bps = bitsPerSample
                            stateLock.unlock()
                            if finalData.isEmpty {
                                finish(.failure(VoiceFailure(
                                    stage: .synthesis,
                                    code: .audioEncodingFailed,
                                    providerID: self.descriptor.id,
                                    retryClass: .none,
                                    artifactState: .absent,
                                    redactedDetail: "Apple synthesis produced empty audio"
                                )))
                            } else {
                                finish(.success((finalData, sr, ch, fl, bps)))
                            }
                            return
                        }

                        let format = pcm.format
                        let chCount = Int(format.channelCount)
                        let sr = format.sampleRate

                        var chunk = Data()
                        if let floatChannels = pcm.floatChannelData {
                            chunk.reserveCapacity(frameLength * chCount * MemoryLayout<Float>.size)
                            for frame in 0..<frameLength {
                                for ch in 0..<chCount {
                                    var sample = floatChannels[ch][frame]
                                    withUnsafeBytes(of: &sample) { chunk.append(contentsOf: $0) }
                                }
                            }
                        } else if let int16Channels = pcm.int16ChannelData {
                            chunk.reserveCapacity(frameLength * chCount * MemoryLayout<Int16>.size)
                            for frame in 0..<frameLength {
                                for ch in 0..<chCount {
                                    var sample = int16Channels[ch][frame]
                                    withUnsafeBytes(of: &sample) { chunk.append(contentsOf: $0) }
                                }
                            }
                        } else {
                            return
                        }

                        stateLock.lock()
                        if sampleRate == 0 {
                            sampleRate = sr
                            channels = chCount
                            isFloat = pcm.floatChannelData != nil
                            bitsPerSample = isFloat ? 32 : 16
                        }
                        if accumulated.count + chunk.count > self.maximumResponseBytes {
                            stateLock.unlock()
                            synthesizer.stopSpeaking(at: .immediate)
                            finish(.failure(VoiceFailure(
                                stage: .synthesis,
                                code: .audioEncodingFailed,
                                providerID: self.descriptor.id,
                                retryClass: .none,
                                artifactState: .absent,
                                redactedDetail: "On-device synthesis exceeded memory ceiling"
                            )))
                            return
                        }
                        accumulated.append(chunk)
                        stateLock.unlock()
                    }
                }
            } onCancel: {
                synthesizer.stopSpeaking(at: .immediate)
            }

        let format: SynthesizedAudioFormat = rendered.isFloat
            ? .pcmFloat32(sampleRate: rendered.sampleRate, channels: rendered.channels)
            : .pcm16(sampleRate: rendered.sampleRate, channels: rendered.channels)

        let validated = try SynthesisAudioValidator.validate(
            data: rendered.data,
            format: format,
            maximumBytes: maximumResponseBytes
        )
        let latencyMs = Date().timeIntervalSince(startTime) * 1000
        return SynthesizedAudio(
            data: rendered.data,
            format: format,
            sampleRate: validated.sampleRate,
            channelCount: validated.channelCount,
            bitsPerSample: validated.bitsPerSample,
            isFloatPCM: validated.isFloatPCM,
            pcmDataRange: validated.pcmDataRange,
            frameCount: validated.frameCount,
            providerID: descriptor.id,
            modelVersion: descriptor.modelVersion,
            voiceID: voice.identifier,
            latencyMs: latencyMs
        )
    }

    public func cancel(sessionID: VoiceSessionID) async {
        let synthesizer: AVSpeechSynthesizer? = {
            lock.lock()
            defer { lock.unlock() }
            return activeSynthesizers.removeValue(forKey: sessionID)
        }()
        synthesizer?.stopSpeaking(at: .immediate)
    }

    private func register(_ synthesizer: AVSpeechSynthesizer, for sessionID: VoiceSessionID) {
        lock.lock()
        activeSynthesizers[sessionID] = synthesizer
        lock.unlock()
    }

    private func unregister(for sessionID: VoiceSessionID) {
        lock.lock()
        activeSynthesizers.removeValue(forKey: sessionID)
        lock.unlock()
    }
}
