import Foundation

/// Ordered text chunk produced by `SpeechTextChunker` with exact UTF-16 coordinates
/// into the original utterance string for `.willSpeak` progress reporting.
public struct SpeechTextChunk: Equatable, Sendable {
    public let text: String
    public let utf16Location: Int
    public let utf16Length: Int

    public init(text: String, utf16Location: Int, utf16Length: Int) {
        self.text = text
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
    }
}

/// Deterministic, volatile-only sentence and clause chunker for streaming local neural TTS.
///
/// Splits admitted utterances into ordered chunks so:
/// - The first chunk is short for low time to first audio.
/// - Multi-sentence utterances stream sentence by sentence with exact UTF-16 progress ranges.
/// - Every chunk stays well below `LocalEndpointSecurity.maximumSynthesisResponseBytes` (16 MiB)
///   even for utterances up to `SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes` (32 KiB).
public enum SpeechTextChunker {
    public static let defaultFirstChunkMaxCharacters = 160
    public static let defaultMaxChunkCharacters = 360
    public static let defaultMaxChunkUTF8Bytes = 1_024

    private static let asciiSentenceTerminators: Set<Character> = [".", "!", "?"]
    private static let immediateSentenceTerminators: Set<Character> = ["。", "！", "？", "…"]
    private static let sentenceTerminators = asciiSentenceTerminators.union(immediateSentenceTerminators)
    private static let closingWrappers: Set<Character> = ["\"", "'", ")", "]", "}", "”", "’", "»", "›", "」", "』", "】", "）"]
    private static let clauseDelimiters: Set<Character> = [";", ":", ",", "—", "–", "、", "；", "：", "，"]

    /// Splits `text` into ordered non-empty chunks with exact UTF-16 `(utf16Location, utf16Length)`
    /// ranges referencing `text`. Returns an empty array for empty or whitespace-only input.
    public static func chunk(
        _ text: String,
        firstChunkMaxCharacters: Int = defaultFirstChunkMaxCharacters,
        maxChunkCharacters: Int = defaultMaxChunkCharacters,
        maxChunkUTF8Bytes: Int = defaultMaxChunkUTF8Bytes
    ) -> [SpeechTextChunk] {
        guard !text.isEmpty else { return [] }

        let effectiveFirstMaxChars = max(1, firstChunkMaxCharacters)
        let effectiveMaxChars = max(1, maxChunkCharacters)
        let effectiveMaxBytes = max(4, maxChunkUTF8Bytes)

        var ranges: [Range<String.Index>] = []
        var hasSpeakableRange = false
        for segmentRange in splitIntoSentenceRanges(in: text) {
            guard let trimmedRange = trimmedNonWhitespaceRange(in: text, within: segmentRange) else {
                continue
            }
            ranges += splitOversizedRange(
                trimmedRange,
                in: text,
                firstChunkMaxCharacters: hasSpeakableRange ? effectiveMaxChars : effectiveFirstMaxChars,
                subsequentMaxCharacters: effectiveMaxChars,
                maxUTF8Bytes: effectiveMaxBytes
            ).compactMap { trimmedNonWhitespaceRange(in: text, within: $0) }
            hasSpeakableRange = hasSpeakableRange || isSpeakable(trimmedRange, in: text)
        }

        // Text with nothing to pronounce at all still goes to the server unchanged.
        if hasSpeakableRange {
            ranges = foldingUnspeakableRanges(
                ranges,
                in: text,
                firstChunkMaxCharacters: effectiveFirstMaxChars,
                maxChunkCharacters: effectiveMaxChars,
                maxUTF8Bytes: effectiveMaxBytes
            )
        }

        return ranges.map { range in
            let (utf16Location, utf16Length) = utf16Range(of: range, in: text)
            return SpeechTextChunk(
                text: String(text[range]),
                utf16Location: utf16Location,
                utf16Length: utf16Length
            )
        }
    }

    // MARK: - Unspeakable Ranges

