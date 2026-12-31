import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

/// On-device Tool routing for natural-language palette queries.
///
/// Prefer tools (`resolveDate`, `runMacro`, `findSnippet`) over a `@Generable`
/// classifier so the model cannot invent IDs. Guarded by `AIPreferences.isSemanticRoutingEnabled`,
/// ~250 ms debounce, and a single-flight latch so typing never starves transforms.
///
/// Everything except the model call itself runs through `route(query:engine:)` with an
/// injected engine, so the gates, the latch, the staleness guard and the trust boundary are
/// all reachable in tests without a model — the same split `SnippetTagSuggester` uses.
public enum PaletteToolRouter {
    public static let debounceMilliseconds: Int = 250

    /// Longest a routing round trip may take before the row is abandoned.
    ///
    /// The caller returns by the deadline plus a short cancellation grace. An engine that
    /// ignores cancellation retains admission until it exits, keeping resource use bounded.
    public static let timeoutSeconds: Double = 8

    /// Longest text a routed row will carry. The palette shows one line; anything longer is
    /// the model having written prose instead of calling a tool, which is not a result.
    public static let maximumResultCharacters = 400

    /// A resolved answer, tagged with the query it was computed for.
    ///
    /// The query travels with the result because routing is asynchronous and debounced: by
    /// the time an answer lands the user has usually typed more, and a row answering an
    /// older query is worse than no row at all.
    public struct Routed: Equatable, Sendable {
        public let query: String
        public let text: String
        /// Set only by `LappiRouteAdmission`, and only from a `model_answered` reading. It
        /// annotates the row's subtitle; it never changes `text` and never creates a row.
        public let lappiNote: LappiNote?

        public init(query: String, text: String, lappiNote: LappiNote? = nil) {
            self.query = query
            self.text = text
            self.lappiNote = lappiNote
        }
    }

    /// Whether Lappi's answered route matches the tool routing actually ran.
    public enum LappiNote: String, Equatable, Sendable {
        case agrees
        case differs
    }

    /// Reports a tool's name when the routing session calls it.
    public typealias ToolCallObserver = @Sendable (String) -> Void

    public typealias RoutingEngine = @Sendable (String) async throws -> String

    /// A tool recognized the call but will not invent a result. `route` drops the throw.
    public enum Refusal: Error, Equatable, Sendable {
        case unrecognizedDate
        case unknownOperation
        /// The text to transform is not in the user's phrase, so the model wrote it.
        case inventedText
    }

    /// Formatted date when `parseTypedQuery` or `parseRelativeDayQuery` accepts `phrase`.
    ///
    /// `format` is the tool's optional preset and is not applied: a hit keeps the format the
    /// parser already chose, and a miss is nil rather than today in that preset.
    public static func resolveDatePhrase(phrase: String, format _: String?) -> String? {
        let phrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        if let typed = CommandPaletteCatalog.parseTypedQuery(phrase) {
            switch typed {
            case .relativeDays(let days, let fmt, _):
                return CommandPaletteCatalog.resolveDate(.offsetDays(days, format: fmt))
            case .relativeOffset(let offset, let fmt, _):
                return CommandPaletteCatalog.resolveDate(.offset(offset, format: fmt))
            default:
                break
            }
        }
        if let relative = CommandPaletteCatalog.parseRelativeDayQuery(phrase) {
            return CommandPaletteCatalog.resolveDate(
                .offsetDays(relative.days, format: relative.format)
            )
        }
        return nil
    }

    /// The text operation `operation` names, applied to `text`. An unknown id is nil —
    /// never `text` echoed back.
    public static func runMacro(operation: String, text: String) -> String? {
        guard let op = PaletteTextOp.resolved(from: operation) else { return nil }
        return PaletteTextOps.apply(op, to: text)
    }

