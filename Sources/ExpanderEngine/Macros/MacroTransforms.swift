// §3.5: Macro capabilities DevType was missing versus TextExpander / Espanso / Alfred —
// case transforms, random values, UUIDs, and persistent counters.
//
// Deliberately NOT implemented here: **clipboard history** (`{clipboard:1}`). macOS exposes no
// pasteboard history API; the only way to provide it is a persistent polling watcher that
// snapshots `NSPasteboard.general` on a timer and keeps every copied item — including passwords
// from password managers — in DevType's own storage. That is a materially different privacy
// posture from "read the clipboard at expansion time", so the feature is skipped rather than
// half-built. See §3.5.

import Foundation

// MARK: - Case transforms

/// §3.5: Case transform applied to fill-in values, nested snippet output, or any literal text.
///
/// Available as `{{upper:…}}` / `{{lower:…}}` / `{{title:…}}` / `{{sentence:…}}` in the mustache
/// syntax, and as the block form `%case:upper%…%caseend%` in the TextExpander syntax.
public enum TextCaseTransform: String, Equatable, CaseIterable, Sendable {
    case upper
    case lower
    case title
    case sentence
    case snake
    case kebab
    case camel
    case pascal
    case trim
    case percentEncoded = "percent-encoded"
    case jsonEncoded = "json-encoded"

