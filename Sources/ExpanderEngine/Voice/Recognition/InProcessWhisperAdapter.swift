import Foundation

/// On-device speech recognizer backed directly by the embedded `whisper.xcframework`
/// runtime (`WhisperRuntimeActor`).
///
/// Feeds 16 kHz mono Float32 PCM samples directly into `whisper_full` on a dedicated serial
/// background queue — zero external server process, zero loopback HTTP hop, strictly `.onDeviceOnly`.
public final class InProcessWhisperAdapter: SpeechRecognizer, @unchecked Sendable {
    public static let providerID = "whispercpp.inprocess"

    typealias ModelStatusInspector = @Sendable (String) async -> WhisperModelStatus
    typealias PCMDecoder = @Sendable (URL, Int) throws -> [Float]

    public let descriptor: SpeechProviderDescriptor

    private let runtime: WhisperRuntimeActor
    private let selectedModelProvider: @Sendable () -> String
    private let modelStatusInspector: ModelStatusInspector
    private let pcmDecoder: PCMDecoder
    private let maximumSamples: Int

    public convenience init(runtime: WhisperRuntimeActor = .shared) {
        self.init(
            runtime: runtime,
            selectedModelProvider: { VoicePreferences.whisperModel },
            modelStatusInspector: { modelID in
                await WhisperServerSetup.inspectModel(modelID)
            },
            pcmDecoder: { url, maximumSamples in
                try WhisperAudioPayload.pcmFloat32_16kMono(
                    from: url,
                    maximumSamples: maximumSamples
                )
            },
            maximumSamples: WhisperAudioPayload.maximumPCM16kFloatSamples
        )
    }

    init(
        runtime: WhisperRuntimeActor,
        selectedModelProvider: @escaping @Sendable () -> String,
        modelStatusInspector: @escaping ModelStatusInspector,
        pcmDecoder: @escaping PCMDecoder,
        maximumSamples: Int = WhisperAudioPayload.maximumPCM16kFloatSamples
    ) {
        self.runtime = runtime
        self.selectedModelProvider = selectedModelProvider
        self.modelStatusInspector = modelStatusInspector
        self.pcmDecoder = pcmDecoder
        self.maximumSamples = maximumSamples
        self.descriptor = SpeechProviderDescriptor(
            id: Self.providerID,
            displayName: "Local Whisper (On-Device)",
            modelVersion: "whisper-embedded",
            privacyRoute: .onDeviceOnly,
            supportsStreaming: false,
            supportsContextualStrings: true
        )
    }

    public func probe() async -> ProviderReadiness {
        let modelID = selectedModelProvider()
        guard WhisperModelCatalog.descriptor(for: modelID) != nil else {
            return .requiresConfiguration(.missingModelDownload)
        }
        let status = await modelStatusInspector(modelID)
        switch status {
        case .verified:
            let evidence = ProviderEvidence(
                providerID: descriptor.id,
                modelVersion: modelID,
                probeTimestamp: Date(),
                capabilities: ["onDevice", "embeddedWhisper", "whisperInference"]
            )
            return .ready(evidence)
        case .missing, .unsupportedModel:
            return .requiresConfiguration(.missingModelDownload)
        case .digestMismatch, .wrongSize, .changedDuringVerification:
            return .corrupt(reason: .modelDigestMismatch)
        case .unreadable:
            return .corrupt(reason: .modelLoadFailed)
        }
    }

