import AppKit
import Foundation

/// Finds and replaces literal or regular-expression matches across plain text and
/// `NSAttributedString` (`.rtfd`) documents while preserving surrounding text attributes
/// and never spanning across or deleting `NSTextAttachment.character` (`U+FFFC`) runs.
public enum RTFDBulkReplacer {
    /// Search and replacement parameters shared by plain-text, Markdown, and `.rtfd` rewrites.
    public struct Query: Equatable, Sendable {
        public let find: String
        public let replace: String
        public let caseSensitive: Bool
        public let useRegex: Bool

        public init(
            find: String,
            replace: String,
            caseSensitive: Bool = false,
            useRegex: Bool = false
        ) {
            self.find = find
            self.replace = replace
            self.caseSensitive = caseSensitive
            self.useRegex = useRegex
        }
    }

    public enum ReplaceError: Error, Equatable, LocalizedError {
        case invalidRegex(String)

        public var errorDescription: String? {
            switch self {
            case .invalidRegex(let detail):
                return detail
            }
        }
    }

    public struct PlainTextResult: Equatable, Sendable {
        public let text: String
        public let matchCount: Int
        public let changed: Bool
        public let firstChangeBeforeRange: NSRange?
        public let firstChangeAfterRange: NSRange?

        public init(
            text: String,
            matchCount: Int,
            changed: Bool,
            firstChangeBeforeRange: NSRange? = nil,
            firstChangeAfterRange: NSRange? = nil
        ) {
            self.text = text
            self.matchCount = matchCount
            self.changed = changed
            self.firstChangeBeforeRange = firstChangeBeforeRange
            self.firstChangeAfterRange = firstChangeAfterRange
        }
    }

    public struct AttributedResult {
        public let attributedString: NSAttributedString
        public let matchCount: Int
        public let changed: Bool
        public let plainTextFallback: String
        public let firstChangeBeforeRange: NSRange?
        public let firstChangeAfterRange: NSRange?

        public init(
            attributedString: NSAttributedString,
            matchCount: Int,
            changed: Bool,
            plainTextFallback: String,
            firstChangeBeforeRange: NSRange? = nil,
            firstChangeAfterRange: NSRange? = nil
        ) {
            self.attributedString = attributedString
            self.matchCount = matchCount
            self.changed = changed
            self.plainTextFallback = plainTextFallback
            self.firstChangeBeforeRange = firstChangeBeforeRange
            self.firstChangeAfterRange = firstChangeAfterRange
        }
    }

    private struct ResolvedMatch {
        let range: NSRange
        let replacement: String
        let differsFromOriginal: Bool
    }

    /// Validates `query` (compiling its regular expression when `query.useRegex` is `true`).
    public static func validate(query: Query) throws {
        guard !query.find.isEmpty else { return }
        if query.useRegex {
            _ = try compileRegex(for: query)
        }
    }

    /// Finds and replaces all matches in a plain-text or Markdown string.
    public static func replace(in text: String, query: Query) throws -> PlainTextResult {
        guard !query.find.isEmpty else {
            return PlainTextResult(text: text, matchCount: 0, changed: false)
        }
        let regex = query.useRegex ? try compileRegex(for: query) : nil
        guard !text.isEmpty else {
            return PlainTextResult(text: text, matchCount: 0, changed: false)
        }

        let matches = collectMatches(
            in: text,
            documentOffset: 0,
            query: query,
            compiledRegex: regex
        )
        guard !matches.isEmpty else {
            return PlainTextResult(text: text, matchCount: 0, changed: false)
        }

        let mutable = NSMutableString(string: text)
        var anyDiffers = false
        for match in matches.reversed() {
            if match.differsFromOriginal {
                anyDiffers = true
            }
            mutable.replaceCharacters(in: match.range, with: match.replacement)
        }
        let updated = mutable as String
        let didChange = anyDiffers && updated != text
        let firstChangeBeforeRange: NSRange?
        let firstChangeAfterRange: NSRange?
        if didChange, let firstChanged = matches.first(where: \.differsFromOriginal) {
            firstChangeBeforeRange = firstChanged.range
            firstChangeAfterRange = NSRange(
                location: firstChanged.range.location,
                length: (firstChanged.replacement as NSString).length
            )
        } else {
            firstChangeBeforeRange = nil
            firstChangeAfterRange = nil
        }
        return PlainTextResult(
            text: updated,
            matchCount: matches.count,
            changed: didChange,
            firstChangeBeforeRange: firstChangeBeforeRange,
            firstChangeAfterRange: firstChangeAfterRange
        )
    }

