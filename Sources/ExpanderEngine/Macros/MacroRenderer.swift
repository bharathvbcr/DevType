// Adapted from SnipKey Kit (MIT) — Copyright 2026 SnipKey contributors

import AppKit
import Foundation

public struct FillInPreview: Equatable {
    public let text: String
    /// UTF-16 ranges in `text` produced by each fill-in field, keyed by `FillField.id`.
    public let fieldRanges: [Int: [NSRange]]
    public let failure: MacroRenderFailure?

    public init(
        text: String,
        fieldRanges: [Int: [NSRange]] = [:],
        failure: MacroRenderFailure? = nil
    ) {
        self.text = text
        self.fieldRanges = fieldRanges
        self.failure = failure
    }
}

/// One ordered unit of a rendered snippet expansion: either text (with literal provenance ranges
/// relative to that segment's UTF-16 start) or an inline `%key:` action.
public enum ExpansionSegment: Equatable {
    case text(String, literalRanges: [NSRange] = [])
    case key(String)

    public var isKey: Bool {
        if case .key = self { return true }
        return false
    }
}

public struct MacroExpansionResult: Equatable {
    public let text: String
    /// UTF-16 offset from start (DevType caret style).
    public let cursorOffset: Int?
    public let trailingKeys: [String]
    /// True when any `%key:` token appeared before trailing position during rendering.
    public let hasInlineKey: Bool
    public let fillFields: [FillField]
    public let needsFillIn: Bool
    public let fillInDocument: FillInDocument?
    public let failure: MacroRenderFailure?
    /// UTF-16 ranges in `text` produced by substituted macro outputs (fill-ins, clipboard, dates,
    /// generated values). Used by `MarkdownRichTextCompiler` to escape Markdown metacharacters
    /// only inside substituted values so they never break surrounding template formatting.
    public let literalRanges: [NSRange]
    /// Ordered text and key segments produced by splitting the rendered document at key anchors.
    public let segments: [ExpansionSegment]

    /// True when the expansion contains at least one `%key:` segment (inline or trailing).
    public var hasKeySegments: Bool {
        segments.contains(where: \.isKey) || !trailingKeys.isEmpty
    }

    public init(
        text: String,
        cursorOffset: Int?,
        trailingKeys: [String],
        fillFields: [FillField],
        needsFillIn: Bool,
        fillInDocument: FillInDocument? = nil,
        failure: MacroRenderFailure? = nil,
        literalRanges: [NSRange] = [],
        segments: [ExpansionSegment]? = nil,
        hasInlineKey: Bool = false
    ) {
        self.text = text
        self.cursorOffset = cursorOffset
        self.trailingKeys = trailingKeys
        self.hasInlineKey = hasInlineKey
        self.fillFields = fillFields
        self.needsFillIn = needsFillIn
        self.fillInDocument = fillInDocument
        self.failure = failure
        self.literalRanges = literalRanges
        if let segments {
            self.segments = segments
        } else {
            var synthesized: [ExpansionSegment] = []
            if !text.isEmpty {
                synthesized.append(.text(text, literalRanges: literalRanges))
            }
            for key in trailingKeys {
                synthesized.append(.key(key))
            }
            self.segments = synthesized
        }
    }
}

/// Explicit lifetime for preparation, including time and clipboard snapshots. Create one per
/// user expansion and retain it while a fill-in panel is open or a preparation is retried.
public final class MacroRenderContext {
    public let operationID: UUID
    public let now: Date
    public let clipboardText: String
    public let selectedText: String
    public let captures: [String: String]
    public let contextSnapshot: ExpansionContextSnapshot
    public let environment: MacroEnvironment
    private let compileLock = NSLock()
    private var compiled: (source: String, tokens: Result<[MacroToken], MacroRenderFailure>)?

