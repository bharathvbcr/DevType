// Adapted from SnipKey Kit (MIT) — Copyright 2026 SnipKey contributors

import AppKit
import Foundation

public struct MacroExpansionResult: Equatable {
    public let text: String
    /// UTF-16 offset from start (DevType caret style).
    public let cursorOffset: Int?
    public let trailingKeys: [String]
    public let fillFields: [FillField]
    public let needsFillIn: Bool
    public let failure: MacroRenderFailure?
    /// Optional expanded RTF payload when expanding a rich-text snippet.
    public let richTextRTFData: Data?

    public init(
        text: String,
        cursorOffset: Int?,
        trailingKeys: [String],
        fillFields: [FillField],
        needsFillIn: Bool,
        failure: MacroRenderFailure? = nil,
        richTextRTFData: Data? = nil
    ) {
        self.text = text
        self.cursorOffset = cursorOffset
        self.trailingKeys = trailingKeys
        self.fillFields = fillFields
        self.needsFillIn = needsFillIn
        self.failure = failure
        self.richTextRTFData = richTextRTFData
    }
}

/// Explicit lifetime for preparation, including time and clipboard snapshots. Create one per
/// user expansion and retain it while a fill-in panel is open or a preparation is retried.
public final class MacroRenderContext {
    public let operationID: UUID
    public let now: Date
    public let clipboardText: String
    public let environment: MacroEnvironment
    private let compileLock = NSLock()
    private var compiled: (source: String, tokens: Result<[MacroToken], MacroRenderFailure>)?

    public init(clipboardText: String, now: Date = Date(), environment: MacroEnvironment = .default) {
        let id = UUID()
        operationID = id
        self.now = now
        self.clipboardText = clipboardText
        var scoped = environment
        scoped.memoSalt = id.uuidString
        scoped.volatileValues = MacroVolatileStore()
        self.environment = scoped
    }
    func tokens(for source: String, lookup: (String) -> String?) -> Result<[MacroToken], MacroRenderFailure> {
        compileLock.lock()
        defer { compileLock.unlock() }
        if let compiled {
            return compiled.source == source ? compiled.tokens : .failure(.sourceChanged)
        }
        let budget = MacroParser.NestedSnippetBudget()
        let nested = MacroParser.resolveNested(source, lookup: lookup, budget: budget)
        let resolved = MacroRenderer.resolveMustacheNested(nested, lookup: lookup, budget: budget)
        let result: Result<[MacroToken], MacroRenderFailure>
        if resolved.utf16.prefix(MacroDocument.maximumUTF16 + 1).count > MacroDocument.maximumUTF16 {
            result = .failure(.sizeLimit)
        } else {
            let tokens = MacroParser.parse(resolved)
            result = tokens.count <= MacroDocument.maximumOperations ? .success(tokens) : .failure(.workLimit)
        }
        compiled = (source, result)
        return result
    }

}

/// Full expansion pipeline: TE parse → nested → fill-in → mustache → emit.
public enum MacroRenderer {

  private static let mustacheSnippetRegex = try? NSRegularExpression(
        pattern: "\\{\\{snippet:([^}]+)\\}\\}",
        options: []
    )

    /// Expands snippet content through TextExpander macros and DevType mustache templates.
    ///
    /// - Parameters:
    ///   - content: Raw snippet replacement text.
    ///   - fillValues: User-provided fill-in values keyed by `FillField.id`.
    ///   - lookup: Resolves nested snippet triggers to replacement text.
    ///   - clipboardText: Pre-snapshot clipboard; when nil, reads pasteboard once at call time.
    ///   - now: Date used for `%date:` and mustache date tags.
    ///   - caseShape: the typed trigger's case (enhancement plan 1.4), applied to template text
    ///     only — see `MacroDocument.propagatingCase`.
  public static func expand(
        content: String,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten
    ) -> MacroExpansionResult {
        expand(
            content: content,
            fillValues: fillValues,
            lookup: lookup,
            clipboardText: clipboardText,
            now: now,
            templateEngine: templateEngine,
            environment: .default,
            context: context,
            caseShape: caseShape
        )
    }