    /// Finds and replaces all matches in an `NSAttributedString`, skipping every
    /// `NSTextAttachment.character` (`U+FFFC`) and `.attachment` run so inline images
    /// are never matched across, deleted, or corrupted.
    ///
    /// Replacements are applied in reverse range order using
    /// `NSMutableAttributedString.replaceCharacters(in:with:)` so each replacement inherits
    /// the attributes of the matched run and preserves surrounding formatting and attachments.
    public static func replace(
        in attributedString: NSAttributedString,
        query: Query
    ) throws -> AttributedResult {
        guard !query.find.isEmpty else {
            let copy = NSAttributedString(attributedString: attributedString)
            return AttributedResult(
                attributedString: copy,
                matchCount: 0,
                changed: false,
                plainTextFallback: RTFDRichTextCompiler.plainTextFallback(from: copy)
            )
        }
        let regex = query.useRegex ? try compileRegex(for: query) : nil
        guard attributedString.length > 0 else {
            let copy = NSAttributedString(attributedString: attributedString)
            return AttributedResult(
                attributedString: copy,
                matchCount: 0,
                changed: false,
                plainTextFallback: RTFDRichTextCompiler.plainTextFallback(from: copy)
            )
        }

        let nsString = attributedString.string as NSString
        let textSegments = attachmentFreeTextRanges(in: attributedString)

        var matches: [ResolvedMatch] = []
        for segmentRange in textSegments {
            let segmentString = nsString.substring(with: segmentRange)
            let segmentMatches = collectMatches(
                in: segmentString,
                documentOffset: segmentRange.location,
                query: query,
                compiledRegex: regex
            )
            matches.append(contentsOf: segmentMatches)
        }

        guard !matches.isEmpty else {
            let copy = NSAttributedString(attributedString: attributedString)
            return AttributedResult(
                attributedString: copy,
                matchCount: 0,
                changed: false,
                plainTextFallback: RTFDRichTextCompiler.plainTextFallback(from: copy)
            )
        }

        let mutable = NSMutableAttributedString(attributedString: attributedString)
        var anyDiffers = false
        for match in matches.reversed() {
            if match.differsFromOriginal {
                anyDiffers = true
            }
            if match.range.length > 0 {
                mutable.replaceCharacters(in: match.range, with: match.replacement)
            } else if !match.replacement.isEmpty {
                let attrs = safeInsertionAttributes(at: match.range.location, in: mutable)
                mutable.insert(NSAttributedString(string: match.replacement, attributes: attrs), at: match.range.location)
            }
        }

        let updated = NSAttributedString(attributedString: mutable)
        let fallback = RTFDRichTextCompiler.plainTextFallback(from: updated)
        let firstChangeBeforeRange: NSRange?
        let firstChangeAfterRange: NSRange?
        if anyDiffers, let firstChanged = matches.first(where: \.differsFromOriginal) {
            let strippedPrefixCount = countAttachmentCharacters(before: firstChanged.range.location, in: nsString)
            let fallbackLocation = max(0, firstChanged.range.location - strippedPrefixCount)
            firstChangeBeforeRange = NSRange(location: fallbackLocation, length: firstChanged.range.length)
            let strippedReplacement = firstChanged.replacement.replacingOccurrences(of: "\u{FFFC}", with: "")
            firstChangeAfterRange = NSRange(
                location: fallbackLocation,
                length: (strippedReplacement as NSString).length
            )
        } else {
            firstChangeBeforeRange = nil
            firstChangeAfterRange = nil
        }
        return AttributedResult(
            attributedString: updated,
            matchCount: matches.count,
            changed: anyDiffers,
            plainTextFallback: fallback,
            firstChangeBeforeRange: firstChangeBeforeRange,
            firstChangeAfterRange: firstChangeAfterRange
        )
    }