    public init(
        clipboardText: String,
        selectedText: String = "",
        now: Date = Date(),
        environment: MacroEnvironment = .default,
        captures: [String: String] = [:],
        contextSnapshot: ExpansionContextSnapshot? = nil
    ) {
        let id = UUID()
        operationID = id
        self.now = now
        self.clipboardText = clipboardText
        self.selectedText = selectedText
        let resolvedCaptures = captures.isEmpty ? environment.regexCaptures : captures
        self.captures = resolvedCaptures
        let resolvedContextSnapshot = contextSnapshot ?? environment.contextSnapshot
        self.contextSnapshot = resolvedContextSnapshot
        var scoped = environment
        scoped.memoSalt = id.uuidString
        scoped.volatileValues = MacroVolatileStore()
        scoped.regexCaptures = resolvedCaptures
        scoped.contextSnapshot = resolvedContextSnapshot
        self.environment = scoped
    }
    private init(sharingOperationOf parent: MacroRenderContext) {
        operationID = parent.operationID
        now = parent.now
        clipboardText = parent.clipboardText
        selectedText = parent.selectedText
        captures = parent.captures
        contextSnapshot = parent.contextSnapshot
        environment = parent.environment
    }

    /// A context for rendering another piece of the same operation (one macro span of a rich-text
    /// document). It keeps this operation's clock, clipboard, captures and volatile-value memo,
    /// so a counter, UUID or random value resolves once per operation however many pieces render
    /// it, and has its own source pin.
    public func derivedForAnotherSource() -> MacroRenderContext {
        MacroRenderContext(sharingOperationOf: self)
    }