    /// An omitted context starts a new operation, even when content and timing match another
    /// expansion. Repeated preparation explicitly passes the original context.
  public static func expand(
        content: String,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        environment: MacroEnvironment,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten
    ) -> MacroExpansionResult {
        guard content.utf16.prefix(MacroDocument.maximumUTF16 + 1).count <= MacroDocument.maximumUTF16 else {
            return MacroExpansionResult(text: "", cursorOffset: nil, trailingKeys: [], fillFields: [], needsFillIn: false, failure: .sizeLimit)
        }
        let context = context ?? MacroRenderContext(
            clipboardText: clipboardText ?? (NSPasteboard.general.string(forType: .string) ?? ""),
            now: now, environment: environment
        )
        let clipboardSnapshot = context.clipboardText
        let now = context.now
        let environment = context.environment

        let tokens: [MacroToken]
        switch context.tokens(for: content, lookup: lookup) {
        case .success(let compiled): tokens = compiled
        case .failure(let reason):
            return MacroExpansionResult(text: "", cursorOffset: nil, trailingKeys: [], fillFields: [], needsFillIn: false, failure: reason)
        }
        let fields = MacroParser.fillFields(in: tokens)
        let needsFillIn = MacroParser.hasFillIns(tokens)

        if needsFillIn && fillValues.isEmpty {
            return MacroExpansionResult(
                text: "",
                cursorOffset: nil,
                trailingKeys: [],
                fillFields: fields,
                needsFillIn: true
            )
        }

        let teResult = MacroParser.renderDocument(
            tokens: tokens, fillValues: fillValues, clipboard: clipboardSnapshot, now: now, environment: environment
        )
        let document = templateEngine.render(teResult.document, currentDate: now, clipboardText: clipboardSnapshot,
                                              environment: environment)
            .propagatingCase(caseShape, locale: environment.locale)
        let mustacheResult = templateEngine.result(document)

        return MacroExpansionResult(
            text: mustacheResult.text,
            cursorOffset: mustacheResult.cursorOffset,
            trailingKeys: document.failure == nil ? teResult.trailingKeys : [],
            fillFields: fields,
            needsFillIn: needsFillIn,
            failure: mustacheResult.failure
        )
    }

    /// Expands a rich-text snippet's RTF payload while preserving text attributes across runs.
    ///
    /// Substituted macro values (`{{date}}`, `%date:...%`, `%filltext:...%`, `%clipboard`, etc.)
    /// inherit the text attributes of the run where the macro appears. Falls back to plain-text
    /// expansion if `rtfData` cannot be decoded.
    public static func expandRichText(
        rtfData: Data,
        fallbackText: String,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        environment: MacroEnvironment = .default,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten
    ) -> MacroExpansionResult {
        guard let attributed = RichTextCodec.decodeRTF(rtfData) else {
            return expand(
                content: fallbackText,
                fillValues: fillValues,
                lookup: lookup,
                clipboardText: clipboardText,
                now: now,
                templateEngine: templateEngine,
                environment: environment,
                context: context,
                caseShape: caseShape
            )
        }
        return expandAttributed(
            attributed,
            fillValues: fillValues,
            lookup: lookup,
            clipboardText: clipboardText,
            now: now,
            templateEngine: templateEngine,
            environment: environment,
            context: context,
            caseShape: caseShape
        )
    }

    /// Expands macros inside an `NSAttributedString` so every substituted macro value inherits the
    /// surrounding run's text attributes and every literal character retains its original styling.
    public static func expandAttributed(
        _ attributed: NSAttributedString,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        environment: MacroEnvironment = .default,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten
    ) -> MacroExpansionResult {
        let renderContext = context ?? MacroRenderContext(
            clipboardText: clipboardText ?? (NSPasteboard.general.string(forType: .string) ?? ""),
            now: now,
            environment: environment
        )
        let base = expand(
            content: attributed.string,
            fillValues: fillValues,
            lookup: lookup,
            clipboardText: renderContext.clipboardText,
            now: renderContext.now,
            templateEngine: templateEngine,
            environment: renderContext.environment,
            context: renderContext,
            caseShape: caseShape
        )
        if base.failure != nil || base.needsFillIn || attributed.length == 0 {
            return base
        }

        var nextFillFieldID = 0
        var hasCapitalizedFirst = false
        let expandedAttributed = renderAttributedSlice(
            attributed,
            fillValues: fillValues,
            nextFillFieldID: &nextFillFieldID,
            hasCapitalizedFirst: &hasCapitalizedFirst,
            lookup: lookup,
            renderContext: renderContext,
            templateEngine: templateEngine,
            caseShape: caseShape
        )
        let rtfData = RichTextCodec.encodeRTF(expandedAttributed)
        return MacroExpansionResult(
            text: expandedAttributed.string,
            cursorOffset: base.cursorOffset,
            trailingKeys: base.trailingKeys,
            fillFields: base.fillFields,
            needsFillIn: false,
            failure: nil,
            richTextRTFData: rtfData
        )
    }

