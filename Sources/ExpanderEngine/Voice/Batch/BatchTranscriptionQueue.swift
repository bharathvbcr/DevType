import Foundation

/// Lifecycle state of a single file in `BatchTranscriptionQueue`.
public enum BatchTranscriptionStatus: Equatable, Sendable {
    case queued
    case extracting
    case transcribing(progress: Double)
    case completed
    case failed(String)
    case cancelled

    public var isActive: Bool {
        switch self {
        case .extracting, .transcribing:
            return true
        case .queued, .completed, .failed, .cancelled:
            return false
        }
    }

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled:
            return true
        case .queued, .extracting, .transcribing:
            return false
        }
    }
}

/// Snapshot of a single media item managed by `BatchTranscriptionQueue`.
public struct BatchTranscriptionItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let sourceURL: URL
    public let fileName: String
    public var durationSeconds: Double?
    public var status: BatchTranscriptionStatus
    public var segments: [SpeechSegment]
    public var providerID: String?
    public var failure: VoiceFailure?

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        fileName: String? = nil,
        durationSeconds: Double? = nil,
        status: BatchTranscriptionStatus = .queued,
        segments: [SpeechSegment] = [],
        providerID: String? = nil,
        failure: VoiceFailure? = nil
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.fileName = fileName ?? sourceURL.lastPathComponent
        self.durationSeconds = durationSeconds
        self.status = status
        self.segments = segments
        self.providerID = providerID
        self.failure = failure
    }

    /// Plain-text transcript stitched from `segments`.
    public var fullText: String {
        TranscriptExporter.export(segments: segments, format: .txt)
    }

    /// Word count across all transcript segments.
    public var wordCount: Int {
        segments.reduce(0) { total, segment in
            total + segment.text.split { $0.isWhitespace || $0.isNewline }.count
        }
    }
}

/// Provider, privacy route, and chunking settings applied to queued batch jobs.
public struct BatchTranscriptionConfiguration: Equatable, Sendable {
    /// Fallback overlap used when continuous audio has no quiet pause in the lookback window.
    public static let defaultChunkOverlapSeconds: Double = 1.5

    /// Default Transcription Studio correction policy: preserves protected spans and applies
    /// custom dictionary replacements while keeping spoken punctuation disabled for pre-recorded audio.
    public static let defaultStudioCorrectionPolicy = CorrectionPolicy(
        tone: .standard,
        allowDisfluencyRemoval: true,
        allowFalseStartRemoval: true,
        allowSpokenPunctuation: false,
        allowNumberFormatting: true,
        preserveProtectedSpans: true
    )

    public var preferredProviderID: String?
    public var privacyRoute: PrivacyRoute
    public var locale: Locale
    /// Spoken-language choice handed to the recognizer (Whisper's `language`, Gemini steering).
    public var dictationLanguage: DictationLanguage
    public var vocabulary: VocabularySnapshot
    public var correctionPolicy: CorrectionPolicy
    public var chunkOverlapSeconds: Double
    public var maxChunkBytesOverride: Int?

    public init(
        preferredProviderID: String? = nil,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        locale: Locale = Locale.current,
        dictationLanguage: DictationLanguage = .system,
        vocabulary: VocabularySnapshot = VocabularySnapshot(),
        correctionPolicy: CorrectionPolicy = BatchTranscriptionConfiguration.defaultStudioCorrectionPolicy,
        chunkOverlapSeconds: Double = BatchTranscriptionConfiguration.defaultChunkOverlapSeconds,
        maxChunkBytesOverride: Int? = nil
    ) {
        self.preferredProviderID = preferredProviderID
        self.privacyRoute = privacyRoute
        self.locale = locale
        self.dictationLanguage = dictationLanguage
        self.vocabulary = vocabulary
        self.correctionPolicy = correctionPolicy
        self.chunkOverlapSeconds = chunkOverlapSeconds
        self.maxChunkBytesOverride = maxChunkBytesOverride
    }

