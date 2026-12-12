import Foundation
import AVFoundation

/// Converts captured audio into the format `whisper.cpp` reads natively.
///
/// Capture writes CAF, but whisper.cpp's own decoding path is 16 kHz mono 16-bit PCM WAV —
/// anything else depends on how the server was built and which decoders were linked in.
/// Converting here means the engine works against a stock `brew install whisper-cpp`
/// server rather than only against one built with extra codecs.
public enum WhisperAudioPayload {
    /// 16 kHz mono Int16 uses 32,000 bytes/second, so this permits roughly 35 minutes while
    /// preventing an unbounded hands-free capture from being materialized in process memory.
    public static let maximumWAVBytes = 64 * 1024 * 1024
    /// 16 kHz mono Float32 sample budget (~35 minutes) matching `maximumWAVBytes`.
    public static let maximumPCM16kFloatSamples = 16_000 * 60 * 35
    private static let wavHeaderBytes = 44

    /// Reads `url` and returns normalized 16 kHz mono 32-bit float PCM samples suitable for
    /// passing directly to `whisper_full`.
    public static func pcmFloat32_16kMono(
        from url: URL,
        maximumSamples: Int = maximumPCM16kFloatSamples
    ) throws -> [Float] {
        guard maximumSamples > 0 else {
            throw oversizedPayloadFailure()
        }
        let file = try AVAudioFile(forReading: url)

        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        ) else {
            throw VoiceFailure(
                stage: .recognition,
                code: .audioEncodingFailed,
                redactedDetail: "Could not construct the 16 kHz mono Float32 target format"
            )
        }

        guard let converter = AVAudioConverter(from: file.processingFormat, to: target) else {
            throw VoiceFailure(
                stage: .recognition,
                code: .audioEncodingFailed,
                redactedDetail: "No conversion path from the capture format to 16 kHz mono Float32"
            )
        }

        var samples: [Float] = []
        let sourceFrames = AVAudioFrameCount(4096)
        var reachedEnd = false

        while !reachedEnd {
            guard let output = AVAudioPCMBuffer(
                pcmFormat: target,
                frameCapacity: AVAudioFrameCount(
                    Double(sourceFrames) * target.sampleRate / file.processingFormat.sampleRate + 1024
                )
            ) else { break }

            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                guard !reachedEnd,
                      let input = AVAudioPCMBuffer(
                        pcmFormat: file.processingFormat,
                        frameCapacity: sourceFrames
                      ) else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: input, frameCount: sourceFrames)
                } catch {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if input.frameLength == 0 {
                    reachedEnd = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return input
            }

            if let conversionError {
                throw VoiceFailure(
                    stage: .recognition,
                    code: .audioEncodingFailed,
                    redactedDetail: conversionError.localizedDescription
                )
            }

            if output.frameLength > 0, let channel = output.floatChannelData {
                let count = Int(output.frameLength)
                guard samples.count <= maximumSamples,
                      count <= maximumSamples - samples.count else {
                    throw oversizedPayloadFailure()
                }
                samples.append(contentsOf: UnsafeBufferPointer(start: channel[0], count: count))
            }

            if status == .endOfStream || (status == .inputRanDry && output.frameLength == 0) {
                break
            }
        }

        return samples
    }

    /// Reads `url` and returns 16 kHz mono 16-bit PCM WAV bytes.
    public static func wav16kMono(
        from url: URL,
        maximumWAVBytes: Int = maximumWAVBytes
    ) throws -> Data {
        guard maximumWAVBytes >= wavHeaderBytes else {
            throw oversizedPayloadFailure()
        }
        let file = try AVAudioFile(forReading: url)

        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16000,
            channels: 1,
            interleaved: true
        ) else {
            throw VoiceFailure(
                stage: .recognition,
                code: .audioEncodingFailed,
                redactedDetail: "Could not construct the 16 kHz mono target format"
            )
        }

        guard let converter = AVAudioConverter(from: file.processingFormat, to: target) else {
            throw VoiceFailure(
                stage: .recognition,
                code: .audioEncodingFailed,
                redactedDetail: "No conversion path from the capture format to 16 kHz mono"
            )
        }

        var samples = Data()
        let sourceFrames = AVAudioFrameCount(4096)
        var reachedEnd = false

        while !reachedEnd {
            guard let output = AVAudioPCMBuffer(
                pcmFormat: target,
                frameCapacity: AVAudioFrameCount(
                    Double(sourceFrames) * target.sampleRate / file.processingFormat.sampleRate + 1024
                )
            ) else { break }

            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                guard !reachedEnd,
                      let input = AVAudioPCMBuffer(
                        pcmFormat: file.processingFormat,
                        frameCapacity: sourceFrames
                      ) else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: input, frameCount: sourceFrames)
                } catch {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if input.frameLength == 0 {
                    reachedEnd = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return input
            }

            if let conversionError {
                throw VoiceFailure(
                    stage: .recognition,
                    code: .audioEncodingFailed,
                    redactedDetail: conversionError.localizedDescription
                )
            }

            if output.frameLength > 0, let channel = output.int16ChannelData {
                let outputByteCount = Int(output.frameLength) * MemoryLayout<Int16>.size
                let maximumPCMBytes = maximumWAVBytes - wavHeaderBytes
                guard samples.count <= maximumPCMBytes,
                      outputByteCount <= maximumPCMBytes - samples.count else {
                    throw oversizedPayloadFailure()
                }
                samples.append(
                    UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength))
                        .withMemoryRebound(to: UInt8.self) { Data($0) }
                )
            }

            if status == .endOfStream || (status == .inputRanDry && output.frameLength == 0) {
                break
            }
        }

        return wavContainer(pcm: samples, sampleRate: 16000, channels: 1, bitsPerSample: 16)
    }

    private static func oversizedPayloadFailure() -> VoiceFailure {
        VoiceFailure(
            stage: .recognition,
            code: .captureBackpressure,
            retryClass: .afterUserAction,
            artifactState: .durable,
            userAction: .retryWithOtherProvider,
            redactedDetail: "Converted Whisper audio exceeded the local payload budget"
        )
    }

    /// Wraps raw PCM in a canonical 44-byte RIFF/WAVE header.
    static func wavContainer(
        pcm: Data,
        sampleRate: Int32,
        channels: Int16,
        bitsPerSample: Int16
    ) -> Data {
        var header = Data()
        let byteRate = sampleRate * Int32(channels) * Int32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)

        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }

        header.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + pcm.count))
        header.append(contentsOf: Array("WAVE".utf8))
        header.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16))              // PCM subchunk size
        append(UInt16(1))               // PCM format
        append(UInt16(channels))
        append(UInt32(sampleRate))
        append(UInt32(byteRate))
        append(UInt16(blockAlign))
        append(UInt16(bitsPerSample))
        header.append(contentsOf: Array("data".utf8))
        append(UInt32(pcm.count))

        return header + pcm
    }
}
