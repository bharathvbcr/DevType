import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Resolves DevType macros and fill-ins in place inside an `NSAttributedString` (RTFD document)
/// while preserving surrounding text attributes and `NSTextAttachment` runs, and compiles the
/// result into `.rtfd`, `.rtf` (when attachment-free), `.html` (with inline base64 images), and
/// `.string` pasteboard payloads.
public enum RTFDRichTextCompiler {

    public struct CompiledOutput {
        public let attributedString: NSAttributedString
        public let rtfd: Data
        public let rtf: Data
        public let html: Data
        public let plainText: String
        public let cursorOffset: Int?
        public let trailingKeys: [String]
        public let hasInlineKey: Bool
        public let fillFields: [FillField]
        public let needsFillIn: Bool
        public let failure: MacroRenderFailure?

        public var richRepresentations: [(NSPasteboard.PasteboardType, Data)] {
            var reps: [(NSPasteboard.PasteboardType, Data)] = []
            if !rtfd.isEmpty {
                reps.append((.rtfd, rtfd))
            }
            if !rtf.isEmpty {
                reps.append((.rtf, rtf))
            }
            if !html.isEmpty {
                reps.append((.html, html))
            }
            return reps
        }

        public var pasteboardRepresentations: [(NSPasteboard.PasteboardType, Data)] {
            var reps = richRepresentations
            reps.append((.string, Data(plainText.utf8)))
            return reps
        }
    }

    private static let attachmentCharacter = String(UnicodeScalar(NSTextAttachment.character)!)

    /// Extracts a plain-text fallback from an `NSAttributedString`, stripping object replacement
    /// characters (`U+FFFC`) produced by `NSTextAttachment` runs.
    public static func plainTextFallback(from attributedString: NSAttributedString) -> String {
        let raw = attributedString.string
        guard raw.contains(attachmentCharacter) else { return raw }
        return raw.replacingOccurrences(of: attachmentCharacter, with: "")
    }

    /// Extracts all fill-in fields across text segments of `attributedString` with
    /// canonical deduplicated IDs matching `MacroParser.fillFieldPlan` and `compile(attributedString:...)`.
    public static func fillFields(in attributedString: NSAttributedString) -> [FillField] {
        var registry = CanonicalFillFieldRegistry()
        for segment in splitSegments(attributedString) {
            guard case .text(let chunk) = segment else { continue }
            let parsed = MacroParser.fillFields(in: MacroParser.parse(chunk.string))
            _ = registry.register(parsed)
        }
        return registry.fields
    }