    // MARK: - Helpers

    private static func compileRegex(for query: Query) throws -> NSRegularExpression {
        let options: NSRegularExpression.Options = query.caseSensitive ? [] : [.caseInsensitive]
        do {
            return try NSRegularExpression(pattern: query.find, options: options)
        } catch {
            throw ReplaceError.invalidRegex(error.localizedDescription)
        }
    }

    /// Partitions `attributed` into contiguous UTF-16 ranges that contain no `.attachment`
    /// attribute and no `NSTextAttachment.character` (`U+FFFC`) code unit.
    private static func attachmentFreeTextRanges(in attributed: NSAttributedString) -> [NSRange] {
        let totalLength = attributed.length
        guard totalLength > 0 else { return [] }

        let nsString = attributed.string as NSString
        var segments: [NSRange] = []
        var segmentStart = 0
        var index = 0

        while index < totalLength {
            let attachment = attributed.attribute(.attachment, at: index, effectiveRange: nil)
            let codeUnit = nsString.character(at: index)
            if attachment != nil || codeUnit == NSTextAttachment.character {
                if index > segmentStart {
                    segments.append(NSRange(location: segmentStart, length: index - segmentStart))
                }
                index += 1
                segmentStart = index
            } else {
                index += 1
            }
        }

        if segmentStart < totalLength {
            segments.append(NSRange(location: segmentStart, length: totalLength - segmentStart))
        }
        return segments
    }

    private static func collectMatches(
        in segment: String,
        documentOffset: Int,
        query: Query,
        compiledRegex: NSRegularExpression?
    ) -> [ResolvedMatch] {
        let nsSegment = segment as NSString
        let segmentLength = nsSegment.length
        guard segmentLength > 0 else { return [] }

        if let regex = compiledRegex {
            let fullRange = NSRange(location: 0, length: segmentLength)
            let checkingResults = regex.matches(in: segment, options: [], range: fullRange)
            var resolved: [ResolvedMatch] = []
            resolved.reserveCapacity(checkingResults.count)
            for result in checkingResults {
                let localRange = result.range
                guard localRange.location != NSNotFound else { continue }
                let replacement = regex.replacementString(
                    for: result,
                    in: segment,
                    offset: 0,
                    template: query.replace
                )
                let original = nsSegment.substring(with: localRange)
                resolved.append(ResolvedMatch(
                    range: NSRange(location: documentOffset + localRange.location, length: localRange.length),
                    replacement: replacement,
                    differsFromOriginal: replacement != original
                ))
            }
            return resolved
        }

        let compareOptions: NSString.CompareOptions = query.caseSensitive ? [] : [.caseInsensitive]
        var resolved: [ResolvedMatch] = []
        var searchLocation = 0
        while searchLocation < segmentLength {
            let searchRange = NSRange(location: searchLocation, length: segmentLength - searchLocation)
            let found = nsSegment.range(of: query.find, options: compareOptions, range: searchRange)
            guard found.location != NSNotFound, found.length > 0 else { break }
            let original = nsSegment.substring(with: found)
            resolved.append(ResolvedMatch(
                range: NSRange(location: documentOffset + found.location, length: found.length),
                replacement: query.replace,
                differsFromOriginal: query.replace != original
            ))
            searchLocation = found.location + found.length
        }
        return resolved
    }

    private static func countAttachmentCharacters(before utf16Location: Int, in string: NSString) -> Int {
        let limit = min(max(utf16Location, 0), string.length)
        var count = 0
        for index in 0..<limit where string.character(at: index) == NSTextAttachment.character {
            count += 1
        }
        return count
    }

    private static func safeInsertionAttributes(
        at location: Int,
        in attributed: NSAttributedString
    ) -> [NSAttributedString.Key: Any] {
        guard attributed.length > 0 else { return [:] }
        let sampleIndex: Int
        if location < attributed.length {
            sampleIndex = location
        } else {
            sampleIndex = attributed.length - 1
        }
        var attrs = attributed.attributes(at: sampleIndex, effectiveRange: nil)
        attrs.removeValue(forKey: .attachment)
        return attrs
    }
}