    public func transcribe(_ request: SpeechRequest) -> AsyncThrowingStream<SpeechEvent, Error> {
        // The session manifest's model wins over the live preference.
        let modelID = request.speechModelID ?? selectedModelProvider()
        let runtime = self.runtime
        let pcmDecoder = self.pcmDecoder
        let maximumSamples = self.maximumSamples
        let descriptor = self.descriptor

        return AsyncThrowingStream { continuation in
            let task = Task {
                let startTime = Date()
                do {
                    try Task.checkCancellation()

                    let samples = try await Task.detached(priority: .userInitiated) {
                        try pcmDecoder(request.audio.fileURL, maximumSamples)
                    }.value
                    try Task.checkCancellation()

                    let languageCode = Self.resolvedWhisperLanguage(
                        for: request,
                        modelID: modelID
                    )
                    let initialPrompt = WhisperCppServerAdapter.vocabularyPrompt(
                        from: request.vocabulary.terms
                    )

                    let inferenceResult = try await runtime.transcribe(
                        sessionID: request.sessionID,
                        modelID: modelID,
                        samples: samples,
                        language: languageCode,
                        initialPrompt: initialPrompt
                    )
                    try Task.checkCancellation()

                    var text = inferenceResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    var segments = inferenceResult.segments
                    // The reducer rebuilds a completion shorter than its segments from the
                    // segments, so both have to drop what was never said.
                    if segments.contains(where: { RecognitionArtifactFilter.isMarker($0.text) }) {
                        segments.removeAll { RecognitionArtifactFilter.isMarker($0.text) }
                        text = RecognitionArtifactFilter.joinedLines(segments.map(\.text).joined(separator: "\n"))
                    }
                    if RecognitionArtifactFilter.isSilenceArtifact(
                        text,
                        promptTerms: request.vocabulary.terms,
                        audio: .measure(samples: samples)
                    ) {
                        text = ""
                        segments = []
                    }
                    let latencyMs = Date().timeIntervalSince(startTime) * 1_000
                    let resolvedLocaleID = inferenceResult.detectedLanguage
                        ?? request.locale.identifier

                    let raw = RawTranscript(
                        text: text,
                        localeIdentifier: resolvedLocaleID,
                        confidence: 0.95,
                        providerID: descriptor.id,
                        modelVersion: modelID,
                        latencyMs: latencyMs,
                        audioSHA256: request.audio.sha256Hex,
                        isFinal: true
                    )

                    if segments.isEmpty {
                        let segment = SpeechSegment(
                            segmentID: UUID().uuidString,
                            revision: 1,
                            startSeconds: 0,
                            durationSeconds: request.audio.durationSeconds,
                            text: text,
                            confidence: 0.95,
                            finality: .final
                        )
                        continuation.yield(.segment(segment))
                    } else {
                        for (index, item) in segments.enumerated() {
                            let segment = SpeechSegment(
                                segmentID: "\(request.sessionID.rawValue.uuidString)-\(index)",
                                revision: 1,
                                startSeconds: item.startSeconds,
                                durationSeconds: item.durationSeconds,
                                text: item.text,
                                confidence: 0.95,
                                finality: .final
                            )
                            continuation.yield(.segment(segment))
                        }
                    }

                    let completion = SpeechCompletion(
                        rawTranscript: raw,
                        finalSegmentCount: max(1, segments.count),
                        totalDurationSeconds: request.audio.durationSeconds
                    )
                    continuation.yield(.completed(completion))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let runtimeError as WhisperRuntimeError {
                    if runtimeError == .cancelled {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.finish(
                            throwing: Self.mapRuntimeError(runtimeError, providerID: descriptor.id)
                        )
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                Task {
                    await runtime.cancel(sessionID: request.sessionID)
                }
            }
        }
    }

    public func cancel(sessionID: VoiceSessionID) async {
        await runtime.cancel(sessionID: sessionID)
    }

    static func resolvedWhisperLanguage(
        for request: SpeechRequest,
        modelID: String
    ) -> String {
        if let modelDescriptor = WhisperModelCatalog.descriptor(for: modelID),
           !modelDescriptor.isMultilingual {
            return "en"
        }
        return request.dictationLanguage.whisperLanguageCode(systemLocale: request.locale)
    }

    private static func mapRuntimeError(
        _ error: WhisperRuntimeError,
        providerID: String
    ) -> VoiceFailure {
        switch error {
        case .unsupportedModel, .modelMissing:
            return VoiceFailure(
                stage: .recognition,
                code: .modelNotFound,
                providerID: providerID,
                retryClass: .afterUserAction,
                artifactState: .durable,
                userAction: .downloadModel,
                redactedDetail: "Selected Whisper model is not downloaded"
            )
        case .modelWrongSize, .modelDigestMismatch, .modelChangedDuringVerification:
            return VoiceFailure(
                stage: .recognition,
                code: .modelDigestMismatch,
                providerID: providerID,
                retryClass: .afterUserAction,
                artifactState: .durable,
                userAction: .downloadModel,
                redactedDetail: "Selected Whisper model failed SHA-256 verification"
            )
        case .modelUnreadable, .loadFailed, .runtimeUnavailable:
            return VoiceFailure(
                stage: .recognition,
                code: .modelLoadFailed,
                providerID: providerID,
                retryClass: .afterUserAction,
                artifactState: .durable,
                userAction: .retryWithOtherProvider,
                redactedDetail: "Embedded Whisper runtime could not load the selected model"
            )
        case .insufficientMemory(let requiredBytes, let availableBytes):
            let requiredMB = requiredBytes / (1_024 * 1_024)
            let availableMB = availableBytes / (1_024 * 1_024)
            return VoiceFailure(
                stage: .recognition,
                code: .modelLoadFailed,
                providerID: providerID,
                retryClass: .afterUserAction,
                artifactState: .durable,
                userAction: .retryWithOtherProvider,
                redactedDetail: "Not enough free memory to load Whisper model (\(availableMB) MB available, \(requiredMB) MB required)"
            )
        case .inferenceFailed(let code):
            return VoiceFailure(
                stage: .recognition,
                code: .modelLoadFailed,
                providerID: providerID,
                retryClass: .immediateSameRoute,
                artifactState: .durable,
                userAction: .retryWithOtherProvider,
                redactedDetail: "Embedded Whisper inference failed with status \(code)"
            )
        case .cancelled:
            return VoiceFailure(
                stage: .recognition,
                code: .requestTimeout,
                providerID: providerID,
                retryClass: .none,
                artifactState: .durable,
                redactedDetail: "Embedded Whisper inference cancelled"
            )
        }
    }
}
