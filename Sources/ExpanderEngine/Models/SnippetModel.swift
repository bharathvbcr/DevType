import Foundation

// MARK: - Expansion policy

/// How a snippet or group decides when a trigger fires and what happens to the trailing delimiter.
public enum ExpansionDelimiterMode: String, Codable, Hashable, CaseIterable, Sendable {
    /// Fire the moment the final character of the trigger is typed (no delimiter required).
    case immediate
    /// Wait for a delimiter from the group's `DelimiterSet`, then keep (re-insert) it after expansion.
    case keepDelimiter
    /// Wait for a delimiter from the group's `DelimiterSet` and discard (swallow) it.
    case abandonDelimiter

    /// True when the trigger must be followed by a delimiter before firing.
    public var requiresDelimiter: Bool { self != .immediate }

    /// True when the triggering delimiter must be preserved after the replacement is injected.
    public var keepsDelimiter: Bool { self == .keepDelimiter }
}

/// Characters that qualify as a trailing delimiter when `ExpansionDelimiterMode.requiresDelimiter` is true.
public enum DelimiterSet: Hashable, Sendable {
    /// Any non-word character (`!AbbreviationMatcher.isWordCharacter`).
    case allNonWord
    /// Whitespace and line-break characters only (Space, Tab, Return/Enter).
    /// Prevents `.` or `/` in code paths and method chains from triggering expansion.
    case whitespaceOnly
    /// Explicit set of delimiter characters supplied by the user.
    case custom(String)

    public func contains(_ character: Character) -> Bool {
        switch self {
        case .allNonWord:
            return !AbbreviationMatcher.isWordCharacter(character)
        case .whitespaceOnly:
            return Self.isWhitespaceDelimiter(character)
        case .custom(let characters):
            return characters.contains(character)
        }
    }

    public static func isWhitespaceDelimiter(_ character: Character) -> Bool {
        character == " " || character == "\t" || character == "\n" || character == "\r"
            || character.isWhitespace || character.isNewline
    }
}

extension DelimiterSet: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case characters
    }

    private enum Kind: String, Codable {
        case allNonWord
        case whitespaceOnly
        case custom
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .allNonWord:
            try c.encode(Kind.allNonWord, forKey: .kind)
        case .whitespaceOnly:
            try c.encode(Kind.whitespaceOnly, forKey: .kind)
        case .custom(let characters):
            try c.encode(Kind.custom, forKey: .kind)
            try c.encode(characters, forKey: .characters)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .allNonWord
        switch kind {
        case .allNonWord:
            self = .allNonWord
        case .whitespaceOnly:
            self = .whitespaceOnly
        case .custom:
            let characters = try c.decodeIfPresent(String.self, forKey: .characters) ?? ""
            self = .custom(characters)
        }
    }
}

/// Precompiled, allocation-free lookup table for `DelimiterSet`, built once inside
/// `SnippetMatchSnapshot` / `AbbreviationMatcher` so the CGEventTap hot path never allocates.
public struct CompiledDelimiterSet: Equatable, Hashable, Sendable {
    private enum Storage: Equatable, Hashable, Sendable {
        case allNonWord
        case whitespaceOnly
        case custom(asciiLow: UInt64, asciiHigh: UInt64, nonASCII: Set<Character>)
    }

    private let storage: Storage

    public init(_ set: DelimiterSet) {
        switch set {
        case .allNonWord:
            self.storage = .allNonWord
        case .whitespaceOnly:
            self.storage = .whitespaceOnly
        case .custom(let characters):
            var low: UInt64 = 0
            var high: UInt64 = 0
            var nonASCII: Set<Character> = []
            for character in characters {
                if let ascii = character.asciiValue {
                    if ascii < 64 {
                        low |= (UInt64(1) &<< UInt64(ascii))
                    } else {
                        high |= (UInt64(1) &<< UInt64(ascii - 64))
                    }
                } else {
                    nonASCII.insert(character)
                }
            }
            self.storage = .custom(asciiLow: low, asciiHigh: high, nonASCII: nonASCII)
        }
    }

    public func contains(_ character: Character) -> Bool {
        switch storage {
        case .allNonWord:
            return !AbbreviationMatcher.isWordCharacter(character)
        case .whitespaceOnly:
            return DelimiterSet.isWhitespaceDelimiter(character)
        case .custom(let low, let high, let nonASCII):
            if let ascii = character.asciiValue {
                if ascii < 64 {
                    return (low & (UInt64(1) &<< UInt64(ascii))) != 0
                } else {
                    return (high & (UInt64(1) &<< UInt64(ascii - 64))) != 0
                }
            }
            return nonASCII.contains(character)
        }
    }
}

/// Group-level default expansion mode and delimiter character set.
public struct ExpansionPolicy: Codable, Hashable, Sendable {
    public var delimiterMode: ExpansionDelimiterMode
    public var delimiterSet: DelimiterSet

    public static let `default` = ExpansionPolicy(
        delimiterMode: .abandonDelimiter,
        delimiterSet: .allNonWord
    )

    public init(
        delimiterMode: ExpansionDelimiterMode = .abandonDelimiter,
        delimiterSet: DelimiterSet = .allNonWord
    ) {
        self.delimiterMode = delimiterMode
        self.delimiterSet = delimiterSet
    }

    private enum CodingKeys: String, CodingKey {
        case delimiterMode
        case delimiterSet
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        delimiterMode = try c.decodeIfPresent(ExpansionDelimiterMode.self, forKey: .delimiterMode) ?? .abandonDelimiter
        delimiterSet = try c.decodeIfPresent(DelimiterSet.self, forKey: .delimiterSet) ?? .allNonWord
    }
}

/// How a snippet or group matches trigger casing and adapts expansion output case.
public enum CaseMatchingMode: String, Codable, Hashable, CaseIterable, Sendable {
    /// Trigger must match the exact stored casing; output case is never adapted.
    case caseSensitive
    /// Trigger matches regardless of case; output keeps its stored casing.
    case ignoreCase
    /// Trigger matches regardless of case and shapes output to match the typed trigger's case
    /// (`sig` / `Sig` / `SIG`).
    case adaptToCase

    public var isCaseSensitive: Bool { self == .caseSensitive }

    public var propagateCase: Bool { self == .adaptToCase }

    public init(isCaseSensitive: Bool, propagateCase: Bool) {
        if isCaseSensitive {
            self = .caseSensitive
        } else if propagateCase {
            self = .adaptToCase
        } else {
            self = .ignoreCase
        }
    }
}

public struct SnippetModel: Codable, Identifiable, Hashable {
    public let id: UUID
    public var title: String
    /// Optional display label (TextExpander import). Falls back to `title` when empty.
    public var label: String
    /// How a snippet may be invoked: either by typing its trigger and searching Command Palette,
    /// or strictly via Command Palette / explicit search without typed expansion.
    public enum InvocationMode: String, Codable, Hashable, CaseIterable, Sendable {
        /// Expands on typed trigger (when non-empty) and appears in Command Palette search.
        case typedAndSearch
        /// Never expands on typing; remains searchable in Command Palette and retains any stored
        /// `triggerKeyword` without participating in matching, conflicts, or group affix composition.
        case searchOnly
    }

    public var triggerKeyword: String
    /// Controls whether this snippet participates in typed trigger expansion. Backward-compatible
    /// via `decodeIfPresent` (defaults to `.typedAndSearch`) and omitted on encode when `.typedAndSearch`.
    public var invocationMode: InvocationMode
    /// Maximum number of secondary trigger aliases allowed per snippet.
    public static let maxTriggerAliases = 16
    /// Optional secondary literal triggers that expand this same snippet (for example from an
    /// Espanso `triggers:` list). Backward-compatible via `decodeIfPresent` (defaults to `[]`) and
    /// omitted on encode when empty. Disallowed and cleared for secrets, regex triggers, and
    /// parameterized triggers.
    public var triggerAliases: [String] {
        didSet {
            if isSecret || isRegexTrigger || isParameterizedTrigger, !triggerAliases.isEmpty {
                triggerAliases = []
                return
            }
            let normalized = Self.normalizedTriggerAliases(triggerAliases, primary: triggerKeyword)
            if normalized != triggerAliases { triggerAliases = normalized }
        }
    }