    func tokens(for source: String, lookup: (String) -> String?) -> Result<[MacroToken], MacroRenderFailure> {
        compileLock.lock()
        defer { compileLock.unlock() }
        if let compiled {
            return compiled.source == source ? compiled.tokens : .failure(.sourceChanged)
        }
        let resolved = NestedSnippetResolver.resolve(source, lookup: lookup)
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

/// Resolves both TextExpander (`%snippet:...%`) and Mustache (`{{snippet:...}}`) nested
/// snippet references under one shared `MacroParser.NestedSnippetBudget`. A static member of
/// the library-backed `NestedSnippetResolver` (Matching/), whose `lookup` callers pass here.
extension NestedSnippetResolver {
    public static func resolve(
        _ content: String,
        lookup: (String) -> String?,
        budget: MacroParser.NestedSnippetBudget = MacroParser.NestedSnippetBudget()
    ) -> String {
        let nested = MacroParser.resolveNested(content, lookup: lookup, budget: budget)
        return MacroRenderer.resolveMustacheNested(nested, lookup: lookup, budget: budget)
    }
}

/// Full expansion pipeline: TE parse → nested → fill-in → mustache → emit.
public enum MacroRenderer {

  private static let mustacheSnippetRegex = try? NSRegularExpression(
        pattern: "\\{\\{snippet:([^}]+)\\}\\}",
        options: []
    )

    /// Returns `true` when `content` (after resolving nested snippets) contains a `%selection`
    /// TextExpander token or a `{{selection}}` Mustache tag.
    public static func referencesSelection(
        _ content: String,
        lookup: (String) -> String? = { _ in nil },
        captures: [String: String] = [:]
    ) -> Bool {
        let resolved = NestedSnippetResolver.resolve(content, lookup: lookup)
        return referencesSelection(inResolvedContent: resolved, captures: captures)
    }

    /// Returns `true` when already-nested-resolved template content contains `%selection` or `{{selection}}`.
    public static func referencesSelection(
        inResolvedContent resolved: String,
        captures: [String: String] = [:]
    ) -> Bool {
        if MacroParser.parse(resolved).contains(.selection) {
            return true
        }
        guard resolved.contains("{{") else { return false }
        let captureNames = Set(captures.keys)
        var doc = MacroDocument(resolved)
        doc.compileMustacheTags()
        guard doc.failure == nil else { return false }
        let ns = doc.text as NSString
        for op in doc.operations {
            guard case .tag = op.kind, op.range.length >= 4 else { continue }
            let bodyRange = NSRange(location: op.range.location + 2, length: op.range.length - 4)
            let body = ns.substring(with: bodyRange)
            if MustacheTagParser.parse(body: body, bodyRange: bodyRange, captureNames: captureNames) == .selection {
                return true
            }
        }
        return false
    }

    /// Returns `true` when `content` (after resolving nested snippets) contains a `%clipboard`
    /// TextExpander token or a `{{clipboard}}` Mustache tag.
    public static func referencesClipboard(
        _ content: String,
        lookup: (String) -> String? = { _ in nil },
        captures: [String: String] = [:]
    ) -> Bool {
        let resolved = NestedSnippetResolver.resolve(content, lookup: lookup)
        return referencesClipboard(inResolvedContent: resolved, captures: captures)
    }

    /// Returns `true` when already-nested-resolved template content contains `%clipboard` or `{{clipboard}}`.
    public static func referencesClipboard(
        inResolvedContent resolved: String,
        captures: [String: String] = [:]
    ) -> Bool {
        if MacroParser.parse(resolved).contains(.clipboard) {
            return true
        }
        guard resolved.contains("{{") else { return false }
        let captureNames = Set(captures.keys)
        var doc = MacroDocument(resolved)
        doc.compileMustacheTags()
        guard doc.failure == nil else { return false }
        let ns = doc.text as NSString
        for op in doc.operations {
            guard case .tag = op.kind, op.range.length >= 4 else { continue }
            let bodyRange = NSRange(location: op.range.location + 2, length: op.range.length - 4)
            let body = ns.substring(with: bodyRange)
            if MustacheTagParser.parse(body: body, bodyRange: bodyRange, captureNames: captureNames) == .clipboard {
                return true
            }
        }
        return false
    }

    /// Returns `true` when `content` (after resolving nested snippets) contains a `%url%` /
    /// `%url:...%` token or a `{{url}}` / `{{url:...}}` Mustache tag (including inside fill-in defaults).
    public static func referencesBrowserURL(
        _ content: String,
        lookup: (String) -> String? = { _ in nil },
        captures: [String: String] = [:]
    ) -> Bool {
        let resolved = NestedSnippetResolver.resolve(content, lookup: lookup)
        return referencesBrowserURL(inResolvedContent: resolved, captures: captures)
    }

    /// Returns `true` when already-nested-resolved template content contains a browser URL macro.
    public static func referencesBrowserURL(
        inResolvedContent resolved: String,
        captures: [String: String] = [:]
    ) -> Bool {
        let tokens = MacroParser.parse(resolved)
        for token in tokens {
            switch token {
            case .url:
                return true
            case .fillText(_, let defaultValue), .fillArea(_, let defaultValue):
                if !defaultValue.isEmpty,
                   referencesBrowserURLInRawText(defaultValue, captures: captures) {
                    return true
                }
            default:
                continue
            }
        }
        return containsMustacheBrowserURL(in: resolved, captures: captures)
    }

    private static func referencesBrowserURLInRawText(
        _ text: String,
        captures: [String: String]
    ) -> Bool {
        if MacroParser.parse(text).contains(where: {
            if case .url = $0 { return true }
            return false
        }) {
            return true
        }
        return containsMustacheBrowserURL(in: text, captures: captures)
    }

    private static func containsMustacheBrowserURL(
        in text: String,
        captures: [String: String]
    ) -> Bool {
        guard text.contains("{{") else { return false }
        let captureNames = Set(captures.keys)
        var doc = MacroDocument(text)
        doc.compileMustacheTags()
        guard doc.failure == nil else { return false }
        let ns = doc.text as NSString
        for op in doc.operations {
            guard case .tag = op.kind, op.range.length >= 4 else { continue }
            let bodyRange = NSRange(location: op.range.location + 2, length: op.range.length - 4)
            let body = ns.substring(with: bodyRange)
            if case .url = MustacheTagParser.parse(body: body, bodyRange: bodyRange, captureNames: captureNames) {
                return true
            }
        }
        return false
    }

    /// Expands snippet content through TextExpander macros and DevType mustache templates.
    ///
    /// - Parameters:
    ///   - content: Raw snippet replacement text.
    ///   - fillValues: User-provided fill-in values keyed by `FillField.id`.
    ///   - lookup: Resolves nested snippet triggers to replacement text.
    ///   - clipboardText: Pre-snapshot clipboard; when nil, uses `environment.clipboardProvider` or empty string.
    ///   - selectedText: Captured selection text substituted for `{{selection}}` and `%selection`.
    ///   - now: Date used for `%date:` and mustache date tags.
    ///   - caseShape: the typed trigger's case (enhancement plan 1.4), applied to template text
    ///     only — see `MacroDocument.propagatingCase`.
  public static func expand(
        content: String,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        selectedText: String = "",
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:]
    ) -> MacroExpansionResult {
        expand(
            content: content,
            fillValues: fillValues,
            lookup: lookup,
            clipboardText: clipboardText,
            selectedText: selectedText,
            now: now,
            templateEngine: templateEngine,
            environment: .default,
            context: context,
            caseShape: caseShape,
            captures: captures
        )
    }

    /// An omitted context starts a new operation, even when content and timing match another
    /// expansion. Repeated preparation explicitly passes the original context.
  public static func expand(
        content: String,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        selectedText: String = "",
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        environment: MacroEnvironment,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:]
    ) -> MacroExpansionResult {
        guard content.utf16.prefix(MacroDocument.maximumUTF16 + 1).count <= MacroDocument.maximumUTF16 else {
            return MacroExpansionResult(text: "", cursorOffset: nil, trailingKeys: [], fillFields: [], needsFillIn: false, failure: .sizeLimit)
        }
        let resolvedClipboard = clipboardText ?? environment.clipboardProvider?() ?? ""
        let context = context ?? MacroRenderContext(
            clipboardText: resolvedClipboard,
            selectedText: selectedText,
            now: now,
            environment: environment,
            captures: captures
        )
        let clipboardSnapshot = context.clipboardText
        let selectionSnapshot = context.selectedText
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
            tokens: tokens,
            fillValues: fillValues,
            clipboard: clipboardSnapshot,
            selectedText: selectionSnapshot,
            now: now,
            environment: environment
        )
        let document = templateEngine.render(
            teResult.document,
            currentDate: now,
            clipboardText: clipboardSnapshot,
            selectedText: selectionSnapshot,
            environment: environment
        ).propagatingCase(caseShape, locale: environment.locale)
        let mustacheResult = templateEngine.result(document)

