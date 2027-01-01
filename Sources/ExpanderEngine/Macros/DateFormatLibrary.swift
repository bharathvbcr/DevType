import Foundation

/// A named date/time output format usable from `%date:NAME%` and `{{date:NAME}}`.
///
/// Presets give users friendly, discoverable formats (US, full date, ISO, …)
/// without memorizing `DateFormatter` patterns. Any spec that does not match a
/// preset name is treated as a raw Unicode date-format pattern (backwards
/// compatible with the previous behavior).
public struct DatePreset: Equatable, Identifiable {
    public enum Style: Equatable {
        /// Fixed `DateFormatter.dateFormat` pattern (locale-independent shape).
        case pattern(String)
        /// Localized `DateFormatter` styles.
        case styles(date: DateFormatter.Style, time: DateFormatter.Style)
    }

    /// Preset name typed by the user, e.g. "us" in `%date:us%`.
    public let id: String
    /// Short human-readable title for menus ("US", "Full", …).
    public let title: String
    public let style: Style

    public init(id: String, title: String, style: Style) {
        self.id = id
        self.title = title
        self.style = style
    }
}

/// §3.5: A relative date offset parsed out of a date macro spec.
///
/// Grammar: one or more `[+-]<digits><unit>` groups, e.g. `+1d`, `-2w`, `+1y-3M`, `+1D`
/// (TextExpander writes the unit uppercase). Units:
///
/// | unit | meaning |
/// |---|---|
/// | `y` / `Y` | years |
/// | `M`       | months (**case sensitive** — uppercase) |
/// | `w` / `W` | weeks |
/// | `d` / `D` | days |
/// | `h` / `H` | hours |
/// | `m`       | minutes (**case sensitive** — lowercase) |
/// | `s` / `S` | seconds |
///
/// Arithmetic is always performed through `Calendar.date(byAdding:)`, never by adding a raw
/// `TimeInterval`, so DST transitions and variable month lengths behave the way users expect.
public struct DateOffset: Equatable, Sendable {
    public var years: Int
    public var months: Int
    public var weeks: Int
    public var days: Int
    public var hours: Int
    public var minutes: Int
    public var seconds: Int

    public init(
        years: Int = 0,
        months: Int = 0,
        weeks: Int = 0,
        days: Int = 0,
        hours: Int = 0,
        minutes: Int = 0,
        seconds: Int = 0
    ) {
        self.years = years
        self.months = months
        self.weeks = weeks
        self.days = days
        self.hours = hours
        self.minutes = minutes
        self.seconds = seconds
    }

    public var isZero: Bool {
        years == 0 && months == 0 && weeks == 0 && days == 0
            && hours == 0 && minutes == 0 && seconds == 0
    }

    public var dateComponents: DateComponents {
        var components = DateComponents()
        components.year = years
        components.month = months
        components.weekOfYear = weeks
        components.day = days
        components.hour = hours
        components.minute = minutes
        components.second = seconds
        return components
    }

    /// Parses `+1d`, `-2w`, `+1y-3M`, `+1D`, … Returns `nil` for anything that is not a
    /// well-formed offset (so a raw `DateFormatter` pattern is never mistaken for one).
    public static func parse(_ raw: String) -> DateOffset? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        var offset = DateOffset()
        var index = text.startIndex
        var matchedAny = false

        while index < text.endIndex {
            let sign = text[index]
            guard sign == "+" || sign == "-" else { return nil }
            let negative = (sign == "-")
            index = text.index(after: index)

            var digits = ""
            while index < text.endIndex, text[index].isNumber, text[index].isASCII {
                digits.append(text[index])
                index = text.index(after: index)
            }
            guard !digits.isEmpty, digits.count <= 6, let magnitude = Int(digits) else { return nil }
            guard index < text.endIndex else { return nil }

            let unit = text[index]
            index = text.index(after: index)
            let value = negative ? -magnitude : magnitude

            switch unit {
            case "y", "Y": offset.years += value
            case "M": offset.months += value
            case "w", "W": offset.weeks += value
            case "d", "D": offset.days += value
            case "h", "H": offset.hours += value
            case "m": offset.minutes += value
            case "s", "S": offset.seconds += value
            default: return nil
            }
            matchedAny = true
        }

