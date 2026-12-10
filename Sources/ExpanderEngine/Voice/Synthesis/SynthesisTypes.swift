import Foundation
@preconcurrency import AVFAudio

// MARK: - Synthesis Request & Errors

/// Configuration for a single on-device speech synthesis request.
public struct SpeechSynthesisRequest: Sendable, Equatable {
    public let text: String
    public let voiceIdentifier: String?
    public let rate: Float
    public let pitch: Float
    public let volume: Float
    public let privacyRoute: PrivacyRoute
    public let providerDescriptor: SynthesisProviderDescriptor

    public init(
        text: String,
        voiceIdentifier: String? = VoicePreferences.ttsVoiceIdentifier,
        rate: Float = VoicePreferences.ttsRate,
        pitch: Float = VoicePreferences.ttsPitch,
        volume: Float = VoicePreferences.ttsVolume,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        providerDescriptor: SynthesisProviderDescriptor = .appleOnDevice
    ) {
        self.text = text
        self.voiceIdentifier = voiceIdentifier
        self.rate = rate
        self.pitch = pitch
        self.volume = volume
        self.privacyRoute = privacyRoute
        self.providerDescriptor = providerDescriptor
    }
}

/// Typed failure outcomes for on-device speech synthesis and audio playback.
public enum SpeechSynthesisError: Error, Sendable, Equatable {
    /// Refused fail-closed because the source item is a `SecretModel` or a secret `SnippetModel`.
    case secretRefused
    /// Refused fail-closed because macOS Secure Event Input is currently active.
    case secureInputActive
    /// Refused because there is no speakable text.
    case emptyText
    /// Refused because the provider's `PrivacyRoute` is wider than the session's `PrivacyRoute`.
    case disallowedPrivacyRoute
    /// Refused because the requested voice identifier is not an allowlisted `com.apple.` voice.
    case disallowedVoice(identifier: String)
    /// No eligible on-device Apple voice is available on this system.
    case voiceUnavailable
    /// `AVAudioConverter` could not convert synthesized PCM frames to the output format.
    case audioConversionFailed
    /// The `AVAudioEngine` playback graph failed to start or recover.
    case playbackEngineFailed(String)
    /// Playback was cancelled or superseded by a newer generation.
    case cancelled
}

/// Lifecycle phase of `SpeechSynthesisCoordinator`.
public enum SpeechSynthesisPhase: Sendable, Equatable {
    case idle
    case speaking(generation: SessionGeneration, text: String, voiceName: String)
    case stopping(generation: SessionGeneration)
}

// MARK: - Owned PCM Buffer Copy & Byte Accounting

/// Utilities for computing PCM byte sizes and making owned copies of `AVAudioPCMBuffer`
/// instances so synthesis callbacks can safely return while buffers remain queued in RAM.
public enum PCMBufferUtilities {
    /// Returns the total byte footprint of `buffer`'s active frames across all audio buffers.
    public static func byteCount(of buffer: AVAudioPCMBuffer) -> Int {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }
        let bytesPerFrame = max(1, Int(buffer.format.streamDescription.pointee.mBytesPerFrame))
        let bufferListCount = max(1, Int(buffer.audioBufferList.pointee.mNumberBuffers))
        let (frameBytes, overflow1) = frames.multipliedReportingOverflow(by: bytesPerFrame)
        guard !overflow1 else { return Int.max }
        let (total, overflow2) = frameBytes.multipliedReportingOverflow(by: bufferListCount)
        return overflow2 ? Int.max : total
    }

    /// Creates a deep copy of `source` so the caller does not alias engine-owned storage.
    public static func copy(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frameLength = source.frameLength
        guard let copy = AVAudioPCMBuffer(
            pcmFormat: source.format,
            frameCapacity: max(frameLength, 1)
        ) else {
            return nil
        }
        copy.frameLength = frameLength
        guard frameLength > 0 else { return copy }

        let srcList = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard srcList.count == dstList.count else { return nil }

        for index in 0..<srcList.count {
            let srcBuf = srcList[index]
            let dstBuf = dstList[index]
            let bytesToCopy = min(Int(srcBuf.mDataByteSize), Int(dstBuf.mDataByteSize))
            guard bytesToCopy > 0 else { continue }
            guard let srcPtr = srcBuf.mData, let dstPtr = dstBuf.mData else { return nil }
            dstPtr.copyMemory(from: srcPtr, byteCount: bytesToCopy)
        }
        return copy
    }
}

// MARK: - Bounded Volatile PCM Ring Buffer

