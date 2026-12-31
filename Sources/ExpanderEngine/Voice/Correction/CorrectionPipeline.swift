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
        targetBundleID: String? = nil,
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

        let spans = ProtectedSpanExtractor.extract(from: rawTranscript.text, dictionaryTerms: vocabulary.terms)

        let request = CorrectionRequest(
            sessionID: sessionID,
            generation: generation,
            rawTranscript: rawTranscript.text,
            locale: Locale(identifier: rawTranscript.localeIdentifier),
            dictationLanguage: dictationLanguage,
            policy: policy,
            protectedSpans: spans,
            vocabulary: vocabulary,
            deadline: deadline,
            privacyRoute: privacyRoute,
            targetBundleID: targetBundleID
        )

        do {
            let candidate = try await corrector.correct(request)
            let outcome = validator?(candidate, rawTranscript, policy, spans)
                ?? CorrectionValidator.validate(candidate: candidate, raw: rawTranscript, policy: policy, protectedSpans: spans)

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