        return matchedAny ? offset : nil
    }

    /// Applies the offset with calendar arithmetic. Falls back to the input date if the
    /// calendar cannot represent the result.
    public func apply(to date: Date, calendar: Calendar) -> Date {
        guard !isZero else { return date }
        return calendar.date(byAdding: dateComponents, to: date) ?? date
    }
}

/// Parsed components of a date macro spec (`format`, optional relative `offset`,
/// optional per-macro `tz=` time zone identifier, and optional `locale=` identifier).
public struct ParsedDateSpec: Equatable, Sendable {
    public let format: String
    public let offset: DateOffset?
    public let timeZoneIdentifier: String?
    public let localeIdentifier: String?

    public init(
        format: String,
        offset: DateOffset? = nil,
        timeZoneIdentifier: String? = nil,
        localeIdentifier: String? = nil
    ) {
        self.format = format
        self.offset = offset
        self.timeZoneIdentifier = timeZoneIdentifier
        self.localeIdentifier = localeIdentifier
    }

    /// True when at least one modifier (`offset`, `tz=`, or `locale=`) was parsed.
    public var hasModifiers: Bool {
        offset != nil || timeZoneIdentifier != nil || localeIdentifier != nil
    }
}

public enum DateFormatLibrary {

    /// Menu / picker ordering. `id` is what appears in snippet macros.
    public static let presets: [DatePreset] = [
        DatePreset(id: "us",        title: "US",            style: .pattern("MM/dd/yyyy")),
        DatePreset(id: "uslong",    title: "US Long",       style: .pattern("MMMM d, yyyy")),
        DatePreset(id: "iso",       title: "ISO",           style: .pattern("yyyy-MM-dd")),
        DatePreset(id: "eu",        title: "EU",            style: .pattern("dd/MM/yyyy")),
        DatePreset(id: "full",      title: "Full",          style: .styles(date: .full, time: .none)),
        DatePreset(id: "long",      title: "Long",          style: .styles(date: .long, time: .none)),
        DatePreset(id: "medium",    title: "Medium",        style: .styles(date: .medium, time: .none)),
        DatePreset(id: "short",     title: "Short",         style: .styles(date: .short, time: .none)),
        DatePreset(id: "datetime",  title: "Date & Time",   style: .styles(date: .medium, time: .short)),
        DatePreset(id: "time",      title: "Time",          style: .styles(date: .none, time: .medium)),
        DatePreset(id: "timeshort", title: "Time Short",    style: .styles(date: .none, time: .short)),
        DatePreset(id: "time24",    title: "Time (24h)",    style: .pattern("HH:mm")),
        DatePreset(id: "weekday",   title: "Weekday",       style: .pattern("EEEE")),
        DatePreset(id: "monthyear", title: "Month & Year",  style: .pattern("MMMM yyyy")),
        DatePreset(id: "day",       title: "Day",           style: .pattern("dd")),
        DatePreset(id: "year",      title: "Year",          style: .pattern("yyyy"))
    ]

