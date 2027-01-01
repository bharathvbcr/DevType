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

    /// Extracts all fill-in fields across `attributedString` using `MacroParser.parseLocated` and
    /// `MacroParser.fillFields(in:)`, producing canonical deduplicated IDs identical to plain-text
    /// `MacroParser.fillFieldPlan` across all blocks and inline attachments.
    public static func fillFields(
        in attributedString: NSAttributedString,
        lookup: ((String) -> String?)? = nil,
        richLookup: ((String) -> NSAttributedString?)? = nil
    ) -> [FillField] {
        let resolved: NSAttributedString
        if lookup != nil || richLookup != nil {
            resolved = resolveNestedAttributed(
                attributedString,
                lookup: lookup ?? { _ in nil },
                richLookup: richLookup
            )
        } else {
            resolved = attributedString
        }
        let tokens = MacroParser.parseLocated(resolved.string).map(\.token)
        return MacroParser.fillFields(in: tokens)
    }

    /// Resolves `%snippet:...%` and `{{snippet:...}}` references inside `attributedString` into
    /// styled `NSAttributedString` fragments under `MacroParser.NestedSnippetBudget`, recursion
    /// depth limit (10), and `RichTextDocumentStore.maximumAttachmentCount`.
    public static func resolveNestedAttributed(
        _ attributedString: NSAttributedString,
        lookup: (String) -> String? = { _ in nil },
        richLookup: ((String) -> NSAttributedString?)? = nil,
        depth: Int = 0,
        budget: MacroParser.NestedSnippetBudget = MacroParser.NestedSnippetBudget(),
        maxAttachments: Int = RichTextDocumentStore.maximumAttachmentCount
    ) -> NSAttributedString {
        let initialAttachments = countAttachments(in: attributedString)
        var remainingAttachments = max(0, maxAttachments - initialAttachments)
        return resolveNestedAttributed(
            attributedString,
            lookup: lookup,
            richLookup: richLookup,
            depth: depth,
            budget: budget,
            remainingAttachments: &remainingAttachments
        )
    }

    private static func resolveNestedAttributed(
        _ attributedString: NSAttributedString,
        lookup: (String) -> String?,
        richLookup: ((String) -> NSAttributedString?)?,
        depth: Int,
        budget: MacroParser.NestedSnippetBudget,
        remainingAttachments: inout Int
    ) -> NSAttributedString {
        guard depth < 10, budget.canResolveMore else { return attributedString }

        var current = attributedString

        // Pass 1: TextExpander `%snippet:...%` tokens via shared located token stream.
        if current.string.contains("%snippet:") {
            let locatedTokens = MacroParser.parseLocated(current.string)
            let rebuilt = NSMutableAttributedString()
            var copyStart: Int?
            var copyEnd = 0
            var didSubstitute = false

            func flushCopiedRange() {
                if let start = copyStart, copyEnd > start {
                    rebuilt.append(current.attributedSubstring(from: NSRange(location: start, length: copyEnd - start)))
                }
                copyStart = nil
            }

            for located in locatedTokens {
                if case .snippet(let abbrev) = located.token {
                    flushCopiedRange()
                    let enclosingAttrs = safeTextAttributes(at: located.range.location, in: current)
                    if let expanded = resolveSingleNestedFragment(
                        trigger: abbrev,
                        enclosingAttrs: enclosingAttrs,
                        lookup: lookup,
                        richLookup: richLookup,
                        depth: depth,
                        budget: budget,
                        remainingAttachments: &remainingAttachments
                    ) {
                        rebuilt.append(expanded)
                        didSubstitute = true
                    } else {
                        rebuilt.append(current.attributedSubstring(from: located.range))
                    }
                } else {
                    if copyStart == nil {
                        copyStart = located.range.location
                    }
                    copyEnd = located.range.location + located.range.length
                }
            }
            flushCopiedRange()
            if didSubstitute {
                current = rebuilt
            }
        }

        // Pass 2: Mustache `{{snippet:...}}` references under the same shared budget.
        if current.string.contains("{{snippet:"),
           budget.canResolveMore,
           let regex = MacroRenderer.mustacheSnippetRegex {
            let ns = current.string as NSString
            let matches = regex.matches(in: current.string, options: [], range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                let rebuilt = NSMutableAttributedString()
                var cursor = 0
                var didSubstitute = false
                for match in matches {
                    guard match.numberOfRanges >= 2 else { continue }
                    if match.range.location > cursor {
                        rebuilt.append(current.attributedSubstring(
                            from: NSRange(location: cursor, length: match.range.location - cursor)
                        ))
                    }
                    let trigger = ns.substring(with: match.range(at: 1))
                    let enclosingAttrs = safeTextAttributes(at: match.range.location, in: current)
                    if let expanded = resolveSingleNestedFragment(
                        trigger: trigger,
                        enclosingAttrs: enclosingAttrs,
                        lookup: lookup,
                        richLookup: richLookup,
                        depth: depth,
                        budget: budget,
                        remainingAttachments: &remainingAttachments
                    ) {
                        rebuilt.append(expanded)
                        didSubstitute = true
                    } else {
                        rebuilt.append(current.attributedSubstring(from: match.range))
                    }
                    cursor = match.range.location + match.range.length
                }
                if cursor < current.length {
                    rebuilt.append(current.attributedSubstring(
                        from: NSRange(location: cursor, length: current.length - cursor)
                    ))
                }
                if didSubstitute {
                    current = rebuilt
                }
            }
        }

        return current
    }

    private static func resolveSingleNestedFragment(
        trigger: String,
        enclosingAttrs: [NSAttributedString.Key: Any],
        lookup: (String) -> String?,
        richLookup: ((String) -> NSAttributedString?)?,
        depth: Int,
        budget: MacroParser.NestedSnippetBudget,
        remainingAttachments: inout Int
    ) -> NSAttributedString? {
        guard budget.canResolveMore else { return nil }

        if let richFragment = richLookup?(trigger) {
            let ownAttachments = countAttachments(in: richFragment)
            guard ownAttachments <= remainingAttachments else { return nil }
            remainingAttachments -= ownAttachments
            let expanded = resolveNestedAttributed(
                richFragment,
                lookup: lookup,
                richLookup: richLookup,
                depth: depth + 1,
                budget: budget,
                remainingAttachments: &remainingAttachments
            )
            budget.recordResolution(producedUTF16Count: expanded.length)
            return expanded
        }

        if let plainFragment = lookup(trigger) {
            let wrapped = NSAttributedString(string: plainFragment, attributes: enclosingAttrs)
            let expanded = resolveNestedAttributed(
                wrapped,
                lookup: lookup,
                richLookup: richLookup,
                depth: depth + 1,
                budget: budget,
                remainingAttachments: &remainingAttachments
            )
            budget.recordResolution(producedUTF16Count: expanded.length)
            return expanded
        }

        return nil
    }

    private static func countAttachments(in attributed: NSAttributedString) -> Int {
        guard attributed.length > 0 else { return 0 }
        var count = 0
        attributed.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: attributed.length),
            options: []
        ) { value, _, _ in
            if value is NSTextAttachment {
                count += 1
            }
        }
        return count
    }

    /// Expands macros and fill-ins in place across `attributedString`, preserving surrounding
    /// formatting attributes and `NSTextAttachment` runs.
    public static func compile(
        attributedString: NSAttributedString,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        richLookup: ((String) -> NSAttributedString?)? = nil,
        clipboardText: String? = nil,
        selectedText: String = "",
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        environment: MacroEnvironment = .default,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:]
    ) -> CompiledOutput {
        guard attributedString.length <= MacroDocument.maximumUTF16 else {
            return failureOutput(.sizeLimit)
        }

        let resolvedClipboard = context?.clipboardText ?? clipboardText ?? ""
        let resolvedSelectedText = context?.selectedText ?? selectedText
        let resolvedNow = context?.now ?? now
        let resolvedCaptures = captures.isEmpty ? (context?.captures ?? environment.regexCaptures) : captures
        let resolvedEnvironment = context?.environment ?? environment

        // Every token renders inside one operation: the caller's (shared with its plain-text
        // expansion of the same snippet) or one made here, so volatile values are reserved once.
        let operationContext = context ?? MacroRenderContext(
            clipboardText: resolvedClipboard,
            selectedText: resolvedSelectedText,
            now: resolvedNow,
            environment: resolvedEnvironment,
            captures: resolvedCaptures
        )
        let activeEnvironment = operationContext.environment

        let resolvedSource = resolveNestedAttributed(
            attributedString,
            lookup: lookup,
            richLookup: richLookup
        )
        guard resolvedSource.length <= MacroDocument.maximumUTF16 else {
            return failureOutput(.sizeLimit)
        }

        let locatedTokens = MacroParser.parseLocated(resolvedSource.string)
        guard locatedTokens.count <= MacroDocument.maximumOperations else {
            return failureOutput(.workLimit)
        }

        let rawTokens = locatedTokens.map(\.token)
        let fieldPlan = MacroParser.fillFieldPlan(in: rawTokens)
        let evaluatedFields = MacroRenderer.evaluateFillFields(
            fieldPlan.fields,
            context: operationContext,
            templateEngine: templateEngine
        )
        let evaluatedDefaults = MacroRenderer.evaluatedDefaultValues(evaluatedFields)

        let needsFillIn: Bool
        if evaluatedFields.isEmpty {
            needsFillIn = false
        } else if fillValues.isEmpty {
            needsFillIn = true
        } else {
            var defaultsByID: [Int: String] = [:]
            defaultsByID.reserveCapacity(evaluatedFields.count)
            for field in evaluatedFields {
                defaultsByID[field.id] = MacroParser.canonicalDefaultValue(for: field)
            }
            needsFillIn = evaluatedFields.contains { field in
                field.isVisible(for: fillValues, defaults: defaultsByID) && fillValues[field.id] == nil
            }
        }

        if needsFillIn {
            return CompiledOutput(
                attributedString: NSAttributedString(),
                rtfd: Data(),
                rtf: Data(),
                html: Data(),
                plainText: "",
                cursorOffset: nil,
                trailingKeys: [],
                hasInlineKey: false,
                fillFields: evaluatedFields,
                needsFillIn: true,
                failure: nil
            )
        }

        var builder = AttributedMacroBuilder()
        var blockStack = MacroParser.BlockStack()
        var caseStack: [(transforms: [TextCaseTransform], start: Int)] = []
        var sawKey = false
        var hasInlineKey = false
        var trailingKeys: [String] = []
        var volatileOccurrence = 0
        var effectiveDate = resolvedNow

        for (tokenIndex, located) in locatedTokens.enumerated() {
            guard builder.failure == nil else { break }
            let token = located.token

            if blockStack.handle(
                token: token,
                tokenIndex: tokenIndex,
                fieldPlan: fieldPlan,
                fillValues: fillValues,
                currentOffset: builder.length
            ) {
                continue
            }
            guard blockStack.isEmitting else {
                continue
            }

            if sawKey, MacroParser.placesContentAfterKey(token) {
                hasInlineKey = true
                trailingKeys = []
            }

            switch token {
            case .text:
                let literalSlice = resolvedSource.attributedSubstring(from: located.range)
                builder.append(literalSlice, literal: false)

            case .fillText, .fillArea, .fillDate:
                guard let canonicalID = fieldPlan.tokenFieldIDs[tokenIndex] else { break }
                let value = fillValues[canonicalID]
                    ?? evaluatedDefaults[canonicalID]
                    ?? MacroParser.canonicalDefaultValue(for: fieldPlan.fields[canonicalID])
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(value, attributes: attrs, literal: true)

            case .fillPopup:
                guard let canonicalID = fieldPlan.tokenFieldIDs[tokenIndex] else { break }
                let value = fillValues[canonicalID]
                    ?? MacroParser.canonicalDefaultValue(for: fieldPlan.fields[canonicalID])
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(value, attributes: attrs, literal: true)

            case .snippet(let abbrev):
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append("%snippet:\(abbrev)%", attributes: attrs, literal: true)

            case .clipboard:
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(resolvedClipboard, attributes: attrs, literal: true)

            case .selection:
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(resolvedSelectedText, attributes: attrs, literal: true)

            case .key(let keyName):
                sawKey = true
                if !hasInlineKey {
                    trailingKeys.append(keyName)
                    if trailingKeys.count > MacroDocument.maximumOperations {
                        builder.failure = .workLimit
                    }
                }

            case .cursor:
                builder.cursor()

            case .date(let format):
                let formatted = DateFormatLibrary.format(
                    format,
                    now: resolvedNow,
                    locale: activeEnvironment.locale,
                    timeZone: activeEnvironment.timeZone
                )
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(formatted, attributes: attrs, literal: true)

            case .textExpanderDateToken(_, let pattern):
                let formatted = DateFormatLibrary.formatter(
                    pattern: pattern,
                    locale: activeEnvironment.locale,
                    timeZone: activeEnvironment.timeZone
                ).string(from: effectiveDate)
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(formatted, attributes: attrs, literal: true)

            case .dateOffset(let spec):
                if let offset = DateOffset.parse(spec) {
                    effectiveDate = offset.apply(
                        to: effectiveDate,
                        calendar: DateFormatLibrary.arithmeticCalendar(
                            locale: activeEnvironment.locale,
                            timeZone: activeEnvironment.timeZone
                        )
                    )
                }

            case .uuid(let spec):
                let value = activeEnvironment.uuidValue(spec: spec, syntax: "te", occurrence: volatileOccurrence)
                volatileOccurrence += 1
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(value, attributes: attrs, literal: true)

            case .random(let spec):
                let value = activeEnvironment.randomValue(spec: spec, syntax: "te", occurrence: volatileOccurrence)
                volatileOccurrence += 1
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(value, attributes: attrs, literal: true)

            case .counter(let name, let step):
                let value = activeEnvironment.counterValue(name: name, step: step)
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(value, attributes: attrs, literal: true)

            case .caseStart(let transform):
                caseStack.append((transforms: [transform], start: builder.length))

            case .caseChainStart(let transforms):
                caseStack.append((transforms: transforms, start: builder.length))

            case .caseEnd:
                if let open = caseStack.popLast() {
                    builder.addCase(open.transforms, from: open.start)
                }

            case .shell(let command):
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                guard let resolver = activeEnvironment.scriptResolver else {
                    if activeEnvironment.rendersScriptPlaceholders {
                        builder.append("%shell:\(command)%", attributes: attrs, literal: true)
                    } else {
                        builder.failure = .scriptExecutionFailed
                    }
                    break
                }
                switch resolver(.shell, command) {
                case .success(let outputText):
                    builder.append(outputText, attributes: attrs, literal: true)
                case .failure:
                    builder.failure = .scriptExecutionFailed
                }

            case .script(let command):
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                guard let resolver = activeEnvironment.scriptResolver else {
                    if activeEnvironment.rendersScriptPlaceholders {
                        builder.append("%script:\(command)%", attributes: attrs, literal: true)
                    } else {
                        builder.failure = .scriptExecutionFailed
                    }
                    break
                }
                switch resolver(.script, command) {
                case .success(let outputText):
                    builder.append(outputText, attributes: attrs, literal: true)
                case .failure:
                    builder.failure = .scriptExecutionFailed
                }

            case .url(let spec):
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(activeEnvironment.contextSnapshot.urlValue(spec: spec), attributes: attrs, literal: true)

            case .app:
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(activeEnvironment.contextSnapshot.appName ?? "", attributes: attrs, literal: true)

            case .appID:
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(activeEnvironment.contextSnapshot.appBundleID ?? "", attributes: attrs, literal: true)

            case .window:
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(activeEnvironment.contextSnapshot.windowTitle ?? "", attributes: attrs, literal: true)

            case .user:
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(activeEnvironment.contextSnapshot.userFullName ?? "", attributes: attrs, literal: true)

            case .username:
                let attrs = safeTextAttributes(at: located.range.location, in: resolvedSource)
                builder.append(activeEnvironment.contextSnapshot.userShortName ?? "", attributes: attrs, literal: true)

            case .fillPartStart, .fillPartEnd, .fillCondStart, .fillBranch, .fillCondEnd:
                break
            }
        }

        // Preserve unbalanced `%case:` convention: transform the remaining body.
        while let open = caseStack.popLast() {
            builder.addCase(open.transforms, from: open.start)
        }
        blockStack.closeAll()

        if builder.failure == nil {
            builder.evaluate(
                templateEngine: templateEngine,
                currentDate: resolvedNow,
                clipboardText: resolvedClipboard,
                selectedText: resolvedSelectedText,
                environment: activeEnvironment
            )
        }
        if builder.failure == nil, caseShape != .asWritten {
            builder.propagateCase(caseShape, locale: activeEnvironment.locale)
        }

        if let failure = builder.failure {
            return CompiledOutput(
                attributedString: NSAttributedString(),
                rtfd: Data(),
                rtf: Data(),
                html: Data(),
                plainText: "",
                cursorOffset: nil,
                trailingKeys: [],
                hasInlineKey: false,
                fillFields: evaluatedFields,
                needsFillIn: false,
                failure: failure
            )
        }

        let resolvedAttributed = NSAttributedString(attributedString: builder.storage)
        let plainText = plainTextFallback(from: resolvedAttributed)
        let cursorOffset = builder.plainCursorOffset()
        let fullRange = NSRange(location: 0, length: resolvedAttributed.length)
        let hasAttachments = countAttachments(in: resolvedAttributed) > 0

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
            fillFields: evaluatedFields,
            needsFillIn: false,
            failure: nil
        )
    }

    private static func failureOutput(_ failure: MacroRenderFailure) -> CompiledOutput {
        CompiledOutput(
            attributedString: NSAttributedString(),
            rtfd: Data(),
            rtf: Data(),
            html: Data(),
            plainText: "",
            cursorOffset: nil,
            trailingKeys: [],
            hasInlineKey: false,
            fillFields: [],
            needsFillIn: false,
            failure: failure
        )
    }

    static func isRecognizedPercentMacro(_ raw: String) -> Bool {
        let tokens = MacroParser.parse(raw)
        guard tokens.count == 1 else { return !tokens.isEmpty }
        if case .text(let literalText) = tokens[0] {
            return literalText != raw
        }
        return true
    }

    // MARK: - Attributed Macro Document Builder

    private struct AttributedMacroBuilder {
        enum OperationKind {
            case tag
            case transform([TextCaseTransform])
        }

        struct Operation {
            var range: NSRange
            let kind: OperationKind
            var occurrence: Int = 0
        }

        let storage = NSMutableAttributedString()
        var literals: [NSRange] = []
        var cursors: [Int] = []
        var operations: [Operation] = []
        var failure: MacroRenderFailure?

        var length: Int { storage.length }

        mutating func append(_ attributed: NSAttributedString, literal: Bool = false) {
            guard failure == nil else { return }
            let count = attributed.length
            guard count <= MacroDocument.maximumUTF16 - length else {
                failure = .sizeLimit
                return
            }
            let span = NSRange(location: length, length: count)
            if literal, count > 0 {
                literals.append(span)
            }
            storage.append(attributed)
        }

        mutating func append(
            _ string: String,
            attributes: [NSAttributedString.Key: Any],
            literal: Bool = false
        ) {
            guard failure == nil else { return }
            let count = string.utf16.prefix(MacroDocument.maximumUTF16 + 1).count
            guard count <= MacroDocument.maximumUTF16 - length else {
                failure = .sizeLimit
                return
            }
            guard count > 0 else { return }
            let span = NSRange(location: length, length: count)
            if literal {
                literals.append(span)
            }
            storage.append(NSAttributedString(string: string, attributes: attributes))
        }

        mutating func cursor() {
            cursors.append(length)
        }

        mutating func addCase(_ transforms: [TextCaseTransform], from start: Int) {
            guard failure == nil else { return }
            guard !transforms.isEmpty, start >= 0, start <= length else {
                failure = .invalidStructure
                return
            }
            guard transforms.count <= MacroDocument.maximumOperations else {
                failure = .workLimit
                return
            }
            operations.append(Operation(
                range: NSRange(location: start, length: length - start),
                kind: .transform(transforms)
            ))
            if operations.count > MacroDocument.maximumOperations {
                failure = .workLimit
            }
        }

        private func isSource(_ range: NSRange) -> Bool {
            !literals.contains { NSIntersectionRange($0, range).length > 0 }
        }

        private mutating func compileMustacheTags() {
            guard storage.string.contains("{{") else { return }
            var units = Array(storage.string.utf16)
            for literal in literals {
                let upper = min(literal.location + literal.length, units.count)
                if literal.location < upper {
                    for idx in literal.location..<upper {
                        units[idx] = 32
                    }
                }
            }

            var stack: [(start: Int, occurrence: Int)] = []
            var ordinal = 0
            var index = 0
            while index + 1 < units.count {
                if units[index] == 123, units[index + 1] == 123 {
                    stack.append((index, ordinal))
                    ordinal += 1
                    if stack.count + operations.count > MacroDocument.maximumOperations {
                        failure = .workLimit
                        return
                    }
                    index += 2
                } else if units[index] == 125, units[index + 1] == 125 {
                    if let start = stack.popLast() {
                        operations.append(Operation(
                            range: NSRange(location: start.start, length: index + 2 - start.start),
                            kind: .tag,
                            occurrence: start.occurrence
                        ))
                        if operations.count > MacroDocument.maximumOperations {
                            failure = .workLimit
                            return
                        }
                    }
                    index += 2
                } else {
                    index += 1
                }
            }
        }

        mutating func evaluate(
            templateEngine: DynamicTemplateEngine,
            currentDate: Date,
            clipboardText: String,
            selectedText: String,
            environment: MacroEnvironment
        ) {
            if failure == nil {
                compileMustacheTags()
            }
            guard failure == nil, !operations.isEmpty else { return }

            let captureNames = environment.regexCaptures.isEmpty ? Set<String>() : Set(environment.regexCaptures.keys)
            var work = 0

            while failure == nil, !operations.isEmpty {
                guard length <= MacroDocument.maximumWork - work else {
                    failure = .workLimit
                    break
                }
                work += length

                guard let index = operations.indices.min(by: { left, right in
                    let a = operations[left]
                    let b = operations[right]
                    if a.range.length != b.range.length { return a.range.length < b.range.length }
                    if a.range.location != b.range.location { return a.range.location > b.range.location }
                    if case .tag = a.kind, case .transform = b.kind { return true }
                    return false
                }) else { break }

                let operation = operations.remove(at: index)
                switch operation.kind {
                case .transform(let transforms):
                    let extraSteps = max(0, transforms.count - 1)
                    if extraSteps > 0 {
                        let extraWork = extraSteps * operation.range.length
                        guard extraWork <= MacroDocument.maximumWork - work else {
                            failure = .workLimit
                            break
                        }
                        work += extraWork
                    }
                    let slice = storage.attributedSubstring(from: operation.range)
                    let interiorCursors = cursorsInRange(operation.range)
                    let transformed = RTFDRichTextCompiler.applyCaseTransforms(
                        transforms,
                        to: slice,
                        locale: environment.locale,
                        cursors: interiorCursors
                    )
                    replace(
                        operation.range,
                        with: transformed.attributed,
                        replacementCursors: transformed.cursors,
                        literal: true,
                        mapsInteriorCursors: true
                    )

                case .tag:
                    guard operation.range.length >= 4 else { continue }
                    let bodyRange = NSRange(location: operation.range.location + 2, length: operation.range.length - 4)
                    let body = (storage.string as NSString).substring(with: bodyRange)
                    let name = MustacheTagParser.commandName(in: body)
                    guard isSource(NSRange(location: bodyRange.location, length: name.utf16.count)) else {
                        continue
                    }
                    let tag = MustacheTagParser.parse(
                        body: body,
                        bodyRange: bodyRange,
                        captureNames: captureNames
                    )
                    switch tag {
                    case .cursor:
                        replace(
                            operation.range,
                            with: NSAttributedString(),
                            replacementCursors: [0],
                            literal: false,
                            mapsInteriorCursors: true
                        )
                    case .transform(let transform, let innerRange):
                        let slice = storage.attributedSubstring(from: innerRange)
                        let interiorCursors = cursorsInRange(innerRange)
                        let transformed = RTFDRichTextCompiler.applyCaseTransforms(
                            [transform],
                            to: slice,
                            locale: environment.locale,
                            cursors: interiorCursors
                        )
                        replace(
                            operation.range,
                            with: transformed.attributed,
                            replacementCursors: transformed.cursors,
                            literal: true,
                            mapsInteriorCursors: true
                        )
                    case .transformChain(let transforms, let innerRange):
                        guard transforms.count <= MacroDocument.maximumOperations else {
                            failure = .workLimit
                            break
                        }
                        let extraWork = max(0, transforms.count - 1) * innerRange.length
                        guard extraWork <= MacroDocument.maximumWork - work else {
                            failure = .workLimit
                            break
                        }
                        work += extraWork
                        let slice = storage.attributedSubstring(from: innerRange)
                        let interiorCursors = cursorsInRange(innerRange)
                        let transformed = RTFDRichTextCompiler.applyCaseTransforms(
                            transforms,
                            to: slice,
                            locale: environment.locale,
                            cursors: interiorCursors
                        )
                        replace(
                            operation.range,
                            with: transformed.attributed,
                            replacementCursors: transformed.cursors,
                            literal: true,
                            mapsInteriorCursors: true
                        )
                    case .snippet, .unknown:
                        break
                    default:
                        switch templateEngine.evaluateValueTag(
                            tag,
                            currentDate: currentDate,
                            clipboardText: clipboardText,
                            selectedText: selectedText,
                            environment: environment,
                            occurrence: operation.occurrence
                        ) {
                        case .unchanged:
                            break
                        case .text(let value):
                            let attrs = RTFDRichTextCompiler.safeTextAttributes(
                                at: operation.range.location,
                                in: storage
                            )
                            let replacement = NSAttributedString(string: value, attributes: attrs)
                            replace(
                                operation.range,
                                with: replacement,
                                replacementCursors: [],
                                literal: true,
                                mapsInteriorCursors: false
                            )
                        case .fail(let reason):
                            failure = reason
                        }
                    }
                }
            }
        }

        private func cursorsInRange(_ range: NSRange) -> [Int] {
            let end = range.location + range.length
            return cursors.filter { $0 >= range.location && $0 <= end }.map { $0 - range.location }
        }

        private mutating func replace(
            _ range: NSRange,
            with replacement: NSAttributedString,
            replacementCursors: [Int],
            literal: Bool,
            mapsInteriorCursors: Bool
        ) {
            guard failure == nil else { return }
            guard range.location >= 0, range.length >= 0, range.location <= length,
                  range.length <= length - range.location else {
                failure = .invalidStructure
                return
            }
            let end = range.location + range.length
            let replacementLength = replacement.length
            let delta = replacementLength - range.length
            guard replacementLength <= MacroDocument.maximumUTF16 - (length - range.length) else {
                failure = .sizeLimit
                return
            }

            var updatedOps: [Operation] = []
            updatedOps.reserveCapacity(operations.count)
            for var op in operations {
                let otherEnd = op.range.location + op.range.length
                if op.range.location >= end {
                    op.range.location += delta
                } else if otherEnd <= range.location {
                    // Entirely before replacement.
                } else if op.range.location <= range.location, otherEnd >= end {
                    op.range.length += delta
                } else if op.range.location >= range.location, otherEnd <= end {
                    continue
                } else {
                    failure = .invalidStructure
                    return
                }
                updatedOps.append(op)
            }

            cursors = cursors.compactMap { offset in
                if offset <= range.location { return offset }
                if offset >= end { return offset + delta }
                return mapsInteriorCursors ? nil : range.location + replacementLength
            } + replacementCursors.map { range.location + $0 }

            var retainedLiterals: [NSRange] = []
            for existing in literals {
                let existingEnd = existing.location + existing.length
                if existing.location < range.location {
                    let count = min(existingEnd, range.location) - existing.location
                    if count > 0 {
                        retainedLiterals.append(NSRange(location: existing.location, length: count))
                    }
                }
                if existingEnd > end {
                    let start = max(existing.location, end)
                    retainedLiterals.append(NSRange(location: start + delta, length: existingEnd - start))
                }
            }
            if literal, replacementLength > 0 {
                retainedLiterals.append(NSRange(location: range.location, length: replacementLength))
            }
            literals = retainedLiterals

            storage.replaceCharacters(in: range, with: replacement)
            operations = updatedOps
        }

        mutating func propagateCase(_ shape: TriggerCaseShape, locale: Locale) {
            guard failure == nil, shape != .asWritten, length > 0 else { return }

            var segments: [(range: NSRange, literal: Bool)] = []
            var position = 0
            for literal in literals.sorted(by: { $0.location < $1.location }) where literal.length > 0 {
                if literal.location > position {
                    segments.append((NSRange(location: position, length: literal.location - position), false))
                }
                segments.append((literal, true))
                position = literal.location + literal.length
            }
            if position < length {
                segments.append((NSRange(location: position, length: length - position), false))
            }

            let rebuilt = NSMutableAttributedString()
            var mappedCursors = Array(repeating: 0, count: cursors.count)
            var pendingCursors = Set(cursors.indices)

            for segment in segments {
                let sub = storage.attributedSubstring(from: segment.range)
                let segEnd = segment.range.location + segment.range.length
                let matchingIndices = pendingCursors.filter {
                    cursors[$0] >= segment.range.location && cursors[$0] < segEnd
                }
                let localOffsets = matchingIndices.map { cursors[$0] - segment.range.location }

                let shaped: (attributed: NSAttributedString, cursors: [Int])
                if segment.literal {
                    shaped = (sub, localOffsets)
                } else {
                    switch shape {
                    case .asWritten:
                        shaped = (sub, localOffsets)
                    case .allUpper:
                        shaped = RTFDRichTextCompiler.applyCaseTransforms(
                            [.upper],
                            to: sub,
                            locale: locale,
                            cursors: localOffsets
                        )
                    case .firstUpper:
                        if segment.range.location == 0 {
                            shaped = RTFDRichTextCompiler.uppercaseFirstCharacter(
                                in: sub,
                                locale: locale,
                                cursors: localOffsets
                            )
                        } else {
                            shaped = (sub, localOffsets)
                        }
                    }
                }

                let baseOffset = rebuilt.length
                for (cursorIdx, localOffset) in zip(matchingIndices, shaped.cursors) {
                    mappedCursors[cursorIdx] = baseOffset + localOffset
                    pendingCursors.remove(cursorIdx)
                }
                rebuilt.append(shaped.attributed)
            }

            for cursorIdx in pendingCursors {
                mappedCursors[cursorIdx] = rebuilt.length
            }

            storage.setAttributedString(rebuilt)
            cursors = mappedCursors
        }

        func plainCursorOffset() -> Int? {
            guard let rawOffset = cursors.min() else { return nil }
            let clamped = min(max(rawOffset, 0), storage.length)
            guard clamped > 0 else { return 0 }
            let ns = storage.string as NSString
            var plainCount = 0
            for idx in 0..<clamped where ns.character(at: idx) != NSTextAttachment.character {
                plainCount += 1
            }
            return plainCount
        }
    }

    // MARK: - Attribute & Case Transform Helpers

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

    /// Applies `transforms` per non-attachment attributed text run in `attributed`, preserving
    /// fonts, colors, hyperlinks, paragraph styles, and inline `NSTextAttachment` runs.
    private static func applyCaseTransforms(
        _ transforms: [TextCaseTransform],
        to attributed: NSAttributedString,
        locale: Locale,
        cursors: [Int] = []
    ) -> (attributed: NSAttributedString, cursors: [Int]) {
        guard attributed.length > 0, !transforms.isEmpty else {
            return (attributed, cursors)
        }

        let result = NSMutableAttributedString()
        let ns = attributed.string as NSString
        var mappedCursors = Array(repeating: 0, count: cursors.count)
        var pendingCursors = Set(cursors.indices)

        func processTextRun(_ range: NSRange, attrs: [NSAttributedString.Key: Any]) {
            guard range.length > 0 else { return }
            let end = range.location + range.length
            let matchingIndices = pendingCursors.filter {
                cursors[$0] >= range.location && cursors[$0] < end
            }
            var currentText = ns.substring(with: range)
            var currentOffsets = matchingIndices.map { cursors[$0] - range.location }

            for transform in transforms {
                if !currentOffsets.isEmpty {
                    currentOffsets = transform.transformedCursorOffsets(
                        in: currentText,
                        offsets: currentOffsets,
                        locale: locale
                    )
                }
                currentText = transform.apply(to: currentText, locale: locale)
            }

            let baseOffset = result.length
            for (cursorIdx, localOffset) in zip(matchingIndices, currentOffsets) {
                mappedCursors[cursorIdx] = baseOffset + localOffset
                pendingCursors.remove(cursorIdx)
            }

            var cleanAttrs = attrs
            cleanAttrs.removeValue(forKey: .attachment)
            result.append(NSAttributedString(string: currentText, attributes: cleanAttrs))
        }

        func processAttachmentRun(_ range: NSRange) {
            let end = range.location + range.length
            let baseOffset = result.length
            for cursorIdx in pendingCursors where cursors[cursorIdx] >= range.location && cursors[cursorIdx] < end {
                mappedCursors[cursorIdx] = baseOffset + (cursors[cursorIdx] - range.location)
                pendingCursors.remove(cursorIdx)
            }
            result.append(attributed.attributedSubstring(from: range))
        }

        let fullRange = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttributes(in: fullRange, options: []) { attrs, runRange, _ in
            if attrs[.attachment] != nil {
                processAttachmentRun(runRange)
                return
            }
            let runText = ns.substring(with: runRange)
            if !runText.contains(attachmentCharacter) {
                processTextRun(runRange, attrs: attrs)
                return
            }
            // Split around any bare U+FFFC characters inside a non-attachment run.
            var textStart = runRange.location
            let runEnd = runRange.location + runRange.length
            var idx = runRange.location
            while idx < runEnd {
                if ns.character(at: idx) == NSTextAttachment.character {
                    if idx > textStart {
                        processTextRun(NSRange(location: textStart, length: idx - textStart), attrs: attrs)
                    }
                    processAttachmentRun(NSRange(location: idx, length: 1))
                    idx += 1
                    textStart = idx
                } else {
                    idx += 1
                }
            }
            if textStart < runEnd {
                processTextRun(NSRange(location: textStart, length: runEnd - textStart), attrs: attrs)
            }
        }

        for cursorIdx in pendingCursors {
            mappedCursors[cursorIdx] = result.length
        }
        return (result, mappedCursors)
    }

    private static func uppercaseFirstCharacter(
        in attributed: NSAttributedString,
        locale: Locale,
        cursors: [Int]
    ) -> (attributed: NSAttributedString, cursors: [Int]) {
        guard attributed.length > 0 else { return (attributed, cursors) }
        if attributed.attribute(.attachment, at: 0, effectiveRange: nil) != nil {
            return (attributed, cursors)
        }
        let raw = attributed.string
        guard let firstChar = raw.first, firstChar != Character(attachmentCharacter) else {
            return (attributed, cursors)
        }
        let firstUTF16Length = firstChar.utf16.count
        let upperFirst = TextCaseTransform.upper.apply(to: String(firstChar), locale: locale)
        let attrs = safeTextAttributes(at: 0, in: attributed)

        let rebuilt = NSMutableAttributedString(string: upperFirst, attributes: attrs)
        if firstUTF16Length < attributed.length {
            rebuilt.append(attributed.attributedSubstring(
                from: NSRange(location: firstUTF16Length, length: attributed.length - firstUTF16Length)
            ))
        }
        let delta = upperFirst.utf16.count - firstUTF16Length
        let mappedCursors = cursors.map { offset -> Int in
            if offset == 0 { return 0 }
            if offset < firstUTF16Length { return upperFirst.utf16.count }
            return offset + delta
        }
        return (rebuilt, mappedCursors)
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

public extension NestedSnippetResolver {
    /// Builds a rich-text lookup closure that loads attributed RTFD payloads for nested
    /// `%snippet:` and `{{snippet:...}}` references from `richTextStore`.
    func richLookup(using richTextStore: RichTextDocumentStore) -> (String) -> NSAttributedString? {
        { trigger in
            guard let candidate = self.snippet(for: trigger),
                  candidate.isRTFDFormatted else {
                return nil
            }
            return richTextStore.loadAttributedString(
                path: candidate.rtfdPath,
                in: candidate.mountOrigin?.richTextDirectory
            )
        }
    }
}