    /// Case-insensitive lookup used by both parsers. Also accepts a few friendly aliases.
    public static func named(_ raw: String) -> TextCaseTransform? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "upper", "uppercase", "uc": return .upper
        case "lower", "lowercase", "lc": return .lower
        case "title", "titlecase", "capitalize": return .title
        case "sentence", "sentencecase": return .sentence
        case "snake", "snake_case": return .snake
        case "kebab", "kebab-case": return .kebab
        case "camel", "camelcase": return .camel
        case "pascal", "pascalcase": return .pascal
        case "trim": return .trim
        case "percent-encoded", "percent-encode", "percentencoded", "percentencode",
             "urlencode", "url-encode", "url-encoded":
            return .percentEncoded
        case "json-encoded", "json-encode", "jsonencoded", "jsonencode", "json":
            return .jsonEncoded
        default: return nil
        }
    }

    /// Parses a single transform name or a pipe-delimited ordered chain
    /// (for example `trim | lower | percent-encoded`). Returns `nil` when empty or
    /// when any modifier in the chain is unrecognized.
    public static func chain(named raw: String) -> [TextCaseTransform]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "|", omittingEmptySubsequences: false)
        var transforms: [TextCaseTransform] = []
        transforms.reserveCapacity(parts.count)
        for part in parts {
            guard let transform = named(String(part)) else { return nil }
            transforms.append(transform)
        }
        return transforms.isEmpty ? nil : transforms
    }

    /// Applies an ordered chain of transforms strictly from left to right.
    public static func apply(
        _ transforms: [TextCaseTransform],
        to text: String,
        locale: Locale = .current
    ) -> String {
        var current = text
        for transform in transforms {
            current = transform.apply(to: current, locale: locale)
        }
        return current
    }

    public func apply(to text: String, locale: Locale = .current) -> String {
        guard !text.isEmpty else { return text }
        switch self {
        case .upper: return text.uppercased(with: locale)
        case .lower: return text.lowercased(with: locale)
        case .title: return text.capitalized(with: locale)
        case .sentence: return Self.sentenceCased(text, locale: locale)
        case .snake, .kebab, .camel, .pascal:
            return identifierTransform(text, cursorOffsets: []).text
        case .trim:
            return Self.trimBoundsUTF16(in: text).trimmed
        case .percentEncoded:
            return Self.percentEncode(text, cursorOffsets: []).text
        case .jsonEncoded:
            return Self.jsonEncode(text, cursorOffsets: []).text
        }
    }

    func transformedCursorOffsets(in text: String, offsets: [Int], locale: Locale) -> [Int] {
        switch self {
        case .snake, .kebab, .camel, .pascal:
            return identifierTransform(text, cursorOffsets: offsets).cursors
        case .trim:
            let bounds = Self.trimBoundsUTF16(in: text)
            return offsets.map { min(max($0 - bounds.leadingUTF16, 0), bounds.trimmedLengthUTF16) }
        case .percentEncoded:
            return Self.percentEncode(text, cursorOffsets: offsets).cursors
        case .jsonEncoded:
            return Self.jsonEncode(text, cursorOffsets: offsets).cursors
        default:
            return offsets.map { apply(to: (text as NSString).substring(to: $0), locale: locale).utf16.count }
        }
    }

    /// Trims leading and trailing Unicode whitespace and newlines while returning the
    /// UTF-16 span needed to map cursor, key, and fill-in field offsets accurately.
    private static func trimBoundsUTF16(
        in text: String
    ) -> (trimmed: String, leadingUTF16: Int, trimmedLengthUTF16: Int) {
        let scalars = text.unicodeScalars
        var start = scalars.startIndex
        var leadingUTF16 = 0
        while start < scalars.endIndex, CharacterSet.whitespacesAndNewlines.contains(scalars[start]) {
            leadingUTF16 += scalars[start].utf16.count
            start = scalars.index(after: start)
        }
        var end = scalars.endIndex
        while end > start {
            let prev = scalars.index(before: end)
            if CharacterSet.whitespacesAndNewlines.contains(scalars[prev]) {
                end = prev
            } else {
                break
            }
        }
        let trimmed = String(scalars[start..<end])
        return (trimmed, leadingUTF16, trimmed.utf16.count)
    }

    /// RFC 3986 unreserved characters (`ALPHA / DIGIT / "-" / "." / "_" / "~"`).
    private static func isRFC3986Unreserved(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        return (value >= 0x41 && value <= 0x5A)
            || (value >= 0x61 && value <= 0x7A)
            || (value >= 0x30 && value <= 0x39)
            || value == 0x2D
            || value == 0x2E
            || value == 0x5F
            || value == 0x7E
    }

    /// Percent-encodes UTF-8 bytes of all non-unreserved scalars while mapping UTF-16 anchors.
    private static func percentEncode(_ text: String, cursorOffsets: [Int]) -> (text: String, cursors: [Int]) {
        // swiftlint:disable:next unused_enumerated - `anchors[i].offset` is read below; the index maps each cursor back.
        let anchors = cursorOffsets.enumerated().sorted { $0.element < $1.element }
        var mapped = Array(repeating: 0, count: cursorOffsets.count)
        var anchorIndex = 0
        var sourceOffset = 0
        var result = ""
        result.reserveCapacity(text.utf8.count)
        var resultLength = 0
        let hex = Array("0123456789ABCDEF")

        for scalar in text.unicodeScalars {
            while anchorIndex < anchors.count && anchors[anchorIndex].element <= sourceOffset {
                mapped[anchors[anchorIndex].offset] = resultLength
                anchorIndex += 1
            }
            sourceOffset += scalar.utf16.count
            if isRFC3986Unreserved(scalar) {
                result.unicodeScalars.append(scalar)
                resultLength += 1
            } else {
                for byte in scalar.utf8 {
                    result.append("%")
                    result.append(hex[Int(byte >> 4)])
                    result.append(hex[Int(byte & 0x0F)])
                    resultLength += 3
                }
            }
        }
        while anchorIndex < anchors.count {
            mapped[anchors[anchorIndex].offset] = resultLength
            anchorIndex += 1
        }
        return (result, mapped)
    }

    /// Escapes backslashes, double quotes, and RFC 8259 control characters (`U+0000...U+001F`)
    /// for safe insertion inside a JSON string literal without adding surrounding quotes.
    private static func jsonEncode(_ text: String, cursorOffsets: [Int]) -> (text: String, cursors: [Int]) {
        // swiftlint:disable:next unused_enumerated - `anchors[i].offset` is read below; the index maps each cursor back.
        let anchors = cursorOffsets.enumerated().sorted { $0.element < $1.element }
        var mapped = Array(repeating: 0, count: cursorOffsets.count)
        var anchorIndex = 0
        var sourceOffset = 0
        var result = ""
        result.reserveCapacity(text.utf8.count)
        var resultLength = 0
        let hex = Array("0123456789abcdef")

        for scalar in text.unicodeScalars {
            while anchorIndex < anchors.count && anchors[anchorIndex].element <= sourceOffset {
                mapped[anchors[anchorIndex].offset] = resultLength
                anchorIndex += 1
            }
            sourceOffset += scalar.utf16.count
            switch scalar.value {
            case 0x22:
                result += "\\\""
                resultLength += 2
            case 0x5C:
                result += "\\\\"
                resultLength += 2
            case 0x08:
                result += "\\b"
                resultLength += 2
            case 0x0C:
                result += "\\f"
                resultLength += 2
            case 0x0A:
                result += "\\n"
                resultLength += 2
            case 0x0D:
                result += "\\r"
                resultLength += 2
            case 0x09:
                result += "\\t"
                resultLength += 2
            case 0x00...0x1F:
                let value = Int(scalar.value)
                result += "\\u00"
                result.append(hex[(value >> 4) & 0x0F])
                result.append(hex[value & 0x0F])
                resultLength += 6
            default:
                result.unicodeScalars.append(scalar)
                resultLength += scalar.utf16.count
            }
        }
        while anchorIndex < anchors.count {
            mapped[anchors[anchorIndex].offset] = resultLength
            anchorIndex += 1
        }
        return (result, mapped)
    }

    /// Split separators, transitions into uppercase and acronym boundaries in one pass.
    /// Map cursor anchors using the whole input: a prefix alone cannot know that the S in
    /// HTTPS|erver starts a new word. Non-Latin letters and digits are retained.
    private func identifierTransform(_ text: String, cursorOffsets: [Int]) -> (text: String, cursors: [Int]) {
        let characters = Array(text)
        let locale = Locale(identifier: "en_US_POSIX")
        // swiftlint:disable:next unused_enumerated - `anchors[i].offset` is read below; the index maps each cursor back.
        let anchors = cursorOffsets.enumerated().sorted { $0.element < $1.element }
        var mapped = Array(repeating: 0, count: cursorOffsets.count)
        var anchorIndex = 0
        var sourceOffset = 0
        var result = ""
        var resultLength = 0
        var atWordStart = true
        for (index, character) in characters.enumerated() {
            while anchorIndex < anchors.count && anchors[anchorIndex].element <= sourceOffset {
                mapped[anchors[anchorIndex].offset] = resultLength
                anchorIndex += 1
            }
            sourceOffset += String(character).utf16.count
            guard character.isLetter || character.isNumber else {
                atWordStart = true
                continue
            }
            if !atWordStart && character.isUppercase {
                let previous = characters[index - 1]
                let nextIsLower = index + 1 < characters.count && characters[index + 1].isLowercase
                // Uncased scripts also delimit a following capital (中文User). Relying on
                // isNumber here made 東京User vary with the platform's Unicode numeric table.
                atWordStart = !previous.isUppercase || nextIsLower
            }
            if atWordStart && !result.isEmpty && (self == .snake || self == .kebab) {
                result.append(self == .snake ? "_" : "-")
                resultLength += 1
            }
            let capitalize = atWordStart && (self == .pascal || (self == .camel && !result.isEmpty))
            let piece: String
            if capitalize {
                // One input character can uppercase into several (ß → SS, ﬃ → FFI).
                // Keep one initial capital so a second conversion sees the same word.
                let upper = String(character).uppercased(with: locale)
                piece = String(upper.prefix(1)) + String(upper.dropFirst()).lowercased(with: locale)
            } else {
                piece = String(character).lowercased(with: locale)
            }
            result += piece
            resultLength += piece.utf16.count
            atWordStart = false
        }
        while anchorIndex < anchors.count {
            mapped[anchors[anchorIndex].offset] = resultLength
            anchorIndex += 1
        }
        return (result, mapped)
    }

    /// Lower-cases everything, then re-capitalizes the first letter of each sentence.
    private static func sentenceCased(_ text: String, locale: Locale) -> String {
        let lowered = text.lowercased(with: locale)
        var result = ""
        result.reserveCapacity(lowered.count)
        var atSentenceStart = true
        for character in lowered {
            if atSentenceStart, character.isLetter {
                result += String(character).uppercased(with: locale)
                atSentenceStart = false
                continue
            }
            result.append(character)
            if character == "." || character == "!" || character == "?" || character == "\n" {
                atSentenceStart = true
            }
        }
        return result
    }
}

