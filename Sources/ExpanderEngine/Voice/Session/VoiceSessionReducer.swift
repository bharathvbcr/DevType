import Foundation

public struct VoiceSessionState: Codable, Sendable, Equatable {
    public var snapshot: VoiceSessionSnapshot
    public var phase: SessionPhase
    public var audioArtifact: AudioArtifact?
    public var rawTranscript: RawTranscript?
    public var correctionCandidate: CorrectionCandidate?
    public var finalTranscript: FinalTranscript?
    public var deliveryReceipt: DeliveryReceipt?
    public var failure: VoiceFailure?
    public var segments: [SpeechSegment]

    public init(
        snapshot: VoiceSessionSnapshot,
        phase: SessionPhase = .preparing,
        audioArtifact: AudioArtifact? = nil,
        rawTranscript: RawTranscript? = nil,
        correctionCandidate: CorrectionCandidate? = nil,
        finalTranscript: FinalTranscript? = nil,
        deliveryReceipt: DeliveryReceipt? = nil,
        failure: VoiceFailure? = nil,
        segments: [SpeechSegment] = []
    ) {
        self.snapshot = snapshot
        self.phase = phase
        self.audioArtifact = audioArtifact
        self.rawTranscript = rawTranscript
        self.correctionCandidate = correctionCandidate
        self.finalTranscript = finalTranscript
        self.deliveryReceipt = deliveryReceipt
        self.failure = failure
        self.segments = segments
    }
}

public enum VoiceSessionEvent: Sendable, Equatable {
    case startCapture(mode: DictationMode)
    case lockInHandsFree
    case stopCapture
    case audioFinalized(AudioArtifact)
    case speechSegmentReceived(SpeechSegment)
    /// A segment produced by the live recognizer *while audio is still being captured*.
    /// Distinct from `speechSegmentReceived`, which belongs to the post-capture pass.
    case liveSegmentReceived(SpeechSegment)
    case speechCompleted(SpeechCompletion)
    case rawValidationPassed(RawTranscript)
    case correctionCandidateReceived(CorrectionCandidate)
    case correctionValidationPassed(FinalTranscript)
    case correctionValidationFailedFallbackRaw(FinalTranscript)
    case deliveryCompleted(DeliveryReceipt)
    case targetLeaseInvalidated(reason: String)
    /// The transcript was a spoken command (e.g. "rewrite this") and was handled by the
    /// app instead of being inserted verbatim.
    case deliveryIntercepted(command: String)
    case cancel
    case failureOccurred(VoiceFailure)
}

public enum VoiceSessionCommand: Sendable, Equatable {
    case startAudioCapture(mode: DictationMode)
    case finalizeAudioCapture
    case transcribeAudio(audio: AudioArtifact)
    /// Hand a live segment to the delivery layer for progressive typing. `finality`
    /// tells the reconciler whether to reconcile (volatile) or seal a commit barrier (final).
    case applyLiveSegment(SpeechSegment)
    case validateRawTranscript(RawTranscript)
    case correctTranscript(raw: RawTranscript)
    case validateCorrectionCandidate(candidate: CorrectionCandidate, raw: RawTranscript)
    case deliverTranscript(finalTranscript: FinalTranscript, lease: TargetLease)
    case persistManifest(phase: SessionPhase)
    case persistAudio(AudioArtifact)
    case persistRaw(RawTranscript)
    case persistFinal(FinalTranscript)
    case persistReceipt(DeliveryReceipt)
    case notifyHUD(phase: SessionPhase)
    case cleanupResources
}

public enum ReducerTransitionError: Error, Equatable, Sendable {
    case invalidTransition(from: SessionPhase, on: String)
    case staleGeneration(current: SessionGeneration, received: SessionGeneration)
    case terminalStateCannotReopen(phase: SessionPhase)
}

