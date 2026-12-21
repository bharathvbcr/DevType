import Foundation

/// Audio payload format returned by a `SpeechSynthesizer` in memory.
public enum SynthesizedAudioFormat: Equatable, Sendable {
    case wav
    case pcm16(sampleRate: Double, channels: Int)
    case pcmFloat32(sampleRate: Double, channels: Int)

    public var requestFormatToken: String {
        switch self {
        case .wav: return "wav"
        case .pcm16, .pcmFloat32: return "pcm"
        }
    }
}

/// Metadata for a voice advertised by a synthesis provider.
public struct SynthesisVoiceDescriptor: Hashable, Codable, Sendable {
    public let id: String
    public let displayName: String
    public let localeIdentifier: String?
    public let providerID: String

    public init(
        id: String,
        displayName: String,
        localeIdentifier: String? = nil,
        providerID: String
    ) {
        self.id = id
        self.displayName = displayName
        self.localeIdentifier = localeIdentifier
        self.providerID = providerID
    }
}

/// Bounded in-memory synthesis request. Never carries secret metadata or disk paths.
public struct SynthesisRequest: Sendable {
    public let sessionID: VoiceSessionID
    public let text: String
    public let voiceID: String
    public let model: String
    public let locale: Locale
    public let speed: Double
    public let deadline: Date
    public let privacyRoute: PrivacyRoute
    public let expectedFormat: SynthesizedAudioFormat

    public init(
        sessionID: VoiceSessionID = VoiceSessionID(),
        text: String,
        voiceID: String = VoicePreferences.localTTSVoice,
        model: String = VoicePreferences.localTTSModel,
        locale: Locale = Locale.current,
        speed: Double = 1.0,
        deadline: Date = Date().addingTimeInterval(30.0),
        privacyRoute: PrivacyRoute = .localNetworkOnly,
        expectedFormat: SynthesizedAudioFormat = .wav
    ) {
        self.sessionID = sessionID
        self.text = text
        self.voiceID = voiceID
        self.model = model
        self.locale = locale
        self.speed = speed
        self.deadline = deadline
        self.privacyRoute = privacyRoute
        self.expectedFormat = expectedFormat
    }
}

/// Validated, bounded in-memory audio payload produced by a `SpeechSynthesizer`.
/// Zero disk persistence: audio bytes live only in memory for immediate playback.
public struct SynthesizedAudio: Sendable, Equatable {
    public let data: Data
    public let format: SynthesizedAudioFormat
    public let sampleRate: Double
    public let channelCount: Int
    public let bitsPerSample: Int
    public let isFloatPCM: Bool
    public let pcmDataRange: Range<Int>
    public let frameCount: Int
    public let providerID: String
    public let modelVersion: String
    public let voiceID: String
    public let latencyMs: Double

    public init(
        data: Data,
        format: SynthesizedAudioFormat,
        sampleRate: Double,
        channelCount: Int,
        bitsPerSample: Int,
        isFloatPCM: Bool,
        pcmDataRange: Range<Int>,
        frameCount: Int,
        providerID: String,
        modelVersion: String,
        voiceID: String,
        latencyMs: Double = 0
    ) {
        self.data = data
        self.format = format
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.bitsPerSample = bitsPerSample
        self.isFloatPCM = isFloatPCM
        self.pcmDataRange = pcmDataRange
        self.frameCount = frameCount
        self.providerID = providerID
        self.modelVersion = modelVersion
        self.voiceID = voiceID
        self.latencyMs = latencyMs
    }
}

/// Provider-neutral speech synthesis contract, mirroring `SpeechRecognizer`.
public protocol SpeechSynthesizer: Sendable {
    var descriptor: SynthesisProviderDescriptor { get }
    func probe() async -> ProviderReadiness
    func availableVoices() async -> [SynthesisVoiceDescriptor]
    func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio
    func cancel(sessionID: VoiceSessionID) async
}

/// Strict in-memory validator for WAV and raw PCM audio responses before decoding into
/// `AVAudioPCMBuffer`. Rejects truncated headers, unsupported encodings, absurd sample rates or
/// channel counts, and misaligned PCM frames without touching disk.
public enum SynthesisAudioValidator {
    public struct ValidatedLayout: Equatable, Sendable {
        public let sampleRate: Double
        public let channelCount: Int
        public let bitsPerSample: Int
        public let isFloatPCM: Bool
        public let pcmDataRange: Range<Int>
        public let frameCount: Int
    }

    public enum ValidationError: Error, Equatable, Sendable {
        case emptyPayload
        case payloadTooLarge
        case invalidWAVHeader
        case unsupportedAudioFormat(UInt16)
        case unsupportedSampleRate(Double)
        case unsupportedChannelCount(Int)
        case unsupportedBitDepth(Int)
        case missingDataChunk
        case unalignedPCMData
    }

    public static let minimumSampleRate: Double = 8_000
    public static let maximumSampleRate: Double = 192_000
    public static let minimumChannels = 1
    public static let maximumChannels = 8

    public static func validate(
        data: Data,
        format: SynthesizedAudioFormat,
        maximumBytes: Int = LocalEndpointSecurity.maximumSynthesisResponseBytes
    ) throws -> ValidatedLayout {
        guard !data.isEmpty else { throw ValidationError.emptyPayload }
        guard data.count <= maximumBytes else { throw ValidationError.payloadTooLarge }

        switch format {
        case .wav:
            return try validateWAV(data)
        case .pcm16(let sampleRate, let channels):
            return try validateRawPCM(
                data: data,
                sampleRate: sampleRate,
                channels: channels,
                bitsPerSample: 16,
                isFloat: false
            )
        case .pcmFloat32(let sampleRate, let channels):
            return try validateRawPCM(
                data: data,
                sampleRate: sampleRate,
                channels: channels,
                bitsPerSample: 32,
                isFloat: true
            )
        }
    }

