import AVFoundation
import CryptoKit
import Foundation

/// A single bounded frame range within a longer audio artifact.
public struct AudioChunkPlanItem: Equatable, Sendable {
    public let index: Int
    public let startFrame: Int64
    public let frameCount: Int64
    public let startOffsetSeconds: Double

    public init(index: Int, startFrame: Int64, frameCount: Int64, startOffsetSeconds: Double) {
        self.index = index
        self.startFrame = startFrame
        self.frameCount = frameCount
        self.startOffsetSeconds = startOffsetSeconds
    }
}

/// A file-backed audio chunk ready for a `SpeechRecognizer` request.
public struct AudioChunk: Equatable, Sendable {
    public let index: Int
    public let totalChunks: Int
    public let artifact: AudioArtifact
    public let startOffsetSeconds: Double
    /// `true` when the chunker created a temporary split file that should be deleted after use.
    public let isTemporaryFile: Bool

    public init(
        index: Int,
        totalChunks: Int,
        artifact: AudioArtifact,
        startOffsetSeconds: Double,
        isTemporaryFile: Bool
    ) {
        self.index = index
        self.totalChunks = totalChunks
        self.artifact = artifact
        self.startOffsetSeconds = startOffsetSeconds
        self.isTemporaryFile = isTemporaryFile
    }
}

/// Splits long audio recordings into bounded WAV chunks that stay strictly under adapter payload
/// limits (`WhisperAudioPayload.maximumWAVBytes` and `GeminiTranscriptionClient.maxPayloadSizeBytes`)
/// and stitches per-chunk `SpeechSegment` timestamps back into a single monotonic timeline.
public enum AudioChunker {
    public static let wavHeaderBytes: Int = MediaAudioExtractor.wavHeaderBytes
    /// Headroom reserved below each provider's hard cap so container headers and converter rounding
    /// never trigger `WhisperAudioPayload.oversizedPayloadFailure()` or `GeminiTranscriptionError.payloadTooLarge`.
    public static let defaultSafetyMarginBytes: Int = 256 * 1_024

    /// Returns the safe maximum WAV chunk size in bytes for the given speech provider ID.
    public static func payloadBudgetBytes(for providerID: String) -> Int {
        switch providerID {
        case VoiceSessionSnapshotFactory.ProviderID.gemini:
            return max(wavHeaderBytes + 4_096, GeminiTranscriptionClient.maxPayloadSizeBytes - defaultSafetyMarginBytes)
        case VoiceSessionSnapshotFactory.ProviderID.whisperServer,
             VoiceSessionSnapshotFactory.ProviderID.whisperInProcess:
            return max(wavHeaderBytes + 4_096, WhisperAudioPayload.maximumWAVBytes - defaultSafetyMarginBytes)
        default:
            return max(wavHeaderBytes + 4_096, WhisperAudioPayload.maximumWAVBytes - defaultSafetyMarginBytes)
        }
    }

    /// Computes a deterministic, bounded chunk plan for `totalFrames` of linear PCM audio.
    public static func chunkPlan(
        totalFrames: Int64,
        sampleRate: Double,
        channelCount: Int = 1,
        bytesPerSample: Int = 2,
        maxChunkBytes: Int,
        overlapSeconds: Double = 0
    ) -> [AudioChunkPlanItem] {
        guard totalFrames > 0, sampleRate > 0, channelCount > 0, bytesPerSample > 0 else {
            return []
        }

        let bytesPerFrame = Int64(channelCount * bytesPerSample)
        let usablePCMBytes = Int64(maxChunkBytes - wavHeaderBytes)
        guard usablePCMBytes >= bytesPerFrame else {
            return []
        }

        let maxFramesPerChunk = usablePCMBytes / bytesPerFrame
        if totalFrames <= maxFramesPerChunk {
            return [
                AudioChunkPlanItem(
                    index: 0,
                    startFrame: 0,
                    frameCount: totalFrames,
                    startOffsetSeconds: 0
                )
            ]
        }

        let requestedOverlapFrames = overlapSeconds > 0
            ? Int64((overlapSeconds * sampleRate).rounded())
            : 0
        let overlapFrames = min(max(0, requestedOverlapFrames), maxFramesPerChunk / 4)
        let stepFrames = max(1, maxFramesPerChunk - overlapFrames)

        var plan: [AudioChunkPlanItem] = []
        var startFrame: Int64 = 0
        var index = 0

        while startFrame < totalFrames {
            let remaining = totalFrames - startFrame
            let count = min(maxFramesPerChunk, remaining)
            plan.append(
                AudioChunkPlanItem(
                    index: index,
                    startFrame: startFrame,
                    frameCount: count,
                    startOffsetSeconds: Double(startFrame) / sampleRate
                )
            )
            if startFrame + count >= totalFrames {
                break
            }
            startFrame += stepFrames
            index += 1
        }

        return plan
    }