// MARK: - Random values

/// §3.5: `%random:SPEC%` / `{{random:SPEC}}`.
///
/// | spec | result |
/// |---|---|
/// | *(empty)*    | integer 0–99 |
/// | `1-100`      | integer in the inclusive range |
/// | `a\|b\|c`    | one of the pipe-separated choices (verbatim, whitespace-trimmed) |
/// | `hex:8`      | 8 lowercase hex characters |
/// | `alnum:12`   | 12 alphanumeric characters |
/// | `digits:6`   | 6 digits |
/// | `letters:8`  | 8 lowercase letters |
public enum MacroRandom {

    /// Hard cap so a malformed spec cannot ask for a megabyte of noise mid-expansion.
    public static let maxGeneratedLength = 256

    public static func value(spec rawSpec: String) -> String {
        let spec = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        if spec.isEmpty {
            return String(Int.random(in: 0...99))
        }

        // Pipe list wins first: a choice list may legitimately contain "-" or ":".
        if spec.contains("|") {
            let choices = spec.components(separatedBy: "|")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            return choices.randomElement() ?? ""
        }

        if let colon = spec.firstIndex(of: ":") {
            let kind = String(spec[..<colon]).lowercased()
            let countText = String(spec[spec.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            let count = min(max(Int(countText) ?? 0, 0), maxGeneratedLength)
            if count > 0, let pool = alphabet(for: kind) {
                return String((0..<count).map { _ in pool.randomElement() ?? "0" })
            }
        }

        if let dash = numericRangeSeparator(in: spec) {
            let lowText = String(spec[..<dash]).trimmingCharacters(in: .whitespaces)
            let highText = String(spec[spec.index(after: dash)...]).trimmingCharacters(in: .whitespaces)
            if let low = Int(lowText), let high = Int(highText) {
                let range = low <= high ? low...high : high...low
                return String(Int.random(in: range))
            }
        }

        // Unrecognized spec — behave like the bare form rather than emitting nothing.
        return String(Int.random(in: 0...99))
    }

    /// Finds the `-` that separates a numeric range, skipping a leading sign (`-5--1`).
    private static func numericRangeSeparator(in spec: String) -> String.Index? {
        var index = spec.startIndex
        if index < spec.endIndex, spec[index] == "-" || spec[index] == "+" {
            index = spec.index(after: index)
        }
        while index < spec.endIndex {
            if spec[index] == "-" { return index }
            index = spec.index(after: index)
        }
        return nil
    }

    private static func alphabet(for kind: String) -> [Character]? {
        switch kind {
        case "hex": return Array("0123456789abcdef")
        case "alnum", "alphanumeric": return Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        case "digits", "digit", "num", "number": return Array("0123456789")
        case "letters", "letter", "alpha": return Array("abcdefghijklmnopqrstuvwxyz")
        default: return nil
        }
    }
}

// MARK: - Counters

/// §3.5: Persistent named counters backing `%counter:name%` / `{{counter:name}}`.
///
/// Values survive relaunch. A render operation reserves a value once; cancellation can leave
/// a gap because output may already have escaped. Values are never rolled back on cancellation.
public final class MacroCounterStore: @unchecked Sendable {

    public static let shared = MacroCounterStore()

    public static let defaultDefaultsKey = "devtype.macroCounters"

    /// How long counter changes are coalesced before `.devTypeMacroCountersChanged` is posted.
    /// A burst of `%counter%` expansions produces one notification (and so one
    /// `preferences.json` package write) instead of one per expansion.
    public static let defaultChangeNotificationDelay: TimeInterval = 0.5

    private let lock = UnfairLock()
    // Serialize mutations through persistence; readers never wait on UserDefaults callbacks.
    private let mutationLock = NSLock()
    private let defaults: UserDefaults
    private let defaultsKey: String
    private var values: [String: Int]
    private let changeNotificationDelay: TimeInterval
    /// Owns `changeNotificationPending`; the coalesced post runs here, never on the expansion thread.
    private let notifyQueue = DispatchQueue(label: "devtype.macroCounters.notify", qos: .utility)
    private var changeNotificationPending = false

    public init(
        defaults: UserDefaults = .standard,
        defaultsKey: String = MacroCounterStore.defaultDefaultsKey,
        changeNotificationDelay: TimeInterval = MacroCounterStore.defaultChangeNotificationDelay
    ) {
        self.defaults = defaults
        self.defaultsKey = defaultsKey
        self.changeNotificationDelay = max(0, changeNotificationDelay)
        self.values = Self.normalizeCounters(
            (defaults.dictionary(forKey: defaultsKey) as? [String: Int]) ?? [:]
        )
    }

    private static func normalize(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? "default" : trimmed
    }

    public static func normalizeCounters(_ raw: [String: Int]) -> [String: Int] {
        var normalized: [String: Int] = [:]
        normalized.reserveCapacity(raw.count)
        for key in raw.keys.sorted() {
            if let value = raw[key] {
                normalized[normalize(key)] = value
            }
        }
        return normalized
    }

    /// Reloads in-memory counter values from `defaults` without posting change notifications
    /// (used after `SyncedPreferencesStore` applies a remote snapshot to `UserDefaults`).
    public func reloadFromDefaults() {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let loaded = Self.normalizeCounters(
            (defaults.dictionary(forKey: defaultsKey) as? [String: Int]) ?? [:]
        )
        lock.lock()
        values = loaded
        lock.unlock()
    }

    /// Current value without advancing. Used by previews so the editor never mutates state.
    public func value(for name: String) -> Int {
        let key = Self.normalize(name)
        return lock.withLock { values[key] ?? 0 }
    }

    /// Advances and returns the new value.
    ///
    /// Addition is saturating: a crafted `%counter:x:+9223372036854775807%` spec
    /// persists `Int.max`, and trapping arithmetic here would crash the app on the
    /// next expansion — a crash loop that survives relaunch because values are
    /// persisted to defaults.
    @discardableResult
    public func advance(_ name: String, by step: Int = 1) -> Int {
        let next: Int = {
            mutationLock.lock()
            defer { mutationLock.unlock() }
            let key = Self.normalize(name)
            let snapshot: [String: Int]
            let computed: Int
            lock.lock()
            let (sum, overflow) = (values[key] ?? 0).addingReportingOverflow(step)
            computed = overflow ? (step > 0 ? Int.max : Int.min) : sum
            values[key] = computed
            snapshot = values
            lock.unlock()
            defaults.set(snapshot, forKey: defaultsKey)
            return computed
        }()
        scheduleChangeNotification()
        return next
    }

    public func set(_ name: String, to newValue: Int) {
        mutationLock.lock()
        let key = Self.normalize(name)
        let snapshot: [String: Int]
        lock.lock()
        values[key] = newValue
        snapshot = values
        lock.unlock()
        defaults.set(snapshot, forKey: defaultsKey)
        mutationLock.unlock()
        scheduleChangeNotification()
    }

    public func reset(_ name: String) {
        set(name, to: 0)
    }

    public func resetAll() {
        mutationLock.lock()
        lock.lock()
        values.removeAll()
        lock.unlock()
        defaults.removeObject(forKey: defaultsKey)
        mutationLock.unlock()
        scheduleChangeNotification()
    }

    /// Posts one `.devTypeMacroCountersChanged` (object: this store) per coalescing window.
    ///
    /// Counter changes deliberately do not post `.devTypePreferencesChanged`: that notification
    /// fans out to menu rebuilds, the Home view, the secret manager and a synchronous package
    /// write, none of which should run once per `%counter%` expansion. The post happens on
    /// `notifyQueue` after the window, so the observer reads the latest persisted values.
    private func scheduleChangeNotification() {
        notifyQueue.async { [weak self] in
            guard let self, !self.changeNotificationPending else { return }
            self.changeNotificationPending = true
            self.notifyQueue.asyncAfter(deadline: .now() + self.changeNotificationDelay) { [weak self] in
                guard let self else { return }
                self.changeNotificationPending = false
                NotificationCenter.default.post(name: .devTypeMacroCountersChanged, object: self)
            }
        }
    }
}

extension Notification.Name {
    /// Coalesced signal that `MacroCounterStore` persisted new counter values. Only
    /// `SyncedPreferencesStore` observes it, to carry the counters into `preferences.json`.
    public static let devTypeMacroCountersChanged = Notification.Name("devtype.macroCounters.changed")
}

// MARK: - Volatile value memoization

/// Volatile values owned by one render operation. Production is serialized with publication,
/// and a value never expires or gets evicted while that operation is alive.
public final class MacroVolatileStore: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: String] = [:]

