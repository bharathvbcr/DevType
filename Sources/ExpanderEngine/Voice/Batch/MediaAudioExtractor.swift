import AVFoundation
import CoreMedia
import CryptoKit
import Foundation

/// Extracts normalized 16 kHz mono 16-bit PCM WAV audio from audio files and video containers.
public protocol MediaAudioExtracting: Sendable {
    func extract(from sourceURL: URL, into scratchDirectory: URL) async throws -> AudioArtifact
}

/// Decodes audio files and video containers (MP4, MOV, M4V, M4A, MP3, WAV, etc.) into temporary
/// 16 kHz mono 16-bit PCM WAV artifacts using `AVAssetReader`. Never requires microphone access.
public struct MediaAudioExtractor: MediaAudioExtracting {
    public static let targetSampleRate: Double = 16_000
    public static let targetChannelCount: Int = 1
    public static let targetBitsPerSample: Int = 16
    public static let wavHeaderBytes: Int = 44

    /// File extensions accepted for drag-and-drop and Finder "Open With" batch transcription.
    public static let supportedFileExtensions: Set<String> = [
        "mp4", "mov", "m4v",
        "m4a", "mp3", "wav", "caf", "aac", "aiff", "aif", "flac", "ogg", "opus", "webm", "mkv"
    ]

    public init() {}