    /// Splits `artifact` into bounded 16 kHz mono 16-bit PCM WAV chunks under `maxChunkBytes`.
    /// When the artifact already fits within `maxChunkBytes`, returns a single chunk pointing at
    /// `artifact` without duplicating the file.
    public static func split(
        artifact: AudioArtifact,
        maxChunkBytes: Int,
        overlapSeconds: Double = 0,
        scratchDirectory: URL
    ) throws -> [AudioChunk] {
        guard maxChunkBytes > wavHeaderBytes + 2 else {
            throw VoiceFailure(
                stage: .recognition,
                code: .captureBackpressure,
                retryClass: .none,
                artifactState: .durable,
                redactedDetail: "Chunk byte budget is too small for a valid WAV payload"
            )
        }

        let estimatedWAVBytes = Int64(wavHeaderBytes) + artifact.frameCount * 2
        if artifact.format.lowercased() == "wav",
           artifact.sampleRate == MediaAudioExtractor.targetSampleRate,
           artifact.channelCount == MediaAudioExtractor.targetChannelCount,
           artifact.byteCount <= Int64(maxChunkBytes),
           estimatedWAVBytes <= Int64(maxChunkBytes) {
            return [
                AudioChunk(
                    index: 0,
                    totalChunks: 1,
                    artifact: artifact,
                    startOffsetSeconds: 0,
                    isTemporaryFile: false
                )
            ]
        }

        let sourceFile = try AVAudioFile(forReading: artifact.fileURL)
        let sourceSampleRate = sourceFile.processingFormat.sampleRate
        let totalSourceFrames = sourceFile.length
        guard totalSourceFrames > 0, sourceSampleRate > 0 else {
            throw VoiceFailure(
                stage: .audioCapture,
                code: .zeroFramesCaptured,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Audio file contains no readable frames"
            )
        }

        let targetSampleRate = MediaAudioExtractor.targetSampleRate
        let targetChannels = MediaAudioExtractor.targetChannelCount
        let targetBitsPerSample = MediaAudioExtractor.targetBitsPerSample

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: AVAudioChannelCount(targetChannels),
            interleaved: true
        ) else {
            throw VoiceFailure(
                stage: .recognition,
                code: .audioEncodingFailed,
                retryClass: .none,
                artifactState: .durable,
                redactedDetail: "Could not construct 16 kHz mono chunk format"
            )
        }

        // Convert the byte budget into source-file frame counts scaled by sample rate ratio.
        let bytesPerTargetFrame = Int64(targetChannels * (targetBitsPerSample / 8))
        let maxTargetFrames = Int64(maxChunkBytes - wavHeaderBytes) / bytesPerTargetFrame
        let maxSourceFrames = max(
            1,
            Int64(floor(Double(maxTargetFrames) * (sourceSampleRate / targetSampleRate)))
        )
        let effectiveMaxChunkBytesForSource = wavHeaderBytes + Int(min(
            Int64(Int.max - wavHeaderBytes) / bytesPerTargetFrame,
            maxSourceFrames
        ) * bytesPerTargetFrame)

        let plan = chunkPlan(
            totalFrames: totalSourceFrames,
            sampleRate: sourceSampleRate,
            channelCount: 1,
            bytesPerSample: 2,
            maxChunkBytes: effectiveMaxChunkBytesForSource,
            overlapSeconds: overlapSeconds
        )

        guard !plan.isEmpty else {
            throw VoiceFailure(
                stage: .recognition,
                code: .captureBackpressure,
                retryClass: .none,
                artifactState: .durable,
                redactedDetail: "Could not build a valid audio chunk plan"
            )
        }

        try FileManager.default.createDirectory(
            at: scratchDirectory,
            withIntermediateDirectories: true
        )

        var createdURLs: [URL] = []
        var chunks: [AudioChunk] = []
        chunks.reserveCapacity(plan.count)

