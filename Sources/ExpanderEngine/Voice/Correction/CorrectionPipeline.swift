import Foundation

public enum CorrectionPipeline {
    public static func execute(
        rawTranscript: RawTranscript,
        corrector: TranscriptCorrector,
        policy: CorrectionPolicy,
        vocabulary: VocabularySnapshot,
        dictationLanguage: DictationLanguage = .system,
        deadline: Date,
        privacyRoute: PrivacyRoute,
        sessionID: VoiceSessionID,
        generation: SessionGeneration,
        validator: ((CorrectionCandidate, RawTranscript, CorrectionPolicy, [ProtectedSpan]) -> ValidationOutcome)? = nil
    ) async -> FinalTranscript {
        // A transcript past the span ceiling is not scanned and not sent to a model, and neither
        // is silence: asked to clean nothing, a model writes a reply of its own.
        // The same outcome as skipping correction: deliver the raw text.
        let isBlank = rawTranscript.text.allSatisfy(\.isWhitespace)
        if isBlank || (rawTranscript.text as NSString).length > ProtectedSpanExtractor.maximumUTF16Length {
            return FinalTranscript(
                text: rawTranscript.text,
                rawTranscript: rawTranscript,
                correctionCandidate: nil,
                validationOutcome: .notApplicable
            )
        }

        let shouldApplyDictionary = policy.tone != .exact && !vocabulary.replacements.isEmpty
        let normalizedText: String
        if shouldApplyDictionary {
            normalizedText = CustomDictionaryApplier.apply(
                in: rawTranscript.text,
                vocabulary: vocabulary,
                preserveProtectedSpans: policy.preserveProtectedSpans
            )
        } else {
            normalizedText = rawTranscript.text
        }

        let dictionaryTerms = shouldApplyDictionary
            ? vocabulary.terms + vocabulary.replacements.values.sorted()
            : vocabulary.terms
        let spans = ProtectedSpanExtractor.extract(from: normalizedText, dictionaryTerms: dictionaryTerms)

        let request = CorrectionRequest(
            sessionID: sessionID,
            generation: generation,
            rawTranscript: normalizedText,
            locale: Locale(identifier: rawTranscript.localeIdentifier),
            dictationLanguage: dictationLanguage,
            policy: policy,
            protectedSpans: spans,
            vocabulary: vocabulary,
            deadline: deadline,
            privacyRoute: privacyRoute
        )

        let validationBaseline: RawTranscript
        if normalizedText == rawTranscript.text {
            validationBaseline = rawTranscript
        } else {
            validationBaseline = RawTranscript(
                text: normalizedText,
                localeIdentifier: rawTranscript.localeIdentifier,
                confidence: rawTranscript.confidence,
                providerID: rawTranscript.providerID,
                modelVersion: rawTranscript.modelVersion,
                latencyMs: rawTranscript.latencyMs,
                audioSHA256: rawTranscript.audioSHA256,
                isFinal: rawTranscript.isFinal
            )
        }

        do {
            let rawCandidate = try await corrector.correct(request)
            let candidate: CorrectionCandidate
            if shouldApplyDictionary {
                let postProcessedText = CustomDictionaryApplier.apply(
                    in: rawCandidate.text,
                    vocabulary: vocabulary,
                    preserveProtectedSpans: policy.preserveProtectedSpans
                )
                if postProcessedText == rawCandidate.text {
                    candidate = rawCandidate
                } else {
                    candidate = CorrectionCandidate(
                        text: postProcessedText,
                        providerID: rawCandidate.providerID,
                        modelVersion: rawCandidate.modelVersion,
                        edits: rawCandidate.edits,
                        latencyMs: rawCandidate.latencyMs,
                        promptVersion: rawCandidate.promptVersion,
                        refusalDetected: rawCandidate.refusalDetected,
                        modelStopIsComplete: rawCandidate.modelStopIsComplete,
                        totalChunks: rawCandidate.totalChunks,
                        fallbackChunks: rawCandidate.fallbackChunks
                    )
                }
            } else {
                candidate = rawCandidate
            }

            let outcome = validator?(candidate, validationBaseline, policy, spans)
                ?? CorrectionValidator.validate(candidate: candidate, raw: validationBaseline, policy: policy, protectedSpans: spans)

            switch outcome {
            case .accepted:
                return FinalTranscript(
                    text: candidate.text,
                    rawTranscript: rawTranscript,
                    correctionCandidate: candidate,
                    validationOutcome: outcome
                )
            case .fallbackToRaw(let reason):
                return FinalTranscript(
                    text: rawTranscript.text,
                    rawTranscript: rawTranscript,
                    correctionCandidate: candidate,
                    validationOutcome: .fallbackToRaw(reason: reason)
                )
            case .rejected(let reasons):
                let firstReason = reasons.first ?? .correctionUnsupportedEdit
                return FinalTranscript(
                    text: rawTranscript.text,
                    rawTranscript: rawTranscript,
                    correctionCandidate: candidate,
                    validationOutcome: .fallbackToRaw(reason: firstReason)
                )
            case .notApplicable:
                return FinalTranscript(
                    text: rawTranscript.text,
                    rawTranscript: rawTranscript,
                    correctionCandidate: nil,
                    validationOutcome: .notApplicable
                )
            }
        } catch {
            let fallbackOutcome: ValidationOutcome = .fallbackToRaw(reason: .correctionTimeout)
            return FinalTranscript(
                text: rawTranscript.text,
                rawTranscript: rawTranscript,
                correctionCandidate: nil,
                validationOutcome: fallbackOutcome
            )
        }
    }
}