    /// Appends a plain suffix (such as a trigger terminator space) to an RTF payload while
    /// inheriting the trailing run's attributes.
    public static func appendingSuffix(_ suffix: String, toRTFData rtfData: Data?) -> Data? {
        guard let rtfData, !suffix.isEmpty, let attributed = RichTextCodec.decodeRTF(rtfData) else {
            return rtfData
        }
        let mutable = NSMutableAttributedString(attributedString: attributed)
        let attrs: [NSAttributedString.Key: Any]
        if mutable.length > 0 {
            attrs = mutable.attributes(at: mutable.length - 1, effectiveRange: nil)
        } else {
            attrs = [.font: RichTextCodec.defaultFont]
        }
        mutable.append(NSAttributedString(string: suffix, attributes: attrs))
        return RichTextCodec.encodeRTF(mutable)
    }

    // MARK: - Attributed Macro Scanner

    private static let attributedMacroScanRegex = try? NSRegularExpression(
        pattern: "\\{\\{[^{}]+\\}\\}|%\\||%clipboard\\b|%@[+-][^%\\s]+%|%(?:filltext|fillarea|fillpopup|fillpart|snippet|key|date|random|counter|case|uuid):(?:%%|[^%])*%?|%(?:fillpartend|caseend|uuid)%",
        options: []
    )

