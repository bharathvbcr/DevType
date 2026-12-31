import AVFAudio
import Foundation

/// Optional on-device speech synthesis floor backed by macOS `AVSpeechSynthesizer`.
///
/// Advertises `privacyRoute: .onDeviceOnly` and restricts voice selection strictly to built-in
/// Apple system voices (`com.apple.*`), excluding third-party `AVSpeechSynthesisProviderAudioUnit`
/// extensions so text never leaves the Apple on-device voice boundary.
public final class AppleSpeechSynthesizerAdapter: SpeechSynthesizer, @unchecked Sendable {
    typealias VoiceCatalogProvider = @Sendable () -> [SynthesisVoiceCandidate]
    typealias BufferRenderer = @Sendable (
        _ text: String,
        _ voiceIdentifier: String,
        _ rate: Float,
        _ onBuffer: @escaping @Sendable (AVAudioBuffer) -> Void
    ) -> (@Sendable () -> Void)?

    public let descriptor: SynthesisProviderDescriptor

    private let safetyGate: SynthesisSafetyGate
    private let maximumResponseBytes: Int
    private let voiceCatalogProvider: VoiceCatalogProvider
    private let bufferRenderer: BufferRenderer
    private let lock = NSLock()
    private var activeSessions: [VoiceSessionID: ActiveSynthesisSession] = [:]

    public convenience init(
        safetyGate: SynthesisSafetyGate = .live,
        maximumResponseBytes: Int = LocalEndpointSecurity.maximumSynthesisResponseBytes
    ) {
        self.init(
            safetyGate: safetyGate,
            maximumResponseBytes: maximumResponseBytes,
            voiceCatalogProvider: {
                AVSpeechSynthesisVoice.speechVoices().map(SynthesisVoiceCandidate.init(voice:))
            },
            bufferRenderer: AVSpeechSynthesizerBackend.renderBuffers
        )
    }