        do {
            for item in plan {
                try Task.checkCancellation()
                let chunkURL = scratchDirectory
                    .appendingPathComponent("chunk-\(item.index)-\(UUID().uuidString).wav")
                createdURLs.append(chunkURL)

                let chunkArtifact = try writeChunkWAV(
                    from: sourceFile,
                    startFrame: item.startFrame,
                    frameCount: item.frameCount,
                    targetFormat: targetFormat,
                    maxChunkBytes: maxChunkBytes,
                    to: chunkURL
                )
                chunks.append(
                    AudioChunk(
                        index: item.index,
                        totalChunks: plan.count,
                        artifact: chunkArtifact,
                        startOffsetSeconds: item.startOffsetSeconds,
                        isTemporaryFile: true
                    )
                )
            }
        } catch {
            for url in createdURLs {
                try? FileManager.default.removeItem(at: url)
            }
            throw error
        }

        return chunks
    }

    /// Merges per-chunk recognition segments into a single monotonically ordered timeline by
    /// offsetting each segment's `startSeconds` by its chunk's `offsetSeconds`.
    public static func mergeChunkSegments(
        _ chunkResults: [(offsetSeconds: Double, segments: [SpeechSegment])]
    ) -> [SpeechSegment] {
        struct IndexedSegment {
            let chunkIndex: Int
            let localIndex: Int
            let startSeconds: Double
            let durationSeconds: Double
            let text: String
            let alternatives: [SpeechAlternative]
            let confidence: Double?
            let segmentID: String
            let revision: UInt64
        }

        var flattened: [IndexedSegment] = []

        for (chunkIndex, chunk) in chunkResults.enumerated() {
            let safeOffset = (chunk.offsetSeconds.isFinite && chunk.offsetSeconds > 0)
                ? chunk.offsetSeconds
                : 0
            for (localIndex, segment) in chunk.segments.enumerated() {
                let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let localStart = (segment.startSeconds.isFinite && segment.startSeconds >= 0)
                    ? segment.startSeconds
                    : 0
                let localDuration = (segment.durationSeconds.isFinite && segment.durationSeconds >= 0)
                    ? segment.durationSeconds
                    : 0
                flattened.append(
                    IndexedSegment(
                        chunkIndex: chunkIndex,
                        localIndex: localIndex,
                        startSeconds: safeOffset + localStart,
                        durationSeconds: localDuration,
                        text: trimmed,
                        alternatives: segment.alternatives,
                        confidence: segment.confidence,
                        segmentID: "chunk-\(chunkIndex)-\(segment.segmentID)",
                        revision: max(1, segment.revision)
                    )
                )
            }
        }

        flattened.sort { lhs, rhs in
            if lhs.startSeconds != rhs.startSeconds {
                return lhs.startSeconds < rhs.startSeconds
            }
            if lhs.chunkIndex != rhs.chunkIndex {
                return lhs.chunkIndex < rhs.chunkIndex
            }
            return lhs.localIndex < rhs.localIndex
        }

        var merged: [SpeechSegment] = []
        merged.reserveCapacity(flattened.count)
        var lastStart: Double = -Double.greatestFiniteMagnitude
        var lastNormalizedText: String?
        var lastChunkIndex: Int?

        for item in flattened {
            let normalized = item.text.lowercased()
            // Deduplicate identical boundary text emitted by overlapping chunks. Within one chunk
            // a repeat is the speaker saying it twice ("No. No.").
            if let lastNormalizedText, item.chunkIndex != lastChunkIndex,
               normalized == lastNormalizedText,
               abs(item.startSeconds - lastStart) <= 3.0 {
                lastChunkIndex = item.chunkIndex
                continue
            }

            let monotonicStart: Double
            if item.startSeconds <= lastStart {
                monotonicStart = lastStart + 0.001
            } else {
                monotonicStart = item.startSeconds
            }

            merged.append(
                SpeechSegment(
                    segmentID: item.segmentID,
                    revision: item.revision,
                    startSeconds: monotonicStart,
                    durationSeconds: item.durationSeconds,
                    text: item.text,
                    alternatives: item.alternatives,
                    confidence: item.confidence,
                    finality: .final
                )
            )
            lastStart = monotonicStart
            lastNormalizedText = normalized
            lastChunkIndex = item.chunkIndex
        }

        return merged
    }

    // MARK: - Private WAV Chunk Writer

    private static func writeChunkWAV(
        from sourceFile: AVAudioFile,
        startFrame: Int64,
        frameCount: Int64,
        targetFormat: AVAudioFormat,
        maxChunkBytes: Int,
        to outputURL: URL
    ) throws -> AudioArtifact {
        guard let converter = AVAudioConverter(from: sourceFile.processingFormat, to: targetFormat) else {
            throw VoiceFailure(
                stage: .recognition,
                code: .audioEncodingFailed,
                retryClass: .none,
                artifactState: .durable,
                redactedDetail: "No conversion path from source audio to 16 kHz mono WAV chunk"
            )
        }

        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil) else {
            throw VoiceFailure(
                stage: .audioFinalization,
                code: .diskFull,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .freeDiskSpace,
                redactedDetail: "Could not create temporary WAV chunk file"
            )
        }

        let handle = try FileHandle(forUpdating: outputURL)
        defer { try? handle.close() }

        let placeholderHeader = MediaAudioExtractor.wavHeader(
            pcmByteCount: 0,
            sampleRate: Int32(targetFormat.sampleRate),
            channels: Int16(targetFormat.channelCount),
            bitsPerSample: 16
        )
        try handle.write(contentsOf: placeholderHeader)

        sourceFile.framePosition = startFrame
        var remainingSourceFrames = frameCount
        let readBlockSize: AVAudioFrameCount = 16_384
        let maximumPCMBytes = maxChunkBytes - wavHeaderBytes
        var totalPCMBytes = 0
        var hasher = SHA256()

        while remainingSourceFrames > 0 {
            try Task.checkCancellation()
            let framesToRead = AVAudioFrameCount(min(Int64(readBlockSize), remainingSourceFrames))
            let estimatedOutFrames = AVAudioFrameCount(
                ceil(Double(framesToRead) * targetFormat.sampleRate / sourceFile.processingFormat.sampleRate)
            ) + 1_024

            guard let outputBuffer = AVAudioPCMBuffer(
                pcmFormat: targetFormat,
                frameCapacity: estimatedOutFrames
            ) else {
                break
            }

            var providedInput = false
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, inputStatus in
                guard !providedInput, remainingSourceFrames > 0 else {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                providedInput = true
                guard let inputBuffer = AVAudioPCMBuffer(
                    pcmFormat: sourceFile.processingFormat,
                    frameCapacity: framesToRead
                ) else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try sourceFile.read(into: inputBuffer, frameCount: framesToRead)
                } catch {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if inputBuffer.frameLength == 0 {
                    remainingSourceFrames = 0
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                remainingSourceFrames = max(0, remainingSourceFrames - Int64(inputBuffer.frameLength))
                inputStatus.pointee = .haveData
                return inputBuffer
            }

            if let conversionError {
                throw VoiceFailure(
                    stage: .recognition,
                    code: .audioEncodingFailed,
                    retryClass: .none,
                    artifactState: .partial,
                    redactedDetail: conversionError.localizedDescription
                )
            }

            if outputBuffer.frameLength > 0, let channelData = outputBuffer.int16ChannelData {
                let rawByteCount = Int(outputBuffer.frameLength) * MemoryLayout<Int16>.size
                let allowedBytes = max(0, maximumPCMBytes - totalPCMBytes)
                let bytesToWrite = min(rawByteCount, allowedBytes)
                // Keep 16-bit frame alignment.
                let alignedBytes = bytesToWrite - (bytesToWrite % MemoryLayout<Int16>.size)
                if alignedBytes > 0 {
                    let pcmData = UnsafeBufferPointer(
                        start: channelData[0],
                        count: alignedBytes / MemoryLayout<Int16>.size
                    ).withMemoryRebound(to: UInt8.self) { Data($0) }
                    try handle.write(contentsOf: pcmData)
                    hasher.update(data: pcmData)
                    totalPCMBytes += alignedBytes
                }
                if totalPCMBytes >= maximumPCMBytes {
                    break
                }
            }

            if status == .endOfStream {
                break
            }
        }

        let finalHeader = MediaAudioExtractor.wavHeader(
            pcmByteCount: UInt32(totalPCMBytes),
            sampleRate: Int32(targetFormat.sampleRate),
            channels: Int16(targetFormat.channelCount),
            bitsPerSample: 16
        )
        try handle.seek(toFileOffset: 0)
        try handle.write(contentsOf: finalHeader)
        try handle.synchronize()

        let outFrameCount = Int64(totalPCMBytes / MemoryLayout<Int16>.size)
        let durationSeconds = Double(outFrameCount) / targetFormat.sampleRate
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()

        return AudioArtifact(
            fileURL: outputURL,
            format: "wav",
            sampleRate: targetFormat.sampleRate,
            channelCount: Int(targetFormat.channelCount),
            frameCount: outFrameCount,
            durationSeconds: durationSeconds,
            byteCount: Int64(wavHeaderBytes + totalPCMBytes),
            sha256Hex: digest
        )
    }
}