    private static func validateRawPCM(
        data: Data,
        sampleRate: Double,
        channels: Int,
        bitsPerSample: Int,
        isFloat: Bool
    ) throws -> ValidatedLayout {
        guard sampleRate.isFinite,
              sampleRate >= minimumSampleRate,
              sampleRate <= maximumSampleRate else {
            throw ValidationError.unsupportedSampleRate(sampleRate)
        }
        guard (minimumChannels...maximumChannels).contains(channels) else {
            throw ValidationError.unsupportedChannelCount(channels)
        }
        let bytesPerSample = bitsPerSample / 8
        let frameSize = bytesPerSample * channels
        guard frameSize > 0, data.count >= frameSize, data.count % frameSize == 0 else {
            throw ValidationError.unalignedPCMData
        }
        return ValidatedLayout(
            sampleRate: sampleRate,
            channelCount: channels,
            bitsPerSample: bitsPerSample,
            isFloatPCM: isFloat,
            pcmDataRange: 0..<data.count,
            frameCount: data.count / frameSize
        )
    }

    private static func validateWAV(_ data: Data) throws -> ValidatedLayout {
        // Minimum RIFF/WAVE header is 12 bytes ("RIFF" + size + "WAVE").
        guard data.count >= 44 else { throw ValidationError.invalidWAVHeader }
        guard ascii(data, offset: 0, length: 4) == "RIFF",
              ascii(data, offset: 8, length: 4) == "WAVE" else {
            throw ValidationError.invalidWAVHeader
        }

        var offset = 12
        var foundFmt = false
        var audioFormat: UInt16 = 0
        var channels = 0
        var sampleRate: Double = 0
        var bitsPerSample = 0
        var dataRange: Range<Int>?

        while offset + 8 <= data.count {
            let chunkID = ascii(data, offset: offset, length: 4)
            let chunkSize = Int(readUInt32LE(data, offset: offset + 4))
            let bodyStart = offset + 8
            guard chunkSize >= 0, bodyStart <= data.count else {
                throw ValidationError.invalidWAVHeader
            }

            // Streaming WAV servers sometimes write 0xFFFFFFFF as the data chunk length.
            let availableBytes = data.count - bodyStart
            let effectiveSize: Int
            if chunkID == "data" && UInt32(truncatingIfNeeded: chunkSize) == UInt32.max {
                effectiveSize = availableBytes
            } else {
                guard chunkSize <= availableBytes else {
                    throw ValidationError.invalidWAVHeader
                }
                effectiveSize = chunkSize
            }

            if chunkID == "fmt " {
                guard effectiveSize >= 16 else { throw ValidationError.invalidWAVHeader }
                audioFormat = readUInt16LE(data, offset: bodyStart)
                channels = Int(readUInt16LE(data, offset: bodyStart + 2))
                sampleRate = Double(readUInt32LE(data, offset: bodyStart + 4))
                bitsPerSample = Int(readUInt16LE(data, offset: bodyStart + 14))
                foundFmt = true
            } else if chunkID == "data" {
                dataRange = bodyStart..<(bodyStart + effectiveSize)
                break
            }

            // RIFF chunks are word-aligned (padded to even length).
            let paddedSize = effectiveSize + (effectiveSize % 2)
            guard paddedSize <= data.count - bodyStart else { break }
            offset = bodyStart + paddedSize
        }

        guard foundFmt else { throw ValidationError.invalidWAVHeader }
        guard let pcmRange = dataRange, !pcmRange.isEmpty else {
            throw ValidationError.missingDataChunk
        }

        let isFloat: Bool
        switch audioFormat {
        case 1:
            isFloat = false
            guard bitsPerSample == 16 || bitsPerSample == 32 else {
                throw ValidationError.unsupportedBitDepth(bitsPerSample)
            }
        case 3:
            isFloat = true
            guard bitsPerSample == 32 else {
                throw ValidationError.unsupportedBitDepth(bitsPerSample)
            }
        default:
            throw ValidationError.unsupportedAudioFormat(audioFormat)
        }

        guard sampleRate.isFinite,
              sampleRate >= minimumSampleRate,
              sampleRate <= maximumSampleRate else {
            throw ValidationError.unsupportedSampleRate(sampleRate)
        }
        guard (minimumChannels...maximumChannels).contains(channels) else {
            throw ValidationError.unsupportedChannelCount(channels)
        }

        let frameSize = (bitsPerSample / 8) * channels
        guard frameSize > 0, pcmRange.count >= frameSize, pcmRange.count % frameSize == 0 else {
            throw ValidationError.unalignedPCMData
        }

        return ValidatedLayout(
            sampleRate: sampleRate,
            channelCount: channels,
            bitsPerSample: bitsPerSample,
            isFloatPCM: isFloat,
            pcmDataRange: pcmRange,
            frameCount: pcmRange.count / frameSize
        )
    }

    private static func ascii(_ data: Data, offset: Int, length: Int) -> String {
        let slice = data.subdata(in: offset..<(offset + length))
        return String(data: slice, encoding: .ascii) ?? ""
    }

    private static func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        let b0 = UInt16(data[offset])
        let b1 = UInt16(data[offset + 1]) << 8
        return b0 | b1
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1]) << 8
        let b2 = UInt32(data[offset + 2]) << 16
        let b3 = UInt32(data[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }
}
