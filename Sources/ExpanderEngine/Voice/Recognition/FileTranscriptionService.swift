import AVFoundation
import Foundation

/// Immutable metadata extracted from a local audio file before transcription begins.
public struct FileTranscriptionFileMetadata: Equatable, Sendable {
    public let fileURL: URL
    public let fileName: String
    public let format: String
    public let sampleRate: Double
    public let channelCount: Int
    public let frameCount: Int64
    public let durationSeconds: Double
    public let byteCount: Int64

    public init(
        fileURL: URL,
        fileName: String? = nil,
        format: String,
        sampleRate: Double,
        channelCount: Int,
        frameCount: Int64,
        durationSeconds: Double,
        byteCount: Int64
    ) {
        self.fileURL = fileURL
        self.fileName = fileName ?? fileURL.lastPathComponent
        self.format = format
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.frameCount = frameCount
        self.durationSeconds = durationSeconds
        self.byteCount = byteCount
    }

    init(artifact: AudioArtifact) {
        self.init(
            fileURL: artifact.fileURL,
            fileName: artifact.fileURL.lastPathComponent,
            format: artifact.format,
            sampleRate: artifact.sampleRate,
            channelCount: artifact.channelCount,
            frameCount: artifact.frameCount,
            durationSeconds: artifact.durationSeconds,
            byteCount: artifact.byteCount
        )
    }
}

/// Immutable preferences snapshot applied to a single-file transcription request.
public struct FileTranscriptionConfiguration: Equatable, Sendable {
    public let preferredProviderID: String?
    public let preferredProviderDisplayName: String
    public let privacyRoute: PrivacyRoute
    public let locale: Locale
    public let vocabulary: VocabularySnapshot
    public let tone: ToneCategory
    public let verbatim: Bool
    public let timeoutSeconds: Double
    public let cloudConsentGranted: Bool

    public init(
        preferredProviderID: String?,
        preferredProviderDisplayName: String,
        privacyRoute: PrivacyRoute,
        locale: Locale = Locale.current,
        vocabulary: VocabularySnapshot = VocabularySnapshot(),
        tone: ToneCategory = .neutral,
        verbatim: Bool = false,
        timeoutSeconds: Double = 120.0,
        cloudConsentGranted: Bool = false
    ) {
        self.preferredProviderID = preferredProviderID
        self.preferredProviderDisplayName = preferredProviderDisplayName
        self.privacyRoute = privacyRoute
        self.locale = locale
        self.vocabulary = vocabulary
        self.tone = tone
        self.verbatim = verbatim
        self.timeoutSeconds = timeoutSeconds
        self.cloudConsentGranted = cloudConsentGranted
    }

    /// Captures the user's current voice preferences, custom vocabulary, locale, and privacy route.
    public static func current(
        bundleIdentifier: String? = nil,
        locale: Locale = Locale.current,
        engine: TranscriptionEngine = VoicePreferences.effectiveEngine
    ) -> FileTranscriptionConfiguration {
        let snapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: bundleIdentifier,
            processIdentifier: 0,
            generation: SessionGeneration(rawValue: 1),
            engine: engine,
            locale: locale
        )
        return FileTranscriptionConfiguration(
            preferredProviderID: snapshot.speechProvider.id,
            preferredProviderDisplayName: snapshot.speechProvider.displayName,
            privacyRoute: snapshot.privacyRoute,
            locale: Locale(identifier: snapshot.localeIdentifier),
            vocabulary: snapshot.vocabularySnapshot,
            tone: snapshot.toneCategory,
            verbatim: snapshot.correctionPolicy.tone == .exact,
            timeoutSeconds: max(120.0, snapshot.timeoutSeconds),
            cloudConsentGranted: VoicePreferences.hasCloudAudioConsent
        )
    }
}

/// Typed failure states surfaced by `FileTranscriptionService`.
public enum FileTranscriptionError: Error, Equatable, Sendable {
    case unreadableAudioFile(fileName: String)
    case emptyAudioFile(fileName: String)
    case cloudConsentRequired(providerDisplayName: String)
    case payloadTooLarge(providerDisplayName: String, limitDescription: String)
    case noReadyProvider(VoiceFailure)
    case providerFailure(VoiceFailure)
    case emptyTranscript
    case cancelled
}

