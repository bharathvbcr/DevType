import Foundation

public struct EditDistanceCounts: Codable, Equatable, Sendable {
    public let substitutions: Int
    public let deletions: Int
    public let insertions: Int
    public let referenceCount: Int

    public init(
        substitutions: Int,
        deletions: Int,
        insertions: Int,
        referenceCount: Int
    ) {
        self.substitutions = substitutions
        self.deletions = deletions
        self.insertions = insertions
        self.referenceCount = referenceCount
    }

    public var totalEdits: Int {
        substitutions + deletions + insertions
    }

    /// Standard error rate: `(S + D + I) / N`.
    /// When the reference is empty, returns `0.0` if there are zero edits and `1.0` if any tokens were hallucinated.
    public var errorRate: Double {
        if referenceCount == 0 {
            return totalEdits == 0 ? 0.0 : 1.0
        }
        return Double(totalEdits) / Double(referenceCount)
    }
}

public struct ClipScore: Codable, Equatable, Sendable {
    public let clipID: String
    public let category: VoiceEvalCategory
    public let noiseBand: VoiceEvalNoiseBand
    public let lengthBand: VoiceEvalLengthBand
    public let locale: String
    public let isSilentOrTooShort: Bool
    public let rawWER: Double
    public let rawCER: Double
    public let postCorrectionWER: Double
    public let postCorrectionCER: Double
    public let protectedSpansExpected: Int
    public let protectedSpansPreserved: Int
    public let dictionaryTermsExpected: Int
    public let dictionaryTermsMatched: Int
    public let silentFalsePositive: Bool
    public let silentFalseNegative: Bool

    public init(
        clipID: String,
        category: VoiceEvalCategory,
        noiseBand: VoiceEvalNoiseBand,
        lengthBand: VoiceEvalLengthBand,
        locale: String,
        isSilentOrTooShort: Bool,
        rawWER: Double,
        rawCER: Double,
        postCorrectionWER: Double,
        postCorrectionCER: Double,
        protectedSpansExpected: Int,
        protectedSpansPreserved: Int,
        dictionaryTermsExpected: Int,
        dictionaryTermsMatched: Int,
        silentFalsePositive: Bool,
        silentFalseNegative: Bool
    ) {
        self.clipID = clipID
        self.category = category
        self.noiseBand = noiseBand
        self.lengthBand = lengthBand
        self.locale = locale
        self.isSilentOrTooShort = isSilentOrTooShort
        self.rawWER = rawWER
        self.rawCER = rawCER
        self.postCorrectionWER = postCorrectionWER
        self.postCorrectionCER = postCorrectionCER
        self.protectedSpansExpected = protectedSpansExpected
        self.protectedSpansPreserved = protectedSpansPreserved
        self.dictionaryTermsExpected = dictionaryTermsExpected
        self.dictionaryTermsMatched = dictionaryTermsMatched
        self.silentFalsePositive = silentFalsePositive
        self.silentFalseNegative = silentFalseNegative
    }
}

public struct AggregateQualityMetrics: Codable, Equatable, Sendable {
    public let clipCount: Int
    public let speechClipCount: Int
    public let silentClipCount: Int
    public let rawWER: Double
    public let rawCER: Double
    public let postCorrectionWER: Double
    public let postCorrectionCER: Double
    public let protectedSpanPreservationRate: Double
    public let dictionaryExactMatchRate: Double
    public let silentFalsePositiveRate: Double
    public let silentFalseNegativeRate: Double

    public init(
        clipCount: Int,
        speechClipCount: Int,
        silentClipCount: Int,
        rawWER: Double,
        rawCER: Double,
        postCorrectionWER: Double,
        postCorrectionCER: Double,
        protectedSpanPreservationRate: Double,
        dictionaryExactMatchRate: Double,
        silentFalsePositiveRate: Double,
        silentFalseNegativeRate: Double
    ) {
        self.clipCount = clipCount
        self.speechClipCount = speechClipCount
        self.silentClipCount = silentClipCount
        self.rawWER = rawWER
        self.rawCER = rawCER
        self.postCorrectionWER = postCorrectionWER
        self.postCorrectionCER = postCorrectionCER
        self.protectedSpanPreservationRate = protectedSpanPreservationRate
        self.dictionaryExactMatchRate = dictionaryExactMatchRate
        self.silentFalsePositiveRate = silentFalsePositiveRate
        self.silentFalseNegativeRate = silentFalseNegativeRate
    }
}