    /// Builds a configuration matching the user's current `VoicePreferences.transcriptionEngine`.
    public static func fromPreferences(
        engine: TranscriptionEngine = VoicePreferences.transcriptionEngine,
        locale: Locale? = nil,
        dictationLanguage: DictationLanguage = VoicePreferences.dictationLanguage
    ) -> BatchTranscriptionConfiguration {
        let route = VoiceSessionSnapshotFactory.privacyRoute(for: engine)
        let preferredID: String
        switch engine {
        case .gemini:
            preferredID = VoiceSessionSnapshotFactory.ProviderID.gemini
        case .whisperLocal:
            // #186 made the embedded runtime the Whisper provider; the server adapter is no
            // longer started by DevType.
            preferredID = VoiceSessionSnapshotFactory.ProviderID.whisperInProcess
        case .appleSpeech, .localLLM:
            if #available(macOS 26.0, *) {
                preferredID = VoiceSessionSnapshotFactory.ProviderID.appleSpeechAnalyzer
            } else {
                preferredID = VoiceSessionSnapshotFactory.ProviderID.appleSpeechLegacy
            }
        }
        let dictionary = VoicePreferences.customDictionary
        return BatchTranscriptionConfiguration(
            preferredProviderID: preferredID,
            privacyRoute: route,
            locale: locale ?? dictationLanguage.resolvedLocale(),
            dictationLanguage: dictationLanguage,
            vocabulary: VocabularySnapshot(
                terms: Array(Set(dictionary.values)).sorted(),
                replacements: dictionary
            ),
            correctionPolicy: Self.defaultStudioCorrectionPolicy,
            chunkOverlapSeconds: Self.defaultChunkOverlapSeconds
        )
    }
}