/// Progress and completion events streamed by `FileTranscriptionService`.
public enum FileTranscriptionUpdate: Equatable, Sendable {
    case inspected(FileTranscriptionFileMetadata)
    case resolvedProvider(SpeechProviderDescriptor)
    case partialTranscript(String)
    case completed(
        text: String,
        provider: SpeechProviderDescriptor,
        metadata: FileTranscriptionFileMetadata
    )
}

/// Transcribes a local audio file through DevType's privacy-routed `SpeechProviderRegistry`
/// without requesting live microphone permission.
public final class FileTranscriptionService: @unchecked Sendable {
    public static let shared = FileTranscriptionService()

    /// Audio file extensions readable by `AVAudioFile` and accepted by the picker.
    public static let supportedFileExtensions: Set<String> = [
        "m4a", "mp3", "wav", "caf", "aiff", "aif", "flac"
    ]

    private static let whisperBytesPerSecond: Double = 32_000.0
    private static let wavHeaderBytes: Double = 44.0
    private static let compressedExtensions: Set<String> = ["m4a", "mp3", "flac"]

    private let registry: SpeechProviderRegistry
    private let lock = UnfairLock()
    private var activeRecognizers: [VoiceSessionID: any SpeechRecognizer] = [:]
    private var activeTasks: [VoiceSessionID: Task<Void, Never>] = [:]

    public init(registry: SpeechProviderRegistry = .shared) {
        self.registry = registry
    }

    /// Reads file attributes and audio stream metadata via `AVAudioFile` to construct an
    /// `AudioArtifact`. Never touches microphone TCC permissions.
    public static func inspectAudioFile(at url: URL) throws -> AudioArtifact {
        let fileName = url.lastPathComponent
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw FileTranscriptionError.unreadableAudioFile(fileName: fileName)
        }

        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let channelCount = Int(format.channelCount)
        let frameCount = file.length

        guard frameCount > 0, sampleRate.isFinite, sampleRate > 0 else {
            throw FileTranscriptionError.emptyAudioFile(fileName: fileName)
        }

        let durationSeconds = Double(frameCount) / sampleRate
        guard durationSeconds.isFinite, durationSeconds > 0 else {
            throw FileTranscriptionError.emptyAudioFile(fileName: fileName)
        }

        let byteCount: Int64
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = (attributes[.size] as? NSNumber)?.int64Value {
            byteCount = size
        } else {
            byteCount = 0
        }