    /// §2.9: built **once**. This used to be a computed property, so the 16-entry dictionary
    /// was rebuilt on every `format()` call — i.e. on every date macro of every expansion.
    private static let presetsByID: [String: DatePreset] =
        Dictionary(presets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

    /// Built once for fast validation of `locale=<id>` override identifiers.
    private static let availableLocaleIdentifiers: Set<String> = {
        var ids = Set(Locale.availableIdentifiers.map {
            Locale.canonicalIdentifier(from: $0).lowercased()
        })
        ids.insert("en_us_posix")
        return ids
    }()

    /// Preset used when a date macro carries only modifiers (`{{date:+1d}}`, `{{date:tz=UTC}}`, `%@+1D%`).
    private static let bareOffsetPresetID = "medium"

    /// Canonical TextExpander strftime date/time tokens mapped to UTS #35 `DateFormatter` patterns.
    ///
    /// Shared by `MacroParser`, `MacroPreview`, `SpeechMacroRenderer`, `RTFDRichTextCompiler`,
    /// and `TEImporter` so expansion, preview, speech, rich text, and import diagnostics all agree
    /// on the exact supported token set.
    public static let textExpanderDateTokenPatterns: [String: String] = [
        "%Y": "yyyy",
        "%y": "yy",
        "%m": "MM",
        "%1m": "M",
        "%d": "dd",
        "%1d": "d",
        "%e": "d",
        "%B": "MMMM",
        "%b": "MMM",
        "%A": "EEEE",
        "%a": "EEE",
        "%H": "HH",
        "%1H": "H",
        "%I": "hh",
        "%1I": "h",
        "%M": "mm",
        "%S": "ss",
        "%p": "a",
        "%Z": "zzz",
        "%z": "Z",
        "%j": "DDD"
    ]

    /// Returns the UTS #35 `DateFormatter` pattern for a canonical TextExpander strftime token
    /// (including its leading `%`, e.g. `"%Y"` → `"yyyy"`, `"%1m"` → `"M"`), or `nil` if unsupported.
    public static func textExpanderDatePattern(for token: String) -> String? {
        textExpanderDateTokenPatterns[token]
    }

    public static func preset(named name: String) -> DatePreset? {
        presetsByID[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    // MARK: - Formatter cache (§2.9)

    /// §2.9: `DateFormatter` allocation costs ~1 ms. The cache is keyed by
    /// `(shape, locale, time zone)` — **locale is part of the key**, which is what makes a
    /// region change safe: a new locale simply produces new keys instead of silently reusing a
    /// formatter that was pinned to `Locale.current` at first use.
    private static let formatterLock = UnfairLock()
    private static var formatterCache: [String: DateFormatter] = [:]
    /// Bounded so a template full of one-off `DateFormatter` patterns cannot grow without limit.
    private static let formatterCacheLimit = 64

    private static let keySeparator = "\u{1}"

    /// Cached formatter for a raw `DateFormatter` pattern.
    public static func formatter(pattern: String, locale: Locale, timeZone: TimeZone) -> DateFormatter {
        let key = ["p", pattern, locale.identifier, timeZone.identifier].joined(separator: keySeparator)
        return cachedFormatter(key: key) {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = timeZone
            formatter.dateFormat = pattern
            return formatter
        }
    }

    /// Cached formatter for localized date/time styles.
    public static func formatter(
        dateStyle: DateFormatter.Style,
        timeStyle: DateFormatter.Style,
        locale: Locale,
        timeZone: TimeZone
    ) -> DateFormatter {
        let key = ["s", "\(dateStyle.rawValue)", "\(timeStyle.rawValue)", locale.identifier, timeZone.identifier]
            .joined(separator: keySeparator)
        return cachedFormatter(key: key) {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = timeZone
            formatter.dateStyle = dateStyle
            formatter.timeStyle = timeStyle
            return formatter
        }
    }

    /// `DateFormatter` is documented as safe for concurrent *formatting* once configured; the
    /// lock only guards configuration + dictionary mutation.
    private static func cachedFormatter(key: String, make: () -> DateFormatter) -> DateFormatter {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        if let existing = formatterCache[key] { return existing }
        if formatterCache.count >= formatterCacheLimit {
            formatterCache.removeAll(keepingCapacity: true)
        }
        let formatter = make()
        formatterCache[key] = formatter
        return formatter
    }

    // MARK: - Spec parsing (§3.5)

    private enum TrailingModifier {
        case offset(DateOffset)
        case timeZone(String)
        case locale(String)
    }

    /// Arithmetic calendar for date offsets. Gregorian so `+1M` means "next month" regardless
    /// of the user's preferred calendar display, with the caller's locale/zone attached so DST
    /// boundaries resolve correctly.
    public static func arithmeticCalendar(locale: Locale, timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        calendar.timeZone = timeZone
        return calendar
    }

    /// Parses a date macro spec by peeling recognized trailing `:tz=<id>`, `:locale=<id>`,
    /// and `:<offset>` modifiers from right to left.
    ///
    /// Raw `DateFormatter` patterns containing colons (e.g. `HH:mm:ss`) are preserved, and
    /// fixed timezone offsets containing colons (e.g. `tz=UTC+05:30`) are kept intact.
    public static func parseSpec(_ spec: String) -> ParsedDateSpec {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ParsedDateSpec(format: spec) }

        var remaining = trimmed
        var offset: DateOffset?
        var timeZoneIdentifier: String?
        var localeIdentifier: String?
        var peeledAny = false

        while !remaining.isEmpty, let (prefix, modifier) = peelTrailingModifier(from: remaining) {
            switch modifier {
            case .offset(let parsedOffset):
                if offset == nil {
                    offset = parsedOffset
                }
            case .timeZone(let tz):
                if timeZoneIdentifier == nil {
                    timeZoneIdentifier = tz
                }
            case .locale(let loc):
                if localeIdentifier == nil {
                    localeIdentifier = loc
                }
            }
            peeledAny = true
            remaining = prefix
        }

        guard peeledAny else { return ParsedDateSpec(format: spec) }
        return ParsedDateSpec(
            format: remaining,
            offset: offset,
            timeZoneIdentifier: timeZoneIdentifier,
            localeIdentifier: localeIdentifier
        )
    }

    /// §3.5: splits a date macro spec into its format part and an optional trailing offset.
    ///
    ///     "iso:+1d"     -> ("iso", +1 day)
    ///     "+1d"         -> ("",    +1 day)
    ///     "HH:mm"       -> ("HH:mm", nil)   // "mm" is not offset syntax
    ///     "yyyy-MM-dd"  -> ("yyyy-MM-dd", nil)
    ///
    /// Only recognized trailing modifiers are peeled — so existing patterns containing colons
    /// are untouched.
    public static func splitSpec(_ spec: String) -> (format: String, offset: DateOffset?) {
        let parsed = parseSpec(spec)
        return (parsed.format, parsed.offset)
    }

    private static func peelTrailingModifier(from remaining: String) -> (prefix: String, modifier: TrailingModifier)? {
        if let lastColon = remaining.lastIndex(of: ":") {
            let tail = String(remaining[remaining.index(after: lastColon)...])
            if let modifier = parseTrailingModifierSegment(tail) {
                return (String(remaining[..<lastColon]), modifier)
            }

            // Support fixed-offset timezone values containing a colon, such as `tz=UTC+05:30`
            // or `tz=-04:00`, where the final segment is two ASCII minute digits.
            let trimmedTail = tail.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedTail.count == 2, trimmedTail.allSatisfy({ $0.isNumber && $0.isASCII }) {
                let beforeLastColon = remaining[..<lastColon]
                if let prevColon = beforeLastColon.lastIndex(of: ":") {
                    let wideTail = String(remaining[remaining.index(after: prevColon)...])
                    if let modifier = parseColonTimeZoneModifier(wideTail) {
                        return (String(remaining[..<prevColon]), modifier)
                    }
                } else if let modifier = parseColonTimeZoneModifier(remaining) {
                    return ("", modifier)
                }
            }

            return nil
        }

        if let modifier = parseTrailingModifierSegment(remaining) {
            return ("", modifier)
        }
        return nil
    }

    private static func parseTrailingModifierSegment(_ segment: String) -> TrailingModifier? {
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("tz=") {
            let value = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            return .timeZone(value)
        }
        if lower.hasPrefix("locale=") {
            let value = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            return .locale(value)
        }
        if let offset = DateOffset.parse(trimmed) {
            return .offset(offset)
        }
        return nil
    }

    private static func parseColonTimeZoneModifier(_ segment: String) -> TrailingModifier? {
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("tz=") else { return nil }
        let value = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, parseFixedOffsetTimeZone(value) != nil else { return nil }
        return .timeZone(value)
    }

    // MARK: - Modifier resolution

    /// Resolves a `tz=` modifier value using IANA identifiers, timezone abbreviations,
    /// and fixed UTC/GMT offsets (e.g. `UTC+05:30`, `GMT-04:00`, `+0530`, `-04`, `Z`).
    public static func resolveTimeZone(_ identifier: String) -> TimeZone? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed == "Z" || trimmed == "z" {
            return TimeZone(secondsFromGMT: 0)
        }
        if let tz = TimeZone(identifier: trimmed) {
            return tz
        }
        if let tz = TimeZone(abbreviation: trimmed) ?? TimeZone(abbreviation: trimmed.uppercased()) {
            return tz
        }
        return parseFixedOffsetTimeZone(trimmed)
    }

    private static func parseFixedOffsetTimeZone(_ raw: String) -> TimeZone? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = text.uppercased()
        if upper.hasPrefix("UTC") || upper.hasPrefix("GMT") {
            text = String(text.dropFirst(3))
        }

        guard let first = text.first, first == "+" || first == "-" else { return nil }
        let sign = first == "-" ? -1 : 1
        let body = String(text.dropFirst())
        guard !body.isEmpty else { return nil }

        let hourText: String
        let minuteText: String
        if body.contains(":") {
            let parts = body.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            hourText = String(parts[0])
            minuteText = String(parts[1])
            guard (1...2).contains(hourText.count), minuteText.count == 2 else { return nil }
        } else if body.count == 4 {
            hourText = String(body.prefix(2))
            minuteText = String(body.suffix(2))
        } else if (1...2).contains(body.count) {
            hourText = body
            minuteText = "00"
        } else {
            return nil
        }

        guard hourText.allSatisfy({ $0.isNumber && $0.isASCII }),
              minuteText.allSatisfy({ $0.isNumber && $0.isASCII }),
              let hours = Int(hourText),
              let minutes = Int(minuteText),
              hours <= 18,
              minutes < 60
        else {
            return nil
        }

        let totalSeconds = (hours * 3_600) + (minutes * 60)
        guard totalSeconds <= 18 * 3_600 else { return nil }
        return TimeZone(secondsFromGMT: sign * totalSeconds)
    }

