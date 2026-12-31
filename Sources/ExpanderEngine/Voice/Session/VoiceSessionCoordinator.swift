import Foundation
import AVFoundation

enum LiveRecognitionFailureDisposition: Equatable, Sendable {
    case disableOptionalPreview
    case failSession
}

public actor VoiceSessionCoordinator {
    public static let shared = VoiceSessionCoordinator()
    /// A forgotten hands-free session must not consume disk forever. Reaching this finite budget
    /// follows the ordinary stop/finalize path so the captured audio is preserved.
    public static let defaultMaximumCaptureSeconds: Double = 30 * 60

    private var activeState: VoiceSessionState? {
        didSet { Self.syncLiveSessionRegistry(old: oldValue, new: activeState) }
    }

    /// Keeps `VoiceLiveSessionRegistry` in step with the session this coordinator is running, so
    /// History and retention skip its directory until it reaches a terminal phase or is replaced.
    private static func syncLiveSessionRegistry(old: VoiceSessionState?, new: VoiceSessionState?) {
        let registry = VoiceLiveSessionRegistry.shared
        if let old, old.snapshot.sessionID != new?.snapshot.sessionID {
            registry.end(old.snapshot.sessionID)
        }
        guard let new else { return }
        switch new.phase {
        case .completed, .failed, .cancelled, .recoverable:
            registry.end(new.snapshot.sessionID)
        default:
            registry.begin(new.snapshot.sessionID)
        }
    }

    /// Whether a phase notification carries new information.
    ///
    /// A notification that does not change the phase says nothing, and the recognizer emits one
    /// per revision: a 32-second session announced `recognizing` eighty times inside 0.7 s, each
    /// one a disk append to the trace and a HUD redraw, burying the transitions that do matter in
    /// the one file a report is diagnosed from.
    ///
    /// Generation is part of the identity so a new session always announces its own first phase,
    /// even when it matches where the previous session left off.
    ///
    /// Expressed as a static so the rule is table-testable rather than reachable only by booting a
    /// session against a real microphone.
    static func shouldAnnouncePhase(
        _ phase: SessionPhase,
        generation: SessionGeneration,
        lastAnnounced: (generation: SessionGeneration, phase: SessionPhase)?
    ) -> Bool {
        guard let last = lastAnnounced else { return true }
        return last.generation != generation || last.phase != phase
    }

    /// The last phase actually announced, and the generation it belonged to.
    ///
    /// Scoped by generation so a new session always announces its own first phase, even when
    /// that phase happens to match where the previous session left off.
    private var lastNotifiedPhase: (generation: SessionGeneration, phase: SessionPhase)?
    /// `internal` rather than `private` only so `VoiceCaptureRaceTests` can retire a generation
    /// mid-flight, which is the whole shape of the race being guarded.
    var taskBag: SessionTaskBag?
    private let capture: any VoiceCaptureEngine
    private let audioArbitrator: VoiceAudioArbitrator
    private let store: VoiceSessionStore
    private let speechRegistry: SpeechProviderRegistry
    private let correctionRegistry: CorrectionProviderRegistry
    private let diagnosticsRecorder: VoiceDiagnosticsRecorder
    private let maximumCaptureSeconds: Double
    private let postCaptureWatchdogArmPreparation: (@Sendable () async -> Void)?
    private let captureWatchdogArmPreparation: (@Sendable () async -> Void)?
    private let startStatePreparation: (@Sendable (SessionGeneration) async -> Void)?
    /// The latest caller admitted to the pre-state portion of `startSession`. The actor is
    /// reentrant at cleanup and MainActor hops, so a task bag alone is not installed early enough
    /// to prevent an older caller from resuming and publishing stale state.
    private var startAdmissionID: UUID?
    /// Half-duplex audio lease held while the microphone tap is open for the active session.
    private var activeAudioLease: VoiceAudioArbitrator.CaptureLease?

    public var onPhaseChange: (@Sendable (SessionPhase) -> Void)?
    /// Generation-aware phase observation for lifecycle owners that must reject a terminal update
    /// queued by an older session after a newer attempt has begun.
    public var onPhaseChangeWithGeneration: (@Sendable (SessionPhase, SessionGeneration) -> Void)?

    /// Emitted for each live segment while audio is still being captured, so the delivery
    /// layer can type progressively. `.volatile` segments are still being revised;
    /// `.final` marks an endpoint and seals a commit barrier.
    public var onLiveSegment: (@Sendable (SpeechSegment) -> Void)?

    /// Live microphone level, forwarded for HUD metering.
    public var onAudioLevel: (@Sendable (Float) -> Void)?

    /// Gives the app a chance to claim the transcript as a spoken command before it is
    /// typed. Returning `true` means the app handled it and nothing should be inserted.
    public var onDeliveryIntercept: (@Sendable (String) async -> Bool)?

    /// One content-free event for any failure, cancellation, or supersession. AppKit uses the
    /// same object that was persisted by `VoiceDiagnosticsRecorder`, so Activity and the support
    /// report cannot drift into two different explanations of the same terminal edge.
    public var onTerminalDiagnostic: (@Sendable (VoiceTerminalDiagnostic) -> Void)?

    /// Emitted immediately when a session finishes as `.savedButNotInserted` so the UI and
    /// Recent Activity can surface a recoverable dictation without waiting for relaunch.
    public var onRecoverableSessionSaved: (@Sendable (VoiceSessionID, Int, Date) -> Void)?

    /// Emitted when an unready selected engine is replaced by a different engine family, so the
    /// HUD can name what actually transcribed the recording.
    public var onSpeechEngineFallback: (@Sendable (SpeechProviderDescriptor, SessionGeneration) -> Void)?

    /// Emitted when stop-to-insert finishes with a content-free stage latency summary.
    public var onFinishLatencyTrace: (@Sendable (VoiceFinishLatencyTrace) -> Void)?

    private struct PendingFinishLatency {
        let generation: SessionGeneration
        let stopStartedAtNs: UInt64
        var speechProvider: VoiceTerminalDiagnostic.Provider
        var correctionProvider: VoiceTerminalDiagnostic.Provider
        var audioFinalizeMs: Double?
        var flacEncodeMs: Double?
        var recognitionMs: Double?
        var correctionMs: Double?
        var deliveryMs: Double?
    }

    private var pendingFinishLatency: PendingFinishLatency?
    private var completedFinishTraceIDs: [(generation: SessionGeneration, traceID: UUID)] = []

    private var liveStream: LiveSpeechStream?
    /// The reducer starts capture in a child task. Stop must join that setup task before it asks
    /// the capture actor to finalize; otherwise the actor may process stop first and a delayed
    /// start second, turning the microphone on after the user pressed Stop.
    private var captureStartTask: Task<Void, Never>?
    /// Terminal reducer commands are synchronous, while capture teardown is actor-isolated. Keep
    /// the scheduled teardown so the next generation can join it before opening the microphone.
    private var captureCleanupTask: Task<Void, Never>?
    /// Identifies the cleanup represented by `captureCleanupTask`. `startSession` is reentrant while
    /// it awaits teardown, so another terminal event can replace the retained task in that window;
    /// the identity makes the barrier loop until the latest cleanup has completed.
    private var captureCleanupID: UUID?
    private let captureCleanupPreparation: (@Sendable () async -> Void)?
    private let speechOutputPreemptionHandler: @Sendable () async -> Void

    /// Bounds every phase after capture ends. See `SessionWatchdog`.
    private let watchdog = SessionWatchdog()
    /// Retained so tests can join the deliberately delayed arm, and so its lifecycle is explicit
    /// rather than fire-and-forget coordinator work.
    private var postCaptureWatchdogArmTask: Task<Void, Never>?
    /// A separate instance bounds active capture, avoiding arm/disarm ordering between the
    /// recording timer and the post-capture provider timer.
    private let captureWatchdog = SessionWatchdog()
    /// Prevents a failed persistence report from recursively trying to persist its own failed
    /// manifest forever. The actor makes this a serialized state bit, not a racy global flag.
    private var handlingPersistenceFailure = false

    private init() {
        capture = DurableVoiceCapture.shared
        audioArbitrator = .shared
        store = .shared
        speechRegistry = .shared
        correctionRegistry = .shared
        diagnosticsRecorder = .shared
        maximumCaptureSeconds = Self.defaultMaximumCaptureSeconds
        postCaptureWatchdogArmPreparation = nil
        captureWatchdogArmPreparation = nil
        startStatePreparation = nil
        captureCleanupPreparation = nil
        speechOutputPreemptionHandler = {
            await SpeechOutputCoordinator.shared.preemptForDictation()
        }
    }

    /// Test seam. Production always goes through `shared`; this exists so the capture-start and
    /// capture-finalize races can be driven against a double instead of a live microphone.
    init(
        capture: any VoiceCaptureEngine,
        audioArbitrator: VoiceAudioArbitrator? = nil,
        store: VoiceSessionStore = .shared,
        speechRegistry: SpeechProviderRegistry = .shared,
        correctionRegistry: CorrectionProviderRegistry = .shared,
        diagnosticsRecorder: VoiceDiagnosticsRecorder = .shared,
        maximumCaptureSeconds: Double = VoiceSessionCoordinator.defaultMaximumCaptureSeconds,
        postCaptureWatchdogArmPreparation: (@Sendable () async -> Void)? = nil,
        captureWatchdogArmPreparation: (@Sendable () async -> Void)? = nil,
        startStatePreparation: (@Sendable (SessionGeneration) async -> Void)? = nil,
        captureCleanupPreparation: (@Sendable () async -> Void)? = nil,
        speechOutputCoordinator: SpeechOutputCoordinator? = nil,
        speechOutputPreemptionHandler: (@Sendable () async -> Void)? = nil,
        cancelActiveSynthesisHandler: (@Sendable () async -> Void)? = nil
    ) {
        self.capture = capture
        self.audioArbitrator = audioArbitrator ?? VoiceAudioArbitrator.makeTestingInstance()
        self.store = store
        self.speechRegistry = speechRegistry
        self.correctionRegistry = correctionRegistry
        self.diagnosticsRecorder = diagnosticsRecorder
        self.maximumCaptureSeconds = maximumCaptureSeconds
        self.postCaptureWatchdogArmPreparation = postCaptureWatchdogArmPreparation
        self.captureWatchdogArmPreparation = captureWatchdogArmPreparation
        self.startStatePreparation = startStatePreparation
        self.captureCleanupPreparation = captureCleanupPreparation
        if let speechOutputPreemptionHandler {
            self.speechOutputPreemptionHandler = speechOutputPreemptionHandler
        } else if let cancelActiveSynthesisHandler {
            self.speechOutputPreemptionHandler = cancelActiveSynthesisHandler
        } else if let speechOutputCoordinator {
            self.speechOutputPreemptionHandler = {
                await speechOutputCoordinator.preemptForDictation()
            }
        } else {
            self.speechOutputPreemptionHandler = {
                await SpeechOutputCoordinator.shared.preemptForDictation()
            }
        }
    }

    /// Test seam: install a bag so `performStartAudioCapture` has a generation to compare against.
    func installTaskBagForTesting(_ bag: SessionTaskBag?) {
        taskBag = bag
    }

    // Actor-isolated setters — callbacks are stored state and cannot be assigned
    // from outside the actor.
    public func setOnPhaseChange(_ handler: (@Sendable (SessionPhase) -> Void)?) {
        onPhaseChange = handler
    }

    public func setOnPhaseChangeWithGeneration(
        _ handler: (@Sendable (SessionPhase, SessionGeneration) -> Void)?
    ) {
        onPhaseChangeWithGeneration = handler
    }

    public func setOnLiveSegment(_ handler: (@Sendable (SpeechSegment) -> Void)?) {
        onLiveSegment = handler
    }

    public func setOnAudioLevel(_ handler: (@Sendable (Float) -> Void)?) {
        onAudioLevel = handler
    }

    public func setOnDeliveryIntercept(_ handler: (@Sendable (String) async -> Bool)?) {
        onDeliveryIntercept = handler
    }

    public func setOnTerminalDiagnostic(
        _ handler: (@Sendable (VoiceTerminalDiagnostic) -> Void)?
    ) {
        onTerminalDiagnostic = handler
    }

    public func setOnRecoverableSessionSaved(
        _ handler: (@Sendable (VoiceSessionID, Int, Date) -> Void)?
    ) {
        onRecoverableSessionSaved = handler
    }

    public func setOnSpeechEngineFallback(
        _ handler: (@Sendable (SpeechProviderDescriptor, SessionGeneration) -> Void)?
    ) {
        onSpeechEngineFallback = handler
    }

    /// Reports only a change the user would recognise as a different engine: Apple's analyzer
    /// falling back to legacy Apple Speech is not one.
    private func reportSpeechEngineFallback(
        from requestedID: String,
        to resolved: SpeechProviderDescriptor,
        generation: SessionGeneration
    ) {
        guard VoiceTerminalDiagnostic.speechProviderFamily(id: requestedID)
            != VoiceTerminalDiagnostic.speechProviderFamily(id: resolved.id) else { return }
        onSpeechEngineFallback?(resolved, generation)
    }

    public func setOnFinishLatencyTrace(
        _ handler: (@Sendable (VoiceFinishLatencyTrace) -> Void)?
    ) {
        onFinishLatencyTrace = handler
    }

    /// Attaches post-delivery diff latency to the recorded trace for `generation`.
    public func recordDiffLatency(_ diffMs: Double, for generation: SessionGeneration) {
        guard let entry = completedFinishTraceIDs.last(where: { $0.generation == generation }) else {
            return
        }
        if let updated = diagnosticsRecorder.updateFinishLatencyDiffMs(diffMs, forTraceID: entry.traceID) {
            onFinishLatencyTrace?(updated)
        }
    }

    private static func elapsedMilliseconds(since startNs: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
    }

    private func beginFinishLatency(for snapshot: VoiceSessionSnapshot, generation: SessionGeneration) {
        pendingFinishLatency = PendingFinishLatency(
            generation: generation,
            stopStartedAtNs: DispatchTime.now().uptimeNanoseconds,
            speechProvider: VoiceFinishLatencyTrace.provider(forID: snapshot.effectiveSpeechProvider.id),
            correctionProvider: VoiceFinishLatencyTrace.provider(forID: snapshot.effectiveCorrectionProvider.id)
        )
    }

    private func recordAudioFinalizeLatency(_ ms: Double, for generation: SessionGeneration) {
        guard pendingFinishLatency?.generation == generation else { return }
        pendingFinishLatency?.audioFinalizeMs = ms
    }

    private func recordFLACEncodeLatency(_ ms: Double, for generation: SessionGeneration) {
        guard pendingFinishLatency?.generation == generation else { return }
        pendingFinishLatency?.flacEncodeMs = ms
    }

    private func recordRecognitionLatency(
        _ ms: Double,
        providerID: String,
        for generation: SessionGeneration
    ) {
        guard pendingFinishLatency?.generation == generation else { return }
        pendingFinishLatency?.recognitionMs = ms
        pendingFinishLatency?.speechProvider = VoiceFinishLatencyTrace.provider(forID: providerID)
    }

    private func recordCorrectionLatency(
        _ ms: Double,
        providerID: String?,
        for generation: SessionGeneration
    ) {
        guard pendingFinishLatency?.generation == generation else { return }
        pendingFinishLatency?.correctionMs = ms
        if let providerID {
            pendingFinishLatency?.correctionProvider = VoiceFinishLatencyTrace.provider(forID: providerID)
        }
    }

    private func completeFinishLatency(
        deliveryMs: Double,
        for generation: SessionGeneration
    ) {
        guard var pending = pendingFinishLatency, pending.generation == generation else { return }
        pending.deliveryMs = deliveryMs
        pendingFinishLatency = nil

        let trace = VoiceFinishLatencyTrace(
            speechProvider: pending.speechProvider,
            correctionProvider: pending.correctionProvider,
            audioFinalizeMs: pending.audioFinalizeMs,
            flacEncodeMs: pending.flacEncodeMs,
            recognitionMs: pending.recognitionMs,
            correctionMs: pending.correctionMs,
            diffMs: nil,
            deliveryMs: pending.deliveryMs,
            totalStopToInsertMs: Self.elapsedMilliseconds(since: pending.stopStartedAtNs)
        )
        completedFinishTraceIDs.append((generation: generation, traceID: trace.id))
        if completedFinishTraceIDs.count > 16 {
            completedFinishTraceIDs.removeFirst(completedFinishTraceIDs.count - 16)
        }
        diagnosticsRecorder.recordFinishLatency(trace)
        onFinishLatencyTrace?(trace)
    }

    /// The raw and corrected transcripts of the requested generation, once recognition has run.
    /// A caller can cross an actor hop while a newer session replaces `activeState`; requiring the
    /// generation here prevents an older UI task from reading that newer session's transcript.
    public func transcripts(
        for generation: SessionGeneration
    ) -> (raw: String, final: String)? {
        guard let state = activeState,
              state.snapshot.generation == generation,
              let raw = state.rawTranscript,
              let final = state.finalTranscript else { return nil }
        return (raw.text, final.text)
    }

    /// Output of an isolated offline re-transcription pass on a persisted `AudioArtifact`.
    public struct RetranscriptionResult: Sendable, Equatable {
        public let rawTranscript: RawTranscript
        public let finalTranscript: FinalTranscript
        public let resolvedSpeechProvider: SpeechProviderDescriptor
        public let resolvedCorrectionProvider: CorrectionProviderDescriptor?

        public init(
            rawTranscript: RawTranscript,
            finalTranscript: FinalTranscript,
            resolvedSpeechProvider: SpeechProviderDescriptor,
            resolvedCorrectionProvider: CorrectionProviderDescriptor?
        ) {
            self.rawTranscript = rawTranscript
            self.finalTranscript = finalTranscript
            self.resolvedSpeechProvider = resolvedSpeechProvider
            self.resolvedCorrectionProvider = resolvedCorrectionProvider
        }
    }

    /// Re-runs speech recognition and transcript correction against a persisted `capture.caf`
    /// recording without opening the microphone or mutating active live-dictation state.
    ///
    /// Saves updated `raw-transcript.json` and `final-transcript.json` back to the session
    /// directory via `VoiceSessionStore` while preserving the original `manifest.json` and
    /// `delivery-receipt.json` audit trail.
    public func retranscribe(
        session: RecoverableVoiceSession,
        engine: TranscriptionEngine? = nil,
        tone: DictationTone? = nil,
        locale: Locale? = nil,
        timeoutSeconds: Double? = nil
    ) async throws -> RetranscriptionResult {
        try Task.checkCancellation()

        let plan = VoiceSessionSnapshotFactory.retranscriptionPlan(
            for: session,
            engine: engine,
            tone: tone
        )

        guard VoicePermissionPolicy.mayStartCloudAudio(
            privacyRoute: plan.privacyRoute,
            consentGranted: VoicePreferences.hasCloudAudioConsent
        ) else {
            DevTypeLog.voice.error(
                "[Voice] cloud-capable re-transcription refused because explicit audio consent is absent"
            )
            throw CloudAudioConsentRequiredError()
        }

        let audioArtifact = try Self.resolvePersistedAudioArtifact(for: session)
        let effectiveTimeout = SessionWatchdog.normalizedSeconds(
            timeoutSeconds ?? session.snapshot.timeoutSeconds
        )
        let effectiveLocale = locale ?? Locale(identifier: session.snapshot.localeIdentifier)
        let replayGeneration = session.snapshot.generation.next()

        let resolution = await speechRegistry.resolveActiveRecognizer(
            preferredID: plan.speechProviderID,
            privacyRoute: plan.privacyRoute
        )
        try Task.checkCancellation()

        guard let recognizer = resolution.recognizer else {
            throw resolution.failure ?? VoiceFailure(
                stage: .recognition,
                code: .noReadyProvider,
                retryClass: .afterUserAction,
                artifactState: .durable,
                userAction: .retryWithOtherProvider
            )
        }

        let speechRequest = SpeechRequest(
            sessionID: session.id,
            generation: replayGeneration,
            audio: audioArtifact,
            locale: effectiveLocale,
            dictationLanguage: session.snapshot.dictationLanguage,
            vocabulary: session.snapshot.vocabularySnapshot,
            tone: plan.toneCategory,
            verbatim: plan.correctionPolicy.tone == .exact,
            deadline: Date().addingTimeInterval(effectiveTimeout),
            privacyRoute: plan.privacyRoute
        )

        let rawTranscript: RawTranscript
        do {
            var completedRaw: RawTranscript?
            var finalSegments: [String] = []
            let stream = recognizer.transcribe(speechRequest)
            for try await event in stream {
                try Task.checkCancellation()
                switch event {
                case .segment(let segment):
                    if segment.finality == .final {
                        finalSegments.append(segment.text)
                    }
                case .metrics:
                    break
                case .completed(let completion):
                    completedRaw = completion.rawTranscript
                }
            }
            if let completedRaw {
                rawTranscript = completedRaw
            } else {
                let joined = finalSegments.joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !joined.isEmpty else {
                    throw VoiceFailure(
                        stage: .recognition,
                        code: .speechNoSpeech,
                        providerID: recognizer.descriptor.id,
                        retryClass: .afterUserAction,
                        artifactState: .durable
                    )
                }
                rawTranscript = RawTranscript(
                    text: joined,
                    localeIdentifier: effectiveLocale.identifier,
                    providerID: recognizer.descriptor.id,
                    modelVersion: recognizer.descriptor.modelVersion,
                    audioSHA256: audioArtifact.sha256Hex
                )
            }
        } catch is CancellationError {
            await recognizer.cancel(sessionID: session.id)
            throw CancellationError()
        } catch let providerFailure as VoiceFailure {
            throw VoiceFailure(
                stage: providerFailure.stage,
                code: providerFailure.code,
                providerID: recognizer.descriptor.id,
                retryClass: providerFailure.effectiveRetryClass,
                artifactState: .durable,
                userAction: providerFailure.userAction,
                diagnosticID: providerFailure.diagnosticID,
                redactedDetail: providerFailure.redactedDetail
            )
        } catch {
            throw VoiceFailure(
                stage: .recognition,
                code: .endpointUnreachable,
                providerID: recognizer.descriptor.id,
                retryClass: .jitteredBackoff,
                artifactState: .durable
            )
        }

        try Task.checkCancellation()

        let corrector = await correctionRegistry.resolveActiveCorrector(
            preferredID: plan.correctionProviderID,
            fallbackIDs: plan.correctionFallbackProviderIDs,
            privacyRoute: plan.privacyRoute
        )
        try Task.checkCancellation()

        let finalTranscript: FinalTranscript
        var resolvedCorrectionProvider = corrector?.descriptor
        if let corrector {
            finalTranscript = await CorrectionPipeline.execute(
                rawTranscript: rawTranscript,
                corrector: corrector,
                policy: plan.correctionPolicy,
                vocabulary: session.snapshot.vocabularySnapshot,
                deadline: Date().addingTimeInterval(effectiveTimeout),
                privacyRoute: plan.privacyRoute,
                sessionID: session.id,
                generation: replayGeneration
            )
            if let candidateID = finalTranscript.correctionCandidate?.providerID,
               candidateID != corrector.descriptor.id,
               let candidateCorrector = await correctionRegistry.corrector(for: candidateID) {
                resolvedCorrectionProvider = candidateCorrector.descriptor
            }
        } else {
            finalTranscript = FinalTranscript(
                text: rawTranscript.text,
                rawTranscript: rawTranscript,
                correctionCandidate: nil,
                validationOutcome: .notApplicable
            )
        }

        try Task.checkCancellation()

        do {
            try store.saveRawTranscript(rawTranscript, for: session.id)
            try store.saveFinalTranscript(finalTranscript, for: session.id)
        } catch {
            throw VoiceFailure(
                stage: .persistence,
                code: .manifestWriteFailed,
                retryClass: .afterUserAction,
                artifactState: .durable,
                userAction: .freeDiskSpace
            )
        }

        return RetranscriptionResult(
            rawTranscript: rawTranscript,
            finalTranscript: finalTranscript,
            resolvedSpeechProvider: recognizer.descriptor,
            resolvedCorrectionProvider: resolvedCorrectionProvider
        )
    }

    private static func resolvePersistedAudioArtifact(
        for session: RecoverableVoiceSession
    ) throws -> AudioArtifact {
        guard let audioURL = session.audioFileURL,
              FileManager.default.fileExists(atPath: audioURL.path) else {
            throw VoiceFailure(
                stage: .audioFinalization,
                code: .zeroFramesCaptured,
                retryClass: .none,
                artifactState: .absent
            )
        }

        if let stored = session.audioArtifact, stored.frameCount > 0 {
            return AudioArtifact(
                fileURL: audioURL,
                format: stored.format,
                sampleRate: stored.sampleRate,
                channelCount: stored.channelCount,
                frameCount: stored.frameCount,
                durationSeconds: stored.durationSeconds,
                byteCount: stored.byteCount,
                sha256Hex: stored.sha256Hex,
                gapCount: stored.gapCount
            )
        }

        let fileAttributes = try? FileManager.default.attributesOfItem(atPath: audioURL.path)
        let byteCount = (fileAttributes?[.size] as? NSNumber)?.int64Value ?? 0
        do {
            let audioFile = try AVAudioFile(forReading: audioURL)
            let sampleRate = audioFile.fileFormat.sampleRate > 0 ? audioFile.fileFormat.sampleRate : 16_000
            let channels = max(1, Int(audioFile.fileFormat.channelCount))
            let frames = audioFile.length
            let duration = sampleRate > 0 ? Double(frames) / sampleRate : 0
            return AudioArtifact(
                fileURL: audioURL,
                format: audioURL.pathExtension.isEmpty ? "caf" : audioURL.pathExtension,
                sampleRate: sampleRate,
                channelCount: channels,
                frameCount: frames,
                durationSeconds: duration,
                byteCount: byteCount
            )
        } catch {
            throw VoiceFailure(
                stage: .audioFinalization,
                code: .audioEncodingFailed,
                retryClass: .none,
                artifactState: .corrupted
            )
        }
    }

    public func startSession(
        snapshot: VoiceSessionSnapshot,
        mode: DictationMode = .hold,
        enableLiveRecognition: Bool = VoicePreferences.isRealTimeTypingEnabled
    ) async throws {
        try Task.checkCancellation()
        guard VoicePermissionPolicy.mayStartCloudAudio(
            privacyRoute: snapshot.privacyRoute,
            consentGranted: VoicePreferences.hasCloudAudioConsent
        ) else {
            DevTypeLog.voice.error(
                "[Voice] cloud-capable session refused because explicit audio consent is absent"
            )
            let failure = VoiceFailure(
                stage: .recognition,
                code: .cloudAudioConsentRequired,
                providerID: snapshot.speechProvider.id,
                retryClass: .afterUserAction
            )
            emitTerminal(VoiceTerminalDiagnostic(failure: failure, snapshot: snapshot))
            // Keep the public preflight contract used by non-AppKit callers. The persisted
            // diagnostic carries the richer failure taxonomy; changing the thrown type would
            // make consent indistinguishable from an ordinary provider/capture failure to them.
            throw CloudAudioConsentRequiredError()
        }

        let admissionID = UUID()
        startAdmissionID = admissionID

        // Exclusive audio lifecycle: starting dictation immediately preempts all active speech
        // output (local neural TTS and on-device AVSpeechSynthesizer) and its arbitrator lease
        // before opening the microphone.
        await speechOutputPreemptionHandler()
        await audioArbitrator.preemptActiveOutput(reason: "dictation")
        try requireStartAdmission(admissionID)

        // A terminal command from the prior generation may have scheduled capture teardown just
        // before retiring its task bag. Join it before any new setup can reach the capture actor.
        // The barrier rechecks its identity so concurrent starts cannot lose a replacement cleanup
        // while one of them is suspended here.
        await awaitCaptureCleanupBarrier()
        try requireStartAdmission(admissionID)

        // Supersession is a terminal result for the old generation. Reduce cancellation before
        // retiring its bag so cleanup and observers cannot be skipped as stale.
        if let existingState = activeState, taskBag != nil {
            emitTerminal(.superseded(
                snapshot: existingState.snapshot,
                stage: Self.stage(for: existingState.phase)
            ))
            _ = processEvent(
                .cancel,
                generation: existingState.snapshot.generation,
                enableLiveRecognition: enableLiveRecognition
            )
            disarmWatchdogs(for: existingState.snapshot.generation)
            liveStream?.cancel()
            liveStream = nil
            await capture.cancelCapture()
            await releaseActiveAudioLease(for: existingState.snapshot.generation)
            try requireStartAdmission(admissionID)
            // `processEvent(.cancel)` schedules a new cleanup for the session being superseded.
            // Waiting only for the task that existed on entry lets that newly-created cancel land
            // after the replacement session opens its microphone.
            await awaitCaptureCleanupBarrier()
            try requireStartAdmission(admissionID)
            captureStartTask = nil
            activeState = nil
            taskBag = nil
        }
        try requireStartAdmission(admissionID)

        let generation = snapshot.generation
        let bag = SessionTaskBag(sessionID: snapshot.sessionID, generation: generation)
        self.taskBag = bag

        await MainActor.run {
            guard bag.isCurrentGeneration(generation) else { return }
            VoiceInsertionService.shared.beginSession(targetLease: snapshot.targetLease, bag: bag, generation: generation)
        }
        try await requireStartOwnership(admissionID, bag: bag, insertionLeaseStarted: true)
        await startStatePreparation?(generation)
        try await requireStartOwnership(admissionID, bag: bag, insertionLeaseStarted: true)

        let state = VoiceSessionState(snapshot: snapshot, phase: .preparing)
        self.activeState = state
        if startAdmissionID == admissionID {
            startAdmissionID = nil
        }

        // Create session directory & manifest before capture starts. If this gate fails, do not
        // leave the insertion service armed or a half-live session behind for a later toggle.
        do {
            _ = try store.createSession(snapshot: snapshot)
        } catch {
            activeState = nil
            taskBag = nil
            _ = await MainActor.run { VoiceInsertionService.shared.rollback() }
            let failure = VoiceFailure(
                stage: .persistence,
                code: .manifestWriteFailed,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .freeDiskSpace
            )
            emitTerminal(VoiceTerminalDiagnostic(failure: failure, snapshot: snapshot))
            throw failure
        }

        // Reduce start event
        _ = processEvent(
            .startCapture(mode: mode),
            generation: generation,
            enableLiveRecognition: enableLiveRecognition
        )
        let pendingCaptureStart = captureStartTask
        await pendingCaptureStart?.value
        if let state = activeState,
           state.snapshot.generation == generation,
           case .failed(let failure) = state.phase {
            throw failure
        }
        guard taskBag === bag,
              activeState?.snapshot.generation == generation else {
            throw CancellationError()
        }
        do {
            try Task.checkCancellation()
        } catch {
            _ = await cancelSession()
            throw error
        }
    }

    /// Rejects a pre-state continuation that was cancelled or superseded while its actor method
    /// was suspended. Only the still-current owner may clear the admission token.
    private func requireStartAdmission(_ admissionID: UUID) throws {
        do {
            try Task.checkCancellation()
        } catch {
            if startAdmissionID == admissionID {
                startAdmissionID = nil
            }
            throw error
        }
        guard startAdmissionID == admissionID else { throw CancellationError() }
    }

    /// Extends admission validation once the task bag and app insertion lease exist. A stale caller
    /// must not roll back a lease already replaced by a newer bag; if it still owns the bag, its
    /// rollback is enqueued before any later start can enqueue `beginSession` on MainActor.
    private func requireStartOwnership(
        _ admissionID: UUID,
        bag: SessionTaskBag,
        insertionLeaseStarted: Bool
    ) async throws {
        do {
            try requireStartAdmission(admissionID)
            guard taskBag === bag else { throw CancellationError() }
        } catch {
            let stillOwnsBag = taskBag === bag
            if startAdmissionID == admissionID {
                startAdmissionID = nil
            }
            if stillOwnsBag {
                taskBag = nil
                if insertionLeaseStarted {
                    _ = await MainActor.run { VoiceInsertionService.shared.rollback() }
                }
            }
            throw error
        }
    }

    @discardableResult
    public func stopSession() async -> Bool {
        let pendingCaptureStart = captureStartTask
        await pendingCaptureStart?.value
        guard let state = activeState, taskBag != nil else { return false }
        let generation = state.snapshot.generation
        return processEvent(.stopCapture, generation: generation)
    }

    /// Transitions an active `.hold` capture session into `.handsFree` without interrupting audio.
    @discardableResult
    public func lockInHandsFree() async -> Bool {
        let pendingCaptureStart = captureStartTask
        await pendingCaptureStart?.value
        guard let state = activeState, taskBag != nil else { return false }
        let generation = state.snapshot.generation
        return processEvent(.lockInHandsFree, generation: generation)
    }

    @discardableResult
    public func cancelSession() async -> Bool {
        await performCancelSession(rollbackInsertion: true, discardedByUser: false)
    }

    /// Cancels the session because the user threw this dictation away. `cancelSession()` is for
    /// interruptions (sleep, lock, supersession), whose audio may still be wanted.
    @discardableResult
    public func discardSession() async -> Bool {
        await performCancelSession(rollbackInsertion: true, discardedByUser: true)
    }

    /// Cancels any active session during process termination without hopping back to `MainActor`.
    /// Callers on the main thread roll back `VoiceInsertionService.shared` synchronously before
    /// waiting on this method, avoiding a main-thread deadlock.
    @discardableResult
    public func cancelSessionForTermination() async -> Bool {
        startAdmissionID = nil
        if activeState == nil || taskBag == nil {
            await capture.cancelCapture()
            return false
        }
        return await performCancelSession(rollbackInsertion: false, discardedByUser: false)
    }

    private func performCancelSession(rollbackInsertion: Bool, discardedByUser: Bool) async -> Bool {
        guard let state = activeState, taskBag != nil else { return false }
        // Reduce cancellation while the session generation is still current. Advancing the bag
        // first makes the reducer reject its own `.cancel` event as stale, which skips the
        // terminal HUD/manifest transition and leaves cancellation invisible to observers.
        let generation = state.snapshot.generation
        emitTerminal(.cancelled(
            snapshot: state.snapshot,
            stage: Self.stage(for: state.phase)
        ))
        disarmWatchdogs(for: generation)
        liveStream?.cancel()
        liveStream = nil
        if rollbackInsertion {
            _ = await MainActor.run { VoiceInsertionService.shared.rollback() }
        }
        let accepted = processEvent(.cancel, generation: generation)
        await capture.cancelCapture()
        await releaseActiveAudioLease(for: generation)
        // Written after the microphone is released, so a slow disk cannot hold it open.
        if discardedByUser {
            do {
                try store.markDiscardedByUser(state.snapshot.sessionID)
            } catch {
                DevTypeLog.voice.error(
                    "[Voice] could not mark cancelled session; its audio is kept until the storage limit \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
            }
        }
        captureStartTask = nil
        self.activeState = nil
        self.taskBag = nil
        return accepted
    }

    private func processEvent(
        _ event: VoiceSessionEvent,
        generation: SessionGeneration,
        enableLiveRecognition: Bool = true
    ) -> Bool {
        guard var state = activeState, let bag = taskBag else { return false }
        guard bag.isCurrentGeneration(generation) else { return false }

        let result = VoiceSessionReducer.reduce(state: &state, event: event, eventGeneration: generation)
        switch result {
        case .success(let commands):
            self.activeState = state
            executeCommands(
                commands,
                for: state.snapshot,
                generation: generation,
                enableLiveRecognition: enableLiveRecognition
            )
            // The reducer can also fail a session itself, for example on an empty recording, so
            // the resulting phase decides rather than the event. Cancelling ends in `.cancelled`.
            if case .failed(let failure) = state.phase {
                playFailureCueIfNeeded(for: failure, generation: generation)
            }
            return true
        case .failure(let error):
            _ = error
            let fail = VoiceFailure(
                stage: .protocolViolation,
                code: .speechProtocolViolation
            )
            state.phase = .failed(fail)
            state.failure = fail
            self.activeState = state
            // A protocol violation is terminal too. Route it through the same command path as
            // provider and persistence failures so an invalid event cannot strand the microphone,
            // live recognizer, watchdog, or insertion lease.
            executeCommands(
                [
                    .notifyHUD(phase: .failed(fail)),
                    .persistManifest(phase: .failed(fail)),
                    .cleanupResources
                ],
                for: state.snapshot,
                generation: generation
            )
            playFailureCueIfNeeded(for: fail, generation: generation)
            return false
        }
    }

    /// Plays the failure cue once this session's microphone lease is gone.
    ///
    /// Unstructured on purpose: cleanup has just cancelled the session's own tasks, and the
    /// arbitrator refuses a cancelled request. A dictation started meanwhile owns the channel, and
    /// a late failure sound would read as that dictation failing, so it is dropped instead.
    private func playFailureCueIfNeeded(for failure: VoiceFailure, generation: SessionGeneration) {
        guard VoicePreferences.isSoundFeedbackEnabled,
              Self.playsFailureCue(for: failure.stage) else { return }
        Task { [audioArbitrator] in
            let holder = await audioArbitrator.currentCaptureGeneration
            guard holder == nil || holder == generation else { return }
            await audioArbitrator.playCue(.failure)
        }
    }

    /// Only failures that lost the dictation itself. Later stages keep the transcript and report
    /// through the HUD.
    static func playsFailureCue(for stage: FailureStage) -> Bool {
        switch stage {
        case .audioCapture, .audioFinalization, .recognition, .rawValidation, .protocolViolation:
            return true
        case .correction, .correctionValidation, .persistence, .delivery, .synthesis:
            return false
        }
    }

    // MARK: - Watchdog

    private func armWatchdog(seconds: Double, generation: SessionGeneration) {
        let budget = SessionWatchdog.normalizedSeconds(seconds)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performPostCaptureWatchdogArm(
                seconds: budget,
                generation: generation
            )
        }
        postCaptureWatchdogArmTask = task
    }

    private func performPostCaptureWatchdogArm(
        seconds: Double,
        generation: SessionGeneration
    ) async {
        guard ownsActiveGeneration(generation) else { return }
        await postCaptureWatchdogArmPreparation?()
        guard ownsActiveGeneration(generation) else { return }

        let didArm = await watchdog.arm(seconds: seconds, generation: generation) { [weak self] expired in
            await self?.failOnTimeout(generation: expired, after: seconds)
        }
        guard didArm else { return }

        // The coordinator actor is reentrant across the watchdog actor hop. If terminal cleanup
        // retired this generation while `arm` was pending, undo only this generation's deadline;
        // a newer session's arm must survive.
        guard ownsActiveGeneration(generation) else {
            await watchdog.disarm(ifArmedFor: generation)
            return
        }
    }

    private func ownsActiveGeneration(_ generation: SessionGeneration) -> Bool {
        guard taskBag?.isCurrentGeneration(generation) == true,
              let state = activeState,
              state.snapshot.generation == generation else { return false }
        switch state.phase {
        case .completed, .failed, .cancelled:
            return false
        default:
            return true
        }
    }

    /// Commits the provider selected by readiness resolution without replacing the requested
    /// plan. The generation checks make a late probe from an older session unable to rewrite the
    /// active session's manifest, and persisting before provider entry leaves recovery with the
    /// exact component that was about to handle the durable audio artifact.
    /// Commits a resolved descriptor without replacing the requested plan. The generation
    /// check runs before the descriptor comparison, so a late probe from an older session
    /// cannot rewrite the active manifest. `current` and `resolving` say which field moves;
    /// speech and correction do not share a mode flag.
    private func recordResolvedProvider<Descriptor: Equatable>(
        _ descriptor: Descriptor,
        generation: SessionGeneration,
        current: (VoiceSessionSnapshot) -> Descriptor?,
        resolving: (VoiceSessionSnapshot) -> VoiceSessionSnapshot
    ) -> Bool {
        guard taskBag?.isCurrentGeneration(generation) == true,
              var state = activeState,
              state.snapshot.generation == generation else { return false }

        if current(state.snapshot) == descriptor { return true }
        state.snapshot = resolving(state.snapshot)
        activeState = state

        do {
            _ = try store.createSession(snapshot: state.snapshot)
            return taskBag?.isCurrentGeneration(generation) == true
        } catch {
            handlePersistenceFailure(error, generation: generation, artifactState: .partial)
            return false
        }
    }

    /// Joins the retained test-delayed arm before exposing the watchdog state.
    func postCaptureWatchdogIsArmedAfterPendingArmForTesting() async -> Bool {
        let pendingArm = postCaptureWatchdogArmTask
        await pendingArm?.value
        return await watchdog.isArmed
    }

    private func disarmWatchdogs(for generation: SessionGeneration) {
        Task { [watchdog, captureWatchdog] in
            await watchdog.disarm(ifArmedFor: generation)
            await captureWatchdog.disarm(ifArmedFor: generation)
        }
    }

    private func disarmCaptureWatchdog(for generation: SessionGeneration) {
        Task { [captureWatchdog] in
            await captureWatchdog.disarm(ifArmedFor: generation)
        }
    }

    private func armCaptureWatchdog(generation: SessionGeneration) async {
        guard ownsCapturingGeneration(generation) else { return }
        await captureWatchdogArmPreparation?()
        guard ownsCapturingGeneration(generation) else { return }

        let didArm = await captureWatchdog.arm(
            seconds: maximumCaptureSeconds,
            generation: generation
        ) { [weak self] expired in
            await self?.stopCaptureAtLimit(generation: expired)
        }
        guard didArm else { return }

        guard ownsCapturingGeneration(generation) else {
            await captureWatchdog.disarm(ifArmedFor: generation)
            return
        }
    }

    private func ownsCapturingGeneration(_ generation: SessionGeneration) -> Bool {
        guard ownsActiveGeneration(generation),
              let state = activeState,
              case .capturing = state.phase else { return false }
        return true
    }

    func captureWatchdogIsArmedForTesting() async -> Bool {
        await captureWatchdog.isArmed
    }

    private func stopCaptureAtLimit(generation: SessionGeneration) {
        guard taskBag?.isCurrentGeneration(generation) == true,
              let state = activeState,
              state.snapshot.generation == generation,
              case .capturing = state.phase else {
            return
        }
        diagnosticsRecorder.record(
            "capture.limit",
            note: "automaticStop seconds=\(Int(SessionWatchdog.normalizedSeconds(maximumCaptureSeconds)))"
        )
        _ = processEvent(.stopCapture, generation: generation)
    }

    /// The input went quiet under the user — a switched device, a tap that never called back, or
    /// buffers the capture cannot copy. Stop now, exactly as the duration limit does, instead of
    /// letting them keep speaking into a recording that is no longer growing. `stopCapture`
    /// decides whether what was heard is delivered or the session fails.
    func stopCaptureOnInterruption(_ reason: CaptureInterruption, generation: SessionGeneration) {
        guard taskBag?.isCurrentGeneration(generation) == true,
              let state = activeState,
              state.snapshot.generation == generation,
              case .capturing = state.phase else {
            return
        }
        diagnosticsRecorder.record("capture.interrupted", note: "reason=\(reason.rawValue)")
        DevTypeLog.voice.error("[Voice] capture interrupted; stopping session reason=\(reason.rawValue, privacy: .public)")
        _ = processEvent(.stopCapture, generation: generation)
    }

    private func failOnTimeout(generation: SessionGeneration, after seconds: Double) {
        guard taskBag?.isCurrentGeneration(generation) == true,
              let state = activeState,
              state.snapshot.generation == generation else { return }
        switch state.phase {
        case .completed, .failed, .cancelled:
            return   // finished in time
        default:
            break
        }

        liveStream?.cancel()
        liveStream = nil

        let failure = VoiceFailure(
            stage: Self.stage(for: state.phase),
            code: .requestTimeout,
            retryClass: .afterUserAction,
            redactedDetail: "Session exceeded \(Int(seconds))s in phase \(state.phase)"
        )
        _ = processEvent(.failureOccurred(failure), generation: generation)
    }

    /// Attributes a timeout to the stage that was actually running, so the diagnostic
    /// names the component that stalled rather than reporting a generic failure.
    static func stage(for phase: SessionPhase) -> FailureStage {
        switch phase {
        case .preparing, .capturing: return .audioCapture
        case .finalizingAudio: return .audioFinalization
        case .recognizing: return .recognition
        case .validatingRaw: return .rawValidation
        case .correcting: return .correction
        case .validatingCorrection: return .correctionValidation
        case .readyForDelivery, .delivering: return .delivery
        case .completed, .failed, .cancelled, .recoverable: return .protocolViolation
        }
    }

    private func startLiveRecognition(
        snapshot: VoiceSessionSnapshot,
        generation: SessionGeneration,
        enabled: Bool
    ) async {
        liveStream?.cancel()
        liveStream = nil

        guard enabled else {
            await capture.setOnPCMBuffer(nil)
            guard taskBag?.isCurrentGeneration(generation) == true, !Task.isCancelled else { return }
            await capture.setOnAudioLevelUpdate { [weak self] level in
                guard let self else { return }
                Task { await self.emitAudioLevel(level, generation: generation) }
            }
            DevTypeLog.voice.info("[Voice] Apple live recognition disabled for this session")
            return
        }

        let stream = LiveSpeechStream(
            locale: Locale(identifier: snapshot.localeIdentifier),
            contextualStrings: snapshot.vocabularySnapshot.terms,
            onSegment: { [weak self] segment in
                Task { [weak self] in
                    guard let self else { return }
                    _ = await self.ingestLiveSegment(segment, generation: generation)
                }
            },
            onFailure: { [weak self] failure in
                Task { [weak self] in
                    guard let self else { return }
                    _ = await self.ingestLiveFailure(
                        failure,
                        snapshot: snapshot,
                        generation: generation
                    )
                }
            }
        )
        liveStream = stream

        await capture.setOnPCMBuffer { [weak stream] buffer in
            stream?.append(buffer)
        }
        guard taskBag?.isCurrentGeneration(generation) == true, !Task.isCancelled else {
            stream.cancel()
            return
        }
        await capture.setOnAudioLevelUpdate { [weak self] level in
            guard let self else { return }
            Task { await self.emitAudioLevel(level, generation: generation) }
        }
    }

    private func finishLiveRecognition(generation: SessionGeneration) async {
        guard taskBag?.isCurrentGeneration(generation) == true else { return }
        await capture.setOnPCMBuffer(nil)
        guard taskBag?.isCurrentGeneration(generation) == true else { return }
        liveStream?.finish()
    }

    private func emitAudioLevel(_ level: Float, generation: SessionGeneration) {
        guard taskBag?.isCurrentGeneration(generation) == true else { return }
        onAudioLevel?(level)
    }

    private func ingestLiveSegment(_ segment: SpeechSegment, generation: SessionGeneration) -> Bool {
        processEvent(.liveSegmentReceived(segment), generation: generation)
    }

    /// FIFO dispatch boundary, separated so cancellation while main is busy is reproducible.
    @discardableResult
    nonisolated static func enqueueLiveSegment(
        _ segment: SpeechSegment,
        generation: SessionGeneration,
        bag: SessionTaskBag,
        apply: @escaping @MainActor @Sendable (SpeechSegment) -> Void
    ) -> Bool {
        guard let bytes = segment.validatedStorageBytes,
              bag.reserveLiveDelivery(bytes: bytes, generation: generation) else { return false }
        DispatchQueue.main.async {
            defer { bag.releaseLiveDelivery(bytes: bytes) }
            guard bag.isCurrentGeneration(generation) else { return }
            apply(segment)
        }
        return true
    }

    static func liveRecognitionFailureDisposition(
        finalSpeechProviderID: String
    ) -> LiveRecognitionFailureDisposition {
        switch finalSpeechProviderID {
        case VoiceSessionSnapshotFactory.ProviderID.gemini,
             VoiceSessionSnapshotFactory.ProviderID.whisperInProcess,
             VoiceSessionSnapshotFactory.ProviderID.whisperServer,
             VoiceSessionSnapshotFactory.ProviderID.appleSpeechAnalyzer:
            return .disableOptionalPreview
        default:
            // Legacy Apple Speech is also the final recognizer for its sessions. SpeechAnalyzer,
            // Gemini, and Whisper consume the durable capture independently of live preview.
            // Unknown future relationships fail closed until their independence is explicit.
            return .failSession
        }
    }

    private func ingestLiveFailure(
        _ failure: VoiceFailure,
        snapshot: VoiceSessionSnapshot,
        generation: SessionGeneration
    ) async -> Bool {
        guard taskBag?.isCurrentGeneration(generation) == true else { return false }
        switch Self.liveRecognitionFailureDisposition(
            finalSpeechProviderID: snapshot.speechProvider.id
        ) {
        case .disableOptionalPreview:
            liveStream?.cancel()
            liveStream = nil
            await capture.setOnPCMBuffer(nil)
            guard taskBag?.isCurrentGeneration(generation) == true, !Task.isCancelled else { return false }
            diagnosticsRecorder.record(
                "stream.unavailable",
                note: "optionalPreviewDisabled code=\(failure.code.rawValue)"
            )
            DevTypeLog.voice.info(
                "[Voice] optional live preview disabled; final provider remains active provider=\(snapshot.speechProvider.id, privacy: .public) code=\(failure.code.rawValue, privacy: .public)"
            )
            return true
        case .failSession:
            return processEvent(.failureOccurred(failure), generation: generation)
        }
    }

    // MARK: - Capture task bodies
    //
    // Lifted out of `executeCommands` so the ordering rules below can be driven directly by
    // `VoiceCaptureRaceTests`. Inside a `Task { }` in a switch case they were reachable only by
    // booting a whole session against a real microphone, which is why the guarantees they carry
    // were previously asserted by grepping this file.

    /// Opens the microphone for `generation`, or tears it back down if that generation retired
    /// while it was being opened.
    ///
    /// Two awaits sit between entry and a live microphone, and a session can be superseded or
    /// stopped across either. Checking only on the way in is what allowed a cancelled session to
    /// still open the mic and leave it open — which the user sees as a recording indicator that
    /// never goes away.
    func performStartAudioCapture(
        sessionDir: URL,
        snapshot: VoiceSessionSnapshot,
        generation: SessionGeneration,
        enableLiveRecognition: Bool = true
    ) async {
        do {
            guard taskBag?.isCurrentGeneration(generation) == true else { return }
            try Task.checkCancellation()
            await startLiveRecognition(
                snapshot: snapshot,
                generation: generation,
                enabled: enableLiveRecognition
            )
            try Task.checkCancellation()
            guard taskBag?.isCurrentGeneration(generation) == true else { return }
            // Installed before the engine starts: an input that dies during start-up must still
            // stop this generation, and a stale generation's handler is refused by its guards.
            await capture.setOnInterruption { [weak self] reason in
                Task { await self?.stopCaptureOnInterruption(reason, generation: generation) }
            }
            try Task.checkCancellation()
            guard taskBag?.isCurrentGeneration(generation) == true else { return }
            let lease = try await audioArbitrator.acquireCaptureLease(
                for: generation,
                playStartCue: VoicePreferences.isSoundFeedbackEnabled,
                onOutputRouteChange: { [capture] route in
                    if let observer = capture as? any OutputRouteChangeObserving {
                        await observer.notifyOutputRouteChange(route)
                    }
                }
            )
            guard taskBag?.isCurrentGeneration(generation) == true, !Task.isCancelled else {
                await audioArbitrator.releaseCaptureLease(lease)
                return
            }
            activeAudioLease = lease
            try await capture.startCapture(sessionDirectory: sessionDir)
            // Setup finished, but this task may have lost the race while it ran.
            guard taskBag?.isCurrentGeneration(generation) == true else {
                await capture.cancelCapture()
                await releaseAudioLease(lease)
                return
            }
            await armCaptureWatchdog(generation: generation)
        } catch is CancellationError {
            // A cooperative stop, not a device problem. This used to fall into the catch below
            // and surface as `.noMicrophone`, so every superseded session accused the user's
            // microphone of being broken.
            await capture.cancelCapture()
            await releaseActiveAudioLease(for: generation)
            cancelCurrentSessionIfNeeded(generation: generation)
        } catch {
            await releaseActiveAudioLease(for: generation)
            let fail = (error as? VoiceFailure) ?? VoiceFailure(
                stage: .audioCapture,
                code: .noMicrophone
            )
            _ = processEvent(.failureOccurred(fail), generation: generation)
        }
    }

    /// Closes the microphone and hands the artifact to the reducer, unless this generation
    /// retired first — in which case the artifact belongs to a session nobody is waiting on.
    func performFinalizeAudioCapture(generation: SessionGeneration) async {
        let finalizeStartNs = DispatchTime.now().uptimeNanoseconds
        do {
            try Task.checkCancellation()
            guard taskBag?.isCurrentGeneration(generation) == true else { return }
            await finishLiveRecognition(generation: generation)
            try Task.checkCancellation()
            guard taskBag?.isCurrentGeneration(generation) == true else { return }
            let artifact = try await capture.stopCapture()
            let shouldPlayFinishCue = VoicePreferences.isSoundFeedbackEnabled
                && taskBag?.isCurrentGeneration(generation) == true
                && !Task.isCancelled
            await releaseActiveAudioLease(
                for: generation,
                playFinishCue: shouldPlayFinishCue
            )
            recordAudioFinalizeLatency(Self.elapsedMilliseconds(since: finalizeStartNs), for: generation)
            _ = processEvent(.audioFinalized(artifact), generation: generation)
        } catch is CancellationError {
            // Reporting `.zeroFramesCaptured` here turned an ordinary stop into a failure
            // banner for a session the user had already moved on from.
            await releaseActiveAudioLease(for: generation)
            cancelCurrentSessionIfNeeded(generation: generation)
        } catch {
            await releaseActiveAudioLease(for: generation)
            // Any error that is not a typed capture failure means the capture/coordinator contract
            // broke (for example stop on an engine that was not capturing). That is a protocol
            // violation, never evidence the user said nothing, so it must not render as "no speech".
            let fail = (error as? VoiceFailure) ?? VoiceFailure(
                stage: .protocolViolation,
                code: .captureProtocolViolation
            )
            _ = processEvent(.failureOccurred(fail), generation: generation)
        }
    }

    private func executeCommands(
        _ commands: [VoiceSessionCommand],
        for snapshot: VoiceSessionSnapshot,
        generation: SessionGeneration,
        enableLiveRecognition: Bool = true
    ) {
        for command in commands {
            // A command can synchronously expose a persistence failure, which transitions the
            // reducer to a terminal state and cancels/removes the task bag. Do not continue the
            // stale command list afterward (for example, do not publish a completed HUD state or
            // attempt the remaining manifest write after a receipt write already failed).
            guard taskBag?.isCurrentGeneration(generation) == true else { return }
            switch command {
            case .notifyHUD(let phase):
                // A notification that does not change the phase carries no information, and
                // the recognizer emits one per revision: a 32-second session logged
                // `recognizing` eighty times inside 0.7 s, each one a disk append to the
                // trace and a HUD redraw. Worse, it buries the transitions that do matter in
                // the one file a report is diagnosed from. Deduplicate here rather than at
                // each of the nineteen emitters, so no future one can reintroduce it.
                guard Self.shouldAnnouncePhase(
                    phase, generation: generation, lastAnnounced: lastNotifiedPhase
                ) else { break }
                lastNotifiedPhase = (generation, phase)

                diagnosticsRecorder.record(
                    "session.phase", note: Self.traceLabel(for: phase)
                )
                let recoverableCount = recoverableCharacterCount()
                if let diagnostic = Self.terminalDiagnostic(
                    for: phase,
                    snapshot: snapshot,
                    characterCount: recoverableCount
                ) {
                    emitTerminal(diagnostic)
                }
                if case .completed(.savedButNotInserted) = phase {
                    onRecoverableSessionSaved?(snapshot.sessionID, recoverableCount, snapshot.createdAt)
                }
                onPhaseChange?(phase)
                onPhaseChangeWithGeneration?(phase, generation)

            case .startAudioCapture:
                let sessionDir = store.sessionDirectory(for: snapshot.sessionID)
                let task = Task { [weak self] in
                    guard let self = self else { return }
                    await self.performStartAudioCapture(
                        sessionDir: sessionDir,
                        snapshot: snapshot,
                        generation: generation,
                        enableLiveRecognition: enableLiveRecognition
                    )
                }
                captureStartTask = task
                _ = taskBag?.add(task)

            case .finalizeAudioCapture:
                beginFinishLatency(for: snapshot, generation: generation)
                disarmCaptureWatchdog(for: generation)
                armWatchdog(seconds: snapshot.timeoutSeconds, generation: generation)
                let task = Task { [weak self] in
                    guard let self = self else { return }
                    await self.performFinalizeAudioCapture(generation: generation)
                }
                _ = taskBag?.add(task)

            case .transcribeAudio(let audio):
                let task = Task { [weak self] in
                    guard let self = self else { return }
                    let resolution = await self.speechRegistry.resolveActiveRecognizer(
                        preferredID: snapshot.speechProvider.id,
                        privacyRoute: snapshot.privacyRoute
                    )
                    guard await self.taskBag?.isCurrentGeneration(generation) == true else {
                        return
                    }
                    guard let recognizer = resolution.recognizer else {
                        let failure = resolution.failure ?? VoiceFailure(
                            stage: .recognition,
                            code: .noReadyProvider,
                            retryClass: .afterUserAction,
                            artifactState: .durable,
                            userAction: .retryWithOtherProvider
                        )
                        _ = await self.processEvent(.failureOccurred(failure), generation: generation)
                        return
                    }
                    guard await self.recordResolvedProvider(
                        recognizer.descriptor,
                        generation: generation,
                        current: { $0.resolvedSpeechProvider },
                        resolving: { $0.resolvingSpeechProvider(recognizer.descriptor) }
                    ) else { return }
                    await self.reportSpeechEngineFallback(
                        from: snapshot.speechProvider.id,
                        to: recognizer.descriptor,
                        generation: generation
                    )

                    let speechRequest = SpeechRequest(
                        sessionID: snapshot.sessionID,
                        generation: generation,
                        audio: audio,
                        locale: Locale(identifier: snapshot.localeIdentifier),
                        dictationLanguage: snapshot.dictationLanguage,
                        vocabulary: snapshot.vocabularySnapshot,
                        tone: snapshot.toneCategory,
                        verbatim: snapshot.correctionPolicy.tone == .exact,
                        deadline: Date().addingTimeInterval(snapshot.timeoutSeconds),
                        privacyRoute: snapshot.privacyRoute,
                        // The immutable manifest decides the model, so a mid-session switch in
                        // Preferences cannot change what this session runs on.
                        speechModelID: snapshot.speechProvider.id == VoiceSessionSnapshotFactory.ProviderID.whisperInProcess
                            ? snapshot.speechProvider.modelVersion
                            : nil
                    )

                    do {
                        let recognitionStartNs = DispatchTime.now().uptimeNanoseconds
                        let stream = recognizer.transcribe(speechRequest)
                        for try await event in stream {
                            guard await self.taskBag?.isCurrentGeneration(generation) == true else { break }
                            switch event {
                            case .segment(let seg):
                                _ = await self.processEvent(.speechSegmentReceived(seg), generation: generation)
                            case .metrics(let sample):
                                if let flacEncodeMs = sample.flacEncodeMs {
                                    await self.recordFLACEncodeLatency(flacEncodeMs, for: generation)
                                }
                            case .completed(let comp):
                                await self.recordRecognitionLatency(
                                    Self.elapsedMilliseconds(since: recognitionStartNs),
                                    providerID: recognizer.descriptor.id,
                                    for: generation
                                )
                                _ = await self.processEvent(.speechCompleted(comp), generation: generation)
                            }
                        }
                    } catch is CancellationError {
                        await self.cancelCurrentSessionIfNeeded(generation: generation)
                    } catch {
                        let fail: VoiceFailure
                        if let providerFailure = error as? VoiceFailure {
                            // The coordinator owns provider resolution. An adapter error may have
                            // no provider id, or may retain the preferred id from before fallback;
                            // neither can override the recognizer that this task actually invoked.
                            fail = VoiceFailure(
                                stage: providerFailure.stage,
                                code: providerFailure.code,
                                providerID: recognizer.descriptor.id,
                                retryClass: providerFailure.effectiveRetryClass,
                                artifactState: providerFailure.artifactState,
                                userAction: providerFailure.userAction,
                                diagnosticID: providerFailure.diagnosticID,
                                redactedDetail: providerFailure.redactedDetail
                            )
                        } else {
                            fail = VoiceFailure(
                                stage: .recognition,
                                code: .endpointUnreachable,
                                providerID: recognizer.descriptor.id,
                                retryClass: .jitteredBackoff
                            )
                        }
                        _ = await self.processEvent(.failureOccurred(fail), generation: generation)
                    }
                }
                _ = taskBag?.add(task)

            case .validateRawTranscript(let raw):
                _ = processEvent(.rawValidationPassed(raw), generation: generation)

            case .correctTranscript(let raw):
                let task = Task { [weak self] in
                    guard let self = self else { return }
                    let correctionStartNs = DispatchTime.now().uptimeNanoseconds

                    // Resolution enforces the session's privacy route and probes the
                    // provider, so an endpoint that is down falls back immediately instead
                    // of stalling the dictation for the whole timeout.
                    let corrector = await self.correctionRegistry.resolveActiveCorrector(
                        preferredID: snapshot.correctionProvider.id,
                        fallbackIDs: snapshot.correctionFallbackProviderIDs,
                        privacyRoute: snapshot.privacyRoute
                    )

                    guard let corrector else {
                        await self.recordCorrectionLatency(
                            Self.elapsedMilliseconds(since: correctionStartNs),
                            providerID: nil,
                            for: generation
                        )
                        // No provider can be used — deliver exactly what was recognized. The
                        // reducer is still in `.correcting` here, so use the explicit terminal
                        // correction event rather than pretending validation already happened in
                        // the `.validatingCorrection` phase.
                        _ = await self.processEvent(
                            .correctionValidationPassed(FinalTranscript(
                                text: raw.text,
                                rawTranscript: raw,
                                correctionCandidate: nil,
                                validationOutcome: .notApplicable
                            )),
                            generation: generation
                        )
                        return
                    }
                    guard await self.recordResolvedProvider(
                        corrector.descriptor,
                        generation: generation,
                        current: { $0.resolvedCorrectionProvider },
                        resolving: { $0.resolvingCorrectionProvider(corrector.descriptor) }
                    ) else { return }

                    let final = await CorrectionPipeline.execute(
                        rawTranscript: raw,
                        corrector: corrector,
                        policy: snapshot.correctionPolicy,
                        vocabulary: snapshot.vocabularySnapshot,
                        dictationLanguage: snapshot.dictationLanguage,
                        deadline: Date().addingTimeInterval(snapshot.timeoutSeconds),
                        privacyRoute: snapshot.privacyRoute,
                        sessionID: snapshot.sessionID,
                        generation: generation
                    )
                    let resolvedCorrectionID = final.correctionCandidate?.providerID ?? corrector.descriptor.id
                    await self.recordCorrectionLatency(
                        Self.elapsedMilliseconds(since: correctionStartNs),
                        providerID: resolvedCorrectionID,
                        for: generation
                    )

                    // Some adapters have an internal, registered fallback. The candidate is the
                    // strongest evidence of which implementation produced the final proposal, so
                    // persist that descriptor when it differs from the outer adapter selected by
                    // the registry (for example Apple transform -> deterministic rules).
                    if let candidateID = final.correctionCandidate?.providerID,
                       candidateID != corrector.descriptor.id,
                       let candidateCorrector = await self.correctionRegistry.corrector(
                           for: candidateID
                       ) {
                        guard await self.recordResolvedProvider(
                            candidateCorrector.descriptor,
                            generation: generation,
                            current: { $0.resolvedCorrectionProvider },
                            resolving: { $0.resolvingCorrectionProvider(candidateCorrector.descriptor) }
                        ) else { return }
                    }

                    // A successful candidate must cross the reducer's candidate-received edge
                    // before validation can complete. The old code emitted only
                    // `correctionValidationPassed` while still in `.correcting`, which turned
                    // every normal voice correction into a protocol failure and made delivery
                    // unreachable. A thrown/empty-provider fallback has no candidate and uses the
                    // reducer's direct raw-result edge above.
                    if let candidate = final.correctionCandidate {
                        guard await self.processEvent(
                            .correctionCandidateReceived(candidate),
                            generation: generation
                        ) else { return }
                    }
                    _ = await self.processEvent(
                        .correctionValidationPassed(final),
                        generation: generation
                    )
                }
                _ = taskBag?.add(task)

            case .applyLiveSegment(let segment):
                // `DispatchQueue.main.async`, not `Task { @MainActor }`.
                //
                // Unstructured tasks carry no ordering guarantee: several are in flight at
                // once at speaking speed, and if a later segment is applied before an
                // earlier one, a new segment id lands out of order and the transcript is
                // assembled in the wrong sequence — which the reconciler then corrects by
                // erasing. The main queue is FIFO, so segments arrive in the order the
                // recognizer produced them.
                if let bag = taskBag {
                    let queued = Self.enqueueLiveSegment(segment, generation: generation, bag: bag) {
                        VoiceInsertionService.shared.applyLiveSegment($0)
                    }
                    if !queued {
                        _ = processEvent(.failureOccurred(VoiceFailure(
                            stage: .delivery, code: .speechProtocolViolation,
                            redactedDetail: "Live delivery backlog exceeded the session budget"
                        )), generation: generation)
                        return
                    }
                }
                onLiveSegment?(segment)

            case .validateCorrectionCandidate:
                break

            case .cleanupResources:
                disarmWatchdogs(for: generation)
                liveStream?.cancel()
                liveStream = nil
                scheduleCaptureCleanup()
                if let phase = activeState?.phase {
                    switch phase {
                    case .completed, .failed, .cancelled:
                        _ = taskBag?.advanceGenerationAndCancelAll()
                        taskBag = nil
                        captureStartTask = nil
                    default:
                        break
                    }
                }

            case .deliverTranscript(let finalTranscript, let lease):
                guard let deliveryBag = taskBag else { return }
                let task = Task { [weak self] in
                    guard let self = self, !Task.isCancelled,
                          deliveryBag.isCurrentGeneration(generation) else { return }
                    let deliveryStartNs = DispatchTime.now().uptimeNanoseconds

                    if let intercept = await self.onDeliveryIntercept,
                       await intercept(finalTranscript.text) {
                        await self.completeFinishLatency(
                            deliveryMs: Self.elapsedMilliseconds(since: deliveryStartNs),
                            for: generation
                        )
                        _ = await self.processEvent(
                            .deliveryIntercepted(command: finalTranscript.text),
                            generation: generation
                        )
                        return
                    }

                    guard !Task.isCancelled, deliveryBag.isCurrentGeneration(generation) else { return }

                    let receipt = await VoiceInsertionService.shared.deliver(
                        text: finalTranscript.text,
                        targetLease: lease,
                        sessionID: snapshot.sessionID,
                        generation: generation,
                        // A proofread or rewrite pass supersedes the live text rather than
                        // refining it, so it is allowed past the commit barrier.
                        replacingOwnedText: Self.shouldReplaceOwnedText(
                            finalTranscript: finalTranscript,
                            snapshot: snapshot
                        ),
                        // The replacement is bounded by the same deletion ceiling this
                        // session's correction policy declares, so a transcript that lost
                        // most of the dictation cannot delete the rest from the document.
                        maxDeletionRatio: snapshot.correctionPolicy.maxDeletionRatio
                    )
                    if receipt.evidenceQuality == .targetMismatch {
                        _ = await self.processEvent(.targetLeaseInvalidated(reason: "Target application PID changed before delivery"), generation: generation)
                    } else {
                        await self.completeFinishLatency(
                            deliveryMs: Self.elapsedMilliseconds(since: deliveryStartNs),
                            for: generation
                        )
                        _ = await self.processEvent(.deliveryCompleted(receipt), generation: generation)
                    }
                }
                _ = taskBag?.add(task)

            case .persistManifest:
                do {
                    _ = try store.createSession(snapshot: snapshot)
                } catch {
                    handlePersistenceFailure(error, generation: generation, artifactState: .partial)
                    return
                }

            case .persistAudio(let artifact):
                do {
                    try store.saveAudioArtifact(artifact, for: snapshot.sessionID)
                } catch {
                    handlePersistenceFailure(error, generation: generation, artifactState: .partial)
                    return
                }

            case .persistRaw(let raw):
                do {
                    try store.saveRawTranscript(raw, for: snapshot.sessionID)
                } catch {
                    handlePersistenceFailure(error, generation: generation, artifactState: .partial)
                    return
                }

            case .persistFinal(let final):
                do {
                    try store.saveFinalTranscript(final, for: snapshot.sessionID)
                } catch {
                    handlePersistenceFailure(error, generation: generation, artifactState: .partial)
                    return
                }

            case .persistReceipt(let receipt):
                do {
                    try store.saveDeliveryReceipt(receipt, for: snapshot.sessionID)
                } catch {
                    handlePersistenceFailure(error, generation: generation, artifactState: .partial)
                    return
                }
            }
        }
    }

    /// Any authoritative final transcript may request guarded cross-barrier replacement at the end
    /// of a session:
    /// - Accepted corrections (deterministic cleanup/dictionary rules, local LLM correctors, or
    ///   Apple Intelligence transforms) with a concrete correction provider.
    /// - Raw final transcripts (`.notApplicable` or `.fallbackToRaw`) produced by a non-Apple
    ///   speech engine (such as Whisper or Gemini), which supersede the live Apple Speech preview.
    ///
    /// Actual transcript provenance (`correctionCandidate.providerID` / `rawTranscript.providerID`)
    /// takes precedence over the requested provider in the snapshot. Destructive-replacement safety
    /// is enforced downstream by `VoiceInsertionService.replacementPreservesDictatedText` and a
    /// minimal-suffix verified `ErasePlan`.
    static func shouldReplaceOwnedText(
        finalTranscript: FinalTranscript,
        snapshot: VoiceSessionSnapshot
    ) -> Bool {
        switch finalTranscript.validationOutcome {
        case .accepted:
            let actualProviderID = finalTranscript.correctionCandidate?.providerID
                ?? snapshot.resolvedCorrectionProvider?.id
            guard let actualProviderID,
                  !actualProviderID.isEmpty,
                  actualProviderID != "deterministic.none" else {
                return false
            }
            return true
        case .notApplicable, .fallbackToRaw:
            let actualSpeechProviderID = finalTranscript.rawTranscript.providerID.isEmpty
                ? (snapshot.resolvedSpeechProvider?.id ?? snapshot.speechProvider.id)
                : finalTranscript.rawTranscript.providerID
            guard !actualSpeechProviderID.isEmpty else { return false }
            return !isAppleSpeechProvider(actualSpeechProviderID)
        case .rejected:
            return false
        }
    }

    private static func isAppleSpeechProvider(_ providerID: String) -> Bool {
        providerID == VoiceSessionSnapshotFactory.ProviderID.appleSpeechLegacy
            || providerID == VoiceSessionSnapshotFactory.ProviderID.appleSpeechAnalyzer
    }

    private func handlePersistenceFailure(
        _ error: Error,
        generation: SessionGeneration,
        artifactState: ArtifactState
    ) {
        guard !handlingPersistenceFailure else {
            let failureKind = String(reflecting: type(of: error))
            DevTypeLog.store.error(
                "[Voice] secondary persistence failure while recording the primary failure type=\(failureKind, privacy: .public)"
            )
            return
        }

        handlingPersistenceFailure = true
        defer { handlingPersistenceFailure = false }

        let failure = VoiceFailure(
            stage: .persistence,
            code: .manifestWriteFailed,
            retryClass: .afterUserAction,
            artifactState: artifactState,
            userAction: .freeDiskSpace
        )
        if let state = activeState {
            switch state.phase {
            case .completed, .failed, .cancelled:
                // Receipt/terminal-manifest persistence can fail after the reducer has already
                // committed a terminal state. Preserve that state and report the storage failure
                // directly instead of converting it into a protocol violation.
                emitTerminal(VoiceTerminalDiagnostic(failure: failure, snapshot: state.snapshot))
                cleanUpAfterUntransitionablePersistenceFailure(generation: generation)
                return
            default:
                break
            }
        }
        guard processEvent(.failureOccurred(failure), generation: generation) else {
            // A receipt failure can happen after the reducer has already reached `.completed`.
            // Preserve that truthful delivery state, but still tear down capture/watchdog/task
            // resources and leave a structured OSLog record instead of silently leaking them.
            DevTypeLog.store.error(
                "[Voice] could not transition after persistence failure because the session was terminal"
            )
            cleanUpAfterUntransitionablePersistenceFailure(generation: generation)
            return
        }
    }

    private func cleanUpAfterUntransitionablePersistenceFailure(generation: SessionGeneration) {
        disarmWatchdogs(for: generation)
        liveStream?.cancel()
        liveStream = nil
        scheduleCaptureCleanup()
        _ = taskBag?.advanceGenerationAndCancelAll()
        taskBag = nil
        captureStartTask = nil
    }

    private func releaseAudioLease(
        _ lease: VoiceAudioArbitrator.CaptureLease,
        playFinishCue: Bool = false
    ) async {
        if activeAudioLease == lease {
            activeAudioLease = nil
        }
        await audioArbitrator.releaseCaptureLease(lease, playFinishCue: playFinishCue)
    }

    private func releaseActiveAudioLease(
        for generation: SessionGeneration,
        playFinishCue: Bool = false
    ) async {
        if let lease = activeAudioLease, lease.generation == generation {
            activeAudioLease = nil
            await audioArbitrator.releaseCaptureLease(lease, playFinishCue: playFinishCue)
            return
        }
        await audioArbitrator.releaseCaptureLease(for: generation, playFinishCue: playFinishCue)
    }

    private func scheduleCaptureCleanup() {
        let preparation = captureCleanupPreparation
        // One retained task must represent every teardown still in flight. If terminal paths race,
        // chain them rather than replacing an older task that a new generation would then miss.
        let precedingCleanup = captureCleanupTask
        let leaseToRelease = activeAudioLease
        activeAudioLease = nil
        let task = Task { [capture, audioArbitrator, leaseToRelease] in
            await precedingCleanup?.value
            await preparation?()
            await capture.cancelCapture()
            if let leaseToRelease {
                await audioArbitrator.releaseCaptureLease(leaseToRelease)
            }
        }
        captureCleanupID = UUID()
        captureCleanupTask = task
    }

    /// Waits until the latest scheduled capture teardown has completed. Actor reentrancy means a
    /// new cleanup can be installed while this method awaits an older one, so a single snapshot is
    /// not a sufficient barrier.
    private func awaitCaptureCleanupBarrier() async {
        while let pendingCleanup = captureCleanupTask,
              let pendingID = captureCleanupID {
            await pendingCleanup.value
            guard captureCleanupID == pendingID else { continue }
            captureCleanupTask = nil
            captureCleanupID = nil
            return
        }
    }

    /// Handles a dependency-originated `CancellationError` only while that generation is still
    /// the active session. User cancellation and supersession retire the bag first and already
    /// emitted their own summary, so late task unwind cannot duplicate it.
    private func cancelCurrentSessionIfNeeded(generation: SessionGeneration) {
        guard let state = activeState,
              taskBag?.isCurrentGeneration(generation) == true else { return }
        switch state.phase {
        case .completed, .failed, .cancelled:
            return
        default:
            break
        }
        emitTerminal(.cancelled(
            snapshot: state.snapshot,
            stage: Self.stage(for: state.phase)
        ))
        _ = processEvent(.cancel, generation: generation)
    }

    private func emitTerminal(_ diagnostic: VoiceTerminalDiagnostic) {
        _ = diagnosticsRecorder.recordTerminal(diagnostic)
        onTerminalDiagnostic?(diagnostic)
    }

    private func recoverableCharacterCount() -> Int {
        let final = activeState?.finalTranscript?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !final.isEmpty { return final.count }
        return activeState?.rawTranscript?.text.trimmingCharacters(in: .whitespacesAndNewlines).count ?? 0
    }

    private static func terminalDiagnostic(
        for phase: SessionPhase,
        snapshot: VoiceSessionSnapshot,
        characterCount: Int = 0
    ) -> VoiceTerminalDiagnostic? {
        switch phase {
        case .failed(let failure):
            return VoiceTerminalDiagnostic(failure: failure, snapshot: snapshot)
        case .completed(.savedButNotInserted):
            return .deliveryFailure(
                code: .targetLeaseExpired,
                recoverability: .userActionRequired,
                sessionID: snapshot.sessionID,
                characterCount: characterCount
            )
        case .completed(.inserted(let receipt)) where receipt.deliveredTextLength == 0:
            return .deliveryFailure(
                code: .speechNoSpeech,
                recoverability: .retryImmediately
            )
        default:
            return nil
        }
    }

    /// The opt-in trace may contain transcript-bearing segment records, but a phase marker never
    /// needs the associated failure description, delivery reason, or spoken command.
    private static func traceLabel(for phase: SessionPhase) -> String {
        switch phase {
        case .preparing: return "preparing"
        case .capturing(let mode): return "capturing.\(mode.rawValue)"
        case .finalizingAudio: return "finalizingAudio"
        case .recognizing: return "recognizing"
        case .validatingRaw: return "validatingRaw"
        case .correcting: return "correcting"
        case .validatingCorrection: return "validatingCorrection"
        case .readyForDelivery: return "readyForDelivery"
        case .delivering: return "delivering"
        case .completed(.inserted): return "completed.inserted"
        case .completed(.savedButNotInserted): return "completed.savedButNotInserted"
        case .completed(.copiedToClipboard): return "completed.copiedToClipboard"
        case .completed(.voiceCommandExecuted): return "completed.voiceCommandExecuted"
        case .failed(let failure):
            return "failed.\(failure.stage.rawValue).\(failure.code.rawValue)"
        case .cancelled: return "cancelled"
        case .recoverable: return "recoverable"
        }
    }
}