/// Sequential batch transcription actor that extracts audio from media files, splits long files
/// to fit provider payload budgets, enforces `PrivacyRoute.permits(_:)`, supports per-item cancel
/// and retry, and immediately deletes temporary scratch files on completion or cancellation.
public actor BatchTranscriptionQueue {
    public typealias ChunkSplitter = @Sendable (AudioArtifact, Int, Double, URL) throws -> [AudioChunk]

    private let registry: SpeechProviderRegistry
    private let extractor: any MediaAudioExtracting
    private let corrector: any TranscriptCorrector
    private let chunkSplitter: ChunkSplitter
    private let cloudConsentProvider: @Sendable () -> Bool
    private let scratchRootDirectory: URL

    private var configuration: BatchTranscriptionConfiguration
    private var items: [BatchTranscriptionItem] = []
    private var activeItemID: UUID?
    private var activeTask: Task<Void, Never>?
    private var activeRecognizer: (any SpeechRecognizer)?
    private var activeSessionID: VoiceSessionID?
    private var activeScratchDirectory: URL?
    private var onChange: (@Sendable ([BatchTranscriptionItem]) -> Void)?

    public init(
        registry: SpeechProviderRegistry = .shared,
        extractor: any MediaAudioExtracting = MediaAudioExtractor(),
        corrector: any TranscriptCorrector = DeterministicCorrector(),
        chunkSplitter: @escaping ChunkSplitter = { artifact, maxBytes, overlap, dir in
            try AudioChunker.split(
                artifact: artifact,
                maxChunkBytes: maxBytes,
                overlapSeconds: overlap,
                scratchDirectory: dir
            )
        },
        cloudConsentProvider: @escaping @Sendable () -> Bool = { VoicePreferences.hasCloudAudioConsent },
        scratchRootDirectory: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-batch-transcription", isDirectory: true),
        configuration: BatchTranscriptionConfiguration = .fromPreferences()
    ) {
        self.registry = registry
        self.extractor = extractor
        self.corrector = corrector
        self.chunkSplitter = chunkSplitter
        self.cloudConsentProvider = cloudConsentProvider
        self.scratchRootDirectory = scratchRootDirectory
        self.configuration = configuration
    }

    public func setOnChange(_ handler: (@Sendable ([BatchTranscriptionItem]) -> Void)?) {
        onChange = handler
    }

    public func currentConfiguration() -> BatchTranscriptionConfiguration {
        configuration
    }

    public func updateConfiguration(_ configuration: BatchTranscriptionConfiguration) {
        self.configuration = configuration
    }

    public func itemsSnapshot() -> [BatchTranscriptionItem] {
        items
    }

    public func item(id: UUID) -> BatchTranscriptionItem? {
        items.first { $0.id == id }
    }

    /// Appends `urls` to the queue and starts sequential processing if idle.
    @discardableResult
    public func enqueue(urls: [URL], autoStart: Bool = true) -> [BatchTranscriptionItem] {
        var added: [BatchTranscriptionItem] = []
        for url in urls {
            let item = BatchTranscriptionItem(sourceURL: url, status: .queued)
            items.append(item)
            added.append(item)
        }
        if !added.isEmpty {
            notifyChange()
            if autoStart {
                startNextIfIdle()
            }
        }
        return added
    }

    /// Starts processing the next queued item if the queue is currently idle.
    public func startProcessing() {
        startNextIfIdle()
    }

    /// Updates a segment's text in place (used for inline edits in Transcription Studio before export).
    public func updateSegmentText(itemID: UUID, segmentIndex: Int, text: String) {
        guard let itemIndex = items.firstIndex(where: { $0.id == itemID }),
              items[itemIndex].segments.indices.contains(segmentIndex) else {
            return
        }
        let existing = items[itemIndex].segments[segmentIndex]
        items[itemIndex].segments[segmentIndex] = SpeechSegment(
            segmentID: existing.segmentID,
            revision: existing.revision + 1,
            startSeconds: existing.startSeconds,
            durationSeconds: existing.durationSeconds,
            text: text,
            alternatives: existing.alternatives,
            confidence: existing.confidence,
            finality: existing.finality
        )
        notifyChange()
    }

    /// Cancels a single queued or actively running item and deletes any scratch files it created.
    public func cancel(id: UUID) async {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }

        if activeItemID == id {
            let task = activeTask
            let recognizer = activeRecognizer
            let sessionID = activeSessionID
            let scratchDir = activeScratchDirectory

            activeTask = nil
            activeItemID = nil
            activeRecognizer = nil
            activeSessionID = nil
            activeScratchDirectory = nil

            task?.cancel()
            if let recognizer, let sessionID {
                await recognizer.cancel(sessionID: sessionID)
            }
            if let scratchDir {
                try? FileManager.default.removeItem(at: scratchDir)
            }

            if let updatedIndex = items.firstIndex(where: { $0.id == id }) {
                items[updatedIndex].status = .cancelled
                items[updatedIndex].failure = nil
            }
            notifyChange()
            startNextIfIdle()
            return
        }

        if items[index].status == .queued {
            items[index].status = .cancelled
            items[index].failure = nil
            notifyChange()
        }
    }

    /// Cancels the active job and every queued job, cleaning up all scratch audio files immediately.
    public func cancelAll() async {
        let task = activeTask
        let recognizer = activeRecognizer
        let sessionID = activeSessionID
        let scratchDir = activeScratchDirectory

        activeTask = nil
        activeItemID = nil
        activeRecognizer = nil
        activeSessionID = nil
        activeScratchDirectory = nil

        task?.cancel()
        if let recognizer, let sessionID {
            await recognizer.cancel(sessionID: sessionID)
        }
        if let scratchDir {
            try? FileManager.default.removeItem(at: scratchDir)
        }

        var changed = false
        for idx in items.indices {
            if items[idx].status == .queued || items[idx].status.isActive {
                items[idx].status = .cancelled
                items[idx].failure = nil
                changed = true
            }
        }
        if changed {
            notifyChange()
        }
    }

    /// Re-queues a failed or cancelled item and starts processing if idle.
    public func retry(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        switch items[index].status {
        case .failed, .cancelled:
            items[index].status = .queued
            items[index].segments = []
            items[index].failure = nil
            notifyChange()
            startNextIfIdle()
        case .queued:
            startNextIfIdle()
        case .extracting, .transcribing, .completed:
            break
        }
    }

    /// Removes an item from the queue, cancelling it first if it is currently running.
    public func remove(id: UUID) async {
        if activeItemID == id {
            await cancel(id: id)
        }
        if let index = items.firstIndex(where: { $0.id == id }) {
            items.remove(at: index)
            notifyChange()
        }
    }

    // MARK: - Sequential Execution

    private func startNextIfIdle() {
        guard activeTask == nil else { return }
        guard let next = items.first(where: { $0.status == .queued }) else { return }

        let itemID = next.id
        let sourceURL = next.sourceURL
        let config = configuration
        activeItemID = itemID

        activeTask = Task {
            await self.runJob(itemID: itemID, sourceURL: sourceURL, config: config)
        }
    }

    private func runJob(
        itemID: UUID,
        sourceURL: URL,
        config: BatchTranscriptionConfiguration
    ) async {
        let jobScratchDir = scratchRootDirectory
            .appendingPathComponent("job-\(itemID.uuidString)-\(UUID().uuidString)", isDirectory: true)
        activeScratchDirectory = jobScratchDir

        defer {
            try? FileManager.default.removeItem(at: jobScratchDir)
            if activeItemID == itemID {
                activeTask = nil
                activeItemID = nil
                activeRecognizer = nil
                activeSessionID = nil
                activeScratchDirectory = nil
            }
            startNextIfIdle()
        }

        do {
            try Task.checkCancellation()

            // Enforce cloud consent before resolving or extracting when cloud is requested.
            guard VoicePermissionPolicy.mayStartCloudAudio(
                privacyRoute: config.privacyRoute,
                consentGranted: cloudConsentProvider()
            ) else {
                throw VoiceFailure(
                    stage: .recognition,
                    code: .cloudAudioConsentRequired,
                    providerID: config.preferredProviderID,
                    retryClass: .afterUserAction,
                    artifactState: .absent,
                    userAction: .retryWithOtherProvider,
                    redactedDetail: "Cloud audio consent is required before uploading audio"
                )
            }

            // Refuse immediately if the preferred provider requires a wider privacy route.
            if let preferredID = config.preferredProviderID,
               let preferredProvider = await registry.provider(for: preferredID),
               !config.privacyRoute.permits(preferredProvider.descriptor.privacyRoute) {
                throw VoiceFailure(
                    stage: .recognition,
                    code: .noReadyProvider,
                    providerID: preferredID,
                    retryClass: .afterUserAction,
                    artifactState: .absent,
                    userAction: .retryWithOtherProvider,
                    redactedDetail: "Selected provider exceeds the active privacy route"
                )
            }

            let resolution = await registry.resolveActiveRecognizer(
                preferredID: config.preferredProviderID,
                privacyRoute: config.privacyRoute
            )
            guard let recognizer = resolution.recognizer else {
                throw resolution.failure ?? VoiceFailure(
                    stage: .recognition,
                    code: .noReadyProvider,
                    providerID: config.preferredProviderID,
                    retryClass: .afterUserAction,
                    artifactState: .absent,
                    userAction: .retryWithOtherProvider,
                    redactedDetail: "No permitted speech provider reported ready"
                )
            }

            // Defense-in-depth: never allow a recognizer wider than the configured privacy route.
            guard config.privacyRoute.permits(recognizer.descriptor.privacyRoute) else {
                throw VoiceFailure(
                    stage: .recognition,
                    code: .noReadyProvider,
                    providerID: recognizer.descriptor.id,
                    retryClass: .afterUserAction,
                    artifactState: .absent,
                    userAction: .retryWithOtherProvider,
                    redactedDetail: "Resolved speech provider is not permitted by privacy route"
                )
            }

            activeRecognizer = recognizer
            updateItem(id: itemID) { item in
                item.providerID = recognizer.descriptor.id
                item.status = .extracting
                item.failure = nil
            }

            let extractedArtifact = try await extractor.extract(from: sourceURL, into: jobScratchDir)
            try Task.checkCancellation()

            updateItem(id: itemID) { item in
                item.durationSeconds = extractedArtifact.durationSeconds
                item.status = .transcribing(progress: 0)
            }

            let maxBytes = config.maxChunkBytesOverride
                ?? AudioChunker.payloadBudgetBytes(for: recognizer.descriptor.id)
            let chunks = try chunkSplitter(
                extractedArtifact,
                maxBytes,
                config.chunkOverlapSeconds,
                jobScratchDir
            )
            try Task.checkCancellation()

            var chunkResults: [(offsetSeconds: Double, segments: [SpeechSegment])] = []
            chunkResults.reserveCapacity(chunks.count)

            for (chunkIndex, chunk) in chunks.enumerated() {
                try Task.checkCancellation()
                let chunkSessionID = VoiceSessionID()
                activeSessionID = chunkSessionID

                let request = SpeechRequest(
                    sessionID: chunkSessionID,
                    generation: SessionGeneration(rawValue: UInt64(chunkIndex + 1)),
                    audio: chunk.artifact,
                    locale: config.locale,
                    dictationLanguage: config.dictationLanguage,
                    vocabulary: config.vocabulary,
                    tone: .neutral,
                    verbatim: false,
                    deadline: Date().addingTimeInterval(max(120, chunk.artifact.durationSeconds * 2 + 60)),
                    privacyRoute: config.privacyRoute
                )

                var collectedSegments: [String: SpeechSegment] = [:]
                var segmentOrder: [String] = []
                var completionTranscript: String?

                do {
                    let stream = recognizer.transcribe(request)
                    for try await event in stream {
                        try Task.checkCancellation()
                        switch event {
                        case .segment(let segment):
                            if collectedSegments[segment.segmentID] == nil {
                                segmentOrder.append(segment.segmentID)
                            }
                            collectedSegments[segment.segmentID] = segment
                        case .metrics:
                            break
                        case .completed(let completion):
                            completionTranscript = completion.rawTranscript.text
                        }
                    }
                } catch is CancellationError {
                    await recognizer.cancel(sessionID: chunkSessionID)
                    throw CancellationError()
                }

                let orderedSegments = segmentOrder.compactMap { collectedSegments[$0] }
                let finalChunkSegments: [SpeechSegment]
                if !orderedSegments.isEmpty {
                    finalChunkSegments = orderedSegments
                } else if let text = completionTranscript?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty {
                    finalChunkSegments = [
                        SpeechSegment(
                            segmentID: "chunk-\(chunkIndex)-full",
                            revision: 1,
                            startSeconds: 0,
                            durationSeconds: chunk.artifact.durationSeconds,
                            text: text,
                            finality: .final
                        )
                    ]
                } else {
                    finalChunkSegments = []
                }

                chunkResults.append((offsetSeconds: chunk.startOffsetSeconds, segments: finalChunkSegments))

                if chunk.isTemporaryFile {
                    try? FileManager.default.removeItem(at: chunk.artifact.fileURL)
                }

                let progress = Double(chunkIndex + 1) / Double(max(1, chunks.count))
                updateItem(id: itemID) { item in
                    item.status = .transcribing(progress: min(0.99, progress))
                }
            }

            try Task.checkCancellation()

            let mergedSegments = AudioChunker.mergeChunkSegments(chunkResults)
            let correctedSegments = try await applyCorrection(
                to: mergedSegments,
                config: config,
                recognizerDescriptor: recognizer.descriptor,
                audioSHA256: extractedArtifact.sha256Hex
            )
            try Task.checkCancellation()

            updateItem(id: itemID) { item in
                item.segments = correctedSegments
                item.status = .completed
                item.failure = nil
            }
        } catch is CancellationError {
            updateItem(id: itemID) { item in
                item.status = .cancelled
                item.failure = nil
            }
        } catch let failure as VoiceFailure {
            DevTypeLog.voice.error(
                "[BatchTranscription] job failed code=\(failure.code.rawValue, privacy: .public)"
            )
            updateItem(id: itemID) { item in
                item.status = .failed(failure.redactedDetail ?? failure.code.rawValue)
                item.failure = failure
            }
        } catch {
            DevTypeLog.voice.error(
                "[BatchTranscription] job failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            let wrapped = VoiceFailure(
                stage: .recognition,
                code: .audioEncodingFailed,
                providerID: config.preferredProviderID,
                retryClass: .afterUserAction,
                artifactState: .absent,
                redactedDetail: error.localizedDescription
            )
            updateItem(id: itemID) { item in
                item.status = .failed(error.localizedDescription)
                item.failure = wrapped
            }
        }
    }

    private func applyCorrection(
        to segments: [SpeechSegment],
        config: BatchTranscriptionConfiguration,
        recognizerDescriptor: SpeechProviderDescriptor,
        audioSHA256: String
    ) async throws -> [SpeechSegment] {
        guard !segments.isEmpty,
              config.privacyRoute.permits(corrector.descriptor.privacyRoute) else {
            return segments
        }

        let correctionSessionID = VoiceSessionID()
        var corrected: [SpeechSegment] = []
        corrected.reserveCapacity(segments.count)

        for (index, segment) in segments.enumerated() {
            try Task.checkCancellation()
            let raw = RawTranscript(
                text: segment.text,
                localeIdentifier: config.locale.identifier,
                confidence: segment.confidence,
                providerID: recognizerDescriptor.id,
                modelVersion: recognizerDescriptor.modelVersion,
                audioSHA256: audioSHA256
            )
            let finalTranscript = await CorrectionPipeline.execute(
                rawTranscript: raw,
                corrector: corrector,
                policy: config.correctionPolicy,
                vocabulary: config.vocabulary,
                dictationLanguage: config.dictationLanguage,
                deadline: Date().addingTimeInterval(30),
                privacyRoute: config.privacyRoute,
                sessionID: correctionSessionID,
                generation: SessionGeneration(rawValue: UInt64(index + 1))
            )
            try Task.checkCancellation()

            let finalText: String
            switch finalTranscript.validationOutcome {
            case .accepted:
                finalText = finalTranscript.text
            case .fallbackToRaw, .rejected, .notApplicable:
                finalText = segment.text
            }

            corrected.append(
                SpeechSegment(
                    segmentID: segment.segmentID,
                    revision: segment.revision,
                    startSeconds: segment.startSeconds,
                    durationSeconds: segment.durationSeconds,
                    text: finalText,
                    alternatives: segment.alternatives,
                    confidence: segment.confidence,
                    finality: segment.finality
                )
            )
        }

        return corrected
    }

    private func updateItem(id: UUID, mutate: (inout BatchTranscriptionItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[index])
        notifyChange()
    }

    private func notifyChange() {
        let snapshot = items
        onChange?(snapshot)
    }
}