/// Thread-safe, strictly memory-bounded FIFO ring queue for in-memory PCM buffers.
///
/// Enforces a hard volatile RAM ceiling (default 16 MiB) with condition-variable backpressure
/// so arbitrarily long text cannot exhaust memory. Never writes PCM data to disk.
public final class BoundedPCMBufferQueue: @unchecked Sendable {
    public struct Entry: @unchecked Sendable {
        public let buffer: AVAudioPCMBuffer
        public let generation: SessionGeneration
        public let byteCount: Int
    }

    /// Default volatile memory cap for queued synthesized PCM buffers: 16 MiB.
    public static let defaultMaximumBytes: Int = 16 * 1024 * 1024

    public let maximumBytes: Int

    private let condition = NSCondition()
    private var entries: [Entry] = []
    private var headIndex: Int = 0
    private var queuedByteCount: Int = 0
    private var closed: Bool = false

    public init(maximumBytes: Int = BoundedPCMBufferQueue.defaultMaximumBytes) {
        self.maximumBytes = max(1, maximumBytes)
    }

    /// Current number of bytes retained in the queue.
    public var currentBytes: Int {
        condition.lock()
        defer { condition.unlock() }
        return queuedByteCount
    }

    /// Current number of buffered entries waiting to be scheduled.
    public var count: Int {
        condition.lock()
        defer { condition.unlock() }
        return entries.count - headIndex
    }

    /// True when the queue has reached or exceeded its byte budget.
    public var isAtCapacity: Bool {
        condition.lock()
        defer { condition.unlock() }
        return queuedByteCount >= maximumBytes
    }

    /// Attempts to enqueue `buffer` without blocking. Returns `false` if closed or if adding
    /// `buffer` would exceed `maximumBytes` (unless the queue is currently empty and the single
    /// buffer itself fits within `maximumBytes`).
    @discardableResult
    public func tryEnqueue(_ buffer: AVAudioPCMBuffer, generation: SessionGeneration) -> Bool {
        let bytes = PCMBufferUtilities.byteCount(of: buffer)
        guard bytes > 0, bytes <= maximumBytes else { return false }

        condition.lock()
        defer { condition.unlock() }

        guard !closed else { return false }
        guard queuedByteCount + bytes <= maximumBytes else { return false }

        entries.append(Entry(buffer: buffer, generation: generation, byteCount: bytes))
        queuedByteCount += bytes
        condition.broadcast()
        return true
    }

    /// Enqueues `buffer`, blocking with backpressure while the queue is full until space is
    /// freed by `dequeue()`, `clear()`, `close()`, or `timeout` elapses.
    ///
    /// Returns `true` if enqueued, `false` if closed, rejected as oversized, or timed out.
    @discardableResult
    public func enqueueWaiting(
        _ buffer: AVAudioPCMBuffer,
        generation: SessionGeneration,
        timeout: TimeInterval = 5.0
    ) -> Bool {
        let bytes = PCMBufferUtilities.byteCount(of: buffer)
        guard bytes > 0, bytes <= maximumBytes else { return false }

        let deadline = Date().addingTimeInterval(max(0, timeout))
        condition.lock()
        defer { condition.unlock() }

        while !closed && (queuedByteCount + bytes > maximumBytes) {
            if !condition.wait(until: deadline) {
                return false
            }
        }
        guard !closed else { return false }

        entries.append(Entry(buffer: buffer, generation: generation, byteCount: bytes))
        queuedByteCount += bytes
        condition.broadcast()
        return true
    }

    /// Dequeues the oldest entry, freeing its byte budget and waking any backpressured producer.
    public func dequeue() -> Entry? {
        condition.lock()
        defer { condition.unlock() }

        guard headIndex < entries.count else { return nil }
        let entry = entries[headIndex]
        headIndex += 1
        queuedByteCount = max(0, queuedByteCount - entry.byteCount)

        if headIndex == entries.count {
            entries.removeAll(keepingCapacity: true)
            headIndex = 0
        } else if headIndex >= 64 && headIndex * 2 >= entries.count {
            entries.removeFirst(headIndex)
            headIndex = 0
        }

        condition.broadcast()
        return entry
    }