    private static func renderAttributedSlice(
        _ source: NSAttributedString,
        fillValues: [Int: String],
        nextFillFieldID: inout Int,
        hasCapitalizedFirst: inout Bool,
        lookup: @escaping (String) -> String?,
        renderContext: MacroRenderContext,
        templateEngine: DynamicTemplateEngine,
        caseShape: TriggerCaseShape
    ) -> NSAttributedString {
        guard source.length > 0, let regex = attributedMacroScanRegex else {
            return source
        }
        let raw = source.string
        let nsRaw = raw as NSString
        let matches = regex.matches(in: raw, options: [], range: NSRange(location: 0, length: nsRaw.length))
        guard !matches.isEmpty else {
            return applyCaseShape(caseShape, toLiteral: source, locale: renderContext.environment.locale, hasCapitalizedFirst: &hasCapitalizedFirst)
        }

        let output = NSMutableAttributedString()
        var cursor = 0
        var idx = 0

        while idx < matches.count {
            let match = matches[idx]
            let range = match.range
            if range.location < cursor {
                idx += 1
                continue
            }
            if range.location > cursor {
                let literal = source.attributedSubstring(from: NSRange(location: cursor, length: range.location - cursor))
                output.append(applyCaseShape(caseShape, toLiteral: literal, locale: renderContext.environment.locale, hasCapitalizedFirst: &hasCapitalizedFirst))
            }

            let tokenText = nsRaw.substring(with: range)
            let tokenAttrs = source.attributes(at: range.location, effectiveRange: nil)

            // Handle %fillpart:...% ... %fillpartend% blocks
            if tokenText.hasPrefix("%fillpart:") {
                let parsed = MacroParser.parse(tokenText)
                if case .fillPartStart(_, let defaultOn)? = parsed.first {
                    let fieldID = nextFillFieldID
                    nextFillFieldID += 1
                    let endIdx = findMatchingClose(in: matches, from: idx + 1, nsRaw: nsRaw, openPrefix: "%fillpart:", closeLiteral: "%fillpartend%")
                    let innerStart = range.location + range.length
                    let innerEnd = endIdx.map { matches[$0].range.location } ?? nsRaw.length
                    let innerRange = NSRange(location: innerStart, length: max(0, innerEnd - innerStart))
                    let innerSlice = source.attributedSubstring(from: innerRange)

                    let isOn: Bool
                    if let rawVal = fillValues[fieldID] {
                        let lower = rawVal.lowercased()
                        isOn = lower == "1" || lower == "true" || lower == "yes" || lower == "on"
                    } else {
                        isOn = defaultOn
                    }

                    if isOn {
                        output.append(renderAttributedSlice(
                            innerSlice,
                            fillValues: fillValues,
                            nextFillFieldID: &nextFillFieldID,
                            hasCapitalizedFirst: &hasCapitalizedFirst,
                            lookup: lookup,
                            renderContext: renderContext,
                            templateEngine: templateEngine,
                            caseShape: caseShape
                        ))
                    } else {
                        nextFillFieldID += MacroParser.fillFields(in: MacroParser.parse(innerSlice.string)).count
                    }
                    if let endIdx {
                        cursor = matches[endIdx].range.location + matches[endIdx].range.length
                        idx = endIdx + 1
                    } else {
                        cursor = nsRaw.length
                        idx = matches.count
                    }
                    continue
                }
            }

            // Handle %case:...% ... %caseend% blocks
            if tokenText.hasPrefix("%case:") {
                let parsed = MacroParser.parse(tokenText)
                if case .caseStart(let transform)? = parsed.first {
                    let endIdx = findMatchingClose(in: matches, from: idx + 1, nsRaw: nsRaw, openPrefix: "%case:", closeLiteral: "%caseend%")
                    let innerStart = range.location + range.length
                    let innerEnd = endIdx.map { matches[$0].range.location } ?? nsRaw.length
                    let innerRange = NSRange(location: innerStart, length: max(0, innerEnd - innerStart))
                    let innerSlice = source.attributedSubstring(from: innerRange)

                    let renderedInner = renderAttributedSlice(
                        innerSlice,
                        fillValues: fillValues,
                        nextFillFieldID: &nextFillFieldID,
                        hasCapitalizedFirst: &hasCapitalizedFirst,
                        lookup: lookup,
                        renderContext: renderContext,
                        templateEngine: templateEngine,
                        caseShape: caseShape
                    )
                    output.append(applyTextCaseTransform(transform, to: renderedInner, locale: renderContext.environment.locale))
                    if let endIdx {
                        cursor = matches[endIdx].range.location + matches[endIdx].range.length
                        idx = endIdx + 1
                    } else {
                        cursor = nsRaw.length
                        idx = matches.count
                    }
                    continue
                }
            }

            // Single fill-in tokens (%filltext:, %fillarea:, %fillpopup:)
            if tokenText.hasPrefix("%filltext:") || tokenText.hasPrefix("%fillarea:") || tokenText.hasPrefix("%fillpopup:") {
                let parsed = MacroParser.parse(tokenText)
                if !MacroParser.fillFields(in: parsed).isEmpty {
                    let fieldID = nextFillFieldID
                    nextFillFieldID += 1
                    let singleFill: [Int: String] = fillValues[fieldID].map { [0: $0] } ?? [:]
                    let sub = expand(
                        content: tokenText,
                        fillValues: singleFill,
                        lookup: lookup,
                        clipboardText: renderContext.clipboardText,
                        now: renderContext.now,
                        templateEngine: templateEngine,
                        environment: renderContext.environment
                    )
                    if !sub.text.isEmpty {
                        output.append(NSAttributedString(string: sub.text, attributes: tokenAttrs))
                    }
                    cursor = range.location + range.length
                    idx += 1
                    continue
                }
            }

            // All other macros (mustache {{...}}, %date:...%, %clipboard, %snippet:...%, %uuid%, %random:...%, %counter:...%, %|, %key:...%)
            let sub = expand(
                content: tokenText,
                fillValues: [:],
                lookup: lookup,
                clipboardText: renderContext.clipboardText,
                now: renderContext.now,
                templateEngine: templateEngine,
                environment: renderContext.environment
            )
            if sub.failure == nil {
                if !sub.text.isEmpty {
                    output.append(NSAttributedString(string: sub.text, attributes: tokenAttrs))
                }
            } else {
                output.append(source.attributedSubstring(from: range))
            }

            cursor = range.location + range.length
            idx += 1
        }

        if cursor < nsRaw.length {
            let tail = source.attributedSubstring(from: NSRange(location: cursor, length: nsRaw.length - cursor))
            output.append(applyCaseShape(caseShape, toLiteral: tail, locale: renderContext.environment.locale, hasCapitalizedFirst: &hasCapitalizedFirst))
        }
        return output
    }