    public init() {}

    public func value(forKey key: String, produce: () -> String) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries[key] { return existing }
        let produced = produce()
        entries[key] = produced
        return produced
    }
}

// MARK: - Expansion context snapshot

/// Immutable snapshot of frontmost app, window, browser URL, and macOS user context captured once
/// per expansion. Always injected explicitly by the caller (`EventTapEngine` or tests) so macro
/// rendering never queries `NSWorkspace`, `BrowserURLBridge`, or system user APIs implicitly.
public struct ExpansionContextSnapshot: Equatable, Hashable, Sendable {
    public let browserURL: String?
    public let appName: String?
    public let appBundleID: String?
    public let windowTitle: String?
    public let userFullName: String?
    public let userShortName: String?

    public static let empty = ExpansionContextSnapshot()

    public init(
        browserURL: String? = nil,
        appName: String? = nil,
        appBundleID: String? = nil,
        windowTitle: String? = nil,
        userFullName: String? = nil,
        userShortName: String? = nil
    ) {
        self.browserURL = browserURL
        self.appName = appName
        self.appBundleID = appBundleID
        self.windowTitle = windowTitle
        self.userFullName = userFullName
        self.userShortName = userShortName
    }

    /// Resolves `{{url}}`, `{{url:host}}`, `{{url:path}}` (and percent equivalents) from the
    /// frozen `browserURL`. Returns an empty string when unavailable or invalid.
    public func urlValue(spec: String? = nil) -> String {
        guard let raw = browserURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return ""
        }
        guard let normalizedSpec = spec?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalizedSpec.isEmpty else {
            return raw
        }
        guard let components = URLComponents(string: raw) else {
            return ""
        }
        switch normalizedSpec {
        case "host":
            return components.host ?? ""
        case "path":
            return components.path
        default:
            return ""
        }
    }
}