    /// Re-inserts an entry at the front of the queue (used during device-change recovery so
    /// already-converted or pending audio is not lost). Drops the entry if closed or over budget.
    @discardableResult
    public func pushFront(_ entry: Entry) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !closed, queuedByteCount + entry.byteCount <= maximumBytes else { return false }
        if headIndex > 0 {
            headIndex -= 1
            entries[headIndex] = entry
        } else {
            entries.insert(entry, at: 0)
        }
        queuedByteCount += entry.byteCount
        condition.broadcast()
        return true
    }

    /// Drops all queued entries, frees all memory immediately, and wakes blocked producers.
    public func clear() {
        condition.lock()
        entries.removeAll(keepingCapacity: false)
        headIndex = 0
        queuedByteCount = 0
        condition.broadcast()
        condition.unlock()
    }

    /// Drops entries that do not match `generation`, freeing their byte budget.
    public func purgeStale(keeping generation: SessionGeneration) {
        condition.lock()
        defer { condition.unlock() }

        guard headIndex < entries.count else { return }
        let remaining = entries[headIndex...].filter { $0.generation == generation }
        entries = Array(remaining)
        headIndex = 0
        queuedByteCount = entries.reduce(0) { $0 + $1.byteCount }
        condition.broadcast()
    }

    /// Marks the queue closed and wakes any waiting producers so teardown cannot deadlock.
    public func close() {
        condition.lock()
        closed = true
        entries.removeAll(keepingCapacity: false)
        headIndex = 0
        queuedByteCount = 0
        condition.broadcast()
        condition.unlock()
    }

    /// Re-opens the queue for a new session generation.
    public func reopen() {
        condition.lock()
        closed = false
        condition.broadcast()
        condition.unlock()
    }
}

// MARK: - Throttled RMS Audio Level Meter

/// Computes normalized RMS power levels `[0.0, 1.0]` from playback PCM buffers and throttles
/// callbacks to a steady HUD frame cadence.
public final class RMSLevelMeter: @unchecked Sendable {
    /// Default minimum interval between emitted HUD level samples (~30 Hz).
    public static let defaultThrottleInterval: TimeInterval = 1.0 / 30.0
    /// Gain factor matching `DurableVoiceCapture`'s HUD metering scale.
    public static let defaultGainScale: Float = 5.0

    private let lock = NSLock()
    private let throttleInterval: TimeInterval
    private let gainScale: Float
    private let nowProvider: @Sendable () -> TimeInterval
    private var lastEmissionTime: TimeInterval = -.infinity

    public init(
        throttleInterval: TimeInterval = RMSLevelMeter.defaultThrottleInterval,
        gainScale: Float = RMSLevelMeter.defaultGainScale,
        nowProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.throttleInterval = max(0, throttleInterval)
        self.gainScale = gainScale
        self.nowProvider = nowProvider
    }

    /// Computes normalized RMS in `[0.0, 1.0]` for `buffer` across all channels.
    public static func computeNormalizedRMS(
        from buffer: AVAudioPCMBuffer,
        gainScale: Float = defaultGainScale
    ) -> Float {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0 else { return 0 }

        var sumSquares: Double = 0
        if let floatData = buffer.floatChannelData {
            for ch in 0..<channelCount {
                let channel = floatData[ch]
                for i in 0..<frameCount {
                    let s = Double(channel[i])
                    sumSquares += s * s
                }
            }
        } else if let int16Data = buffer.int16ChannelData {
            let scale = 1.0 / Double(Int16.max)
            for ch in 0..<channelCount {
                let channel = int16Data[ch]
                for i in 0..<frameCount {
                    let s = Double(channel[i]) * scale
                    sumSquares += s * s
                }
            }
        } else if let int32Data = buffer.int32ChannelData {
            let scale = 1.0 / Double(Int32.max)
            for ch in 0..<channelCount {
                let channel = int32Data[ch]
                for i in 0..<frameCount {
                    let s = Double(channel[i]) * scale
                    sumSquares += s * s
                }
            }
        } else {
            return 0
        }

        let meanSquare = sumSquares / Double(frameCount * channelCount)
        let rms = Float(sqrt(max(0, meanSquare)))
        guard rms.isFinite else { return 0 }
        return min(max(rms * gainScale, 0.0), 1.0)
    }

    /// Evaluates `buffer` and returns a level update if the throttle interval has elapsed,
    /// or `nil` when throttled.
    public func sampleIfDue(from buffer: AVAudioPCMBuffer) -> Float? {
        let now = nowProvider()
        let shouldEmit: Bool = lock.withLock {
            guard now - lastEmissionTime >= throttleInterval else { return false }
            lastEmissionTime = now
            return true
        }
        guard shouldEmit else { return nil }
        return Self.computeNormalizedRMS(from: buffer, gainScale: gainScale)
    }

    /// Resets throttle state so the next buffer emits immediately.
    public func reset() {
        lock.withLock {
            lastEmissionTime = -.infinity
        }
    }
}