/// Pure scoring functions for WER, CER, protected-span preservation, dictionary exact-match,
/// and silent/too-short false-positive/false-negative rates.
public enum VoiceEvalMetrics {
    /// Normalizes text for WER tokenization: lowercase, strip edge punctuation on tokens, collapse whitespace.
    public static func normalizeWords(_ text: String) -> [String] {
        let folded = text
            .precomposedStringWithCanonicalMapping
            .lowercased()
        let rawTokens = folded.components(separatedBy: .whitespacesAndNewlines)
        return rawTokens.compactMap { token in
            let trimmed = token.trimmingCharacters(in: .punctuationCharacters)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    /// Normalizes text for CER scoring: lowercase, collapse runs of whitespace to single spaces, trim edges.
    public static func normalizeCharacters(_ text: String) -> [Character] {
        let folded = text
            .precomposedStringWithCanonicalMapping
            .lowercased()
        let collapsed = folded
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return Array(collapsed)
    }

    /// Computes Levenshtein substitution/deletion/insertion counts between `reference` and `hypothesis`.
    public static func editDistance<T: Equatable>(
        reference: [T],
        hypothesis: [T]
    ) -> EditDistanceCounts {
        let n = reference.count
        let m = hypothesis.count
        if n == 0 {
            return EditDistanceCounts(
                substitutions: 0,
                deletions: 0,
                insertions: m,
                referenceCount: 0
            )
        }
        if m == 0 {
            return EditDistanceCounts(
                substitutions: 0,
                deletions: n,
                insertions: 0,
                referenceCount: n
            )
        }

        // Dynamic programming table storing minimum edit cost and backpointer counts.
        var dp = Array(
            repeating: Array(repeating: (cost: 0, sub: 0, del: 0, ins: 0), count: m + 1),
            count: n + 1
        )
        for i in 1...n {
            dp[i][0] = (i, 0, i, 0)
        }
        for j in 1...m {
            dp[0][j] = (j, 0, 0, j)
        }

        for i in 1...n {
            for j in 1...m {
                if reference[i - 1] == hypothesis[j - 1] {
                    dp[i][j] = dp[i - 1][j - 1]
                } else {
                    let subPrev = dp[i - 1][j - 1]
                    let delPrev = dp[i - 1][j]
                    let insPrev = dp[i][j - 1]

                    let subCandidate = (subPrev.cost + 1, subPrev.sub + 1, subPrev.del, subPrev.ins)
                    let delCandidate = (delPrev.cost + 1, delPrev.sub, delPrev.del + 1, delPrev.ins)
                    let insCandidate = (insPrev.cost + 1, insPrev.sub, insPrev.del, insPrev.ins + 1)

                    var best = subCandidate
                    if delCandidate.0 < best.0 {
                        best = delCandidate
                    }
                    if insCandidate.0 < best.0 {
                        best = insCandidate
                    }
                    dp[i][j] = best
                }
            }
        }

        let final = dp[n][m]
        return EditDistanceCounts(
            substitutions: final.sub,
            deletions: final.del,
            insertions: final.ins,
            referenceCount: n
        )
    }

    public static func wordErrorRate(reference: String, hypothesis: String) -> Double {
        let counts = editDistance(
            reference: normalizeWords(reference),
            hypothesis: normalizeWords(hypothesis)
        )
        return roundFour(counts.errorRate)
    }

    public static func characterErrorRate(reference: String, hypothesis: String) -> Double {
        let counts = editDistance(
            reference: normalizeCharacters(reference),
            hypothesis: normalizeCharacters(hypothesis)
        )
        return roundFour(counts.errorRate)
    }

    /// Counts how many `expectedSpans` appear verbatim (case-sensitive) in `hypothesis`.
    public static func protectedSpanMatches(
        expectedSpans: [String],
        in hypothesis: String
    ) -> (preserved: Int, total: Int) {
        let nonEmpty = expectedSpans.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return (0, 0) }
        let preserved = nonEmpty.filter { hypothesis.contains($0) }.count
        return (preserved, nonEmpty.count)
    }

    /// Counts how many expected custom dictionary terms appear with exact casing/spelling in `hypothesis`.
    public static func dictionaryExactMatches(
        terms: [String],
        in hypothesis: String
    ) -> (matched: Int, total: Int) {
        let nonEmpty = terms.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return (0, 0) }
        let matched = nonEmpty.filter { containsExactWordOrToken($0, in: hypothesis) }.count
        return (matched, nonEmpty.count)
    }