// MARK: - Macro environment

/// Injectable collaborators. Each environment owns an operation memo by default; the counter
/// store is shared because its persistent sequence spans operations.
public struct MacroEnvironment {
    public var locale: Locale
    public var timeZone: TimeZone
    public var counters: MacroCounterStore
    public var volatileValues: MacroVolatileStore
    public var memoSalt: String
    /// When true, `%counter:%` and `{{counter:}}` peek the next value without advancing
    /// `counters` or memoizing into `volatileValues`. Used by live fill-in previews so edits
    /// stay side-effect-free while showing the exact value that submission will insert.
    public var peekCounters: Bool
    /// Named and positional captures extracted from a regex trigger match (`{{name}}`, `{{1}}`).
    public var regexCaptures: [String: String]
    /// Optional pre-resolved or explicit executor for `%shell:...%`, `%script:...%`,
    /// `{{shell:...}}`, and `{{script:...}}`. Nil by default so previews, tests, and default
    /// rendering paths never spawn subprocesses.
    public var scriptResolver: ((ScriptMacroKind, String) -> Result<String, ScriptExecutionFailure>)?
    /// What a script macro renders to when there is no `scriptResolver`. False (every delivery
    /// path): the render fails with `.scriptExecutionFailed`, so a command that was not run is
    /// never typed into the user's document as its own source text. True only for
    /// `MacroRenderer.preview`, which shows the macro's source as a placeholder.
    public var rendersScriptPlaceholders: Bool = false
    /// Optional explicit clipboard provider used when `clipboardText` is omitted by a caller.
    /// Nil by default so template rendering never reads `NSPasteboard.general` implicitly.
    public var clipboardProvider: (() -> String?)?
    /// Frozen host/app/browser/user context for native context macros (`{{url}}`, `{{app}}`,
    /// `{{app_id}}`, `{{window}}`, `{{user}}`, `{{username}}`). Empty by default so previews and
    /// unit tests stay local-first and side-effect-free.
    public var contextSnapshot: ExpansionContextSnapshot