    /// Whether the text a macro is asked to transform came from the user's phrase. The operation
    /// itself is real code, but on text the model made up its result is still the model's prose.
    static func isAuthored(text: String, query: String) -> Bool {
        func folded(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        let text = folded(text)
        return !text.isEmpty && folded(query).contains(text)
    }

    /// The one tool result a session's reply stands for, or `nil` when it stands for none.
    ///
    /// The reply itself is never the row: without a tool call it is the model's own answer, and
    /// with one it may wrap the result in prose. It only picks between results when the model
    /// called several tools.
    static func toolResult(for reply: String, among results: [String]) -> String? {
        func key(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
        let distinct = Set(results.filter { !key($0).isEmpty })
        if distinct.count == 1 { return distinct.first }
        return distinct.first { key($0) == key(reply) }
    }

    /// Whether this query is worth a model round trip.
    public static func shouldAttemptRouting(
        query: String,
        sourceAppBundleID: String? = nil,
        pageHost: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        appRuleStore: AppRuleStore = .shared
    ) -> Bool {
        guard AIPreferences.isEnabled, AIPreferences.isSemanticRoutingEnabled else { return false }
        if appRuleStore.resolvedAIEgressPolicy(
            for: sourceAppBundleID,
            pageHost: pageHost,
            windowTitle: windowTitle,
            browserURL: browserURL
        ) == .blockAI {
            return false
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return false }
        // Past the ranking cap it is a paste, not a question. Refusing here also keeps the
        // routed row's staleness check honest: `buildRows` compares against a clamped query,
        // so a routed answer to an unclamped one could never match it anyway.
        guard trimmed.count <= CommandPaletteCatalog.maximumQueryCharacters else { return false }
        // Typed prefixes already have deterministic handlers.
        if trimmed.hasPrefix("=") || trimmed.hasPrefix(">") { return false }
        return true
    }

    /// Serializes routing so a fast typist cannot stack model calls, and so routing never
    /// competes with an AI transform the user explicitly asked for. Its own instance: tag
    /// suggestion has a separate one and the two must not block each other.
    static let latch = SingleFlightLatch()

    /// Nothing the model returns is trusted as a row.
    ///
    /// The tools resolve through `DateFormatLibrary` / `PaletteTextOps` / `SnippetSearch`, so
    /// a *tool result* is always real, and `toolResult(for:among:)` keeps the production engine
    /// to those. This guards any engine: multi-line or overlong output is prose, not an answer.
    static func sanitize(_ raw: String) -> String? {
        let collapsed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        guard !collapsed.contains(where: \.isNewline) else { return nil }
        guard collapsed.count <= maximumResultCharacters else { return nil }
        return collapsed
    }

    /// Best-effort. Returns `nil` for every failure — gates closed, latch busy, model refusal,
    /// prose instead of a tool call — because the palette's offline ranking is the primary
    /// answer and routing is only ever an addition to it.
    ///
    /// A `nil` engine means "no model available here" and is the normal state below macOS 26.
    public static func route(
        query: String,
        engine: RoutingEngine?,
        timeout: Double = timeoutSeconds,
        sourceAppBundleID: String? = nil,
        pageHost: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        appRuleStore: AppRuleStore = .shared
    ) async -> Routed? {
        guard let engine,
              shouldAttemptRouting(
                  query: query,
                  sourceAppBundleID: sourceAppBundleID,
                  pageHost: pageHost,
                  windowTitle: windowTitle,
                  browserURL: browserURL,
                  appRuleStore: appRuleStore
              ) else {
            return nil
        }
        let trimmed = CommandPaletteCatalog.boundedQuery(query)
        do {
            let raw: String? = try await latch.run(timeout: timeout) { try await engine(trimmed) }
            try Task.checkCancellation()
            return raw.flatMap(sanitize).map { Routed(query: trimmed, text: $0) }
        } catch {
            DevTypeLog.store.debug(
                "[AI] palette routing declined \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return nil
        }
    }

    #if canImport(FoundationModels)
    /// Tool definitions the session may call. Implementations resolve through
    /// `DateFormatLibrary` / `CommandPaletteCatalog` / `SnippetSearch` — never guess IDs.
    @available(macOS 26.0, *)
    public struct ResolveDateTool: Tool {
        public let name = "resolveDate"
        public let description = "Resolve a relative or named date phrase into a formatted date string."

        @Generable
        public struct Arguments {
            @Guide(description: "Natural-language date phrase, e.g. 'next friday' or '+3w'.")
            public var phrase: String
            @Guide(description: "Optional format preset: medium, full, iso, time, datetime.")
            public var format: String?
        }

        public let onCall: ToolCallObserver?
        let results: ToolResults?

        public init(onCall: ToolCallObserver? = nil) {
            self.init(onCall: onCall, results: nil)
        }

        init(onCall: ToolCallObserver?, results: ToolResults?) {
            self.onCall = onCall
            self.results = results
        }

        public func call(arguments: Arguments) async throws -> String {
            onCall?(name)
            guard let resolved = PaletteToolRouter.resolveDatePhrase(
                phrase: arguments.phrase,
                format: arguments.format
            ) else {
                throw PaletteToolRouter.Refusal.unrecognizedDate
            }
            results?.append(resolved)
            return resolved
        }
    }

    @available(macOS 26.0, *)
    public struct RunMacroTool: Tool {
        public let name = "runMacro"
        public let description = "Run a built-in palette text operation on the supplied text."

        @Generable
        public struct Arguments {
            @Guide(description: "Operation id such as upper, lower, sortLines, base64Encode.")
            public var operation: String
            @Guide(description: "Input text to transform.")
            public var text: String
        }

        public let onCall: ToolCallObserver?
        /// The user's phrase, which the text must come from. `nil` accepts any text.
        let query: String?
        let results: ToolResults?

        public init(onCall: ToolCallObserver? = nil) {
            self.init(onCall: onCall, query: nil, results: nil)
        }

        init(onCall: ToolCallObserver?, query: String?, results: ToolResults?) {
            self.onCall = onCall
            self.query = query
            self.results = results
        }

        public func call(arguments: Arguments) async throws -> String {
            onCall?(name)
            if let query, !PaletteToolRouter.isAuthored(text: arguments.text, query: query) {
                throw PaletteToolRouter.Refusal.inventedText
            }
            guard let transformed = PaletteToolRouter.runMacro(
                operation: arguments.operation,
                text: arguments.text
            ) else {
                throw PaletteToolRouter.Refusal.unknownOperation
            }
            results?.append(transformed)
            return transformed
        }
    }

    @available(macOS 26.0, *)
    public struct FindSnippetTool: Tool {
        public let name = "findSnippet"
        public let description = "Find the best matching snippet trigger for a search phrase."

        @Generable
        public struct Arguments {
            @Guide(description: "Search phrase for the snippet library.")
            public var query: String
        }

        public let groupsProvider: @Sendable () -> [SnippetGroup]
        /// Library revision matching whatever `groupsProvider` returns, so the search index
        /// cache can identify it without hashing every snippet. `nil` means "unknown", which
        /// falls back to the content fingerprint.
        public let revisionProvider: @Sendable () -> UInt64?
        /// Identity of the library `revisionProvider` counts in. A revision means nothing
        /// without it, so `nil` still falls back to the content fingerprint.
        public let libraryIDProvider: @Sendable () -> UUID?
        public let onCall: ToolCallObserver?
        let results: ToolResults?

        public init(
            groupsProvider: @escaping @Sendable () -> [SnippetGroup] = { SnippetStore.shared.loadGroups() },
            revisionProvider: @escaping @Sendable () -> UInt64? = { nil },
            libraryIDProvider: @escaping @Sendable () -> UUID? = { nil },
            onCall: ToolCallObserver? = nil
        ) {
            self.init(
                groupsProvider: groupsProvider,
                revisionProvider: revisionProvider,
                libraryIDProvider: libraryIDProvider,
                onCall: onCall,
                results: nil
            )
        }

        init(
            groupsProvider: @escaping @Sendable () -> [SnippetGroup],
            revisionProvider: @escaping @Sendable () -> UInt64? = { nil },
            libraryIDProvider: @escaping @Sendable () -> UUID? = { nil },
            onCall: ToolCallObserver?,
            results: ToolResults?
        ) {
            self.groupsProvider = groupsProvider
            self.revisionProvider = revisionProvider
            self.libraryIDProvider = libraryIDProvider
            self.onCall = onCall
            self.results = results
        }

        public func call(arguments: Arguments) async throws -> String {
            onCall?(name)
            let hits = SnippetSearch.run(
                query: arguments.query,
                in: SnippetDocument(groups: groupsProvider()).groups,
                includeDisabled: false,
                limit: 1,
                revision: revisionProvider(),
                libraryID: libraryIDProvider()
            )
            guard let hit = hits.first else { return "" }
            results?.append(hit.snippet.triggerKeyword)
            return hit.snippet.triggerKeyword
        }
    }

    /// Builds the tool list for a routing session. Callers must still debounce and
    /// respect the AI transform single-flight latch before creating a session.
    @available(macOS 26.0, *)
    public static func makeTools(
        groupsProvider: @escaping @Sendable () -> [SnippetGroup] = { SnippetStore.shared.loadGroups() },
        onToolCalled: ToolCallObserver? = nil
    ) -> [any Tool] {
        makeTools(groupsProvider: groupsProvider, onToolCalled: onToolCalled, query: nil, results: nil)
    }

    @available(macOS 26.0, *)
    private static func makeTools(
        groupsProvider: @escaping @Sendable () -> [SnippetGroup],
        onToolCalled: ToolCallObserver?,
        query: String?,
        results: ToolResults?
    ) -> [any Tool] {
        [
            ResolveDateTool(onCall: onToolCalled, results: results),
            RunMacroTool(onCall: onToolCalled, query: query, results: results),
            FindSnippetTool(groupsProvider: groupsProvider, onCall: onToolCalled, results: results),
        ]
    }

    /// The production engine, or `nil` when this Mac cannot serve one.
    ///
    /// Availability and locale are checked here rather than inside the returned closure so an
    /// unusable model reads as "no engine" — the same state as running below macOS 26 — and
    /// takes the identical path through `route`.
    @available(macOS 26.0, *)
    public static func foundationModelsEngine(
        groupsProvider: @escaping @Sendable () -> [SnippetGroup] = { SnippetStore.shared.loadGroups() },
        onToolCalled: ToolCallObserver? = nil
    ) -> RoutingEngine? {
        let probe = SystemLanguageModel(
            useCase: .general,
            guardrails: .permissiveContentTransformations
        )
        guard probe.isAvailable else { return nil }
        guard probe.supportsLocale(.current) else { return nil }

        return { query in
            let model = SystemLanguageModel(
                useCase: .general,
                guardrails: .permissiveContentTransformations
            )
            let results = ToolResults()
            let session = LanguageModelSession(
                model: model,
                tools: makeTools(
                    groupsProvider: groupsProvider,
                    onToolCalled: onToolCalled,
                    query: query,
                    results: results
                ),
                instructions: routingInstructions
            )
            // Greedy: routing is classification, so the same query must route the same way
            // twice. A palette row that changes between keystrokes reads as a bug.
            let response = try await session.respond(
                to: query,
                options: GenerationOptions(sampling: .greedy)
            )
            return toolResult(for: response.content, among: results.values) ?? ""
        }
    }
    #endif

    /// What the tools of one routing session returned. The session may call them concurrently.
    final class ToolResults: @unchecked Sendable {
        private let lock = UnfairLock()
        private var stored: [String] = []

        func append(_ result: String) {
            lock.withLock { stored.append(result) }
        }

        var values: [String] {
            lock.withLock { stored }
        }
    }

    /// Deliberately narrow. The tools resolve through real code and cannot invent an id, and a
    /// reply that no tool backs is dropped by `toolResult(for:among:)`.
    static let routingInstructions = """
        You turn a short phrase typed into a text-expander palette into a concrete result.
        Call exactly one of the provided tools and reply with only that tool's result.
        Reply with an empty string if no tool fits the phrase.
        Never explain, never add punctuation of your own, never answer from your own knowledge.
        """
}