    init(
        safetyGate: SynthesisSafetyGate = .live,
        maximumResponseBytes: Int = LocalEndpointSecurity.maximumSynthesisResponseBytes,
        voiceCatalogProvider: @escaping VoiceCatalogProvider,
        bufferRenderer: @escaping BufferRenderer
    ) {
        self.safetyGate = safetyGate
        self.maximumResponseBytes = maximumResponseBytes
        self.voiceCatalogProvider = voiceCatalogProvider
        self.bufferRenderer = bufferRenderer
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
            OnDeviceVoiceFilter.isPermitted(SynthesisVoiceCandidate(voice: voice))
        }
    }

    /// Maps a synthesis speed multiplier (where `1.0` is normal speed) onto Apple's
    /// `AVSpeechUtterance` rate scale, clamping to `[AVSpeechUtteranceMinimumSpeechRate,
    /// AVSpeechUtteranceMaximumSpeechRate]`. Non-finite or non-positive speeds fall back to
    /// `AVSpeechUtteranceDefaultSpeechRate`.
    public static func utteranceRate(forSpeed speed: Double) -> Float {
        guard speed.isFinite, speed > 0 else {
            return AVSpeechUtteranceDefaultSpeechRate
        }
        let scaled = AVSpeechUtteranceDefaultSpeechRate * Float(speed)
        return min(max(scaled, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    }

    /// Normalizes a request's `voiceID` for `OnDeviceVoiceFilter.resolveVoice`.
    ///
    /// When `VoiceSynthesisCoordinator` falls back from `LocalNeuralTTSProvider`, `request.voiceID`
    /// may carry a non-dotted neural voice name such as `af_heart` or `en_US-lessac-medium`.
    /// Those map cleanly to `nil` so `OnDeviceVoiceFilter` picks the best admitted Apple voice for
    /// the locale, whereas explicit reverse-DNS bundle IDs (e.g. `com.thirdparty.*`) and malformed
    /// identifiers containing whitespace, control characters, or path separators are forwarded so
    /// `OnDeviceVoiceFilter.resolveVoice` fails closed with `.voiceNotPermitted`.
    static func preferredAppleVoiceIdentifier(for requestVoiceID: String) -> String? {
        let trimmed = requestVoiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        let hasDisallowedCharacters = trimmed.unicodeScalars.contains { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
                || scalar == "/"
                || scalar == "\\"
        }
        if !hasDisallowedCharacters && !trimmed.contains(".") {
            return nil
        }
        return trimmed
    }

    public func probe() async -> ProviderReadiness {
        let voices = OnDeviceVoiceFilter.admittedVoices(
            from: voiceCatalogProvider(),
            privacyRoute: .onDeviceOnly,
            descriptor: descriptor
        )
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
        OnDeviceVoiceFilter.admittedVoices(
            from: voiceCatalogProvider(),
            privacyRoute: .onDeviceOnly,
            descriptor: descriptor
        ).map { voice in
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

        let voice: SynthesisVoiceCandidate
        switch OnDeviceVoiceFilter.resolveVoice(
            preferredIdentifier: Self.preferredAppleVoiceIdentifier(for: request.voiceID),
            candidates: voiceCatalogProvider(),
            preferredLanguage: request.locale.identifier,
            privacyRoute: request.privacyRoute,
            descriptor: descriptor
        ) {
        case .success(let resolved):
            voice = resolved
        case .failure(.voiceNotPermitted):
            throw VoiceFailure(
                stage: .synthesis,
                code: .synthesisVoiceNotPermitted,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .retryWithOtherProvider,
                redactedDetail: "Requested voice identifier is not permitted for on-device synthesis"
            )
        case .failure(.privacyRouteDenied):
            throw VoiceFailure(
                stage: .synthesis,
                code: .noReadyProvider,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .retryWithOtherProvider,
                redactedDetail: "Active privacy route refuses on-device synthesis"
            )
        case .failure:
            throw VoiceFailure(
                stage: .synthesis,
                code: .modelNotFound,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .retryWithOtherProvider,
                redactedDetail: "No built-in Apple on-device voice available"
            )
        }

        let startTime = Date()
        let remainingBudget = request.deadline.timeIntervalSince(startTime)
        guard remainingBudget > 0 else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .requestTimeout,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .retryWithOtherProvider,
                redactedDetail: "Apple on-device synthesis deadline expired before rendering"
            )
        }

        let rate = Self.utteranceRate(forSpeed: request.speed)
        let session = ActiveSynthesisSession(
            providerID: descriptor.id,
            maximumResponseBytes: maximumResponseBytes
        )
        register(session, for: request.sessionID)
        defer { unregister(session, for: request.sessionID) }

        let providerID = descriptor.id
        let sleepNanos = Self.sleepNanoseconds(for: remainingBudget)
        let deadlineTask = Task {
            do {
                try await Task.sleep(nanoseconds: sleepNanos)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            session.fail(VoiceFailure(
                stage: .synthesis,
                code: .requestTimeout,
                providerID: providerID,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .retryWithOtherProvider,
                redactedDetail: "Apple on-device synthesis timed out"
            ))
        }
        defer { deadlineTask.cancel() }

        let rendered: RenderedPCM = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard session.attachContinuation(continuation) else {
                    return
                }
                guard let stopHandler = bufferRenderer(request.text, voice.identifier, rate, { buffer in
                    session.handleBuffer(buffer)
                }) else {
                    session.fail(VoiceFailure(
                        stage: .synthesis,
                        code: .modelNotFound,
                        providerID: descriptor.id,
                        retryClass: .afterUserAction,
                        artifactState: .absent,
                        userAction: .retryWithOtherProvider,
                        redactedDetail: "Selected Apple on-device voice is no longer available"
                    ))
                    return
                }
                session.attachStopHandler(stopHandler)
            }
        } onCancel: {
            session.cancel()
        }

        let format: SynthesizedAudioFormat = rendered.isFloat
            ? .pcmFloat32(sampleRate: rendered.sampleRate, channels: rendered.channels)
            : .pcm16(sampleRate: rendered.sampleRate, channels: rendered.channels)

        let validated = try SynthesisAudioValidator.validate(
            data: rendered.data,
            format: format,
            maximumBytes: maximumResponseBytes
        )
        let latencyMs = Date().timeIntervalSince(startTime) * 1_000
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
        let session: ActiveSynthesisSession? = {
            lock.lock()
            defer { lock.unlock() }
            return activeSessions.removeValue(forKey: sessionID)
        }()
        session?.cancel()
    }

    private func register(_ session: ActiveSynthesisSession, for sessionID: VoiceSessionID) {
        lock.lock()
        activeSessions[sessionID] = session
        lock.unlock()
    }

    private func unregister(_ session: ActiveSynthesisSession, for sessionID: VoiceSessionID) {
        lock.lock()
        if activeSessions[sessionID] === session {
            activeSessions.removeValue(forKey: sessionID)
        }
        lock.unlock()
    }

    private static func sleepNanoseconds(for interval: TimeInterval) -> UInt64 {
        guard interval.isFinite, interval > 0 else { return 0 }
        let scaled = interval * 1_000_000_000
        let cap: Double = 1_000_000_000_000_000_000
        if scaled >= cap {
            return 1_000_000_000_000_000_000
        }
        return max(1, UInt64(scaled))
    }
}

private struct RenderedPCM: Sendable {
    let data: Data
    let sampleRate: Double
    let channels: Int
    let isFloat: Bool
    let bitsPerSample: Int
}