    public init(
        locale: Locale = .current,
        timeZone: TimeZone = .current,
        counters: MacroCounterStore = .shared,
        volatileValues: MacroVolatileStore = MacroVolatileStore(),
        memoSalt: String = UUID().uuidString,
        peekCounters: Bool = false,
        regexCaptures: [String: String] = [:],
        scriptResolver: ((ScriptMacroKind, String) -> Result<String, ScriptExecutionFailure>)? = nil,
        clipboardProvider: (() -> String?)? = nil,
        contextSnapshot: ExpansionContextSnapshot = .empty
    ) {
        self.locale = locale
        self.timeZone = timeZone
        self.counters = counters
        self.volatileValues = volatileValues
        self.memoSalt = memoSalt
        self.peekCounters = peekCounters
        self.regexCaptures = regexCaptures
        self.scriptResolver = scriptResolver
        self.clipboardProvider = clipboardProvider
        self.contextSnapshot = contextSnapshot
    }

    public static var `default`: MacroEnvironment { MacroEnvironment() }

    private static let keySeparator = "\u{1}"

    /// Memo key for a volatile token. `syntax` separates the TextExpander and mustache passes so
    /// their occurrence counters cannot collide.
    public func memoKey(syntax: String, kind: String, spec: String, occurrence: Int) -> String {
        [syntax, kind, spec, "\(occurrence)", memoSalt].joined(separator: Self.keySeparator)
    }