public enum VoiceSessionReducer {
    public static func reduce(
        state: inout VoiceSessionState,
        event: VoiceSessionEvent,
        eventGeneration: SessionGeneration
    ) -> Result<[VoiceSessionCommand], ReducerTransitionError> {
        guard eventGeneration == state.snapshot.generation else {
            return .failure(.staleGeneration(current: state.snapshot.generation, received: eventGeneration))
        }

        // Terminal state guards
        switch state.phase {
        case .completed, .failed, .cancelled:
            return .failure(.terminalStateCannotReopen(phase: state.phase))
        default:
            break
        }

        var commands: [VoiceSessionCommand] = []

        switch (state.phase, event) {
        // Global Cancellation
        case (_, .cancel):
            state.phase = .cancelled
            commands.append(.notifyHUD(phase: .cancelled))
            commands.append(.persistManifest(phase: .cancelled))
            commands.append(.cleanupResources)
            return .success(commands)

        // Global Failure
        case (_, .failureOccurred(let failure)):
            state.phase = .failed(failure)
            state.failure = failure
            commands.append(.notifyHUD(phase: .failed(failure)))
            commands.append(.persistManifest(phase: .failed(failure)))
            commands.append(.cleanupResources)
            return .success(commands)

        // Preparing -> Capturing
        case (.preparing, .startCapture(let mode)):
            state.phase = .capturing(mode: mode)
            commands.append(.startAudioCapture(mode: mode))
            commands.append(.notifyHUD(phase: state.phase))
            commands.append(.persistManifest(phase: state.phase))

        // Live and batch providers share admission rules before retaining or delivering text.
        case (.capturing, .liveSegmentReceived(let segment)),
             (.recognizing, .speechSegmentReceived(let segment)):
            let live: Bool
            if case .capturing = state.phase { live = true } else { live = false }
            switch Self.acceptSegment(segment, state: &state, live: live) {
            case .success(let changed):
                if live && changed { commands.append(.applyLiveSegment(segment)) }
            case .failure(let failure):
                return reduce(state: &state, event: .failureOccurred(failure), eventGeneration: eventGeneration)
            }

        // Late live segments can arrive after the stop event; absorb them without
        // faulting the session, but do not type them — capture has already ended.
        case (.finalizingAudio, .liveSegmentReceived),
             (.recognizing, .liveSegmentReceived):
            return .success(commands)

        // Capturing transitions
        case (.capturing(.hold), .lockInHandsFree):
            state.phase = .capturing(mode: .handsFree)
            commands.append(.notifyHUD(phase: state.phase))
            commands.append(.persistManifest(phase: state.phase))

        case (.capturing, .stopCapture):
            state.phase = .finalizingAudio
            commands.append(.finalizeAudioCapture)
            commands.append(.notifyHUD(phase: .finalizingAudio))
            commands.append(.persistManifest(phase: .finalizingAudio))

        // Automatic capture stops (duration limit or input interruption) can transition
        // to post-capture phases before a user's stop gesture arrives; absorb late
        // `.stopCapture` events without faulting the in-flight session.
        case (.finalizingAudio, .stopCapture),
             (.recognizing, .stopCapture),
             (.validatingRaw, .stopCapture),
             (.correcting, .stopCapture),
             (.validatingCorrection, .stopCapture),
             (.readyForDelivery, .stopCapture),
             (.delivering, .stopCapture):
            return .success(commands)

        // Finalizing Audio -> Recognizing
        case (.finalizingAudio, .audioFinalized(let artifact)):
            // The one owner of "an artifact worth recognizing". An artifact with no frames, no
            // bytes, or no finite positive duration cannot contain speech, so letting it reach
            // recognition only turns a broken capture into a misleading "no speech" result.
            // Reject it before it is retained, persisted, or handed to a provider.
            guard Self.isRecognizable(artifact) else {
                return reduce(state: &state, event: .failureOccurred(VoiceFailure(
                    stage: .audioFinalization, code: .captureProtocolViolation,
                    artifactState: .absent,
                    redactedDetail: "Capture finalized without a usable audio artifact"
                )), eventGeneration: eventGeneration)
            }
            state.audioArtifact = artifact
            state.phase = .recognizing
            // The batch pass restates the whole session rather than extending the live
            // preview, so `segments` is reset here — exactly once — and from now on means
            // "what this provider recognized". That is what the completion is checked
            // against below, and it was previously accumulated and never read at all.
            state.segments.removeAll()
            commands.append(.persistAudio(artifact))
            commands.append(.transcribeAudio(audio: artifact))
            commands.append(.notifyHUD(phase: .recognizing))
            commands.append(.persistManifest(phase: .recognizing))

        // Recognizing -> Completion
        case (.recognizing, .speechCompleted(let completion)):
            guard completion.rawTranscript.text.utf8.count <= SpeechSegment.maximumTranscriptBytes else {
                return reduce(state: &state, event: .failureOccurred(VoiceFailure(
                    stage: .recognition, code: .speechProtocolViolation,
                    redactedDetail: "Speech completion exceeds the session storage budget"
                )), eventGeneration: eventGeneration)
            }
            // A provider's completion is a claim, and its own segment stream is the evidence
            // against it. `LegacyAppleSpeechAdapter` used to report the last utterance as the
            // whole transcript, and nothing downstream could tell — the session persisted and
            // delivered a fraction of what had just been recognized.
            //
            // That specific defect is fixed at its source, but this check is what makes the
            // *class* unreachable: any provider, present or future, that under-reports its own
            // recognition is corrected here rather than silently believed.
            let raw = Self.reconcileCompletion(completion, against: state.segments)
            state.rawTranscript = raw
            state.phase = .validatingRaw
            commands.append(.persistRaw(raw))
            commands.append(.validateRawTranscript(raw))
            commands.append(.notifyHUD(phase: .validatingRaw))
            commands.append(.persistManifest(phase: .validatingRaw))

        // Validating Raw -> Correcting (or ReadyForDelivery if correction disabled)
        case (.validatingRaw, .rawValidationPassed(let raw)):
            state.rawTranscript = raw
            if state.snapshot.correctionProvider.id == "deterministic.none" ||
               state.snapshot.correctionPolicy.tone == .exact && !state.snapshot.correctionPolicy.allowSpokenPunctuation {
                // Skip model correction, produce final transcript immediately
                let final = FinalTranscript(
                    text: raw.text,
                    rawTranscript: raw,
                    correctionCandidate: nil,
                    validationOutcome: .notApplicable
                )
                state.finalTranscript = final
                state.phase = .readyForDelivery
                commands.append(.persistFinal(final))
                commands.append(.deliverTranscript(finalTranscript: final, lease: state.snapshot.targetLease))
                commands.append(.notifyHUD(phase: .readyForDelivery))
                commands.append(.persistManifest(phase: .readyForDelivery))
            } else {
                state.phase = .correcting
                commands.append(.correctTranscript(raw: raw))
                commands.append(.notifyHUD(phase: .correcting))
                commands.append(.persistManifest(phase: .correcting))
            }

        // Correcting -> Validating Correction
        case (.correcting, .correctionCandidateReceived(let candidate)):
            guard let raw = state.rawTranscript else {
                let fail = VoiceFailure(stage: .correctionValidation, code: .speechProtocolViolation, redactedDetail: "Raw transcript missing during correction candidate receipt")
                state.phase = .failed(fail)
                state.failure = fail
                commands.append(.notifyHUD(phase: .failed(fail)))
                commands.append(.persistManifest(phase: .failed(fail)))
                commands.append(.cleanupResources)
                return .success(commands)
            }
            state.correctionCandidate = candidate
            state.phase = .validatingCorrection
            commands.append(.validateCorrectionCandidate(candidate: candidate, raw: raw))
            commands.append(.notifyHUD(phase: .validatingCorrection))
            commands.append(.persistManifest(phase: .validatingCorrection))

        // Validating Correction -> Ready for Delivery
        // A provider can fail before producing a candidate. In that case the correction pipeline
        // intentionally returns the raw transcript with `correctionCandidate == nil`; allow that
        // explicit fallback to bypass the candidate-validation subphase while remaining in the
        // reducer's valid state machine.
        case (.correcting, .correctionValidationPassed(let final)) where final.correctionCandidate == nil:
            state.finalTranscript = final
            state.phase = .readyForDelivery
            commands.append(.persistFinal(final))
            commands.append(.deliverTranscript(finalTranscript: final, lease: state.snapshot.targetLease))
            commands.append(.notifyHUD(phase: .readyForDelivery))
            commands.append(.persistManifest(phase: .readyForDelivery))

        case (.validatingCorrection, .correctionValidationPassed(let final)):
            state.finalTranscript = final
            state.phase = .readyForDelivery
            commands.append(.persistFinal(final))
            commands.append(.deliverTranscript(finalTranscript: final, lease: state.snapshot.targetLease))
            commands.append(.notifyHUD(phase: .readyForDelivery))
            commands.append(.persistManifest(phase: .readyForDelivery))

        case (.validatingCorrection, .correctionValidationFailedFallbackRaw(let final)):
            state.finalTranscript = final
            state.phase = .readyForDelivery
            commands.append(.persistFinal(final))
            commands.append(.deliverTranscript(finalTranscript: final, lease: state.snapshot.targetLease))
            commands.append(.notifyHUD(phase: .readyForDelivery))
            commands.append(.persistManifest(phase: .readyForDelivery))

        // Delivery
        case (.readyForDelivery, .deliveryCompleted(let receipt)):
            guard receipt.sessionID == state.snapshot.sessionID,
                  receipt.generation == state.snapshot.generation,
                  receipt.targetLease == state.snapshot.targetLease else {
                return reduce(state: &state, event: .failureOccurred(VoiceFailure(
                    stage: .delivery, code: .staleGeneration,
                    redactedDetail: "Delivery receipt does not belong to the active session target"
                )), eventGeneration: eventGeneration)
            }
            state.deliveryReceipt = receipt
            let outcome: SessionOutcome
            switch receipt.evidenceQuality {
            case .verifiedDirectAX, .settledUnverifiedPaste:
                outcome = .inserted(receipt)
            case .clipboardOnly, .targetMismatch, .secureInputRefused, .permissionDenied,
                 .timedOut, .cancelled, .failed:
                outcome = .savedButNotInserted(reason: "Delivery did not insert text (\(receipt.evidenceQuality.rawValue))")
            }
            state.phase = .completed(outcome)
            commands.append(.persistReceipt(receipt))
            commands.append(.notifyHUD(phase: state.phase))
            commands.append(.persistManifest(phase: state.phase))
            commands.append(.cleanupResources)

        case (.readyForDelivery, .deliveryIntercepted(let command)):
            let outcome: SessionOutcome = .voiceCommandExecuted(command: command)
            state.phase = .completed(outcome)
            commands.append(.notifyHUD(phase: state.phase))
            commands.append(.persistManifest(phase: state.phase))
            commands.append(.cleanupResources)

        case (.readyForDelivery, .targetLeaseInvalidated(let reason)):
            let outcome: SessionOutcome = .savedButNotInserted(reason: reason)
            state.phase = .completed(outcome)
            commands.append(.notifyHUD(phase: state.phase))
            commands.append(.persistManifest(phase: state.phase))
            commands.append(.cleanupResources)

        default:
            return .failure(.invalidTransition(from: state.phase, on: String(describing: event)))
        }

        return .success(commands)
    }
}