    private static func findMatchingClose(
        in matches: [NSTextCheckingResult],
        from startIndex: Int,
        nsRaw: NSString,
        openPrefix: String,
        closeLiteral: String
    ) -> Int? {
        var depth = 1
        var i = startIndex
        while i < matches.count {
            let text = nsRaw.substring(with: matches[i].range)
            if text.hasPrefix(openPrefix) {
                depth += 1
            } else if text == closeLiteral {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }

    private static func applyTextCaseTransform(
        _ transform: TextCaseTransform,
        to attributed: NSAttributedString,
        locale: Locale
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length), options: []) { attrs, range, _ in
            let text = (attributed.string as NSString).substring(with: range)
            output.append(NSAttributedString(string: transform.apply(to: text, locale: locale), attributes: attrs))
        }
        return output
    }

    private static func applyCaseShape(
        _ shape: TriggerCaseShape,
        toLiteral attributed: NSAttributedString,
        locale: Locale,
        hasCapitalizedFirst: inout Bool
    ) -> NSAttributedString {
        guard shape != .asWritten, attributed.length > 0 else { return attributed }
        let output = NSMutableAttributedString()
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length), options: []) { attrs, range, _ in
            let text = (attributed.string as NSString).substring(with: range)
            switch shape {
            case .asWritten:
                output.append(NSAttributedString(string: text, attributes: attrs))
            case .allUpper:
                output.append(NSAttributedString(string: text.uppercased(with: locale), attributes: attrs))
            case .firstUpper:
                if hasCapitalizedFirst {
                    output.append(NSAttributedString(string: text, attributes: attrs))
                } else if let idx = text.firstIndex(where: \.isLetter) {
                    hasCapitalizedFirst = true
                    var copy = text
                    let upper = String(copy[idx]).uppercased(with: locale)
                    copy.replaceSubrange(idx...idx, with: upper)
                    output.append(NSAttributedString(string: copy, attributes: attrs))
                } else {
                    output.append(NSAttributedString(string: text, attributes: attrs))
                }
            }
        }
        return output
    }

    /// Resolves `{{snippet:trigger}}` mustache nested snippets (depth < 10).
    ///
    /// The budget bounds total fan-out across this pass *and* every TE resolution
    /// it performs (a branching reference library previously cost Fᴸ expansions —
    /// a hang/memory bomb from one typed trigger). Exhaustion leaves references
    /// literal, matching depth-cap and unresolved-reference behavior.
    public static func resolveMustacheNested(
        _ content: String,
        lookup: (String) -> String?,
        depth: Int = 0,
        budget: MacroParser.NestedSnippetBudget = MacroParser.NestedSnippetBudget()
    ) -> String {
        guard depth < 10, content.contains("{{snippet:"), let regex = mustacheSnippetRegex,
              budget.canResolveMore
        else {
            return content
        }
        let ns = content as NSString
        let range = NSRange(location: 0, length: ns.length)
        var result = content
        let matches = regex.matches(in: content, options: [], range: range).reversed()
        for match in matches {
            guard match.numberOfRanges >= 2 else { continue }
            let trigger = ns.substring(with: match.range(at: 1))
            let replacement: String
            if let nested = lookup(trigger), budget.canResolveMore {
                let resolved = MacroParser.resolveNested(nested, lookup: lookup, depth: depth + 1, budget: budget)
                let fullyResolved = resolveMustacheNested(resolved, lookup: lookup, depth: depth + 1, budget: budget)
                budget.recordResolution(producedUTF16Count: fullyResolved.utf16.count)
                replacement = fullyResolved
            } else {
                // Unresolved or over-budget: keep the reference literal.
                replacement = "{{snippet:\(trigger)}}"
            }
            result = (result as NSString).replacingCharacters(in: match.range, with: replacement)
        }
        return result
    }

}