    /// Resolves a `random` token, memoized for the current expansion.
    public func randomValue(spec: String, syntax: String, occurrence: Int) -> String {
        volatileValues.value(forKey: memoKey(syntax: syntax, kind: "random", spec: spec, occurrence: occurrence)) {
            MacroRandom.value(spec: spec)
        }
    }

    /// Resolves a `counter` token, advancing it at most once per expansion.
    /// Counter identity is intentionally *not* salted by template or occurrence: every
    /// `{{counter:invoice}}` in one expansion renders the same number.
    public func counterValue(name: String, step: Int) -> String {
        if peekCounters {
            let current = counters.value(for: name)
            let (sum, overflow) = current.addingReportingOverflow(step)
            let next = overflow ? (step > 0 ? Int.max : Int.min) : sum
            return String(next)
        }
        let key = ["counter", name.trimmingCharacters(in: .whitespaces).lowercased(), "\(step)", memoSalt]
            .joined(separator: Self.keySeparator)
        return volatileValues.value(forKey: key) {
            String(counters.advance(name, by: step))
        }
    }

    /// UUIDs, like random values, stay fixed for each occurrence in this operation.
    public func uuidValue(spec: String, syntax: String = "direct", occurrence: Int = 0) -> String {
        volatileValues.value(forKey: memoKey(syntax: syntax, kind: "uuid", spec: spec, occurrence: occurrence)) {
            let raw = UUID().uuidString
            switch spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "short": return String(raw.prefix(8))
            case "lower", "lowercase": return raw.lowercased()
            case "compact": return raw.replacingOccurrences(of: "-", with: "")
            default: return raw
            }
        }
    }
}

/// §3.5: Parses `name` / `name:+5` out of a counter macro body.
public enum MacroCounterSpec {
    /// Bounds one counter step so a crafted spec (`+9223372036854775807`) cannot
    /// push a persistent counter to the integer edge on its first expansion.
    /// No legitimate counter needs more than a million increments per use.
    public static let maxStepMagnitude = 1_000_000

    public static func parse(_ body: String) -> (name: String, step: Int) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.lastIndex(of: ":") else {
            return (trimmed.isEmpty ? "default" : trimmed, 1)
        }
        let tail = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        guard tail.hasPrefix("+") || tail.hasPrefix("-"), let step = Int(tail) else {
            return (trimmed, 1)
        }
        let name = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
        let clamped = min(max(step, -maxStepMagnitude), maxStepMagnitude)
        return (name.isEmpty ? "default" : name, clamped)
    }
}