    /// Expands macros and fill-ins in place across `attributedString`, preserving surrounding
    /// formatting attributes and `NSTextAttachment` runs.
    public static func compile(
        attributedString: NSAttributedString,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        environment: MacroEnvironment = .default,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:]
    ) -> CompiledOutput {
        let resolvedClipboard = context?.clipboardText ?? clipboardText ?? ""
        let resolvedNow = context?.now ?? now
        let resolvedCaptures = captures.isEmpty ? (context?.captures ?? environment.regexCaptures) : captures
        let resolvedEnvironment = context?.environment ?? environment

        // Every span renders inside one operation: the caller's (shared with its plain-text
        // expansion of the same snippet) or one made here, so volatile values are reserved once.
        let operationContext = context ?? MacroRenderContext(
            clipboardText: resolvedClipboard,
            now: resolvedNow,
            environment: resolvedEnvironment,
            captures: resolvedCaptures
        )

        let segments = splitSegments(attributedString)
        let segmentSpans: [(segment: Segment, spans: [TextSpan])] = segments.map { segment in
            switch segment {
            case .attachment:
                return (segment, [])
            case .text(let textSegment):
                return (segment, extractSpans(in: textSegment.string))
            }
        }

        // Precompute whether any TextExpander strftime date token follows each span so
        // `%@+1D%` acts as a stateful offset when followed by `%Y`/`%m`/`%d`... and keeps
        // standalone medium-date rendering otherwise.
        var hasFollowingTEDateToken: [[Bool]] = segmentSpans.map {
            Array(repeating: false, count: $0.spans.count)
        }
        var sawTrailingTEDateToken = false
        for segIdx in stride(from: segmentSpans.count - 1, through: 0, by: -1) {
            guard case .text(let textSegment) = segmentSpans[segIdx].segment else { continue }
            let ns = textSegment.string as NSString
            let spans = segmentSpans[segIdx].spans
            for spanIdx in stride(from: spans.count - 1, through: 0, by: -1) {
                hasFollowingTEDateToken[segIdx][spanIdx] = sawTrailingTEDateToken
                guard case .macro(let range) = spans[spanIdx] else { continue }
                let rawMacro = ns.substring(with: range)
                if DateFormatLibrary.textExpanderDatePattern(for: rawMacro) != nil {
                    sawTrailingTEDateToken = true
                }
            }
        }

        let output = NSMutableAttributedString()
        var plainUTF16Offset = 0
        var fieldRegistry = CanonicalFillFieldRegistry()
        var needsFillIn = false
        var cursorOffset: Int?
        var trailingKeys: [String] = []
        var hasInlineKey = false
        var hasAttachments = false
        var firstFailure: MacroRenderFailure?
        var effectiveDate = resolvedNow

        for (segIdx, entry) in segmentSpans.enumerated() {
            switch entry.segment {
            case .attachment(let attachmentRun):
                hasAttachments = true
                if !trailingKeys.isEmpty {
                    hasInlineKey = true
                    trailingKeys = []
                }
                output.append(attachmentRun)

            case .text(let textSegment):
                for (spanIdx, span) in entry.spans.enumerated() {
                    switch span {
                    case .literal(let range):
                        let literalSub = textSegment.attributedSubstring(from: range)
                        if !trailingKeys.isEmpty, literalSub.length > 0 {
                            hasInlineKey = true
                            trailingKeys = []
                        }
                        if caseShape == .asWritten {
                            output.append(literalSub)
                            plainUTF16Offset += literalSub.length
                        } else {
                            let transformed = applyCaseShape(
                                to: literalSub,
                                caseShape: caseShape,
                                lookup: lookup,
                                clipboardText: resolvedClipboard,
                                now: resolvedNow,
                                templateEngine: templateEngine,
                                environment: resolvedEnvironment,
                                captures: resolvedCaptures
                            )
                            output.append(transformed)
                            plainUTF16Offset += transformed.length
                        }

                    case .macro(let range):
                        let rawMacro = (textSegment.string as NSString).substring(with: range)
                        let attrs = safeTextAttributes(at: range.location, in: textSegment)

                        if rawMacro.hasPrefix("%@"), rawMacro.hasSuffix("%"), rawMacro.count >= 3,
                           hasFollowingTEDateToken[segIdx][spanIdx],
                           let offset = DateOffset.parse(String(rawMacro.dropFirst(2).dropLast())) {
                            effectiveDate = offset.apply(
                                to: effectiveDate,
                                calendar: DateFormatLibrary.arithmeticCalendar(
                                    locale: resolvedEnvironment.locale,
                                    timeZone: resolvedEnvironment.timeZone
                                )
                            )
                            continue
                        }

                        if let pattern = DateFormatLibrary.textExpanderDatePattern(for: rawMacro) {
                            let formatted = DateFormatLibrary.formatter(
                                pattern: pattern,
                                locale: resolvedEnvironment.locale,
                                timeZone: resolvedEnvironment.timeZone
                            ).string(from: effectiveDate)
                            if !trailingKeys.isEmpty, !formatted.isEmpty {
                                hasInlineKey = true
                                trailingKeys = []
                            }
                            if !formatted.isEmpty {
                                output.append(NSAttributedString(string: formatted, attributes: attrs))
                                plainUTF16Offset += (formatted as NSString).length
                            }
                            continue
                        }

                        // Probe field count for this span so fill-in IDs stay globally aligned
                        // with `MacroRenderer.expand(content: plainTextFallback)`.
                        let spanContext = operationContext.derivedForAnotherSource()
                        let probe = MacroRenderer.expand(
                            content: rawMacro,
                            fillValues: [:],
                            lookup: lookup,
                            clipboardText: resolvedClipboard,
                            now: resolvedNow,
                            templateEngine: templateEngine,
                            environment: resolvedEnvironment,
                            context: spanContext,
                            caseShape: caseShape,
                            captures: resolvedCaptures
                        )
                        var shiftedValues: [Int: String] = [:]
                        if !probe.fillFields.isEmpty {
                            let localToCanonicalID = fieldRegistry.register(probe.fillFields)
                            for localField in probe.fillFields {
                                if let canonicalID = localToCanonicalID[localField.id],
                                   let value = fillValues[canonicalID] {
                                    shiftedValues[localField.id] = value
                                }
                            }
                        }

                        let expanded: MacroExpansionResult
                        if shiftedValues.isEmpty {
                            expanded = probe
                        } else {
                            expanded = MacroRenderer.expand(
                                content: rawMacro,
                                fillValues: shiftedValues,
                                lookup: lookup,
                                clipboardText: resolvedClipboard,
                                now: resolvedNow,
                                templateEngine: templateEngine,
                                environment: resolvedEnvironment,
                                context: spanContext,
                                caseShape: caseShape,
                                captures: resolvedCaptures
                            )
                        }

                        // `MacroRenderer` reports that the template has fill-ins. This output refuses
                        // delivery only while one of them has no submitted value.
                        if expanded.needsFillIn,
                           shiftedValues.count < probe.fillFields.count {
                            needsFillIn = true
                        }
                        if let failure = expanded.failure, firstFailure == nil {
                            firstFailure = failure
                        }
                        if expanded.hasInlineKey {
                            hasInlineKey = true
                        }
                        if !trailingKeys.isEmpty, !expanded.text.isEmpty {
                            hasInlineKey = true
                            trailingKeys = []
                        }
                        if let localCursor = expanded.cursorOffset, cursorOffset == nil {
                            cursorOffset = plainUTF16Offset + localCursor
                        }
                        if !expanded.text.isEmpty {
                            output.append(NSAttributedString(string: expanded.text, attributes: attrs))
                            plainUTF16Offset += (expanded.text as NSString).length
                        }
                        if !expanded.trailingKeys.isEmpty {
                            trailingKeys.append(contentsOf: expanded.trailingKeys)
                        }
                    }
                }
            }
        }

        let resolvedAttributed = NSAttributedString(attributedString: output)
        let plainText = plainTextFallback(from: resolvedAttributed)
        let fullRange = NSRange(location: 0, length: resolvedAttributed.length)
        let rtfdData = (try? resolvedAttributed.data(
            from: fullRange,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        )) ?? Data()
        let rtfData: Data
        if hasAttachments {
            rtfData = Data()
        } else {
            rtfData = (try? resolvedAttributed.data(
                from: fullRange,
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
            )) ?? Data()
        }
        let htmlData = buildSelfContainedHTML(from: resolvedAttributed)

        return CompiledOutput(
            attributedString: resolvedAttributed,
            rtfd: rtfdData,
            rtf: rtfData,
            html: htmlData,
            plainText: plainText,
            cursorOffset: cursorOffset,
            trailingKeys: trailingKeys,
            hasInlineKey: hasInlineKey,
            fillFields: fieldRegistry.fields,
            needsFillIn: needsFillIn,
            failure: firstFailure
        )
    }

    // MARK: - Segmentation

    private enum Segment {
        case text(NSAttributedString)
        case attachment(NSAttributedString)
    }

    private static func splitSegments(_ attributed: NSAttributedString) -> [Segment] {
        let totalLength = attributed.length
        guard totalLength > 0 else { return [] }

        var segments: [Segment] = []
        let nsString = attributed.string as NSString
        var textStart = 0

        var index = 0
        while index < totalLength {
            var effectiveRange = NSRange(location: 0, length: 0)
            let attachment = attributed.attribute(.attachment, at: index, effectiveRange: &effectiveRange)
            let codeUnit = nsString.character(at: index)
            if attachment != nil || codeUnit == NSTextAttachment.character {
                if index > textStart {
                    let textRange = NSRange(location: textStart, length: index - textStart)
                    segments.append(.text(attributed.attributedSubstring(from: textRange)))
                }
                let attachRange = NSRange(location: index, length: 1)
                segments.append(.attachment(attributed.attributedSubstring(from: attachRange)))
                index += 1
                textStart = index
            } else {
                index += 1
            }
        }

        if textStart < totalLength {
            let textRange = NSRange(location: textStart, length: totalLength - textStart)
            segments.append(.text(attributed.attributedSubstring(from: textRange)))
        }
        return segments
    }

    // MARK: - Top-level macro span scanner

    private enum TextSpan {
        case literal(NSRange)
        case macro(NSRange)
    }

    /// Scans `text` into alternating literal and top-level macro UTF-16 ranges so literal text
    /// retains exact per-run attributes while macros (including block macros like `%fillpart%...%fillpartend%`,
    /// `%fillcond%...%fillcondend%`, `%case%...%caseend%`, and `{{...}}`) are expanded in place.
    private static func extractSpans(in text: String) -> [TextSpan] {
        let ns = text as NSString
        let length = ns.length
        guard length > 0 else { return [] }

        let units = Array(text.utf16)
        let percent: UInt16 = 37 // '%'
        let openBrace: UInt16 = 123 // '{'
        let closeBrace: UInt16 = 125 // '}'
        let pipe: UInt16 = 124 // '|'

        var spans: [TextSpan] = []
        var literalStart = 0
        var index = 0

        func flushLiteral(upTo end: Int) {
            if end > literalStart {
                spans.append(.literal(NSRange(location: literalStart, length: end - literalStart)))
            }
        }

        while index < length {
            if units[index] == percent {
                // `%|` cursor marker (no closing `%`)
                if index + 1 < length, units[index + 1] == pipe {
                    flushLiteral(upTo: index)
                    spans.append(.macro(NSRange(location: index, length: 2)))
                    index += 2
                    literalStart = index
                    continue
                }
                // `%clipboard` (standalone without trailing `%`, or `%clipboard%`)
                if matchesASCIIPrefix(units, at: index, prefix: "%clipboard") {
                    let end = index + 10
                    let fullEnd = (end < length && units[end] == percent) ? end + 1 : end
                    flushLiteral(upTo: index)
                    spans.append(.macro(NSRange(location: index, length: fullEnd - index)))
                    index = fullEnd
                    literalStart = index
                    continue
                }
                // Block macros: `%fillpart:...%...%fillpartend%`, `%fillcond:...%...%fillcondend%`, `%case:...%...%caseend%`
                if let blockEnd = findBlockMacroEnd(in: units, startingAt: index) {
                    flushLiteral(upTo: index)
                    spans.append(.macro(NSRange(location: index, length: blockEnd - index)))
                    index = blockEnd
                    literalStart = index
                    continue
                }
                // Inline `%...%` delimited macro
                if let closeIndex = findNextPercent(in: units, from: index + 1) {
                    let candidateLen = closeIndex - index + 1
                    let candidate = ns.substring(with: NSRange(location: index, length: candidateLen))
                    if isRecognizedDelimitedPercentMacro(candidate) {
                        flushLiteral(upTo: index)
                        spans.append(.macro(NSRange(location: index, length: candidateLen)))
                        index = closeIndex + 1
                        literalStart = index
                        continue
                    }
                }
                // Bare TextExpander strftime date/time token (`%Y`, `%m`, `%1d`, `%B`, `%I`, ...)
                if let tokenLen = matchTextExpanderDateTokenUTF16(in: units, ns: ns, at: index) {
                    flushLiteral(upTo: index)
                    spans.append(.macro(NSRange(location: index, length: tokenLen)))
                    index += tokenLen
                    literalStart = index
                    continue
                }
                index += 1
            } else if units[index] == openBrace, index + 1 < length, units[index + 1] == openBrace {
                // Mustache `{{...}}` macro
                if let closeIndex = findClosingDoubleBrace(in: units, from: index + 2) {
                    flushLiteral(upTo: index)
                    spans.append(.macro(NSRange(location: index, length: closeIndex - index)))
                    index = closeIndex
                    literalStart = index
                    continue
                }
                index += 1
            } else {
                index += 1
            }
        }

        flushLiteral(upTo: length)
        return spans
    }

    private static func matchesASCIIPrefix(_ units: [UInt16], at index: Int, prefix: String) -> Bool {
        let prefixUnits = Array(prefix.utf16)
        guard index + prefixUnits.count <= units.count else { return false }
        for offset in 0..<prefixUnits.count where units[index + offset] != prefixUnits[offset] {
            return false
        }
        return true
    }

    private static func findNextPercent(in units: [UInt16], from start: Int) -> Int? {
        let percent: UInt16 = 37
        let newline: UInt16 = 10
        var i = start
        while i < units.count {
            if units[i] == percent { return i }
            if units[i] == newline { return nil }
            i += 1
        }
        return nil
    }

    private static func findClosingDoubleBrace(in units: [UInt16], from start: Int) -> Int? {
        let closeBrace: UInt16 = 125
        var i = start
        while i + 1 < units.count {
            if units[i] == closeBrace, units[i + 1] == closeBrace {
                return i + 2
            }
            i += 1
        }
        return nil
    }

    private static func findBlockMacroEnd(in units: [UInt16], startingAt index: Int) -> Int? {
        let pairs: [(open: String, close: String)] = [
            ("%fillpart:", "%fillpartend%"),
            ("%fillcond:", "%fillcondend%"),
            ("%case:", "%caseend%")
        ]
        for pair in pairs {
            guard matchesASCIIPrefix(units, at: index, prefix: pair.open) else { continue }
            guard let headerEnd = findNextPercent(in: units, from: index + pair.open.utf16.count) else {
                return nil
            }
            let closeUnits = Array(pair.close.utf16)
            var depth = 1
            var cursor = headerEnd + 1
            while cursor < units.count {
                if matchesASCIIPrefix(units, at: cursor, prefix: pair.open),
                   let nestedHeaderEnd = findNextPercent(in: units, from: cursor + pair.open.utf16.count) {
                    depth += 1
                    cursor = nestedHeaderEnd + 1
                    continue
                }
                if matchesASCIIPrefix(units, at: cursor, prefix: pair.close) {
                    depth -= 1
                    cursor += closeUnits.count
                    if depth == 0 {
                        return cursor
                    }
                    continue
                }
                cursor += 1
            }
            return nil
        }
        return nil
    }

    private static let delimitedPercentMacroPrefixes = [
        "%filltext:", "%fillarea:", "%fillpopup:", "%filldate:", "%filltop%",
        "%date:", "%date%", "%time:", "%time%",
        "%snippet:", "%key:", "%clipboard%",
        "%uuid", "%random", "%counter",
        "%shell:", "%script:"
    ]

    private static func isRecognizedDelimitedPercentMacro(_ raw: String) -> Bool {
        if raw.hasPrefix("%@"), raw.hasSuffix("%"), raw.count >= 3 {
            return DateOffset.parse(String(raw.dropFirst(2).dropLast())) != nil
        }
        let lower = raw.lowercased()
        return delimitedPercentMacroPrefixes.contains { lower.hasPrefix($0) }
    }

    static func isRecognizedPercentMacro(_ raw: String) -> Bool {
        if isRecognizedDelimitedPercentMacro(raw) {
            return true
        }
        if DateFormatLibrary.textExpanderDatePattern(for: raw) != nil {
            return true
        }
        // Fallback: if MacroParser parses it into anything other than a single literal token,
        // treat it as a macro so newly added TextExpander directives work automatically.
        let tokens = MacroParser.parse(raw)
        guard tokens.count == 1 else { return true }
        if case .text(let literalText) = tokens[0] {
            return literalText != raw
        }
        return true
    }

    private static func matchTextExpanderDateTokenUTF16(
        in units: [UInt16],
        ns: NSString,
        at index: Int
    ) -> Int? {
        guard index + 1 < units.count, units[index] == 37 else { return nil }
        let unit1 = units[index + 1]

        // 3-character TextExpander tokens (`%1m`, `%1d`, `%1H`, `%1I`).
        if unit1 == 49, index + 2 < units.count { // '1'
            let candidate = ns.substring(with: NSRange(location: index, length: 3))
            if DateFormatLibrary.textExpanderDatePattern(for: candidate) != nil {
                if candidate == "%1d",
                   isInHexEscapeOrURLContextUTF16(in: units, tokenStart: index, tokenEnd: index + 3) {
                    return nil
                }
                return 3
            }
        }

        // 2-character strftime tokens.
        let candidate = ns.substring(with: NSRange(location: index, length: 2))
        guard DateFormatLibrary.textExpanderDatePattern(for: candidate) != nil else {
            return nil
        }
        if MacroParser.isASCIIHexCodeUnit(unit1),
           index + 2 < units.count,
           MacroParser.isASCIIHexCodeUnit(units[index + 2]) {
            return nil
        }
        return 2
    }

    private static func isInHexEscapeOrURLContextUTF16(
        in units: [UInt16],
        tokenStart: Int,
        tokenEnd: Int
    ) -> Bool {
        if tokenStart >= 3,
           units[tokenStart - 3] == 37,
           MacroParser.isASCIIHexCodeUnit(units[tokenStart - 2]),
           MacroParser.isASCIIHexCodeUnit(units[tokenStart - 1]) {
            return true
        }
        if tokenEnd + 2 < units.count,
           units[tokenEnd] == 37,
           MacroParser.isASCIIHexCodeUnit(units[tokenEnd + 1]),
           MacroParser.isASCIIHexCodeUnit(units[tokenEnd + 2]) {
            return true
        }
        var cursor = tokenStart
        var steps = 0
        var slashRun = 0
        while cursor > 0, steps < 64 {
            cursor -= 1
            steps += 1
            let u = units[cursor]
            if u == 32 || u == 9 || u == 10 || u == 13 { // space, tab, LF, CR
                return false
            }
            if u == 47 { // '/'
                slashRun += 1
            } else if u == 58, slashRun >= 2 { // ':'
                return true
            } else {
                slashRun = 0
            }
        }
        return false
    }

    // MARK: - Attribute & FillField Helpers

    private static func safeTextAttributes(
        at location: Int,
        in attributed: NSAttributedString
    ) -> [NSAttributedString.Key: Any] {
        guard attributed.length > 0 else { return [:] }
        let clamped = min(max(location, 0), attributed.length - 1)
        var attrs = attributed.attributes(at: clamped, effectiveRange: nil)
        attrs.removeValue(forKey: .attachment)
        return attrs
    }

    private static func applyCaseShape(
        to attributed: NSAttributedString,
        caseShape: TriggerCaseShape,
        lookup: @escaping (String) -> String?,
        clipboardText: String,
        now: Date,
        templateEngine: DynamicTemplateEngine,
        environment: MacroEnvironment,
        captures: [String: String]
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let fullRange = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
            let sub = (attributed.string as NSString).substring(with: range)
            let expanded = MacroRenderer.expand(
                content: sub,
                fillValues: [:],
                lookup: lookup,
                clipboardText: clipboardText,
                now: now,
                templateEngine: templateEngine,
                environment: environment,
                caseShape: caseShape,
                captures: captures
            )
            var cleanAttrs = attrs
            cleanAttrs.removeValue(forKey: .attachment)
            result.append(NSAttributedString(string: expanded.text, attributes: cleanAttrs))
        }
        return result
    }

    private struct CanonicalFillFieldRegistry {
        private(set) var fields: [FillField] = []
        private var canonicalIDByKey: [MacroParser.FillFieldKey: Int] = [:]

        mutating func register(_ parsedFields: [FillField]) -> [Int: Int] {
            var localToCanonicalID: [Int: Int] = [:]
            for localField in parsedFields {
                let trimmedName = localField.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let canonicalID: Int
                let isExisting: Bool
                if !trimmedName.isEmpty {
                    let key = MacroParser.FillFieldKey(
                        kind: MacroParser.FillFieldKindClass(localField.kind),
                        name: trimmedName
                    )
                    if let existingID = canonicalIDByKey[key] {
                        canonicalID = existingID
                        isExisting = true
                    } else {
                        canonicalID = fields.count
                        canonicalIDByKey[key] = canonicalID
                        isExisting = false
                    }
                } else {
                    canonicalID = fields.count
                    isExisting = false
                }

                localToCanonicalID[localField.id] = canonicalID
                let remappedPaths = Self.remapVisibilityPaths(
                    localField.visibilityPaths,
                    using: localToCanonicalID
                )

                if isExisting {
                    let existing = fields[canonicalID]
                    let mergedPaths = Self.mergeVisibilityPaths(
                        existing.visibilityPaths,
                        with: remappedPaths
                    )
                    let mergedRemember = existing.rememberLastValue || localField.rememberLastValue
                    if mergedPaths != existing.visibilityPaths || mergedRemember != existing.rememberLastValue {
                        fields[canonicalID] = FillField(
                            id: existing.id,
                            name: existing.name,
                            kind: existing.kind,
                            defaultValue: existing.defaultValue,
                            rawDefaultValue: existing.rawDefaultValue,
                            visibilityPaths: mergedPaths,
                            rememberLastValue: mergedRemember
                        )
                    }
                } else {
                    fields.append(FillField(
                        id: canonicalID,
                        name: localField.name,
                        kind: localField.kind,
                        defaultValue: localField.defaultValue,
                        rawDefaultValue: localField.rawDefaultValue,
                        visibilityPaths: remappedPaths,
                        rememberLastValue: localField.rememberLastValue
                    ))
                }
            }
            return localToCanonicalID
        }

        private static func remapVisibilityPaths(
            _ paths: [[FillFieldCondition]],
            using localToCanonicalID: [Int: Int]
        ) -> [[FillFieldCondition]] {
            paths.map { path in
                path.map { condition -> FillFieldCondition in
                    switch condition {
                    case .partEnabled(let fieldID):
                        return .partEnabled(fieldID: localToCanonicalID[fieldID] ?? fieldID)
                    case .branchSelected(let fieldID, let branch):
                        return .branchSelected(fieldID: localToCanonicalID[fieldID] ?? fieldID, branch: branch)
                    }
                }
            }
        }

        private static func mergeVisibilityPaths(
            _ existingPaths: [[FillFieldCondition]],
            with incomingPaths: [[FillFieldCondition]]
        ) -> [[FillFieldCondition]] {
            if existingPaths.isEmpty || incomingPaths.isEmpty {
                return []
            }
            var merged = existingPaths
            for path in incomingPaths where !merged.contains(path) {
                merged.append(path)
            }
            return merged
        }
    }

    // MARK: - Self-Contained HTML Generation

    private struct HTMLAttachmentPlaceholder {
        let token: String
        let imgTag: String
    }

    private static func buildSelfContainedHTML(from attributed: NSAttributedString) -> Data {
        let working = NSMutableAttributedString(attributedString: attributed)
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var placeholders: [HTMLAttachmentPlaceholder] = []

        var attachmentRanges: [(range: NSRange, attachment: NSTextAttachment)] = []
        working.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: working.length),
            options: []
        ) { value, range, _ in
            if let attachment = value as? NSTextAttachment {
                attachmentRanges.append((range: range, attachment: attachment))
            }
        }

        // Replace attachments from back to front with unique tokens before invoking AppKit HTML export.
        for (idx, item) in attachmentRanges.enumerated().reversed() {
            let token = "DEVTYPERTFDATTACHMENT\(nonce)IDX\(idx)END"
            let imgTag = inlineImageTag(for: item.attachment)
            working.replaceCharacters(in: item.range, with: token)
            placeholders.append(HTMLAttachmentPlaceholder(token: token, imgTag: imgTag))
        }

        let fullRange = NSRange(location: 0, length: working.length)
        guard let rawHTMLData = try? working.data(
            from: fullRange,
            documentAttributes: [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue
            ]
        ) else {
            return Data()
        }
        guard !placeholders.isEmpty, var htmlString = String(data: rawHTMLData, encoding: .utf8) else {
            return rawHTMLData
        }
        for placeholder in placeholders {
            htmlString = htmlString.replacingOccurrences(of: placeholder.token, with: placeholder.imgTag)
        }
        return Data(htmlString.utf8)
    }

    private static func inlineImageTag(for attachment: NSTextAttachment) -> String {
        guard let encoded = validatedInlineImage(for: attachment) else {
            return ""
        }
        let base64 = encoded.data.base64EncodedString()
        var sizeAttrs = ""
        if let size = encoded.displaySize, size.width > 0, size.height > 0 {
            sizeAttrs = " width=\"\(Int(size.width.rounded()))\" height=\"\(Int(size.height.rounded()))\""
        }
        return "<img src=\"data:\(encoded.mimeType);base64,\(base64)\" alt=\"\"\(sizeAttrs) style=\"max-width:100%;height:auto;\" />"
    }

    private static let webImageMIMETypes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]

    private static func validatedInlineImage(
        for attachment: NSTextAttachment
    ) -> (data: Data, mimeType: String, displaySize: CGSize?)? {
        if let wrapper = attachment.fileWrapper,
           wrapper.isRegularFile,
           let rawData = wrapper.regularFileContents,
           !rawData.isEmpty,
           RichTextDocumentStore.validateAttachmentImageData(rawData) {
            let mime = mimeType(forFilename: wrapper.preferredFilename ?? wrapper.filename, data: rawData)
            let displaySize = attachment.bounds.size.width > 0 && attachment.bounds.size.height > 0
                ? attachment.bounds.size
                : nil
            if webImageMIMETypes.contains(mime) {
                return (rawData, mime, displaySize)
            }
            // Web hosts cannot show TIFF or HEIC, so only the HTML copy is converted.
            if let pngData = NSBitmapImageRep(data: rawData)?.representation(using: .png, properties: [:]),
               RichTextDocumentStore.validateAttachmentImageData(pngData) {
                return (pngData, "image/png", displaySize)
            }
            return (rawData, mime, displaySize)
        }
        if let image = attachment.image,
           let tiff = image.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiff),
           let pngData = bitmap.representation(using: .png, properties: [:]),
           RichTextDocumentStore.validateAttachmentImageData(pngData) {
            let displaySize = image.size.width > 0 && image.size.height > 0 ? image.size : nil
            return (pngData, "image/png", displaySize)
        }
        return nil
    }

    private static func mimeType(forFilename filename: String?, data: Data) -> String {
        if let ext = filename.map({ URL(fileURLWithPath: $0).pathExtension.lowercased() }),
           !ext.isEmpty,
           let type = UTType(filenameExtension: ext),
           let mime = type.preferredMIMEType {
            return mime
        }
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let uti = CGImageSourceGetType(source) as String?,
           let type = UTType(uti),
           let mime = type.preferredMIMEType {
            return mime
        }
        return "image/png"
    }
}