    /// The one normalizer for stored aliases (init, decode and every assignment): trimmed,
    /// non-empty, distinct from the primary trigger and from one another, in stored order, and
    /// capped at `maxTriggerAliases`. A hand-edited or imported library cannot carry more
    /// aliases than the editor and matcher budget for.
    public static func normalizedTriggerAliases(_ aliases: [String], primary: String) -> [String] {
        var result: [String] = []
        var seen: Set<String> = [primary]
        for alias in aliases {
            guard result.count < maxTriggerAliases else { break }
            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// True when `triggerKeyword` uses structured parameterized placeholders (e.g. `:pr{num:digits}`).
    /// Backward-compatible via `decodeIfPresent` (defaults to `false`). Always `false` for secrets.
    /// Mutually exclusive with `isRegexTrigger`: setting either one on clears the other.
    public var isParameterizedTrigger: Bool {
        didSet {
            if isParameterizedTrigger {
                if isRegexTrigger { isRegexTrigger = false }
                if !triggerAliases.isEmpty { triggerAliases = [] }
            }
        }
    }

    public var replacementText: String
    public var isCaseSensitive: Bool
    /// Enhancement plan 1.4: the expansion takes the case the trigger was typed in (`sig` / `Sig` /
    /// `SIG`). Only honoured while `isCaseSensitive` is false — see `TriggerCaseShape`. Applies to
    /// the template text alone, never to fill-in values, clipboard contents or generated values.
    public var propagateCase: Bool
    /// Per-snippet case-matching mode override. `nil` inherits the parent group's `caseMode`
    /// (or preserves legacy per-snippet `isCaseSensitive` / `propagateCase` when the group has none).
    public var caseModeOverride: CaseMatchingMode?
    /// Transient group case mode folded by `SnippetStore.expandableSnippets(in:)`. Never persisted
    /// and excluded from `Equatable`/`Hashable` so stored-model equality is unaffected by folding.
    public var foldedGroupCaseMode: CaseMatchingMode?
    /// Storage format for `replacementText` when `isPlainText` is `false`.
    /// `replacementText` always stays a plain UTF-8 string with zero binary/base64 payloads;
    /// `.rtfd` snippets store their styled text and inline attachments in a managed package
    /// referenced by `rtfdPath`.
    public enum ContentFormat: String, Codable, Hashable, Sendable {
        case plainText
        case markdown
        case rtfd
    }

    /// Legacy word-boundary flag, retained and written on encode for downgrade compatibility.
    public var requireWordBoundary: Bool
    /// Per-snippet delimiter mode override. `nil` inherits the parent group's `ExpansionPolicy`.
    public var delimiterModeOverride: ExpansionDelimiterMode?
    /// Transient group policy folded by `SnippetStore.expandableSnippets(in:)`. Never persisted
    /// and excluded from `Equatable`/`Hashable` so stored-model equality is unaffected by folding.
    public var foldedExpansionPolicy: ExpansionPolicy?
    /// The trigger(s) the user stored and the ones `SnippetStore.expandableSnippets(in:)` composed
    /// from them with the group's trigger affixes.
    public struct FoldedGroupAffixes: Hashable, Sendable {
        public let storedTrigger: String
        public let composedTrigger: String
        public let storedAliases: [String]
        public let composedAliases: [String]

        public init(
            storedTrigger: String,
            composedTrigger: String,
            storedAliases: [String] = [],
            composedAliases: [String] = []
        ) {
            self.storedTrigger = storedTrigger
            self.composedTrigger = composedTrigger
            self.storedAliases = storedAliases
            self.composedAliases = composedAliases
        }
    }

    /// Transient: set only on the matcher's copy whose `triggerKeyword` (and `triggerAliases`)
    /// carries composed group affixes. Both are persisted fields, so encoding and `SnippetDocument`
    /// write the stored triggers back through `unfoldingGroupAffixes`; a composed copy that reached
    /// a save would otherwise gain the prefix again on every load. Never persisted; excluded from
    /// equality.
    public var foldedGroupAffixes: FoldedGroupAffixes?

    /// Transient: runtime mount origin metadata propagated from a mounted `SnippetGroup`.
    /// Never persisted into JSON and excluded from `Equatable`/`Hashable`.
    public var mountOrigin: SnippetGroup.MountOrigin?

    /// True when this snippet comes from a read-only mounted folder; edits must be refused.
    public var isReadOnly: Bool { mountOrigin?.isReadOnly ?? false }

    /// This snippet as stored: while `triggerKeyword` (and `triggerAliases`) are still the composed
    /// triggers, the user's own triggers. A trigger edited after folding is kept as edited.
    public var unfoldingGroupAffixes: SnippetModel {
        guard let folded = foldedGroupAffixes else { return self }
        var stored = self
        if stored.triggerKeyword == folded.composedTrigger {
            stored.triggerKeyword = folded.storedTrigger
        }
        if stored.triggerAliases == folded.composedAliases {
            stored.triggerAliases = folded.storedAliases
        }
        stored.foldedGroupAffixes = nil
        return stored
    }

    public var isPlainText: Bool
    /// Optional content format. Only an explicit `.markdown` compiles Markdown at expansion:
    /// `isPlainText == false` existed before Markdown support and expanded as plain text, so a
    /// library written then (no `contentFormat`) must keep expanding as plain text.
    public var contentFormat: ContentFormat?
    public var enabled: Bool
    /// File name of an attached image inside `ImageAttachmentStore` (empty = text snippet).
    public var imagePath: String
    /// File name of a managed `.rtfd` package inside `RichTextDocumentStore` (empty = not RTFD).
    public var rtfdPath: String
    public var createdAt: Date
    public var updatedAt: Date
    /// Legacy in-library usage counter. Live counts now live in `UsageStatsStore`
    /// (§1.5); this field is retained so existing JSON keeps decoding and so the
    /// sidecar can be seeded from it on first load.
    public var usageCount: Int
    /// §4.4: Free-form tags for organization / filtering. Backward-compatible (defaults to empty).
    public var tags: [String]
    /// Explicitly pinned favorite snippet. Backward-compatible via `decodeIfPresent` (defaults to `false`).
    public var isPinned: Bool
    /// §4.4: Bundle IDs this snippet is limited to. Empty = available everywhere.
    public var includeApps: [String]
    /// §4.4: Bundle IDs this snippet is suppressed in. Takes precedence over `includeApps`.
    public var excludeApps: [String]
    /// Window-title patterns this snippet is limited to. Empty = any window title.
    public var includeWindowTitles: [String]
    /// Window-title patterns this snippet is suppressed in. Takes precedence over `includeWindowTitles`.
    public var excludeWindowTitles: [String]
    /// Linear-time regex window-title patterns this snippet is limited to. Backward-compatible via `decodeIfPresent`.
    public var includeWindowTitleRegexes: [String]
    /// Linear-time regex window-title patterns this snippet is suppressed in. Backward-compatible via `decodeIfPresent`.
    public var excludeWindowTitleRegexes: [String]
    /// Browser URL patterns this snippet is limited to. Empty = any URL.
    public var includeURLs: [String]
    /// Browser URL patterns this snippet is suppressed in. Takes precedence over `includeURLs`.
    public var excludeURLs: [String]
    /// Linear-time regex executable-path patterns (`filter_exec`) this snippet is limited to.
    public var includeExecPatterns: [String]
    /// Linear-time regex executable-path patterns (`filter_exec`) this snippet is suppressed in.
    public var excludeExecPatterns: [String]
    /// Transient group window-title includes folded by `SnippetStore.expandableSnippets(in:)` when
    /// both group and snippet specify non-empty title includes. Never persisted; excluded from equality.
    public var foldedGroupIncludeWindowTitles: [String]?
    /// Transient group regex window-title includes folded by `SnippetStore.expandableSnippets(in:)`.
    /// Never persisted; excluded from equality.
    public var foldedGroupIncludeWindowTitleRegexes: [String]?
    /// Transient group URL includes folded by `SnippetStore.expandableSnippets(in:)` when
    /// both group and snippet specify non-empty URL includes. Never persisted; excluded from equality.
    public var foldedGroupIncludeURLs: [String]?
    /// Transient group exec-path regex includes folded by `SnippetStore.expandableSnippets(in:)`.
    /// Never persisted; excluded from equality.
    public var foldedGroupIncludeExecPatterns: [String]?
    /// Multi-layer conjunctive window-title allowlists folded from active ancestor groups.
    /// Every layer must match (within each layer, any literal OR any regex satisfies it).
    /// Never persisted; excluded from equality.
    public var foldedGroupIncludeWindowTitleLayers: [FoldedWindowTitleIncludeLayer]
    /// Multi-layer conjunctive URL allowlists folded from active ancestor groups.
    /// Never persisted; excluded from equality.
    public var foldedGroupIncludeURLLayers: [[String]]
    /// Multi-layer conjunctive executable-path regex allowlists folded from active ancestor groups.
    /// Never persisted; excluded from equality.
    public var foldedGroupIncludeExecPatternLayers: [[String]]
    /// On-device AI transform kind id (empty = plain snippet). Backward-compatible via `decodeIfPresent`.
    public var aiTransform: String
    /// When `true`, `triggerKeyword` is compiled as a linear-time NFA/PikeVM regular expression
    /// rather than a static literal trigger. Backward-compatible via `decodeIfPresent` (defaults to `false`).
    /// Secret snippets (`isSecret == true`) are never eligible for regex triggers.
    /// Mutually exclusive with `isParameterizedTrigger`: setting either one on clears the other.
    public var isRegexTrigger: Bool {
        didSet {
            if isRegexTrigger {
                if isParameterizedTrigger { isParameterizedTrigger = false }
                if !triggerAliases.isEmpty { triggerAliases = [] }
            }
        }
    }

    /// When `true`, this snippet opts out of inherited group `triggerPrefix` and `triggerSuffix`
    /// affixes and expands on its literal `triggerKeyword`. Backward-compatible via `decodeIfPresent`
    /// (defaults to `false`).
    public var ignoreGroupAffixes: Bool

    /// The trigger is a literal key: neither a regex nor a parameterized template. Only literal
    /// triggers can duplicate, case-shadow or prefix-shadow one another, or be nested by name.
    public var isLiteralTrigger: Bool { !isRegexTrigger && !isParameterizedTrigger }

    /// Normalized list of all triggers for this snippet: `triggerKeyword` (when non-empty)
    /// followed by unique non-empty aliases in stored order. Secrets, regex triggers, and
    /// parameterized triggers never expose aliases.
    public var allTriggers: [String] {
        var result: [String] = []
        var seen: Set<String> = []
        if !triggerKeyword.isEmpty {
            result.append(triggerKeyword)
            seen.insert(triggerKeyword)
        }
        guard !isSecret, isLiteralTrigger else { return result }
        for alias in triggerAliases {
            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// The replacement text lives in the keychain (`SecretStore`), not in this struct.
    ///
    /// `replacementText` is empty for a secret both on disk and in memory: it is fetched at the
    /// moment of use and dropped. That is what keeps a password out of the library JSON, out of
    /// every export, out of the editor's text view, and out of the diagnostic report — none of
    /// which had to learn a new rule, because there is nothing there to leak.
    public var isSecret: Bool {
        didSet {
            if isSecret, !triggerAliases.isEmpty {
                triggerAliases = []
            }
        }
    }

    /// True when this snippet pastes an image instead of text.
    public var isImageSnippet: Bool { !isSecret && !imagePath.isEmpty }

    /// True when this snippet runs an on-device AI transform on selected text rather than
    /// expanding literal replacement text.
    public var isAITransformSnippet: Bool {
        !isSecret && !aiTransform.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Effective format used during expansion and editor presentation.
    public var effectiveContentFormat: ContentFormat {
        isPlainText ? .plainText : (contentFormat ?? .plainText)
    }

    /// True when this snippet's `replacementText` should be compiled from Markdown at expansion.
    public var isMarkdownFormatted: Bool {
        !isPlainText && !isSecret && !isImageSnippet && effectiveContentFormat == .markdown
    }

    /// True when this snippet expands from a managed `.rtfd` rich-text package.
    public var isRTFDFormatted: Bool {
        !isPlainText && !isSecret && !isImageSnippet && effectiveContentFormat == .rtfd && !rtfdPath.isEmpty
    }

    /// May this snippet expand from a *typed* trigger?
    ///
    /// Never, for a secret, a `.searchOnly` snippet, or a snippet with an empty trigger.
    /// For secrets, two independent reasons, either sufficient:
    ///
    /// 1. It cannot work where it is wanted. macOS Secure Event Input withholds keystrokes from
    ///    every event tap while a password field has focus (TN2150), so the trigger is never seen.
    /// 2. It is dangerous everywhere else. A trigger that fires on typing fires in the chat window
    ///    and the shared document too — the one place a password must never appear is wherever the
    ///    user did not deliberately ask for it. An explicit gesture (menu, palette) cannot misfire.
    public var isTypedTriggerExpandable: Bool {
        !isSecret && invocationMode != .searchOnly && !triggerKeyword.isEmpty
    }

    /// What the UI may show in place of the value. Never the value itself.
    public var maskedReplacement: String { String(repeating: "•", count: 12) }

    /// Legacy fallback when neither a per-snippet override nor a group `ExpansionPolicy` is present:
    /// parameterized triggers always default to `.keepDelimiter`; punctuation-started static triggers
    /// fire immediately; bare-word triggers honor `requireWordBoundary`.
    public func legacyDefaultDelimiterMode(forTrigger trigger: String) -> ExpansionDelimiterMode {
        if isParameterizedTrigger { return .keepDelimiter }
        let isPunctuationStarted = trigger.first.map { !AbbreviationMatcher.isWordCharacter($0) } ?? false
        if isPunctuationStarted { return .immediate }
        return requireWordBoundary ? .abandonDelimiter : .immediate
    }

    /// Legacy fallback for the primary `triggerKeyword`.
    public var legacyDefaultDelimiterMode: ExpansionDelimiterMode {
        legacyDefaultDelimiterMode(forTrigger: triggerKeyword)
    }

    /// Effective delimiter mode for a specific trigger string (primary or alias).
    /// Precedence: per-snippet override > folded group policy > legacy per-trigger default.
    public func resolvedDelimiterMode(forTrigger trigger: String) -> ExpansionDelimiterMode {
        if let override = delimiterModeOverride { return override }
        if let folded = foldedExpansionPolicy { return folded.delimiterMode }
        return legacyDefaultDelimiterMode(forTrigger: trigger)
    }

    /// Effective delimiter mode used by `AbbreviationMatcher`, `TriggerPrefixIndex`, and
    /// `TextInjectionPipeline`. Precedence: per-snippet override > folded group policy > legacy default.
    public var resolvedDelimiterMode: ExpansionDelimiterMode {
        resolvedDelimiterMode(forTrigger: triggerKeyword)
    }

    /// Effective delimiter mode for a specific trigger string inside a `SnippetGroup` (before folding).
    public func resolvedDelimiterMode(forTrigger trigger: String, in group: SnippetGroup?) -> ExpansionDelimiterMode {
        resolvedDelimiterMode(forTrigger: trigger, policy: group?.expansionPolicy)
    }

    /// Effective delimiter mode for a specific trigger string given an already-resolved ancestor `ExpansionPolicy`.
    public func resolvedDelimiterMode(forTrigger trigger: String, policy: ExpansionPolicy?) -> ExpansionDelimiterMode {
        if let override = delimiterModeOverride { return override }
        if let policy { return policy.delimiterMode }
        return legacyDefaultDelimiterMode(forTrigger: trigger)
    }

    /// Effective delimiter mode when evaluated inside a specific `SnippetGroup` (before folding).
    public func resolvedDelimiterMode(in group: SnippetGroup?) -> ExpansionDelimiterMode {
        resolvedDelimiterMode(forTrigger: triggerKeyword, in: group)
    }

    /// Effective delimiter character set inherited from the parent group (default `.allNonWord`).
    public var resolvedDelimiterSet: DelimiterSet {
        foldedExpansionPolicy?.delimiterSet ?? .allNonWord
    }

    /// Legacy fallback derived from `isCaseSensitive` and `propagateCase` when neither
    /// `caseModeOverride` nor a group `caseMode` is present.
    public var legacyCaseMode: CaseMatchingMode {
        CaseMatchingMode(isCaseSensitive: isCaseSensitive, propagateCase: propagateCase)
    }

    /// Effective case-matching mode used at runtime.
    /// Precedence: per-snippet override > folded group case mode > legacy per-snippet flags.
    public var resolvedCaseMode: CaseMatchingMode {
        if let override = caseModeOverride { return override }
        if let folded = foldedGroupCaseMode { return folded }
        return legacyCaseMode
    }

    /// Effective case-matching mode when evaluated inside a specific `SnippetGroup` (before folding).
    public func resolvedCaseMode(in group: SnippetGroup?) -> CaseMatchingMode {
        resolvedCaseMode(groupCaseMode: group?.caseMode)
    }

    /// Effective case-matching mode given an already-resolved ancestor `CaseMatchingMode`.
    public func resolvedCaseMode(groupCaseMode: CaseMatchingMode?) -> CaseMatchingMode {
        if let override = caseModeOverride { return override }
        if let groupMode = groupCaseMode { return groupMode }
        return legacyCaseMode
    }

    /// Effective case-sensitivity flag (`resolvedCaseMode.isCaseSensitive`).
    public var effectiveIsCaseSensitive: Bool {
        resolvedCaseMode.isCaseSensitive
    }

    /// Effective case-propagation flag (`resolvedCaseMode.propagateCase`).
    public var effectivePropagateCase: Bool {
        resolvedCaseMode.propagateCase
    }

    public init(
        id: UUID = UUID(),
        title: String,
        label: String = "",
        triggerKeyword: String,
        triggerAliases: [String] = [],
        replacementText: String,
        isCaseSensitive: Bool = false,
        propagateCase: Bool = false,
        caseModeOverride: CaseMatchingMode? = nil,
        requireWordBoundary: Bool = true,
        delimiterModeOverride: ExpansionDelimiterMode? = nil,
        isPlainText: Bool = true,
        contentFormat: ContentFormat? = nil,
        enabled: Bool = true,
        imagePath: String = "",
        rtfdPath: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        usageCount: Int = 0,
        tags: [String] = [],
        includeApps: [String] = [],
        excludeApps: [String] = [],
        includeWindowTitles: [String] = [],
        excludeWindowTitles: [String] = [],
        includeWindowTitleRegexes: [String] = [],
        excludeWindowTitleRegexes: [String] = [],
        includeURLs: [String] = [],
        excludeURLs: [String] = [],
        includeExecPatterns: [String] = [],
        excludeExecPatterns: [String] = [],
        aiTransform: String = "",
        isRegexTrigger: Bool = false,
        isSecret: Bool = false,
        isParameterizedTrigger: Bool = false,
        isPinned: Bool = false,
        ignoreGroupAffixes: Bool = false,
        invocationMode: InvocationMode = .typedAndSearch
    ) {
        self.id = id
        self.title = title
        self.label = label
        self.triggerKeyword = triggerKeyword
        self.invocationMode = invocationMode
        // A trigger is literal, parameterized or regex — never two at once. The Regex chip is the
        // explicit choice, so it wins over a parameterized flag derived from brace syntax.
        let resolvedParameterized = isSecret || isRegexTrigger ? false : isParameterizedTrigger
        self.isParameterizedTrigger = resolvedParameterized
        self.triggerAliases = (isSecret || isRegexTrigger || resolvedParameterized)
            ? []
            : Self.normalizedTriggerAliases(triggerAliases, primary: triggerKeyword)
        self.replacementText = replacementText
        self.caseModeOverride = caseModeOverride
        self.isCaseSensitive = caseModeOverride?.isCaseSensitive ?? isCaseSensitive
        self.propagateCase = caseModeOverride?.propagateCase ?? propagateCase
        self.foldedGroupCaseMode = nil
        self.delimiterModeOverride = delimiterModeOverride
        self.requireWordBoundary = delimiterModeOverride?.requiresDelimiter ?? requireWordBoundary
        self.foldedExpansionPolicy = nil
        self.foldedGroupAffixes = nil
        self.mountOrigin = nil
        self.isPlainText = isPlainText
        self.contentFormat = contentFormat
        self.enabled = enabled
        self.imagePath = imagePath
        self.rtfdPath = rtfdPath
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.usageCount = usageCount
        self.tags = tags
        self.isPinned = isPinned
        self.includeApps = includeApps
        self.excludeApps = excludeApps
        self.includeWindowTitles = includeWindowTitles
        self.excludeWindowTitles = excludeWindowTitles
        self.includeWindowTitleRegexes = includeWindowTitleRegexes
        self.excludeWindowTitleRegexes = excludeWindowTitleRegexes
        self.includeURLs = includeURLs
        self.excludeURLs = excludeURLs
        self.includeExecPatterns = includeExecPatterns
        self.excludeExecPatterns = excludeExecPatterns
        self.foldedGroupIncludeWindowTitles = nil
        self.foldedGroupIncludeWindowTitleRegexes = nil
        self.foldedGroupIncludeURLs = nil
        self.foldedGroupIncludeExecPatterns = nil
        self.foldedGroupIncludeWindowTitleLayers = []
        self.foldedGroupIncludeURLLayers = []
        self.foldedGroupIncludeExecPatternLayers = []
        self.aiTransform = aiTransform
        self.isRegexTrigger = isRegexTrigger
        self.ignoreGroupAffixes = isSecret ? false : ignoreGroupAffixes
        self.isSecret = isSecret
        // A secret's value never lives in the struct, not even transiently: an initialiser that
        // accepted one would put it in every copy, every listener callback, and every `Recent`
        // entry. Callers hand the value to `SecretStore` and the trigger to this.
        if isSecret {
            self.replacementText = ""
            self.imagePath = ""
            self.rtfdPath = ""
            self.contentFormat = nil
            // No AI transform either. Nothing routes a secret to the model today, but the field
            // existing on a secret is an invitation for some future path to read it and send a
            // password off to be rewritten. Unrepresentable beats guarded-everywhere.
            self.aiTransform = ""
            // Secrets must never be eligible for regex triggers.
            self.isRegexTrigger = false
            self.isParameterizedTrigger = false
            self.triggerAliases = []
        }
    }

    public static func == (lhs: SnippetModel, rhs: SnippetModel) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.label == rhs.label
            && lhs.triggerKeyword == rhs.triggerKeyword
            && lhs.invocationMode == rhs.invocationMode
            && lhs.triggerAliases == rhs.triggerAliases
            && lhs.isParameterizedTrigger == rhs.isParameterizedTrigger
            && lhs.replacementText == rhs.replacementText
            && lhs.isCaseSensitive == rhs.isCaseSensitive
            && lhs.propagateCase == rhs.propagateCase
            && lhs.caseModeOverride == rhs.caseModeOverride
            && lhs.requireWordBoundary == rhs.requireWordBoundary
            && lhs.delimiterModeOverride == rhs.delimiterModeOverride
            && lhs.isPlainText == rhs.isPlainText
            && lhs.contentFormat == rhs.contentFormat
            && lhs.enabled == rhs.enabled
            && lhs.imagePath == rhs.imagePath
            && lhs.rtfdPath == rhs.rtfdPath
            && lhs.createdAt == rhs.createdAt
            && lhs.updatedAt == rhs.updatedAt
            && lhs.usageCount == rhs.usageCount
            && lhs.tags == rhs.tags
            && lhs.isPinned == rhs.isPinned
            && lhs.includeApps == rhs.includeApps
            && lhs.excludeApps == rhs.excludeApps
            && lhs.includeWindowTitles == rhs.includeWindowTitles
            && lhs.excludeWindowTitles == rhs.excludeWindowTitles
            && lhs.includeWindowTitleRegexes == rhs.includeWindowTitleRegexes
            && lhs.excludeWindowTitleRegexes == rhs.excludeWindowTitleRegexes
            && lhs.includeURLs == rhs.includeURLs
            && lhs.excludeURLs == rhs.excludeURLs
            && lhs.includeExecPatterns == rhs.includeExecPatterns
            && lhs.excludeExecPatterns == rhs.excludeExecPatterns
            && lhs.aiTransform == rhs.aiTransform
            && lhs.isRegexTrigger == rhs.isRegexTrigger
            && lhs.ignoreGroupAffixes == rhs.ignoreGroupAffixes
            && lhs.isSecret == rhs.isSecret
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(title)
        hasher.combine(label)
        hasher.combine(triggerKeyword)
        hasher.combine(invocationMode)
        hasher.combine(triggerAliases)
        hasher.combine(isParameterizedTrigger)
        hasher.combine(replacementText)
        hasher.combine(isCaseSensitive)
        hasher.combine(propagateCase)
        hasher.combine(caseModeOverride)
        hasher.combine(requireWordBoundary)
        hasher.combine(delimiterModeOverride)
        hasher.combine(isPlainText)
        hasher.combine(contentFormat)
        hasher.combine(enabled)
        hasher.combine(imagePath)
        hasher.combine(rtfdPath)
        hasher.combine(createdAt)
        hasher.combine(updatedAt)
        hasher.combine(usageCount)
        hasher.combine(tags)
        hasher.combine(isPinned)
        hasher.combine(includeApps)
        hasher.combine(excludeApps)
        hasher.combine(includeWindowTitles)
        hasher.combine(excludeWindowTitles)
        hasher.combine(includeWindowTitleRegexes)
        hasher.combine(excludeWindowTitleRegexes)
        hasher.combine(includeURLs)
        hasher.combine(excludeURLs)
        hasher.combine(includeExecPatterns)
        hasher.combine(excludeExecPatterns)
        hasher.combine(aiTransform)
        hasher.combine(isRegexTrigger)
        hasher.combine(ignoreGroupAffixes)
        hasher.combine(isSecret)
    }

    /// Display title for lists: label if present, else title, else trigger.
    public var displayTitle: String {
        if !label.isEmpty { return label }
        if !title.isEmpty { return title }
        return triggerKeyword
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, label, triggerKeyword, replacementText
        case isCaseSensitive, requireWordBoundary, delimiterModeOverride, isPlainText, contentFormat, enabled
        // Enhancement plan 1.4 — absent in every library written before it.
        case propagateCase
        // Group case-matching default — absent in every library written before it.
        case caseModeOverride
        case imagePath, rtfdPath, createdAt, updatedAt, usageCount
        // §4.4: added in schema v2.1 — always decoded with `decodeIfPresent`.
        case tags, includeApps, excludeApps
        // Hybrid AX title + browser URL scoping — always decoded with `decodeIfPresent`.
        case includeWindowTitles, excludeWindowTitles, includeURLs, excludeURLs
        // Linear-time regex title + exec-path scoping — always decoded with `decodeIfPresent`.
        case includeWindowTitleRegexes, excludeWindowTitleRegexes
        case includeExecPatterns, excludeExecPatterns
        // On-device AI — absent in every pre-existing library file.
        case aiTransform
        // Linear-time regex trigger — absent in every pre-existing library file.
        case isRegexTrigger
        // Keychain-backed secrets — absent in every library written before them.
        case isSecret
        // Parameterized triggers — absent in every library written before them.
        case isParameterizedTrigger
        // Pinned favorites — absent in every library written before them.
        case isPinned
        // Per-snippet group affix opt-out — absent in every library written before it.
        case ignoreGroupAffixes
        // Secondary literal trigger aliases — absent in every library written before them.
        case triggerAliases
        // Explicit invocation mode — omitted on encode when `.typedAndSearch` for downgrade compatibility.
        case invocationMode
    }

    /// Encoding is where the guarantee is enforced, not at the call sites.
    ///
    /// Every path that writes a library — `saveSnippets`, `exportLibraryData`, the JSON/CSV/YAML
    /// exporters, the conflict snapshots — runs through this one method. Redacting here means a
    /// future writer cannot forget to, and `replacementText` for a secret is written as the empty
    /// string rather than omitted so a downgraded build still reads a well-formed snippet.
    public func encode(to encoder: Encoder) throws {
        let unfolded = unfoldingGroupAffixes
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(label, forKey: .label)
        try c.encode(unfolded.triggerKeyword, forKey: .triggerKeyword)
        if !isSecret, isLiteralTrigger, !unfolded.triggerAliases.isEmpty {
            try c.encode(unfolded.triggerAliases, forKey: .triggerAliases)
        }
        try c.encode(isSecret ? "" : replacementText, forKey: .replacementText)
        let encodedCaseMode = resolvedCaseMode
        try c.encode(encodedCaseMode.isCaseSensitive, forKey: .isCaseSensitive)
        try c.encode(encodedCaseMode.propagateCase, forKey: .propagateCase)
        try c.encodeIfPresent(caseModeOverride, forKey: .caseModeOverride)
        // Always write legacy `requireWordBoundary` for downgrade compatibility.
        try c.encode(delimiterModeOverride?.requiresDelimiter ?? requireWordBoundary, forKey: .requireWordBoundary)
        try c.encodeIfPresent(delimiterModeOverride, forKey: .delimiterModeOverride)
        try c.encode(isPlainText, forKey: .isPlainText)
        // `.rtfd` is never written as a `contentFormat` value: builds before RTFD decode that key
        // as a closed enum and would fail the whole library on an unknown case. An RTFD snippet is
        // written as a non-plain snippet with no format (older builds expand its plain-text
        // fallback) plus `rtfdPath`, an extra key they ignore; `init(from:)` restores `.rtfd`.
        try c.encodeIfPresent((isSecret || contentFormat == .rtfd) ? nil : contentFormat, forKey: .contentFormat)
        try c.encode(enabled, forKey: .enabled)
        // Same reasoning as `replacementText`: a snippet that is both a secret and an image is
        // an ambiguous state every consumer would resolve differently — the copy path reads the
        // keychain, `isImageSnippet` says to paste a file. Make it unrepresentable on disk.
        try c.encode(isSecret ? "" : imagePath, forKey: .imagePath)
        if !isSecret, contentFormat == .rtfd, !rtfdPath.isEmpty {
            try c.encode(rtfdPath, forKey: .rtfdPath)
        }
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(usageCount, forKey: .usageCount)
        try c.encode(tags, forKey: .tags)
        try c.encode(includeApps, forKey: .includeApps)
        try c.encode(excludeApps, forKey: .excludeApps)
        if !includeWindowTitles.isEmpty {
            try c.encode(includeWindowTitles, forKey: .includeWindowTitles)
        }
        if !excludeWindowTitles.isEmpty {
            try c.encode(excludeWindowTitles, forKey: .excludeWindowTitles)
        }
        if !includeWindowTitleRegexes.isEmpty {
            try c.encode(includeWindowTitleRegexes, forKey: .includeWindowTitleRegexes)
        }
        if !excludeWindowTitleRegexes.isEmpty {
            try c.encode(excludeWindowTitleRegexes, forKey: .excludeWindowTitleRegexes)
        }
        if !includeURLs.isEmpty {
            try c.encode(includeURLs, forKey: .includeURLs)
        }
        if !excludeURLs.isEmpty {
            try c.encode(excludeURLs, forKey: .excludeURLs)
        }
        if !includeExecPatterns.isEmpty {
            try c.encode(includeExecPatterns, forKey: .includeExecPatterns)
        }
        if !excludeExecPatterns.isEmpty {
            try c.encode(excludeExecPatterns, forKey: .excludeExecPatterns)
        }
        try c.encode(isSecret ? "" : aiTransform, forKey: .aiTransform)
        try c.encode(isSecret ? false : isRegexTrigger, forKey: .isRegexTrigger)
        try c.encode(isSecret, forKey: .isSecret)
        try c.encode(isSecret ? false : isParameterizedTrigger, forKey: .isParameterizedTrigger)
        try c.encode(isPinned, forKey: .isPinned)
        if !isSecret, ignoreGroupAffixes {
            try c.encode(ignoreGroupAffixes, forKey: .ignoreGroupAffixes)
        }
        if !isSecret, invocationMode == .searchOnly {
            try c.encode(invocationMode, forKey: .invocationMode)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        triggerKeyword = try c.decode(String.self, forKey: .triggerKeyword)
        replacementText = try c.decode(String.self, forKey: .replacementText)
        let decodedCaseOverride = try c.decodeIfPresent(CaseMatchingMode.self, forKey: .caseModeOverride)
        let decodedCaseSensitive = try c.decodeIfPresent(Bool.self, forKey: .isCaseSensitive) ?? false
        let decodedPropagateCase = try c.decodeIfPresent(Bool.self, forKey: .propagateCase) ?? false
        caseModeOverride = decodedCaseOverride
        isCaseSensitive = decodedCaseOverride?.isCaseSensitive ?? decodedCaseSensitive
        propagateCase = decodedCaseOverride?.propagateCase ?? decodedPropagateCase
        foldedGroupCaseMode = nil
        let decodedOverride = try c.decodeIfPresent(ExpansionDelimiterMode.self, forKey: .delimiterModeOverride)
        let decodedBoundary = try c.decodeIfPresent(Bool.self, forKey: .requireWordBoundary) ?? true
        delimiterModeOverride = decodedOverride
        requireWordBoundary = decodedOverride?.requiresDelimiter ?? decodedBoundary
        foldedExpansionPolicy = nil
        foldedGroupAffixes = nil
        mountOrigin = nil
        isPlainText = try c.decodeIfPresent(Bool.self, forKey: .isPlainText) ?? true
        contentFormat = try c.decodeIfPresent(ContentFormat.self, forKey: .contentFormat)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        imagePath = try c.decodeIfPresent(String.self, forKey: .imagePath) ?? ""
        rtfdPath = try c.decodeIfPresent(String.self, forKey: .rtfdPath) ?? ""
        // See `encode(to:)`: an RTFD snippet is stored without a format plus its `rtfdPath`.
        if contentFormat == nil, !isPlainText, !rtfdPath.isEmpty {
            contentFormat = .rtfd
        }
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        usageCount = try c.decodeIfPresent(Int.self, forKey: .usageCount) ?? 0
        // §4.4: absent in every pre-existing library file — default, never fail.
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        includeApps = try c.decodeIfPresent([String].self, forKey: .includeApps) ?? []
        excludeApps = try c.decodeIfPresent([String].self, forKey: .excludeApps) ?? []
        includeWindowTitles = try c.decodeIfPresent([String].self, forKey: .includeWindowTitles) ?? []
        excludeWindowTitles = try c.decodeIfPresent([String].self, forKey: .excludeWindowTitles) ?? []
        includeWindowTitleRegexes = try c.decodeIfPresent([String].self, forKey: .includeWindowTitleRegexes) ?? []
        excludeWindowTitleRegexes = try c.decodeIfPresent([String].self, forKey: .excludeWindowTitleRegexes) ?? []
        includeURLs = try c.decodeIfPresent([String].self, forKey: .includeURLs) ?? []
        excludeURLs = try c.decodeIfPresent([String].self, forKey: .excludeURLs) ?? []
        includeExecPatterns = try c.decodeIfPresent([String].self, forKey: .includeExecPatterns) ?? []
        excludeExecPatterns = try c.decodeIfPresent([String].self, forKey: .excludeExecPatterns) ?? []
        foldedGroupIncludeWindowTitles = nil
        foldedGroupIncludeWindowTitleRegexes = nil
        foldedGroupIncludeURLs = nil
        foldedGroupIncludeExecPatterns = nil
        foldedGroupIncludeWindowTitleLayers = []
        foldedGroupIncludeURLLayers = []
        foldedGroupIncludeExecPatternLayers = []
        aiTransform = try c.decodeIfPresent(String.self, forKey: .aiTransform) ?? ""
        isRegexTrigger = try c.decodeIfPresent(Bool.self, forKey: .isRegexTrigger) ?? false
        isSecret = try c.decodeIfPresent(Bool.self, forKey: .isSecret) ?? false
        isParameterizedTrigger = try c.decodeIfPresent(Bool.self, forKey: .isParameterizedTrigger) ?? false
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        ignoreGroupAffixes = try c.decodeIfPresent(Bool.self, forKey: .ignoreGroupAffixes) ?? false
        invocationMode = try c.decodeIfPresent(InvocationMode.self, forKey: .invocationMode) ?? .typedAndSearch
        let decodedAliases = try c.decodeIfPresent([String].self, forKey: .triggerAliases) ?? []
        // A hand-edited or merged library can carry both flags; regex wins, as in `init`.
        if isRegexTrigger { isParameterizedTrigger = false }
        triggerAliases = (isSecret || isRegexTrigger || isParameterizedTrigger)
            ? []
            : Self.normalizedTriggerAliases(decodedAliases, primary: triggerKeyword)
        // Belt and braces against a library written by a build that did not redact, or edited by
        // hand: a snippet that says it is secret never carries a value in memory either.
        if isSecret {
            replacementText = ""
            imagePath = ""
            rtfdPath = ""
            contentFormat = nil
            aiTransform = ""
            isRegexTrigger = false
            isParameterizedTrigger = false
            ignoreGroupAffixes = false
            triggerAliases = []
        }
    }
}

public struct SnippetMatch: Equatable {
    public enum Source: Equatable {
        case composed
        case physical
    }

    public let snippet: SnippetModel
    /// Trigger keyword character count (without terminator).
    public let triggerLength: Int
    /// Terminator character(s) when bare-word match required one; empty for punct-instant.
    public let terminator: String
    public let source: Source
    /// Screen units to erase. Composed: UTF-16 of trigger (± terminator rules applied by caller).
    /// Physical Hangul: visible grapheme count from LayoutAwareMatcher.
    public let eraseCount: Int
    /// Trigger text as it stands in the target field, when the match path can reconstruct it.
    /// `nil` for physical-Hangul matches. Used by the injection pipeline to verify — before
    /// deleting anything — that the field really holds the trigger.
    public let fieldText: String?
    /// Named and positional captures extracted when `snippet.isRegexTrigger` is `true`.
    public let captures: [String: String]
    /// True when the snippet carries URL rules and matched against a cold cache miss (`browserURL == nil`)
    /// on a supported browser, so `processingQueue` must verify the live URL before erasing.
    public let needsURLVerification: Bool
    /// Effective delimiter mode that produced this match (incorporating any per-app `ExpansionPolicy`
    /// override active at match time).
    public let effectiveDelimiterMode: ExpansionDelimiterMode
    /// Additional in-scope colliding candidates beyond `snippet` (empty for single-match).
    public let additionalCandidates: [SnippetModel]

    /// All in-scope matching candidates in library order, starting with the primary `snippet`.
    public var candidates: [SnippetModel] {
        additionalCandidates.isEmpty ? [snippet] : [snippet] + additionalCandidates
    }

    public init(
        snippet: SnippetModel,
        triggerLength: Int,
        terminator: String = "",
        source: Source = .composed,
        eraseCount: Int? = nil,
        fieldText: String? = nil,
        captures: [String: String] = [:],
        needsURLVerification: Bool = false,
        effectiveDelimiterMode: ExpansionDelimiterMode? = nil,
        additionalCandidates: [SnippetModel] = []
    ) {
        self.snippet = snippet
        self.triggerLength = triggerLength
        self.terminator = terminator
        self.source = source
        self.eraseCount = eraseCount ?? triggerLength
        self.fieldText = fieldText
        self.captures = captures
        self.needsURLVerification = needsURLVerification
        self.effectiveDelimiterMode = effectiveDelimiterMode ?? snippet.resolvedDelimiterMode
        self.additionalCandidates = additionalCandidates
    }

    /// The case this expansion takes, read from the trigger as typed (`fieldText`).
    public var caseShape: TriggerCaseShape {
        TriggerCaseShape.forExpansion(of: snippet, typedTrigger: fieldText)
    }
}

// MARK: - SnippetGroup

public struct SnippetGroup: Codable, Identifiable, Hashable {
    /// Runtime-only origin metadata attached to groups loaded from a secondary mounted folder.
    /// Never encoded into `SnippetGroup` JSON and excluded from `Equatable`/`Hashable` so
    /// on-disk verification and sync diffs remain completely unaffected.
    public struct MountOrigin: Equatable, Hashable, Sendable {
        public let mountID: UUID
        public let isReadOnly: Bool
        public let mountDisplayName: String
        public let imagesDirectory: URL?
        public let richTextDirectory: URL?

        public init(
            mountID: UUID,
            isReadOnly: Bool,
            mountDisplayName: String,
            imagesDirectory: URL? = nil,
            richTextDirectory: URL? = nil
        ) {
            self.mountID = mountID
            self.isReadOnly = isReadOnly
            self.mountDisplayName = mountDisplayName
            self.imagesDirectory = imagesDirectory
            self.richTextDirectory = richTextDirectory
        }
    }

    public var id: UUID
    public var name: String
    public var enabled: Bool
    /// SF Symbol used in the sidebar (default "folder.fill").
    public var symbol: String
    /// Hex color tag (e.g. "#F24A3D"). Empty = default accent.
    public var colorHex: String
    /// Bundle IDs every snippet in this group is limited to. Empty = no group-level limit.
    ///
    /// Composes with each snippet's own `includeApps` by intersection: both must allow the app.
    /// Two lists that do not overlap mean the snippet can never fire anywhere, and
    /// `SnippetStore.expandableSnippets` reports that by disabling it rather than by producing
    /// an empty list — an empty `includeApps` means "everywhere", so collapsing to one would
    /// invert the rule.
    public var includeApps: [String]
    /// Bundle IDs every snippet in this group is suppressed in. Unions with each snippet's own
    /// `excludeApps`; blocking is subtractive, so a union needs no tie-break.
    public var excludeApps: [String]
    /// Window-title patterns every snippet in this group is limited to. Empty = no group-level limit.
    public var includeWindowTitles: [String]
    /// Window-title patterns every snippet in this group is suppressed in.
    public var excludeWindowTitles: [String]
    /// Linear-time regex window-title patterns every snippet in this group is limited to.
    public var includeWindowTitleRegexes: [String]
    /// Linear-time regex window-title patterns every snippet in this group is suppressed in.
    public var excludeWindowTitleRegexes: [String]
    /// Browser URL patterns every snippet in this group is limited to. Empty = no group-level limit.
    public var includeURLs: [String]
    /// Browser URL patterns every snippet in this group is suppressed in.
    public var excludeURLs: [String]
    /// Linear-time regex executable-path patterns (`filter_exec`) every snippet in this group is limited to.
    public var includeExecPatterns: [String]
    /// Linear-time regex executable-path patterns (`filter_exec`) every snippet in this group is suppressed in.
    public var excludeExecPatterns: [String]
    /// Group-level default expansion mode and delimiter character set.
    /// `nil` preserves legacy per-snippet `requireWordBoundary` / punctuation-instant rules until
    /// configured on the group.
    public var expansionPolicy: ExpansionPolicy?
    /// Group-level default case-matching mode inherited by snippets without a `caseModeOverride`.
    /// `nil` preserves legacy per-snippet `isCaseSensitive` and `propagateCase` flags until
    /// configured on the group.
    public var caseMode: CaseMatchingMode?
    public var snippets: [SnippetModel]
    /// Optional parent group ID for hierarchical sidebar nesting while keeping `SnippetDocument.groups` flat.
    /// Backward-compatible via `decodeIfPresent` (defaults to `nil`, meaning a root group).
    public var parentID: UUID?
    /// Whether snippets in this group appear in Inline Search (Quick Search).
    /// Affects only Inline Search; typed expansion is unaffected. Defaults to `true` for
    /// backward compatibility with existing library files and sync payloads.
    public var includeInQuickSearch: Bool
    /// Dynamic trigger prefix inherited by snippets in this group and its descendant subgroups.
    /// Composed outer-to-inner along the `SnippetGroupTree` ancestor chain.
    public var triggerPrefix: String
    /// Dynamic trigger suffix inherited by snippets in this group and its descendant subgroups.
    /// Composed inner-to-outer along the `SnippetGroupTree` ancestor chain.
    public var triggerSuffix: String
    /// Controls whether this subgroup inherits and composes ancestor scope restrictions
    /// (`.inheritAndRestrict`, default) or evaluates its own scope independently
    /// (`.overrideParentScope`). Never bypasses a disabled ancestor group.
    /// Backward-compatible via `decodeIfPresent` and omitted on encode when default.
    public var scopeInheritanceMode: GroupScopeInheritanceMode
    /// Transient runtime metadata for groups originating from a mounted secondary folder.
    /// Never persisted to disk and excluded from `Equatable`/`Hashable`.
    public var mountOrigin: MountOrigin?

    public var mountID: UUID? { mountOrigin?.mountID }
    public var isReadOnly: Bool { mountOrigin?.isReadOnly ?? false }
    public var mountDisplayName: String? { mountOrigin?.mountDisplayName }
    public var isMounted: Bool { mountOrigin != nil }

    /// Effective policy shown in editors when `expansionPolicy` has not been customized yet.
    public var effectiveExpansionPolicy: ExpansionPolicy {
        expansionPolicy ?? .default
    }

    public init(
        id: UUID = UUID(),
        name: String,
        enabled: Bool = true,
        symbol: String = "folder.fill",
        colorHex: String = "",
        includeApps: [String] = [],
        excludeApps: [String] = [],
        includeWindowTitles: [String] = [],
        excludeWindowTitles: [String] = [],
        includeWindowTitleRegexes: [String] = [],
        excludeWindowTitleRegexes: [String] = [],
        includeURLs: [String] = [],
        excludeURLs: [String] = [],
        includeExecPatterns: [String] = [],
        excludeExecPatterns: [String] = [],
        expansionPolicy: ExpansionPolicy? = nil,
        caseMode: CaseMatchingMode? = nil,
        snippets: [SnippetModel] = [],
        parentID: UUID? = nil,
        includeInQuickSearch: Bool = true,
        triggerPrefix: String = "",
        triggerSuffix: String = "",
        scopeInheritanceMode: GroupScopeInheritanceMode = .inheritAndRestrict
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.symbol = symbol
        self.colorHex = colorHex
        self.includeApps = includeApps
        self.excludeApps = excludeApps
        self.includeWindowTitles = includeWindowTitles
        self.excludeWindowTitles = excludeWindowTitles
        self.includeWindowTitleRegexes = includeWindowTitleRegexes
        self.excludeWindowTitleRegexes = excludeWindowTitleRegexes
        self.includeURLs = includeURLs
        self.excludeURLs = excludeURLs
        self.includeExecPatterns = includeExecPatterns
        self.excludeExecPatterns = excludeExecPatterns
        self.expansionPolicy = expansionPolicy
        self.caseMode = caseMode
        self.snippets = snippets
        self.parentID = parentID
        self.includeInQuickSearch = includeInQuickSearch
        self.triggerPrefix = triggerPrefix
        self.triggerSuffix = triggerSuffix
        self.scopeInheritanceMode = scopeInheritanceMode
        self.mountOrigin = nil
    }

    public static func == (lhs: SnippetGroup, rhs: SnippetGroup) -> Bool {
        lhs.id == rhs.id
            && lhs.name == rhs.name
            && lhs.enabled == rhs.enabled
            && lhs.symbol == rhs.symbol
            && lhs.colorHex == rhs.colorHex
            && lhs.includeApps == rhs.includeApps
            && lhs.excludeApps == rhs.excludeApps
            && lhs.includeWindowTitles == rhs.includeWindowTitles
            && lhs.excludeWindowTitles == rhs.excludeWindowTitles
            && lhs.includeWindowTitleRegexes == rhs.includeWindowTitleRegexes
            && lhs.excludeWindowTitleRegexes == rhs.excludeWindowTitleRegexes
            && lhs.includeURLs == rhs.includeURLs
            && lhs.excludeURLs == rhs.excludeURLs
            && lhs.includeExecPatterns == rhs.includeExecPatterns
            && lhs.excludeExecPatterns == rhs.excludeExecPatterns
            && lhs.expansionPolicy == rhs.expansionPolicy
            && lhs.caseMode == rhs.caseMode
            && lhs.snippets == rhs.snippets
            && lhs.parentID == rhs.parentID
            && lhs.includeInQuickSearch == rhs.includeInQuickSearch
            && lhs.triggerPrefix == rhs.triggerPrefix
            && lhs.triggerSuffix == rhs.triggerSuffix
            && lhs.scopeInheritanceMode == rhs.scopeInheritanceMode
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(name)
        hasher.combine(enabled)
        hasher.combine(symbol)
        hasher.combine(colorHex)
        hasher.combine(includeApps)
        hasher.combine(excludeApps)
        hasher.combine(includeWindowTitles)
        hasher.combine(excludeWindowTitles)
        hasher.combine(includeWindowTitleRegexes)
        hasher.combine(excludeWindowTitleRegexes)
        hasher.combine(includeURLs)
        hasher.combine(excludeURLs)
        hasher.combine(includeExecPatterns)
        hasher.combine(excludeExecPatterns)
        hasher.combine(expansionPolicy)
        hasher.combine(caseMode)
        hasher.combine(snippets)
        hasher.combine(parentID)
        hasher.combine(includeInQuickSearch)
        hasher.combine(triggerPrefix)
        hasher.combine(triggerSuffix)
        hasher.combine(scopeInheritanceMode)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, enabled, symbol, colorHex, includeApps, excludeApps
        case includeWindowTitles, excludeWindowTitles, includeURLs, excludeURLs
        case includeWindowTitleRegexes, excludeWindowTitleRegexes
        case includeExecPatterns, excludeExecPatterns
        case expansionPolicy, caseMode, snippets, parentID, includeInQuickSearch, triggerPrefix, triggerSuffix
        case scopeInheritanceMode
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(symbol, forKey: .symbol)
        try c.encode(colorHex, forKey: .colorHex)
        try c.encode(includeApps, forKey: .includeApps)
        try c.encode(excludeApps, forKey: .excludeApps)
        if !includeWindowTitles.isEmpty {
            try c.encode(includeWindowTitles, forKey: .includeWindowTitles)
        }
        if !excludeWindowTitles.isEmpty {
            try c.encode(excludeWindowTitles, forKey: .excludeWindowTitles)
        }
        if !includeWindowTitleRegexes.isEmpty {
            try c.encode(includeWindowTitleRegexes, forKey: .includeWindowTitleRegexes)
        }
        if !excludeWindowTitleRegexes.isEmpty {
            try c.encode(excludeWindowTitleRegexes, forKey: .excludeWindowTitleRegexes)
        }
        if !includeURLs.isEmpty {
            try c.encode(includeURLs, forKey: .includeURLs)
        }
        if !excludeURLs.isEmpty {
            try c.encode(excludeURLs, forKey: .excludeURLs)
        }
        if !includeExecPatterns.isEmpty {
            try c.encode(includeExecPatterns, forKey: .includeExecPatterns)
        }
        if !excludeExecPatterns.isEmpty {
            try c.encode(excludeExecPatterns, forKey: .excludeExecPatterns)
        }
        try c.encodeIfPresent(expansionPolicy, forKey: .expansionPolicy)
        try c.encodeIfPresent(caseMode, forKey: .caseMode)
        try c.encode(snippets, forKey: .snippets)
        try c.encodeIfPresent(parentID, forKey: .parentID)
        try c.encode(includeInQuickSearch, forKey: .includeInQuickSearch)
        if !triggerPrefix.isEmpty {
            try c.encode(triggerPrefix, forKey: .triggerPrefix)
        }
        if !triggerSuffix.isEmpty {
            try c.encode(triggerSuffix, forKey: .triggerSuffix)
        }
        if scopeInheritanceMode != .inheritAndRestrict {
            try c.encode(scopeInheritanceMode, forKey: .scopeInheritanceMode)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        symbol = try c.decodeIfPresent(String.self, forKey: .symbol) ?? "folder.fill"
        colorHex = try c.decodeIfPresent(String.self, forKey: .colorHex) ?? ""
        includeApps = try c.decodeIfPresent([String].self, forKey: .includeApps) ?? []
        excludeApps = try c.decodeIfPresent([String].self, forKey: .excludeApps) ?? []
        includeWindowTitles = try c.decodeIfPresent([String].self, forKey: .includeWindowTitles) ?? []
        excludeWindowTitles = try c.decodeIfPresent([String].self, forKey: .excludeWindowTitles) ?? []
        includeWindowTitleRegexes = try c.decodeIfPresent([String].self, forKey: .includeWindowTitleRegexes) ?? []
        excludeWindowTitleRegexes = try c.decodeIfPresent([String].self, forKey: .excludeWindowTitleRegexes) ?? []
        includeURLs = try c.decodeIfPresent([String].self, forKey: .includeURLs) ?? []
        excludeURLs = try c.decodeIfPresent([String].self, forKey: .excludeURLs) ?? []
        includeExecPatterns = try c.decodeIfPresent([String].self, forKey: .includeExecPatterns) ?? []
        excludeExecPatterns = try c.decodeIfPresent([String].self, forKey: .excludeExecPatterns) ?? []
        expansionPolicy = try c.decodeIfPresent(ExpansionPolicy.self, forKey: .expansionPolicy)
        caseMode = try c.decodeIfPresent(CaseMatchingMode.self, forKey: .caseMode)
        snippets = try c.decodeIfPresent([SnippetModel].self, forKey: .snippets) ?? []
        parentID = try c.decodeIfPresent(UUID.self, forKey: .parentID)
        includeInQuickSearch = try c.decodeIfPresent(Bool.self, forKey: .includeInQuickSearch) ?? true
        triggerPrefix = try c.decodeIfPresent(String.self, forKey: .triggerPrefix) ?? ""
        triggerSuffix = try c.decodeIfPresent(String.self, forKey: .triggerSuffix) ?? ""
        scopeInheritanceMode = try c.decodeIfPresent(GroupScopeInheritanceMode.self, forKey: .scopeInheritanceMode)
            ?? .inheritAndRestrict
        mountOrigin = nil
    }
}

/// Controls how a nested subgroup composes scope restrictions with its ancestor groups.
public enum GroupScopeInheritanceMode: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    /// Inherit all ancestor app, window-title, URL, and executable scope rules and intersect/union
    /// them with this subgroup's own scope (default, TextExpander-compatible behavior).
    case inheritAndRestrict
    /// Ignore ancestor scope restrictions and evaluate only this subgroup's own scope (and any
    /// descendant scopes). Disabled ancestors still suppress the entire subtree.
    case overrideParentScope
}

/// One conjunctive window-title allowlist layer folded from an active ancestor group.
/// Within a single layer, matching any literal OR any regex satisfies the layer;
/// across multiple layers, every layer must match.
public struct FoldedWindowTitleIncludeLayer: Equatable, Sendable {
    public let literals: [String]
    public let regexes: [String]

    public var isEmpty: Bool { literals.isEmpty && regexes.isEmpty }

    public init(literals: [String] = [], regexes: [String] = []) {
        self.literals = literals
        self.regexes = regexes
    }
}

/// App-scope rule shared by a snippet and the group that contains it.
///
/// `nil` or an empty bundle means the frontmost app is unknown, which only
/// satisfies a scope that is not limited to a list. Exclusions win. An empty
/// include list means everywhere. The two lists compose outside this check:
/// a group intersects includes and unions excludes, then each side asks here.
public protocol AppScoped {
    var includeApps: [String] { get }
    var excludeApps: [String] { get }
    var includeWindowTitles: [String] { get }
    var excludeWindowTitles: [String] { get }
    var includeWindowTitleRegexes: [String] { get }
    var excludeWindowTitleRegexes: [String] { get }
    var includeURLs: [String] { get }
    var excludeURLs: [String] { get }
    var includeExecPatterns: [String] { get }
    var excludeExecPatterns: [String] { get }
    var foldedGroupIncludeWindowTitles: [String]? { get }
    var foldedGroupIncludeWindowTitleRegexes: [String]? { get }
    var foldedGroupIncludeURLs: [String]? { get }
    var foldedGroupIncludeExecPatterns: [String]? { get }
    var foldedGroupIncludeWindowTitleLayers: [FoldedWindowTitleIncludeLayer] { get }
    var foldedGroupIncludeURLLayers: [[String]] { get }
    var foldedGroupIncludeExecPatternLayers: [[String]] { get }
}

extension AppScoped {
    public var includeWindowTitleRegexes: [String] { [] }
    public var excludeWindowTitleRegexes: [String] { [] }
    public var includeExecPatterns: [String] { [] }
    public var excludeExecPatterns: [String] { [] }
    public var foldedGroupIncludeWindowTitles: [String]? { nil }
    public var foldedGroupIncludeWindowTitleRegexes: [String]? { nil }
    public var foldedGroupIncludeURLs: [String]? { nil }
    public var foldedGroupIncludeExecPatterns: [String]? { nil }
    public var foldedGroupIncludeWindowTitleLayers: [FoldedWindowTitleIncludeLayer] { [] }
    public var foldedGroupIncludeURLLayers: [[String]] { [] }
    public var foldedGroupIncludeExecPatternLayers: [[String]] { [] }

    public var hasAppScope: Bool {
        !includeApps.isEmpty || !excludeApps.isEmpty
    }

    public var hasWindowTitleScope: Bool {
        !includeWindowTitles.isEmpty || !excludeWindowTitles.isEmpty
            || !includeWindowTitleRegexes.isEmpty || !excludeWindowTitleRegexes.isEmpty
            || !(foldedGroupIncludeWindowTitles?.isEmpty ?? true)
            || !(foldedGroupIncludeWindowTitleRegexes?.isEmpty ?? true)
            || foldedGroupIncludeWindowTitleLayers.contains(where: { !$0.isEmpty })
    }

    public var hasURLScope: Bool {
        !includeURLs.isEmpty || !excludeURLs.isEmpty
            || !(foldedGroupIncludeURLs?.isEmpty ?? true)
            || foldedGroupIncludeURLLayers.contains(where: { !$0.isEmpty })
    }

    public var hasExecScope: Bool {
        !includeExecPatterns.isEmpty || !excludeExecPatterns.isEmpty
            || !(foldedGroupIncludeExecPatterns?.isEmpty ?? true)
            || foldedGroupIncludeExecPatternLayers.contains(where: { !$0.isEmpty })
    }

    public var hasAnyScope: Bool {
        hasAppScope || hasWindowTitleScope || hasURLScope || hasExecScope
    }

    public func appliesTo(bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return includeApps.isEmpty }
        if excludeApps.contains(where: { ScopePatternMatcher.matchesBundleID(bundleID, rule: $0) }) {
            return false
        }
        if includeApps.isEmpty { return true }
        return includeApps.contains(where: { ScopePatternMatcher.matchesBundleID(bundleID, rule: $0) })
    }

    public func appliesTo(
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?,
        executablePath: String? = nil,
        allowPendingURL: Bool = false,
        compiledScope: CompiledScopeRules? = nil
    ) -> Bool {
        guard appliesTo(bundleID: bundleID) else { return false }

        if let compiled = compiledScope {
            if compiled.failsClosed { return false }

            if let windowTitle, !windowTitle.isEmpty {
                if compiled.excludeWindowTitleLiterals.contains(where: { ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0) }) {
                    return false
                }
                if compiled.excludeWindowTitleRegexes.contains(where: { ScopePatternMatcher.matchesWindowTitle(windowTitle, compiledRegex: $0) }) {
                    return false
                }
            }
            if !compiled.includeWindowTitleLiterals.isEmpty || !compiled.includeWindowTitleRegexes.isEmpty {
                guard let windowTitle, !windowTitle.isEmpty else { return false }
                let matchedLiteral = compiled.includeWindowTitleLiterals.contains(where: {
                    ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                })
                let matchedRegex = compiled.includeWindowTitleRegexes.contains(where: {
                    ScopePatternMatcher.matchesWindowTitle(windowTitle, compiledRegex: $0)
                })
                guard matchedLiteral || matchedRegex else { return false }
            }
            if !compiled.foldedGroupIncludeWindowTitleLayers.isEmpty {
                for layer in compiled.foldedGroupIncludeWindowTitleLayers
                    where !layer.literals.isEmpty || !layer.regexes.isEmpty {
                    guard let windowTitle, !windowTitle.isEmpty else { return false }
                    let matchedLiteral = layer.literals.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                    })
                    let matchedRegex = layer.regexes.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, compiledRegex: $0)
                    })
                    guard matchedLiteral || matchedRegex else { return false }
                }
            } else {
                let hasFoldedTitleLiterals = !(compiled.foldedGroupIncludeWindowTitleLiterals?.isEmpty ?? true)
                let hasFoldedTitleRegexes = !(compiled.foldedGroupIncludeWindowTitleRegexes?.isEmpty ?? true)
                if hasFoldedTitleLiterals || hasFoldedTitleRegexes {
                    guard let windowTitle, !windowTitle.isEmpty else { return false }
                    let matchedLiteral = compiled.foldedGroupIncludeWindowTitleLiterals?.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                    }) ?? false
                    let matchedRegex = compiled.foldedGroupIncludeWindowTitleRegexes?.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, compiledRegex: $0)
                    }) ?? false
                    guard matchedLiteral || matchedRegex else { return false }
                }
            }

            if !compiled.excludeExecRegexes.isEmpty, let executablePath, !executablePath.isEmpty {
                if compiled.excludeExecRegexes.contains(where: {
                    ScopePatternMatcher.matchesExecutablePath(executablePath, compiledRegex: $0)
                }) {
                    return false
                }
            }
            if !compiled.includeExecRegexes.isEmpty {
                guard let executablePath, !executablePath.isEmpty else { return false }
                guard compiled.includeExecRegexes.contains(where: {
                    ScopePatternMatcher.matchesExecutablePath(executablePath, compiledRegex: $0)
                }) else {
                    return false
                }
            }
            if !compiled.foldedGroupIncludeExecRegexLayers.isEmpty {
                for layer in compiled.foldedGroupIncludeExecRegexLayers where !layer.isEmpty {
                    guard let executablePath, !executablePath.isEmpty else { return false }
                    guard layer.contains(where: {
                        ScopePatternMatcher.matchesExecutablePath(executablePath, compiledRegex: $0)
                    }) else {
                        return false
                    }
                }
            } else if let foldedExec = compiled.foldedGroupIncludeExecRegexes, !foldedExec.isEmpty {
                guard let executablePath, !executablePath.isEmpty else { return false }
                guard foldedExec.contains(where: {
                    ScopePatternMatcher.matchesExecutablePath(executablePath, compiledRegex: $0)
                }) else {
                    return false
                }
            }
        } else {
            if !excludeWindowTitles.isEmpty, let windowTitle, !windowTitle.isEmpty {
                if excludeWindowTitles.contains(where: { ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0) }) {
                    return false
                }
            }
            if !excludeWindowTitleRegexes.isEmpty, let windowTitle, !windowTitle.isEmpty {
                if excludeWindowTitleRegexes.contains(where: { ScopePatternMatcher.matchesWindowTitleRegex(windowTitle, pattern: $0) }) {
                    return false
                }
            }
            if !includeWindowTitles.isEmpty || !includeWindowTitleRegexes.isEmpty {
                guard let windowTitle, !windowTitle.isEmpty else { return false }
                let matchedTitle = includeWindowTitles.contains(where: { ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0) })
                let matchedRegex = includeWindowTitleRegexes.contains(where: { ScopePatternMatcher.matchesWindowTitleRegex(windowTitle, pattern: $0) })
                guard matchedTitle || matchedRegex else {
                    return false
                }
            }
            if !foldedGroupIncludeWindowTitleLayers.isEmpty {
                for layer in foldedGroupIncludeWindowTitleLayers where !layer.isEmpty {
                    guard let windowTitle, !windowTitle.isEmpty else { return false }
                    let matchedTitle = layer.literals.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                    })
                    let matchedRegex = layer.regexes.contains(where: {
                        ScopePatternMatcher.matchesWindowTitleRegex(windowTitle, pattern: $0)
                    })
                    guard matchedTitle || matchedRegex else {
                        return false
                    }
                }
            } else {
                let hasFoldedTitles = !(foldedGroupIncludeWindowTitles?.isEmpty ?? true)
                let hasFoldedRegexes = !(foldedGroupIncludeWindowTitleRegexes?.isEmpty ?? true)
                if hasFoldedTitles || hasFoldedRegexes {
                    guard let windowTitle, !windowTitle.isEmpty else { return false }
                    let matchedTitle = foldedGroupIncludeWindowTitles?.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                    }) ?? false
                    let matchedRegex = foldedGroupIncludeWindowTitleRegexes?.contains(where: {
                        ScopePatternMatcher.matchesWindowTitleRegex(windowTitle, pattern: $0)
                    }) ?? false
                    guard matchedTitle || matchedRegex else {
                        return false
                    }
                }
            }

            if !excludeExecPatterns.isEmpty, let executablePath, !executablePath.isEmpty {
                if excludeExecPatterns.contains(where: { ScopePatternMatcher.matchesExecutablePath(executablePath, pattern: $0) }) {
                    return false
                }
            }
            if !includeExecPatterns.isEmpty {
                guard let executablePath, !executablePath.isEmpty else { return false }
                guard includeExecPatterns.contains(where: { ScopePatternMatcher.matchesExecutablePath(executablePath, pattern: $0) }) else {
                    return false
                }
            }
            if !foldedGroupIncludeExecPatternLayers.isEmpty {
                for layer in foldedGroupIncludeExecPatternLayers where !layer.isEmpty {
                    guard let executablePath, !executablePath.isEmpty else { return false }
                    guard layer.contains(where: { ScopePatternMatcher.matchesExecutablePath(executablePath, pattern: $0) }) else {
                        return false
                    }
                }
            } else if let groupExec = foldedGroupIncludeExecPatterns, !groupExec.isEmpty {
                guard let executablePath, !executablePath.isEmpty else { return false }
                guard groupExec.contains(where: { ScopePatternMatcher.matchesExecutablePath(executablePath, pattern: $0) }) else {
                    return false
                }
            }
        }

        if !excludeURLs.isEmpty, let browserURL, !browserURL.isEmpty {
            if excludeURLs.contains(where: { ScopePatternMatcher.matchesURL(browserURL, pattern: $0) }) {
                return false
            }
        }
        if !includeURLs.isEmpty {
            if let browserURL, !browserURL.isEmpty {
                guard includeURLs.contains(where: { ScopePatternMatcher.matchesURL(browserURL, pattern: $0) }) else {
                    return false
                }
            } else {
                return allowPendingURL
            }
        }
        if !foldedGroupIncludeURLLayers.isEmpty {
            for layer in foldedGroupIncludeURLLayers where !layer.isEmpty {
                if let browserURL, !browserURL.isEmpty {
                    guard layer.contains(where: { ScopePatternMatcher.matchesURL(browserURL, pattern: $0) }) else {
                        return false
                    }
                } else {
                    return allowPendingURL
                }
            }
        } else if let groupURLs = foldedGroupIncludeURLs, !groupURLs.isEmpty {
            if let browserURL, !browserURL.isEmpty {
                guard groupURLs.contains(where: { ScopePatternMatcher.matchesURL(browserURL, pattern: $0) }) else {
                    return false
                }
            } else {
                return allowPendingURL
            }
        }

        return true
    }

    public func appliesTo(
        context: ScopeMatchContext,
        compiledScope: CompiledScopeRules? = nil
    ) -> Bool {
        appliesTo(
            bundleID: context.bundleID,
            windowTitle: context.windowTitle,
            browserURL: context.browserURL,
            executablePath: context.executablePath,
            allowPendingURL: context.allowPendingURLVerification,
            compiledScope: compiledScope
        )
    }

    /// True when this item requires URL verification on `processingQueue` because it has URL rules
    /// and the current context has no cached `browserURL` yet.
    public func requiresDeferredURLVerification(for context: ScopeMatchContext) -> Bool {
        hasURLScope && (context.browserURL == nil || context.browserURL?.isEmpty == true) && context.allowPendingURLVerification
    }
}

extension SnippetModel: AppScoped {}
extension SnippetGroup: AppScoped {}