        let pathExt = url.pathExtension.lowercased()
        return AudioArtifact(
            fileURL: url,
            format: pathExt.isEmpty ? "audio" : pathExt,
            sampleRate: sampleRate,
            channelCount: max(1, channelCount),
            frameCount: frameCount,
            durationSeconds: durationSeconds,
            byteCount: byteCount
        )
    }

    /// Enforces known provider payload limits before starting a potentially expensive conversion
    /// or upload, returning a clear actionable error when exceeded.
    public static func validatePayloadLimit(
        artifact: AudioArtifact,
        provider: SpeechProviderDescriptor
    ) throws {
        switch provider.id {
        case VoiceSessionSnapshotFactory.ProviderID.whisperServer:
            let estimatedWAVBytes = (artifact.durationSeconds * whisperBytesPerSecond) + wavHeaderBytes
            if !estimatedWAVBytes.isFinite || estimatedWAVBytes > Double(WhisperAudioPayload.maximumWAVBytes) {
                throw FileTranscriptionError.payloadTooLarge(
                    providerDisplayName: provider.displayName,
                    limitDescription: payloadLimitDescription(forProviderID: provider.id)
                )
            }
        case VoiceSessionSnapshotFactory.ProviderID.gemini:
            if compressedExtensions.contains(artifact.format.lowercased()),
               artifact.byteCount > Int64(GeminiTranscriptionClient.maxPayloadSizeBytes) {
                throw FileTranscriptionError.payloadTooLarge(
                    providerDisplayName: provider.displayName,
                    limitDescription: payloadLimitDescription(forProviderID: provider.id)
                )
            }
        default:
            break
        }
    }

    /// Human-readable payload limit summary for a provider.
    public static func payloadLimitDescription(forProviderID providerID: String) -> String {
        switch providerID {
        case VoiceSessionSnapshotFactory.ProviderID.whisperServer:
            let megabytes = WhisperAudioPayload.maximumWAVBytes / (1024 * 1024)
            return "\(megabytes) MB (~35 min)"
        case VoiceSessionSnapshotFactory.ProviderID.gemini:
            let megabytes = GeminiTranscriptionClient.maxPayloadSizeBytes / (1024 * 1024)
            return "\(megabytes) MB"
        default:
            return ""
        }
    }

    /// Transcribes a local audio file and streams metadata, provider resolution, partial text,
    /// and the completed transcript.
    public func transcribe(
        fileURL: URL,
        configuration: FileTranscriptionConfiguration,
        sessionID: VoiceSessionID = VoiceSessionID()
    ) -> AsyncThrowingStream<FileTranscriptionUpdate, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { [weak self] in
                guard let self else {
                    continuation.finish(throwing: FileTranscriptionError.cancelled)
                    return
                }
                await self.runTranscription(
                    fileURL: fileURL,
                    configuration: configuration,
                    sessionID: sessionID,
                    continuation: continuation
                )
            }
            self.registerTask(task, for: sessionID)
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.cancel(sessionID: sessionID)
                }
            }
        }
    }

    /// Cancels an in-progress file transcription and stops its underlying `SpeechRecognizer`.
    public func cancel(sessionID: VoiceSessionID) async {
        let (task, recognizer): (Task<Void, Never>?, (any SpeechRecognizer)?) = lock.withLock {
            let removedTask = activeTasks.removeValue(forKey: sessionID)
            let removedRecognizer = activeRecognizers.removeValue(forKey: sessionID)
            return (removedTask, removedRecognizer)
        }
        task?.cancel()
        if let recognizer {
            await recognizer.cancel(sessionID: sessionID)
        }
    }

    private func registerTask(_ task: Task<Void, Never>, for sessionID: VoiceSessionID) {
        lock.withLock {
            activeTasks[sessionID] = task
        }
    }

    private func setActiveRecognizer(_ recognizer: any SpeechRecognizer, for sessionID: VoiceSessionID) {
        lock.withLock {
            activeRecognizers[sessionID] = recognizer
        }
    }

    private func activeRecognizer(for sessionID: VoiceSessionID) -> (any SpeechRecognizer)? {
        lock.withLock {
            activeRecognizers[sessionID]
        }
    }

    private func clearSession(_ sessionID: VoiceSessionID) {
        lock.withLock {
            activeTasks.removeValue(forKey: sessionID)
            activeRecognizers.removeValue(forKey: sessionID)
        }
    }

    private func runTranscription(
        fileURL: URL,
        configuration: FileTranscriptionConfiguration,
        sessionID: VoiceSessionID,
        continuation: AsyncThrowingStream<FileTranscriptionUpdate, Error>.Continuation
    ) async {
        defer {
            clearSession(sessionID)
        }

        do {
            try Task.checkCancellation()

            let artifact = try Self.inspectAudioFile(at: fileURL)
            let metadata = FileTranscriptionFileMetadata(artifact: artifact)
            continuation.yield(.inspected(metadata))

            try Task.checkCancellation()

            if configuration.privacyRoute == .cloudPermitted, !configuration.cloudConsentGranted {
                throw FileTranscriptionError.cloudConsentRequired(
                    providerDisplayName: configuration.preferredProviderDisplayName
                )
            }

            let resolution = await registry.resolveActiveRecognizer(
                preferredID: configuration.preferredProviderID,
                privacyRoute: configuration.privacyRoute
            )
            try Task.checkCancellation()

            guard let recognizer = resolution.recognizer else {
                let failure = resolution.failure ?? VoiceFailure(
                    stage: .recognition,
                    code: .noReadyProvider,
                    retryClass: .afterUserAction,
                    artifactState: .durable,
                    userAction: .retryWithOtherProvider,
                    redactedDetail: "No permitted speech provider reported ready"
                )
                throw FileTranscriptionError.noReadyProvider(failure)
            }

            let descriptor = recognizer.descriptor
            guard configuration.privacyRoute.permits(descriptor.privacyRoute) else {
                throw FileTranscriptionError.noReadyProvider(
                    VoiceFailure(
                        stage: .recognition,
                        code: .noReadyProvider,
                        providerID: descriptor.id,
                        retryClass: .afterUserAction,
                        artifactState: .durable,
                        userAction: .retryWithOtherProvider,
                        redactedDetail: "Resolved provider exceeded the session privacy route"
                    )
                )
            }

            if descriptor.privacyRoute == .cloudPermitted, !configuration.cloudConsentGranted {
                throw FileTranscriptionError.cloudConsentRequired(
                    providerDisplayName: descriptor.displayName
                )
            }

            try Self.validatePayloadLimit(artifact: artifact, provider: descriptor)

            setActiveRecognizer(recognizer, for: sessionID)
            continuation.yield(.resolvedProvider(descriptor))

            let timeoutBudget = min(
                1_800.0,
                max(configuration.timeoutSeconds, artifact.durationSeconds * 2.0 + 60.0)
            )
            let request = SpeechRequest(
                sessionID: sessionID,
                generation: SessionGeneration(rawValue: 1),
                audio: artifact,
                locale: configuration.locale,
                vocabulary: configuration.vocabulary,
                tone: configuration.tone,
                verbatim: configuration.verbatim,
                deadline: Date().addingTimeInterval(timeoutBudget),
                privacyRoute: configuration.privacyRoute
            )

            var finalTranscriptText: String?
            var latestSegmentText = ""

            let stream = recognizer.transcribe(request)
            for try await event in stream {
                try Task.checkCancellation()
                switch event {
                case .segment(let segment):
                    let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        latestSegmentText = trimmed
                        continuation.yield(.partialTranscript(trimmed))
                    }
                case .metrics:
                    break
                case .completed(let completion):
                    finalTranscriptText = completion.rawTranscript.text
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }

            try Task.checkCancellation()

            let resolvedText = (finalTranscriptText ?? latestSegmentText)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !resolvedText.isEmpty else {
                throw FileTranscriptionError.emptyTranscript
            }

            continuation.yield(.completed(
                text: resolvedText,
                provider: descriptor,
                metadata: metadata
            ))
            continuation.finish()
        } catch is CancellationError {
            if let recognizer = activeRecognizer(for: sessionID) {
                await recognizer.cancel(sessionID: sessionID)
            }
            continuation.finish(throwing: FileTranscriptionError.cancelled)
        } catch let error as FileTranscriptionError {
            continuation.finish(throwing: error)
        } catch let failure as VoiceFailure {
            if failure.code == .captureBackpressure,
               let providerID = failure.providerID,
               providerID == VoiceSessionSnapshotFactory.ProviderID.whisperServer
               || providerID == VoiceSessionSnapshotFactory.ProviderID.gemini {
                let providerName = activeRecognizer(for: sessionID)?.descriptor.displayName
                    ?? configuration.preferredProviderDisplayName
                continuation.finish(throwing: FileTranscriptionError.payloadTooLarge(
                    providerDisplayName: providerName,
                    limitDescription: Self.payloadLimitDescription(forProviderID: providerID)
                ))
            } else if failure.code == .cloudAudioConsentRequired {
                let providerName = activeRecognizer(for: sessionID)?.descriptor.displayName
                    ?? configuration.preferredProviderDisplayName
                continuation.finish(throwing: FileTranscriptionError.cloudConsentRequired(
                    providerDisplayName: providerName
                ))
            } else if failure.code == .speechNoSpeech {
                continuation.finish(throwing: FileTranscriptionError.emptyTranscript)
            } else {
                continuation.finish(throwing: FileTranscriptionError.providerFailure(failure))
            }
        } catch {
            continuation.finish(throwing: FileTranscriptionError.providerFailure(
                VoiceFailure(
                    stage: .recognition,
                    code: .endpointUnreachable,
                    redactedDetail: error.localizedDescription
                )
            ))
        }
    }
}