    private static func isSpeakable(_ range: Range<String.Index>, in text: String) -> Bool {
        text[range].contains { $0.isLetter || $0.isNumber }
    }

    /// Joins ranges without a letter or number (`---`, a lone emoji) to a neighbour, or drops one
    /// that does not fit. A server may answer such a request with an error or empty audio, and one
    /// failed chunk ends the whole utterance.
    private static func foldingUnspeakableRanges(
        _ ranges: [Range<String.Index>],
        in text: String,
        firstChunkMaxCharacters: Int,
        maxChunkCharacters: Int,
        maxUTF8Bytes: Int
    ) -> [Range<String.Index>] {
        var folded: [Range<String.Index>] = []
        var leadingStart: String.Index?

        for range in ranges {
            let speakable = isSpeakable(range, in: text)
            let start: String.Index
            if speakable {
                // Only the first speakable range can follow unspeakable ones that have no neighbour yet.
                start = leadingStart ?? range.lowerBound
                leadingStart = nil
            } else if let previous = folded.last {
                start = previous.lowerBound
            } else {
                leadingStart = leadingStart ?? range.lowerBound
                continue
            }

            let joined = start..<range.upperBound
            let targetIndex = speakable ? folded.count : folded.count - 1
            let fits = fitsWithinLimits(
                joined,
                in: text,
                maxCharacters: targetIndex == 0 ? firstChunkMaxCharacters : maxChunkCharacters,
                maxUTF8Bytes: maxUTF8Bytes
            )
            if speakable {
                folded.append(fits ? joined : range)
            } else if fits {
                folded[targetIndex] = joined
            }
        }
        return folded
    }

    // MARK: - Sentence Splitting

    private static func splitIntoSentenceRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var segmentStart = text.startIndex
        var index = text.startIndex

        while index < text.endIndex {
            let char = text[index]

            if char.isNewline {
                if segmentStart < index {
                    ranges.append(segmentStart..<index)
                }
                index = text.index(after: index)
                while index < text.endIndex && text[index].isNewline {
                    index = text.index(after: index)
                }
                segmentStart = index
                continue
            }

            if sentenceTerminators.contains(char) {
                // Consume the whole run of terminators ("?!", "！？", "……") and the closing quotes or
                // brackets around it, so no chunk is left with punctuation alone.
                var isImmediateBoundary = false
                var end = index
                while end < text.endIndex,
                      sentenceTerminators.contains(text[end]) || closingWrappers.contains(text[end]) {
                    isImmediateBoundary = isImmediateBoundary || immediateSentenceTerminators.contains(text[end])
                    end = text.index(after: end)
                }
                // ASCII terminators end a sentence only before whitespace, a newline, or the end of
                // the text, so decimals ("3.14"), versions ("v1.2.3"), and domains ("example.com")
                // stay intact.
                if isImmediateBoundary || end == text.endIndex || text[end].isWhitespace || text[end].isNewline {
                    ranges.append(segmentStart..<end)
                    segmentStart = end
                }
                index = end
                continue
            }

            index = text.index(after: index)
        }

        if segmentStart < text.endIndex {
            ranges.append(segmentStart..<text.endIndex)
        }