    /// Resolves a `locale=` modifier value against known ICU locale identifiers.
    /// Returns `nil` for unrecognized identifiers so callers fall back to the environment locale.
    /// A `tz=` value an importer may write into a `{{date:...}}` spec, or `nil`. The value must
    /// resolve, and may only use characters a time-zone identifier or fixed offset needs: an
    /// imported string is otherwise written verbatim into the macro, where `}}` would close it
    /// early and a `:` would smuggle in another modifier.
    public static func importableTimeZoneModifier(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isImportableModifierValue(trimmed, allowColon: true), resolveTimeZone(trimmed) != nil else {
            return nil
        }
        return trimmed
    }

    /// A `locale=` value an importer may write into a `{{date:...}}` spec, or `nil`; see
    /// `importableTimeZoneModifier`. Locale identifiers never need a colon.
    public static func importableLocaleModifier(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isImportableModifierValue(trimmed, allowColon: false), resolveLocale(trimmed) != nil else {
            return nil
        }
        return trimmed
    }

    private static func isImportableModifierValue(_ value: String, allowColon: Bool) -> Bool {
        guard !value.isEmpty, value.utf16.count <= 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) { return true }
            switch scalar {
            case "_", "-", "+", "/", "@", "=", ".", ";": return true
            case ":": return allowColon
            default: return false
            }
        }
    }

    public static func resolveLocale(_ identifier: String) -> Locale? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // BCP-47 tags ("fr-FR", the form Espanso and most configs use) canonicalize to themselves
        // on current macOS, while the available-identifier set is ICU-style ("fr_FR"), so fold
        // the separator in the language/region part first. Keywords after "@" keep theirs.
        let parts = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        let icuStyle = parts[0].replacingOccurrences(of: "-", with: "_")
            + (parts.count > 1 ? "@" + parts[1] : "")
        let canonical = Locale.canonicalIdentifier(from: icuStyle)
        let base = canonical.split(separator: "@", maxSplits: 1).first.map(String.init) ?? canonical
        guard availableLocaleIdentifiers.contains(base.lowercased()) else {
            return nil
        }
        return Locale(identifier: canonical)
    }

    // MARK: - Formatting

    /// Formats `now` according to `spec`: a preset name (case-insensitive), a raw
    /// `DateFormatter` pattern, or either of those followed by `:+1d`, `:tz=<id>`, and/or
    /// `:locale=<id>` modifiers (§3.5). Locale/time zone injectable for tests.
    public static func format(
        _ spec: String,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let parsed = parseSpec(spec)
        let effectiveLocale = parsed.localeIdentifier.flatMap(resolveLocale) ?? locale
        let effectiveTimeZone = parsed.timeZoneIdentifier.flatMap(resolveTimeZone) ?? timeZone

        let date: Date
        if let offset = parsed.offset {
            date = offset.apply(
                to: now,
                calendar: arithmeticCalendar(locale: effectiveLocale, timeZone: effectiveTimeZone)
            )
        } else {
            date = now
        }

        // Modifier-only spec (`{{date:+1d}}`, `{{date:tz=UTC}}`, `{{date:locale=fr_FR}}`) —
        // fall back to the localized medium date, which is what a bare `{{date}}` produces.
        if parsed.format.isEmpty, parsed.hasModifiers, let preset = presetsByID[bareOffsetPresetID] {
            return format(preset: preset, now: date, locale: effectiveLocale, timeZone: effectiveTimeZone)
        }

        let key = parsed.format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let preset = presetsByID[key] {
            return format(preset: preset, now: date, locale: effectiveLocale, timeZone: effectiveTimeZone)
        }
        // Unknown spec (including the empty string) stays a raw pattern — historical behavior.
        return formatter(pattern: parsed.format, locale: effectiveLocale, timeZone: effectiveTimeZone)
            .string(from: date)
    }

    public static func format(
        preset: DatePreset,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        switch preset.style {
        case .pattern(let pattern):
            return formatter(pattern: pattern, locale: locale, timeZone: timeZone).string(from: now)
        case .styles(let dateStyle, let timeStyle):
            return formatter(dateStyle: dateStyle, timeStyle: timeStyle, locale: locale, timeZone: timeZone)
                .string(from: now)
        }
    }

    /// Live example shown next to preset names in menus.
    public static func example(
        for preset: DatePreset,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        format(preset: preset, now: now, locale: locale, timeZone: timeZone)
    }

    // MARK: - Fill-in date helpers

    /// Canonical fallback format when a `%filldate:` token omits `format=` or supplies an empty one.
    public static let defaultFillDateFormat = "iso"

    /// Resolves a `%filldate:` default specification (`+7d`, `-1M`, `2026-06-15`, etc.) into a `Date`.
    /// Relative offsets use `DateOffset.apply(to:calendar:)` so DST and variable month lengths stay accurate.
    public static func resolveFillDate(
        defaultSpec: String,
        format: String,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> Date {
        parseFillDateDefault(defaultSpec, format: format, now: now, locale: locale, timeZone: timeZone) ?? now
    }

    /// The date a `%filldate:` default names, or `nil` when it is empty or unreadable. The
    /// builder uses the difference to say so instead of quietly previewing today.
    public static func parseFillDateDefault(
        _ defaultSpec: String,
        format: String,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> Date? {
        let trimmed = defaultSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let offset = DateOffset.parse(trimmed) {
            return offset.apply(
                to: now,
                calendar: arithmeticCalendar(locale: locale, timeZone: timeZone)
            )
        }

        if let isoDate = parseISODateString(trimmed, timeZone: timeZone) {
            return isoDate
        }

        return parseFillDateString(trimmed, format: format, now: now, locale: locale, timeZone: timeZone)
    }

    /// The date a picker should show for a stored fill-in value. A value that is still the
    /// formatted default comes from the default itself, because formatting may have dropped the
    /// month or year; any other value is parsed back.
    public static func fillDatePickerDate(
        for value: String,
        format: String,
        defaultSpec: String,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> Date {
        let resolved = resolveFillDate(
            defaultSpec: defaultSpec, format: format, now: now, locale: locale, timeZone: timeZone
        )
        if formatFillDate(resolved, format: format, locale: locale, timeZone: timeZone) == value {
            return resolved
        }
        return parseFillDateString(value, format: format, now: now, locale: locale, timeZone: timeZone) ?? resolved
    }

    /// Formats a picked `Date` using a `DateFormatLibrary` preset name or raw `DateFormatter` pattern.
    /// Does not peel trailing colon modifiers so custom patterns like `HH:mm` render verbatim.
    public static func formatFillDate(
        _ date: Date,
        format: String,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let trimmed = format.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? defaultFillDateFormat : trimmed
        if let preset = preset(named: effective) {
            return self.format(preset: preset, now: date, locale: locale, timeZone: timeZone)
        }
        return formatter(pattern: effective, locale: locale, timeZone: timeZone).string(from: date)
    }

    /// Parses a formatted fill-in date string back into a `Date` for restoring drafts or remembered values.
    /// A format without a year (`weekday`, `HH:mm`, `MMMM d`) yields its next match from `now`:
    /// `DateFormatter` alone would place it in the year 2000.
    public static func parseFillDateString(
        _ value: String,
        format: String,
        now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let trimmedFormat = format.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmedFormat.isEmpty ? defaultFillDateFormat : trimmedFormat

        if let preset = preset(named: effective) {
            let dateFormatter: DateFormatter
            switch preset.style {
            case .pattern(let pattern):
                dateFormatter = formatter(pattern: pattern, locale: locale, timeZone: timeZone)
            case .styles(let dateStyle, let timeStyle):
                dateFormatter = formatter(dateStyle: dateStyle, timeStyle: timeStyle, locale: locale, timeZone: timeZone)
            }
            if let parsed = dateFormatter.date(from: trimmed) {
                return completingMissingYear(
                    of: parsed, formattedAs: trimmed, with: dateFormatter, format: effective,
                    now: now, locale: locale, timeZone: timeZone
                )
            }
        } else {
            let dateFormatter = formatter(pattern: effective, locale: locale, timeZone: timeZone)
            if let parsed = dateFormatter.date(from: trimmed) {
                return completingMissingYear(
                    of: parsed, formattedAs: trimmed, with: dateFormatter, format: effective,
                    now: now, locale: locale, timeZone: timeZone
                )
            }
        }

        return parseISODateString(trimmed, timeZone: timeZone)
    }

    /// Returns `parsed` unchanged when `format` carries a year. Otherwise keeps the parsed time of
    /// day and returns the first day from `now` on that formats back to `text`. The search covers
    /// eight years, the longest gap between two 29 Februaries.
    private static func completingMissingYear(
        of parsed: Date,
        formattedAs text: String,
        with dateFormatter: DateFormatter,
        format: String,
        now: Date,
        locale: Locale,
        timeZone: TimeZone
    ) -> Date {
        guard !includesYearComponent(format: format) else { return parsed }
        let calendar = arithmeticCalendar(locale: locale, timeZone: timeZone)
        var start = now
        if includesTimeComponent(format: format) {
            let time = calendar.dateComponents([.hour, .minute, .second], from: parsed)
            start = calendar.date(
                bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: time.second ?? 0, of: now
            ) ?? now
        }
        for dayOffset in 0...(8 * 366) {
            guard let candidate = calendar.date(byAdding: .day, value: dayOffset, to: start) else { break }
            if dateFormatter.string(from: candidate) == text {
                return candidate
            }
        }
        return start
    }

    private static func includesYearComponent(format: String) -> Bool {
        if let preset = preset(named: format) {
            switch preset.style {
            case .styles(let dateStyle, _):
                return dateStyle != .none
            case .pattern(let pattern):
                return patternIncludes(anyOf: ["y", "Y", "u", "U", "r"], in: pattern)
            }
        }
        return patternIncludes(anyOf: ["y", "Y", "u", "U", "r"], in: format)
    }

    /// True when the given preset or custom `DateFormatter` pattern includes time-of-day fields.
    public static func includesTimeComponent(format: String) -> Bool {
        let trimmed = format.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? defaultFillDateFormat : trimmed
        if let preset = preset(named: effective) {
            switch preset.style {
            case .styles(_, let timeStyle):
                return timeStyle != .none
            case .pattern(let pattern):
                return patternIncludesTimeComponent(pattern)
            }
        }
        return patternIncludesTimeComponent(effective)
    }

    private static func patternIncludesTimeComponent(_ pattern: String) -> Bool {
        patternIncludes(anyOf: ["H", "h", "k", "K", "m", "s", "S", "a"], in: pattern)
    }

    /// True when `pattern` uses one of `fields` outside a quoted literal.
    private static func patternIncludes(anyOf fields: Set<Character>, in pattern: String) -> Bool {
        var insideQuotes = false
        for character in pattern {
            if character == "'" {
                insideQuotes.toggle()
                continue
            }
            if !insideQuotes, fields.contains(character) {
                return true
            }
        }
        return false
    }

    private static func parseISODateString(_ text: String, timeZone: TimeZone) -> Date? {
        let posix = Locale(identifier: "en_US_POSIX")
        for pattern in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            if let date = formatter(pattern: pattern, locale: posix, timeZone: timeZone).date(from: text) {
                return date
            }
        }
        return nil
    }
}