private final class ActiveSynthesisSession: @unchecked Sendable {
    private let providerID: String
    private let maximumResponseBytes: Int
    private let stateLock = NSLock()

    private var accumulated = Data()
    private var sampleRate: Double = 0
    private var channels = 0
    private var isFloat = true
    private var bitsPerSample = 32
    private var cancelled = false
    private var failed = false
    private var resumed = false
    private var pendingFailure: Error?
    private var continuation: CheckedContinuation<RenderedPCM, Error>?
    private var stopHandler: (@Sendable () -> Void)?

    init(providerID: String, maximumResponseBytes: Int) {
        self.providerID = providerID
        self.maximumResponseBytes = maximumResponseBytes
    }

    func attachContinuation(_ continuation: CheckedContinuation<RenderedPCM, Error>) -> Bool {
        stateLock.lock()
        if cancelled || Task.isCancelled {
            cancelled = true
            resumed = true
            stateLock.unlock()
            continuation.resume(throwing: CancellationError())
            return false
        }
        if let pendingFailure {
            resumed = true
            self.pendingFailure = nil
            stateLock.unlock()
            continuation.resume(throwing: pendingFailure)
            return false
        }
        self.continuation = continuation
        stateLock.unlock()
        return true
    }

    func attachStopHandler(_ stop: @escaping @Sendable () -> Void) {
        let shouldStopImmediately: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            if cancelled || failed {
                return true
            }
            if resumed {
                return false
            }
            stopHandler = stop
            return false
        }()
        if shouldStopImmediately {
            stop()
        }
    }

    func cancel() {
        let (stop, activeContinuation): ((@Sendable () -> Void)?, CheckedContinuation<RenderedPCM, Error>?) = {
            stateLock.lock()
            defer { stateLock.unlock() }
            cancelled = true
            let currentStop = stopHandler
            stopHandler = nil
            guard !resumed, let currentContinuation = continuation else {
                return (currentStop, nil)
            }
            resumed = true
            continuation = nil
            return (currentStop, currentContinuation)
        }()
        stop?()
        activeContinuation?.resume(throwing: CancellationError())
    }

    func fail(_ error: Error) {
        let (stop, activeContinuation): ((@Sendable () -> Void)?, CheckedContinuation<RenderedPCM, Error>?) = {
            stateLock.lock()
            defer { stateLock.unlock() }
            if resumed {
                return (nil, nil)
            }
            failed = true
            let currentStop = stopHandler
            stopHandler = nil
            guard let currentContinuation = continuation else {
                if pendingFailure == nil {
                    pendingFailure = error
                }
                return (currentStop, nil)
            }
            resumed = true
            continuation = nil
            return (currentStop, currentContinuation)
        }()
        stop?()
        activeContinuation?.resume(throwing: error)
    }

    func handleBuffer(_ buffer: AVAudioBuffer) {
        guard let pcm = buffer as? AVAudioPCMBuffer else { return }
        let frameLength = Int(pcm.frameLength)
        if frameLength == 0 {
            let outcome: (CheckedContinuation<RenderedPCM, Error>, Result<RenderedPCM, Error>)? = {
                stateLock.lock()
                defer { stateLock.unlock() }
                guard !cancelled, !failed, !resumed, let currentContinuation = continuation else {
                    return nil
                }
                resumed = true
                continuation = nil
                stopHandler = nil
                if accumulated.isEmpty {
                    return (
                        currentContinuation,
                        .failure(VoiceFailure(
                            stage: .synthesis,
                            code: .audioEncodingFailed,
                            providerID: providerID,
                            retryClass: .none,
                            artifactState: .absent,
                            redactedDetail: "Apple synthesis produced empty audio"
                        ))
                    )
                }
                return (
                    currentContinuation,
                    .success(RenderedPCM(
                        data: accumulated,
                        sampleRate: sampleRate,
                        channels: channels,
                        isFloat: isFloat,
                        bitsPerSample: bitsPerSample
                    ))
                )
            }()
            if let (currentContinuation, result) = outcome {
                currentContinuation.resume(with: result)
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

        let overflowed: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            guard !cancelled, !failed, !resumed else {
                return false
            }
            if sampleRate == 0 {
                sampleRate = sr
                channels = chCount
                isFloat = pcm.floatChannelData != nil
                bitsPerSample = isFloat ? 32 : 16
            }
            if accumulated.count + chunk.count > maximumResponseBytes {
                return true
            }
            accumulated.append(chunk)
            return false
        }()

        if overflowed {
            fail(VoiceFailure(
                stage: .synthesis,
                code: .audioEncodingFailed,
                providerID: providerID,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "On-device synthesis exceeded memory ceiling"
            ))
        }
    }
}