    /// Scores a single corpus clip given the raw ASR transcript and post-corrected final transcript.
    public static func score(
        clip: VoiceEvalClip,
        rawHypothesis: String,
        finalHypothesis: String
    ) -> ClipScore {
        let rawWER = wordErrorRate(reference: clip.rawReference, hypothesis: rawHypothesis)
        let rawCER = characterErrorRate(reference: clip.rawReference, hypothesis: rawHypothesis)
        let postWER = wordErrorRate(reference: clip.referenceTranscript, hypothesis: finalHypothesis)
        let postCER = characterErrorRate(reference: clip.referenceTranscript, hypothesis: finalHypothesis)

        let spans = protectedSpanMatches(expectedSpans: clip.expectedProtectedSpans, in: finalHypothesis)
        let dict = dictionaryExactMatches(terms: clip.dictionaryTerms, in: finalHypothesis)

        let trimmedFinal = finalHypothesis.trimmingCharacters(in: .whitespacesAndNewlines)
        let silentFP = clip.isSilentOrTooShort && !trimmedFinal.isEmpty
        let silentFN = !clip.isSilentOrTooShort && trimmedFinal.isEmpty

        return ClipScore(
            clipID: clip.id,
            category: clip.category,
            noiseBand: clip.noiseBand,
            lengthBand: clip.lengthBand,
            locale: clip.locale,
            isSilentOrTooShort: clip.isSilentOrTooShort,
            rawWER: rawWER,
            rawCER: rawCER,
            postCorrectionWER: postWER,
            postCorrectionCER: postCER,
            protectedSpansExpected: spans.total,
            protectedSpansPreserved: spans.preserved,
            dictionaryTermsExpected: dict.total,
            dictionaryTermsMatched: dict.matched,
            silentFalsePositive: silentFP,
            silentFalseNegative: silentFN
        )
    }

    /// Aggregates per-clip scores into corpus-wide or slice-level quality metrics.
    public static func aggregate(_ scores: [ClipScore]) -> AggregateQualityMetrics {
        guard !scores.isEmpty else {
            return AggregateQualityMetrics(
                clipCount: 0,
                speechClipCount: 0,
                silentClipCount: 0,
                rawWER: 0.0,
                rawCER: 0.0,
                postCorrectionWER: 0.0,
                postCorrectionCER: 0.0,
                protectedSpanPreservationRate: 1.0,
                dictionaryExactMatchRate: 1.0,
                silentFalsePositiveRate: 0.0,
                silentFalseNegativeRate: 0.0
            )
        }

        let speech = scores.filter { !$0.isSilentOrTooShort }
        let silent = scores.filter(\.isSilentOrTooShort)

        let avgRawWER = mean(speech.map(\.rawWER))
        let avgRawCER = mean(speech.map(\.rawCER))
        let avgPostWER = mean(speech.map(\.postCorrectionWER))
        let avgPostCER = mean(speech.map(\.postCorrectionCER))

        let totalSpans = scores.reduce(0) { $0 + $1.protectedSpansExpected }
        let preservedSpans = scores.reduce(0) { $0 + $1.protectedSpansPreserved }
        let spanRate = totalSpans > 0 ? Double(preservedSpans) / Double(totalSpans) : 1.0

        let totalDict = scores.reduce(0) { $0 + $1.dictionaryTermsExpected }
        let matchedDict = scores.reduce(0) { $0 + $1.dictionaryTermsMatched }
        let dictRate = totalDict > 0 ? Double(matchedDict) / Double(totalDict) : 1.0

        let silentFPs = silent.filter(\.silentFalsePositive).count
        let silentFPRate = silent.isEmpty ? 0.0 : Double(silentFPs) / Double(silent.count)

        let silentFNs = speech.filter(\.silentFalseNegative).count
        let silentFNRate = speech.isEmpty ? 0.0 : Double(silentFNs) / Double(speech.count)

        return AggregateQualityMetrics(
            clipCount: scores.count,
            speechClipCount: speech.count,
            silentClipCount: silent.count,
            rawWER: roundFour(avgRawWER),
            rawCER: roundFour(avgRawCER),
            postCorrectionWER: roundFour(avgPostWER),
            postCorrectionCER: roundFour(avgPostCER),
            protectedSpanPreservationRate: roundFour(spanRate),
            dictionaryExactMatchRate: roundFour(dictRate),
            silentFalsePositiveRate: roundFour(silentFPRate),
            silentFalseNegativeRate: roundFour(silentFNRate)
        )
    }

    public static func aggregateByCategory(_ scores: [ClipScore]) -> [String: AggregateQualityMetrics] {
        let grouped = Dictionary(grouping: scores, by: { $0.category.rawValue })
        return grouped.mapValues { aggregate($0) }
    }

    public static func aggregateByNoiseBand(_ scores: [ClipScore]) -> [String: AggregateQualityMetrics] {
        let grouped = Dictionary(grouping: scores, by: { $0.noiseBand.rawValue })
        return grouped.mapValues { aggregate($0) }
    }

    private static func containsExactWordOrToken(_ term: String, in text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: term)
        let pattern = #"(?<!\w)"# + escaped + #"(?!\w)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return text.contains(term)
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func mean(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0.0 }
        return values.reduce(0.0, +) / Double(values.count)
    }

    public static func roundFour(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return (value * 10_000.0).rounded() / 10_000.0
    }
}