        return MacroExpansionResult(
            text: mustacheResult.text,
            cursorOffset: mustacheResult.cursorOffset,
            trailingKeys: document.failure == nil ? document.orderedKeyNames() : [],
            fillFields: fields,
            needsFillIn: needsFillIn,
            failure: mustacheResult.failure,
            literalRanges: document.failure == nil ? document.literals : [],
            segments: document.failure == nil ? document.segments() : [],
            hasInlineKey: document.failure == nil ? teResult.hasInlineKey : false
        )
    }


    /// Renders a structured `FillInDocument` from `MacroRenderContext` without advancing counters.
    public static func renderFillInDocument(
        content: String,
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        environment: MacroEnvironment = .default,
        context: MacroRenderContext? = nil
    ) -> FillInDocument {
        guard content.utf16.prefix(MacroDocument.maximumUTF16 + 1).count <= MacroDocument.maximumUTF16 else {
            return FillInDocument(segments: [], fields: [])
        }
        let resolvedContext = context ?? MacroRenderContext(
            clipboardText: clipboardText ?? "",
            now: now,
            environment: environment
        )
        let tokens: [MacroToken]
        switch resolvedContext.tokens(for: content, lookup: lookup) {
        case .success(let compiled): tokens = compiled
        case .failure: return FillInDocument(segments: [], fields: [])
        }
        let fields = MacroParser.fillFields(in: tokens)
        let segments = resolveFillInSegments(
            tokens: tokens,
            clipboard: resolvedContext.clipboardText,
            selectedText: resolvedContext.selectedText,
            now: resolvedContext.now,
            templateEngine: templateEngine,
            environment: resolvedContext.environment
        )
        return FillInDocument(segments: segments, fields: fields)
    }

    private static func resolveFillInSegments(
        tokens: [MacroToken],
        clipboard: String,
        selectedText: String,
        now: Date,
        templateEngine: DynamicTemplateEngine,
        environment: MacroEnvironment
    ) -> [FillInSegment] {
        let rawSegments = MacroParser.renderFillInSegments(
            tokens: tokens,
            clipboard: clipboard,
            selectedText: selectedText,
            now: now,
            environment: environment
        )
        return resolveMustacheText(
            in: rawSegments,
            clipboard: clipboard,
            selectedText: selectedText,
            now: now,
            templateEngine: templateEngine,
            environment: environment
        )
    }

    private static func resolveMustacheText(
        in segments: [FillInSegment],
        clipboard: String,
        selectedText: String,
        now: Date,
        templateEngine: DynamicTemplateEngine,
        environment: MacroEnvironment
    ) -> [FillInSegment] {
        segments.map { segment in
            switch segment {
            case .text(let text):
                guard text.contains("{{"), !text.lowercased().contains("{{counter") else {
                    return .text(text)
                }
                let rendered = templateEngine.render(
                    MacroDocument(text),
                    currentDate: now,
                    clipboardText: clipboard,
                    selectedText: selectedText,
                    environment: environment
                )
                return .text(rendered.failure == nil ? rendered.text : text)
            case .field(let field):
                return .field(field)
            case .optionalSection(let field, let children):
                return .optionalSection(
                    field: field,
                    children: resolveMustacheText(
                        in: children,
                        clipboard: clipboard,
                        selectedText: selectedText,
                        now: now,
                        templateEngine: templateEngine,
                        environment: environment
                    )
                )
            }
        }
    }

    /// Returns `true` when `rawDefault` contains at least one supported dynamic macro token
    /// eligible for pre-panel fill-in default evaluation (excluding scripts, nested snippets,
    /// keys, cursor anchors, and nested fill-in tokens).
    public static func containsDynamicDefault(
        _ rawDefault: String,
        captures: [String: String] = [:]
    ) -> Bool {
        guard !rawDefault.isEmpty, rawDefault.contains("%") || rawDefault.contains("{{") else {
            return false
        }
        if rawDefault.contains("%") {
            let tokens = MacroParser.parse(rawDefault)
            for token in tokens {
                switch token {
                case .clipboard, .selection, .date, .uuid, .random, .counter, .caseStart,
                     .url, .app, .appID, .window, .user, .username:
                    return true
                default:
                    continue
                }
            }
        }
        guard rawDefault.contains("{{") else { return false }
        let captureNames = Set(captures.keys)
        var doc = MacroDocument(rawDefault)
        doc.compileMustacheTags()
        guard doc.failure == nil else { return false }
        let ns = doc.text as NSString
        for op in doc.operations {
            guard case .tag = op.kind, op.range.length >= 4 else { continue }
            let bodyRange = NSRange(location: op.range.location + 2, length: op.range.length - 4)
            let body = ns.substring(with: bodyRange)
            switch MustacheTagParser.parse(body: body, bodyRange: bodyRange, captureNames: captureNames) {
            case .clipboard, .selection, .date, .time, .calc, .uuid, .random, .counter, .transform, .capture,
                 .url, .app, .appID, .window, .user, .username:
                return true
            case .cursor, .shell, .script, .snippet, .unknown:
                continue
            }
        }
        return false
    }

    /// Evaluates a single `.text` or `.area` fill-in default expression in a single,
    /// side-effect-free pass with literal provenance.
    ///
    /// Excludes `%shell:`, `%script:`, `{{shell:}}`, `{{script:}}`, nested `%snippet:` / `{{snippet:}}`,
    /// counter mutations (`peekCounters = true`), `%key:`, cursor anchors (`%|` / `{{cursor}}`),
    /// and nested fill-in tokens.
    public static func evaluateDefaultValue(
        _ rawDefault: String,
        context: MacroRenderContext,
        templateEngine: DynamicTemplateEngine = .shared
    ) -> String {
        guard !rawDefault.isEmpty, rawDefault.contains("%") || rawDefault.contains("{{") else {
            return rawDefault
        }
        guard rawDefault.utf16.prefix(MacroDocument.maximumUTF16 + 1).count <= MacroDocument.maximumUTF16 else {
            return rawDefault
        }

        var safeEnvironment = context.environment
        safeEnvironment.peekCounters = true
        safeEnvironment.scriptResolver = nil
        safeEnvironment.rendersScriptPlaceholders = true

        let tokens = MacroParser.parse(rawDefault)
        guard tokens.count <= MacroDocument.maximumOperations else {
            return rawDefault
        }

        var out = MacroDocument()
        var volatileOccurrence = 0
        var caseStack: [(transform: TextCaseTransform, start: Int)] = []

        for token in tokens {
            guard out.failure == nil else { return rawDefault }
            switch token {
            case .text(let s):
                out.append(s)
            case .clipboard:
                out.append(context.clipboardText, literal: true)
            case .selection:
                out.append(context.selectedText, literal: true)
            case .date(let format):
                out.append(
                    DateFormatLibrary.format(
                        format,
                        now: context.now,
                        locale: safeEnvironment.locale,
                        timeZone: safeEnvironment.timeZone
                    ),
                    literal: true
                )
            case .uuid(let spec):
                out.append(
                    safeEnvironment.uuidValue(spec: spec, syntax: "te-default", occurrence: volatileOccurrence),
                    literal: true
                )
                volatileOccurrence += 1
            case .random(let spec):
                out.append(
                    safeEnvironment.randomValue(spec: spec, syntax: "te-default", occurrence: volatileOccurrence),
                    literal: true
                )
                volatileOccurrence += 1
            case .counter(let name, let step):
                out.append(safeEnvironment.counterValue(name: name, step: step), literal: true)
            case .url(let spec):
                out.append(context.contextSnapshot.urlValue(spec: spec), literal: true)
            case .app:
                out.append(context.contextSnapshot.appName ?? "", literal: true)
            case .appID:
                out.append(context.contextSnapshot.appBundleID ?? "", literal: true)
            case .window:
                out.append(context.contextSnapshot.windowTitle ?? "", literal: true)
            case .user:
                out.append(context.contextSnapshot.userFullName ?? "", literal: true)
            case .username:
                out.append(context.contextSnapshot.userShortName ?? "", literal: true)
            case .caseStart(let transform):
                caseStack.append((transform: transform, start: out.length))
            case .caseEnd:
                if let open = caseStack.popLast() {
                    out.addCase(open.transform, from: open.start)
                }
            case .shell, .script, .snippet, .key, .cursor,
                 .fillText, .fillArea, .fillPopup,
                 .fillPartStart, .fillPartEnd,
                 .fillCondStart, .fillBranch, .fillCondEnd:
                out.append(MacroParser.literal(of: token), literal: true)
            }
        }

        let document = templateEngine.renderDefault(
            out,
            currentDate: context.now,
            clipboardText: context.clipboardText,
            selectedText: context.selectedText,
            environment: safeEnvironment
        )
        guard document.failure == nil else {
            return rawDefault
        }
        return document.text
    }

    /// Side-effect-free convenience overload for evaluating a default expression outside an active
    /// expansion session (for example, live resolved-default preview in `FillInBuilderSheet`).
    public static func evaluateDefaultValue(
        _ rawDefault: String,
        clipboardText: String = "",
        selectedText: String = "",
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        environment: MacroEnvironment = .default,
        captures: [String: String] = [:]
    ) -> String {
        let context = MacroRenderContext(
            clipboardText: clipboardText,
            selectedText: selectedText,
            now: now,
            environment: environment,
            captures: captures
        )
        return evaluateDefaultValue(rawDefault, context: context, templateEngine: templateEngine)
    }

    private static func evaluateFillFields(
        _ rawFields: [FillField],
        context: MacroRenderContext,
        templateEngine: DynamicTemplateEngine
    ) -> [FillField] {
        rawFields.map { field in
            switch field.kind {
            case .text, .area:
                let evaluated = evaluateDefaultValue(
                    field.rawDefaultValue,
                    context: context,
                    templateEngine: templateEngine
                )
                return FillField(
                    id: field.id,
                    name: field.name,
                    kind: field.kind,
                    defaultValue: evaluated,
                    rawDefaultValue: field.rawDefaultValue,
                    visibilityPaths: field.visibilityPaths,
                    rememberLastValue: field.rememberLastValue
                )
            case .popup, .part, .conditional:
                return field
            }
        }
    }

    /// Expands snippet content through TextExpander macros and DevType mustache templates.
    ///
    /// - Parameters:
    ///   - content: Raw snippet replacement text.
    ///   - fillValues: User-provided fill-in values keyed by `FillField.id`.
    ///   - lookup: Resolves nested snippet triggers to replacement text.
    ///   - clipboardText: Pre-snapshot clipboard; when nil, reads pasteboard once at call time.
    ///   - selectedText: Captured selection text substituted for `{{selection}}` and `%selection`.
    ///   - now: Date used for `%date:` and mustache date tags.
    ///   - caseShape: the typed trigger's case (enhancement plan 1.4), applied to template text
    ///     only — see `MacroDocument.propagatingCase`.
  public static func expand(
        content: String,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        selectedText: String = "",
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:]
    ) -> MacroExpansionResult {
        expand(
            content: content,
            fillValues: fillValues,
            lookup: lookup,
            clipboardText: clipboardText,
            selectedText: selectedText,
            now: now,
            templateEngine: templateEngine,
            environment: .default,
            context: context,
            caseShape: caseShape,
            captures: captures
        )
    }

    /// An omitted context starts a new operation, even when content and timing match another
    /// expansion. Repeated preparation explicitly passes the original context.
  public static func expand(
        content: String,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        selectedText: String = "",
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        environment: MacroEnvironment,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:]
    ) -> MacroExpansionResult {
        guard content.utf16.prefix(MacroDocument.maximumUTF16 + 1).count <= MacroDocument.maximumUTF16 else {
            return MacroExpansionResult(text: "", cursorOffset: nil, trailingKeys: [], fillFields: [], needsFillIn: false, failure: .sizeLimit)
        }
        let context = context ?? MacroRenderContext(
            clipboardText: clipboardText ?? (NSPasteboard.general.string(forType: .string) ?? ""),
            selectedText: selectedText,
            now: now,
            environment: environment,
            captures: captures
        )
        let clipboardSnapshot = context.clipboardText
        let selectionSnapshot = context.selectedText
        let now = context.now
        let environment = context.environment

        let tokens: [MacroToken]
        switch context.tokens(for: content, lookup: lookup) {
        case .success(let compiled): tokens = compiled
        case .failure(let reason):
            return MacroExpansionResult(text: "", cursorOffset: nil, trailingKeys: [], fillFields: [], needsFillIn: false, failure: reason)
        }
        let rawFields = MacroParser.fillFields(in: tokens)
        let fields = evaluateFillFields(rawFields, context: context, templateEngine: templateEngine)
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

        let evaluatedDefaults = Dictionary(
            uniqueKeysWithValues: fields.compactMap { field -> (Int, String)? in
                guard field.kind == .text || field.kind == .area else { return nil }
                return (field.id, field.defaultValue)
            }
        )

        let teResult = MacroParser.renderDocument(
            tokens: tokens,
            fillValues: fillValues,
            evaluatedDefaults: evaluatedDefaults,
            clipboard: clipboardSnapshot,
            selectedText: selectionSnapshot,
            now: now,
            environment: environment
        )
        let document = templateEngine.render(
            teResult.document,
            currentDate: now,
            clipboardText: clipboardSnapshot,
            selectedText: selectionSnapshot,
            environment: environment
        ).propagatingCase(caseShape, locale: environment.locale)
        let mustacheResult = templateEngine.result(document)

        return MacroExpansionResult(
            text: mustacheResult.text,
            cursorOffset: mustacheResult.cursorOffset,
            trailingKeys: document.failure == nil ? document.orderedKeyNames() : [],
            fillFields: fields,
            needsFillIn: needsFillIn,
            failure: mustacheResult.failure,
            literalRanges: document.failure == nil ? document.literals : [],
            segments: document.failure == nil ? document.segments() : [],
            hasInlineKey: document.failure == nil ? teResult.hasInlineKey : false
        )
    }

    /// Side-effect-free live preview for an in-progress fill-in expansion.
    ///
    /// Reuses `context`'s frozen date, clipboard snapshot, compiled tokens, and volatile memo
    /// while peeking `%counter:%` / `{{counter:}}` values instead of incrementing them.
    public static func preview(
        content: String,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        selectedText: String = "",
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:]
    ) -> FillInPreview {
        preview(
            content: content,
            fillValues: fillValues,
            lookup: lookup,
            clipboardText: clipboardText,
            selectedText: selectedText,
            now: now,
            templateEngine: templateEngine,
            environment: .default,
            context: context,
            caseShape: caseShape,
            captures: captures
        )
    }

    public static func preview(
        content: String,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        selectedText: String = "",
        now: Date = Date(),
        templateEngine: DynamicTemplateEngine = .shared,
        environment: MacroEnvironment,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:]
    ) -> FillInPreview {
        guard content.utf16.prefix(MacroDocument.maximumUTF16 + 1).count <= MacroDocument.maximumUTF16 else {
            return FillInPreview(text: "", failure: .sizeLimit)
        }
        let context = context ?? MacroRenderContext(
            clipboardText: clipboardText ?? "",
            selectedText: selectedText,
            now: now,
            environment: environment,
            captures: captures
        )
        let tokens: [MacroToken]
        switch context.tokens(for: content, lookup: lookup) {
        case .success(let compiled): tokens = compiled
        case .failure(let reason):
            return FillInPreview(text: "", failure: reason)
        }

        var previewEnvironment = context.environment
        previewEnvironment.peekCounters = true
        previewEnvironment.scriptResolver = nil
        previewEnvironment.rendersScriptPlaceholders = true

        let teResult = MacroParser.renderDocument(
            tokens: tokens,
            fillValues: fillValues,
            clipboard: context.clipboardText,
            selectedText: context.selectedText,
            now: context.now,
            environment: previewEnvironment
        )
        let document = templateEngine.render(
            teResult.document,
            currentDate: context.now,
            clipboardText: context.clipboardText,
            selectedText: context.selectedText,
            environment: previewEnvironment
        ).propagatingCase(caseShape, locale: previewEnvironment.locale)
        let mustacheResult = templateEngine.result(document)

        return FillInPreview(
            text: mustacheResult.text,
            fieldRanges: document.failure == nil ? document.groupedFieldRanges() : [:],
            failure: mustacheResult.failure
        )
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