extension VoiceSessionReducer {

    /// A finalized artifact is recognizable only if it holds audio: positive frames and bytes and a
    /// finite, positive duration. Negative values are treated like zero (a corrupt count is not audio).
    static func isRecognizable(_ artifact: AudioArtifact) -> Bool {
        artifact.frameCount > 0
            && artifact.byteCount > 0
            && artifact.durationSeconds.isFinite
            && artifact.durationSeconds > 0
    }

    private static func acceptSegment(
        _ segment: SpeechSegment, state: inout VoiceSessionState, live: Bool
    ) -> Result<Bool, VoiceFailure> {
        func rejected(_ detail: String) -> Result<Bool, VoiceFailure> {
            .failure(VoiceFailure(stage: .recognition, code: .speechProtocolViolation, redactedDetail: detail))
        }
        guard let incomingBytes = segment.validatedStorageBytes else {
            return rejected("Speech segment contains invalid metadata or exceeds the result budget")
        }
        let index = state.segments.firstIndex { $0.segmentID == segment.segmentID }
        if let index, !segment.canReplace(
            revision: state.segments[index].revision, finality: state.segments[index].finality
        ) { return .success(false) }
        let limit = live ? LiveTranscriptAssembler.maxSegments : SpeechSegment.maximumSegments
        guard state.segments.count <= limit, index != nil || state.segments.count < limit else {
            return rejected("Speech segment count exceeds the session budget")
        }
        var remaining = SpeechSegment.maximumTranscriptBytes - incomingBytes
        for position in state.segments.indices where position != index {
            guard let bytes = state.segments[position].validatedStorageBytes, bytes <= remaining else {
                return rejected("Speech segments exceed the session storage budget")
            }
            remaining -= bytes
        }
        if let index { state.segments[index] = segment } else { state.segments.append(segment) }
        return .success(true)
    }