    /// Returns `true` when `url` is a local file URL with a supported audio or video extension.
    public static func isSupportedMediaURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        return !ext.isEmpty && supportedFileExtensions.contains(ext)
    }

    public func extract(from sourceURL: URL, into scratchDirectory: URL) async throws -> AudioArtifact {
        try Task.checkCancellation()

        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw VoiceFailure(
                stage: .audioCapture,
                code: .audioEncodingFailed,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Source media file does not exist"
            )
        }

        let asset = AVURLAsset(url: sourceURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        try Task.checkCancellation()

        guard let audioTrack = audioTracks.first else {
            throw VoiceFailure(
                stage: .audioCapture,
                code: .zeroFramesCaptured,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Media container does not contain an audio track"
            )
        }

        return try Self.extractTrack(
            asset: asset,
            audioTrack: audioTrack,
            into: scratchDirectory
        )
    }

    /// Runs `AVAssetReader` synchronously to stream decoded PCM directly to disk without holding
    /// the entire waveform in memory.
    private static func extractTrack(
        asset: AVURLAsset,
        audioTrack: AVAssetTrack,
        into scratchDirectory: URL
    ) throws -> AudioArtifact {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw VoiceFailure(
                stage: .audioCapture,
                code: .audioEncodingFailed,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Could not initialize AVAssetReader: \(error.localizedDescription)"
            )
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: targetChannelCount,
            AVLinearPCMBitDepthKey: targetBitsPerSample,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        let trackOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: outputSettings)
        trackOutput.alwaysCopiesSampleData = false

        guard reader.canAdd(trackOutput) else {
            throw VoiceFailure(
                stage: .audioCapture,
                code: .audioEncodingFailed,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "AVAssetReader rejected 16 kHz mono PCM output configuration"
            )
        }
        reader.add(trackOutput)

        try FileManager.default.createDirectory(
            at: scratchDirectory,
            withIntermediateDirectories: true
        )
        let outputURL = scratchDirectory
            .appendingPathComponent("extracted-\(UUID().uuidString).wav")

        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil) else {
            throw VoiceFailure(
                stage: .audioFinalization,
                code: .diskFull,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .freeDiskSpace,
                redactedDetail: "Could not create temporary WAV output file"
            )
        }

        var succeeded = false
        defer {
            if !succeeded {
                reader.cancelReading()
                try? FileManager.default.removeItem(at: outputURL)
            }
        }

        let handle = try FileHandle(forUpdating: outputURL)
        defer { try? handle.close() }

        let placeholderHeader = Self.wavHeader(
            pcmByteCount: 0,
            sampleRate: Int32(targetSampleRate),
            channels: Int16(targetChannelCount),
            bitsPerSample: Int16(targetBitsPerSample)
        )
        try handle.write(contentsOf: placeholderHeader)

        guard reader.startReading() else {
            throw VoiceFailure(
                stage: .audioCapture,
                code: .audioEncodingFailed,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: reader.error?.localizedDescription ?? "AVAssetReader failed to start"
            )
        }

        var hasher = SHA256()
        var totalPCMBytes: UInt64 = 0
        let maxWAVPCMBytes = UInt64(UInt32.max) - UInt64(wavHeaderBytes)

        while let sampleBuffer = trackOutput.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                continue
            }
            let length = CMBlockBufferGetDataLength(blockBuffer)
            guard length > 0 else { continue }

            var chunk = Data(count: length)
            let copyStatus = chunk.withUnsafeMutableBytes { rawBuffer -> OSStatus in
                guard let baseAddress = rawBuffer.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
                return CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: length,
                    destination: baseAddress
                )
            }
            guard copyStatus == kCMBlockBufferNoErr else {
                throw VoiceFailure(
                    stage: .audioFinalization,
                    code: .audioEncodingFailed,
                    retryClass: .none,
                    artifactState: .partial,
                    redactedDetail: "CMBlockBufferCopyDataBytes failed with status \(copyStatus)"
                )
            }

            guard totalPCMBytes <= maxWAVPCMBytes,
                  UInt64(length) <= maxWAVPCMBytes - totalPCMBytes else {
                throw VoiceFailure(
                    stage: .audioFinalization,
                    code: .captureBackpressure,
                    retryClass: .none,
                    artifactState: .partial,
                    redactedDetail: "Extracted PCM audio exceeded maximum WAV container size"
                )
            }

            try handle.write(contentsOf: chunk)
            hasher.update(data: chunk)
            totalPCMBytes += UInt64(length)
        }

        try Task.checkCancellation()

        if reader.status == .failed {
            throw VoiceFailure(
                stage: .audioFinalization,
                code: .audioEncodingFailed,
                retryClass: .none,
                artifactState: .partial,
                redactedDetail: reader.error?.localizedDescription ?? "AVAssetReader failed while decoding audio"
            )
        }

        guard totalPCMBytes > 0 else {
            throw VoiceFailure(
                stage: .audioCapture,
                code: .zeroFramesCaptured,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Media audio track produced zero PCM samples"
            )
        }

        let finalHeader = Self.wavHeader(
            pcmByteCount: UInt32(totalPCMBytes),
            sampleRate: Int32(targetSampleRate),
            channels: Int16(targetChannelCount),
            bitsPerSample: Int16(targetBitsPerSample)
        )
        try handle.seek(toFileOffset: 0)
        try handle.write(contentsOf: finalHeader)
        try handle.synchronize()

        let bytesPerFrame = UInt64(targetChannelCount * (targetBitsPerSample / 8))
        let frameCount = Int64(totalPCMBytes / bytesPerFrame)
        let durationSeconds = Double(frameCount) / targetSampleRate
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()

        succeeded = true
        return AudioArtifact(
            fileURL: outputURL,
            format: "wav",
            sampleRate: targetSampleRate,
            channelCount: targetChannelCount,
            frameCount: frameCount,
            durationSeconds: durationSeconds,
            byteCount: Int64(UInt64(wavHeaderBytes) + totalPCMBytes),
            sha256Hex: digest
        )
    }

    /// Builds a canonical 44-byte RIFF/WAVE header for little-endian signed linear PCM.
    static func wavHeader(
        pcmByteCount: UInt32,
        sampleRate: Int32,
        channels: Int16,
        bitsPerSample: Int16
    ) -> Data {
        var header = Data()
        header.reserveCapacity(wavHeaderBytes)
        let byteRate = sampleRate * Int32(channels) * Int32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)

        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }

        header.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36) &+ pcmByteCount)
        header.append(contentsOf: Array("WAVE".utf8))
        header.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(channels))
        append(UInt32(sampleRate))
        append(UInt32(byteRate))
        append(UInt16(blockAlign))
        append(UInt16(bitsPerSample))
        header.append(contentsOf: Array("data".utf8))
        append(pcmByteCount)
        return header
    }
}