        return ranges
    }

    // MARK: - Oversized Sentence / Clause Splitting

    private static func splitOversizedRange(
        _ range: Range<String.Index>,
        in text: String,
        firstChunkMaxCharacters: Int,
        subsequentMaxCharacters: Int,
        maxUTF8Bytes: Int
    ) -> [Range<String.Index>] {
        var chunks: [Range<String.Index>] = []
        var cursor = range.lowerBound

        while cursor < range.upperBound {
            while cursor < range.upperBound && (text[cursor].isWhitespace || text[cursor].isNewline) {
                cursor = text.index(after: cursor)
            }
            guard cursor < range.upperBound else { break }

            let charLimit = chunks.isEmpty ? firstChunkMaxCharacters : subsequentMaxCharacters
            let remaining = cursor..<range.upperBound
            if fitsWithinLimits(remaining, in: text, maxCharacters: charLimit, maxUTF8Bytes: maxUTF8Bytes) {
                chunks.append(remaining)
                break
            }

            let hardLimitEnd = furthestFittingIndex(
                from: cursor,
                upperBound: range.upperBound,
                in: text,
                maxCharacters: charLimit,
                maxUTF8Bytes: maxUTF8Bytes
            )

            let splitIndex = preferredSplitIndex(
                from: cursor,
                hardLimitEnd: hardLimitEnd,
                in: text
            )

            chunks.append(cursor..<splitIndex)
            cursor = splitIndex
        }

        return chunks
    }

    private static func fitsWithinLimits(
        _ range: Range<String.Index>,
        in text: String,
        maxCharacters: Int,
        maxUTF8Bytes: Int
    ) -> Bool {
        let slice = text[range]
        if slice.utf8.count > maxUTF8Bytes {
            return false
        }
        var charCount = 0
        for _ in slice {
            charCount += 1
            if charCount > maxCharacters {
                return false
            }
        }
        return true
    }

    private static func furthestFittingIndex(
        from start: String.Index,
        upperBound: String.Index,
        in text: String,
        maxCharacters: Int,
        maxUTF8Bytes: Int
    ) -> String.Index {
        var index = start
        var chars = 0
        var utf8Bytes = 0

        while index < upperBound {
            let next = text.index(after: index)
            let charBytes = text[index..<next].utf8.count
            if chars > 0 && (chars + 1 > maxCharacters || utf8Bytes + charBytes > maxUTF8Bytes) {
                break
            }
            chars += 1
            utf8Bytes += charBytes
            index = next
        }

        // Always advance by at least one grapheme cluster to guarantee termination.
        if index == start && start < upperBound {
            return text.index(after: start)
        }
        return index
    }

    private static func preferredSplitIndex(
        from start: String.Index,
        hardLimitEnd: String.Index,
        in text: String
    ) -> String.Index {
        var lastClauseEnd: String.Index?
        var lastWhitespaceStart: String.Index?

        var index = start
        while index < hardLimitEnd {
            let char = text[index]
            let next = text.index(after: index)
            if clauseDelimiters.contains(char) {
                if next == hardLimitEnd || text[next].isWhitespace || text[next].isNewline || !char.isASCII {
                    lastClauseEnd = next
                }
            } else if char.isWhitespace || char.isNewline {
                lastWhitespaceStart = index
            }
            index = next
        }

        if let clauseEnd = lastClauseEnd, clauseEnd > start {
            return clauseEnd
        }
        if let whitespaceStart = lastWhitespaceStart, whitespaceStart > start {
            return whitespaceStart
        }
        return hardLimitEnd
    }

    // MARK: - Trimming & UTF-16 Coordinates

    private static func trimmedNonWhitespaceRange(
        in text: String,
        within range: Range<String.Index>
    ) -> Range<String.Index>? {
        var lower = range.lowerBound
        var upper = range.upperBound

        while lower < upper && (text[lower].isWhitespace || text[lower].isNewline) {
            lower = text.index(after: lower)
        }
        while upper > lower {
            let prev = text.index(before: upper)
            if text[prev].isWhitespace || text[prev].isNewline {
                upper = prev
            } else {
                break
            }
        }

        guard lower < upper else { return nil }
        return lower..<upper
    }

    private static func utf16Range(
        of range: Range<String.Index>,
        in text: String
    ) -> (location: Int, length: Int) {
        let utf16 = text.utf16
        let startUTF16 = range.lowerBound.samePosition(in: utf16) ?? utf16.startIndex
        let endUTF16 = range.upperBound.samePosition(in: utf16) ?? utf16.endIndex
        let location = utf16.distance(from: utf16.startIndex, to: startUTF16)
        let length = utf16.distance(from: startUTF16, to: endUTF16)
        return (location, length)
    }
}