    /// How much shorter a provider's own completion may be than the segments it emitted
    /// before that counts as under-reporting rather than tidying.
    ///
    /// A provider legitimately trims its final answer a little — trailing silence, a
    /// half-word retracted at the endpoint. Losing a fifth of what it just recognized is not
    /// trimming; it is a whole utterance going missing, which is precisely the shape of the
    /// defect this guards.
    static let maxCompletionShortfall = 0.20

    /// Returns the transcript to treat as authoritative for `completion`.
    ///
    /// Normally the provider's own `rawTranscript`. When that accounts for materially less
    /// than the segments the same provider emitted, the segments win: they are the provider's
    /// own evidence, and a completion that contradicts them downward is the provider losing
    /// text, never finding it.
    ///
    /// Deliberately one-directional. A completion *longer* than its segments is a provider
    /// that streamed partial results and finished with a fuller answer, which is ordinary and
    /// must not be second-guessed.
    static func reconcileCompletion(
        _ completion: SpeechCompletion,
        against segments: [SpeechSegment]
    ) -> RawTranscript {
        let claimed = completion.rawTranscript
        guard !segments.isEmpty else { return claimed }

        // The reducer already retains the latest revision per ID in arrival order. Batch
        // evidence can exceed the live preview's 512-segment budget; using that assembler
        // here silently truncated the evidence used to repair an incomplete completion.
        let recognized = VoiceTranscriptReconciler.combineUtterances(
            committed: segments.map(\.text), activePartial: ""
        )
        guard !recognized.isEmpty else { return claimed }

        let recognizedContent = contentCharacterCount(recognized)
        guard recognizedContent > 0 else { return claimed }

        let claimedContent = contentCharacterCount(claimed.text)
        let retained = Double(claimedContent) / Double(recognizedContent)
        guard retained < 1.0 - maxCompletionShortfall else { return claimed }

        DevTypeLog.voice.error(
            """
            [Voice] provider under-reported its own recognition \
            provider=\(claimed.providerID, privacy: .public) \
            completion=\(claimedContent, privacy: .public) segments=\(recognizedContent, privacy: .public) \
            — using the segment stream
            """
        )
        VoiceDiagnosticsRecorder.shared.record(
            "recognition.completionShortfall",
            cumulative: recognized,
            note: "provider=\(claimed.providerID) completionChars=\(claimedContent) segmentChars=\(recognizedContent)"
        )

        return RawTranscript(
            text: recognized,
            localeIdentifier: claimed.localeIdentifier,
            confidence: claimed.confidence,
            providerID: claimed.providerID,
            modelVersion: claimed.modelVersion,
            latencyMs: claimed.latencyMs,
            audioSHA256: claimed.audioSHA256,
            isFinal: true
        )
    }

    /// Letters and digits only — punctuation and spacing are not evidence about lost words.
    private static func contentCharacterCount(_ text: String) -> Int {
        text.reduce(into: 0) { count, character in
            if character.isLetter || character.isNumber { count += 1 }
        }
    }
}
