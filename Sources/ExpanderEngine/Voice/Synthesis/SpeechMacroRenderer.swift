import Foundation

/// Side-effect-free macro renderer tailored for spoken text-to-speech playback.
///
/// Unlike `MacroPreview`, which emits visual markers such as `(name)` or `[clipboard]`,
/// `SpeechMacroRenderer` produces natural spoken words without parentheses or brackets,
/// peeks counters without advancing them, formats `%date:...%` tokens, and drops non-spoken
/// cursor (`%|`), keystroke (`%key:...%`), `%shell:...%` and `%script:...%` tokens.
public struct SpeechMacroRenderer: Sendable {
    /// Configurable spoken labels for dynamic runtime tokens that must not be evaluated
    /// with live side effects during audition or preview playback.
    public struct Labels: Equatable, Sendable {
        public let clipboard: String
        public let uuid: String
        public let random: String

        public init(
            clipboard: String = "clipboard",
            uuid: String = "UUID",
            random: String = "random value"
        ) {
            self.clipboard = clipboard
            self.uuid = uuid
            self.random = random
        }

        public static func localized(using localization: LocalizationManager = .shared) -> Labels {
            Labels(
                clipboard: localization.s("voice.speech.macro.clipboard"),
                uuid: localization.s("voice.speech.macro.uuid"),
                random: localization.s("voice.speech.macro.random")
            )
        }
    }

    /// Character budget across `%case:...%` transforms per render pass so pathological
    /// nested/unterminated case blocks stay linear.
    static let maximumCaseTransformCharacters = 200_000

    private let labelsProvider: @Sendable () -> Labels
    private let counterStore: MacroCounterStore
    private let locale: Locale
    private let timeZone: TimeZone

    public init(
        labelsProvider: @escaping @Sendable () -> Labels = { Labels.localized() },
        counterStore: MacroCounterStore = .shared,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) {
        self.labelsProvider = labelsProvider
        self.counterStore = counterStore
        self.locale = locale
        self.timeZone = timeZone
    }

    public init(
        labels: Labels,
        counterStore: MacroCounterStore = .shared,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) {
        self.init(
            labelsProvider: { labels },
            counterStore: counterStore,
            locale: locale,
            timeZone: timeZone
        )
    }

    /// Walks tokens from `MacroParser.parse` and renders them into spoken text without side effects.
    public func render(_ content: String, now: Date = Date()) -> String {
        let tokens = MacroParser.parse(content)
        let labels = labelsProvider()

        // Bracket-match `%fillpart...%` ... `%fillpartend%` pairs in one linear pass.
        var endsByStart: [Int: Int] = [:]
        var openStarts: [Int] = []
        for (index, token) in tokens.enumerated() {
            switch token {
            case .fillPartStart:
                openStarts.append(index)
            case .fillPartEnd:
                if let start = openStarts.popLast() {
                    endsByStart[start] = index
                }
            case .text, .fillText, .fillArea, .fillPopup, .snippet, .clipboard,
                 .key, .cursor, .date, .uuid, .random, .counter, .caseStart, .caseEnd,
                 .shell, .script:
                break
            }
        }

        var out = ""
        var outCount = 0
        var i = 0
        var caseStack: [(transform: TextCaseTransform, start: Int)] = []
        var caseBudget = Self.maximumCaseTransformCharacters

        func emit(_ text: String) {
            guard !text.isEmpty else { return }
            out += text
            outCount += text.count
        }

        func applyCase(_ open: (transform: TextCaseTransform, start: Int)) {
            guard open.start <= outCount else { return }
            guard caseBudget > 0 else { return }
            caseBudget -= outCount - open.start
            let head = String(out.prefix(open.start))
            let body = String(out.dropFirst(open.start))
            out = head + open.transform.apply(to: body)
            outCount = out.count
        }

        while i < tokens.count {
            let token = tokens[i]
            switch token {
            case .text(let s):
                emit(s)

            case .fillText(let name, let defaultValue), .fillArea(let name, let defaultValue):
                emit(defaultValue.isEmpty ? name : defaultValue)

            case .fillPopup(let name, let options, let defaultValue):
                if !defaultValue.isEmpty {
                    emit(defaultValue)
                } else if let first = options.first, !first.isEmpty {
                    emit(first)
                } else {
                    emit(name)
                }

            case .fillPartStart(_, let defaultOn):
                if !defaultOn {
                    if let end = endsByStart[i] {
                        i = end + 1
                    } else {
                        i = tokens.count
                    }
                    continue
                }
                i += 1
                continue

            case .fillPartEnd:
                break

            case .snippet(let abbreviation):
                emit(abbreviation)

            case .clipboard:
                emit(labels.clipboard)

            case .key:
                break

            case .cursor:
                break

            case .shell, .script:
                // Never executed and never read aloud: speaking the command text would disclose it,
                // and running it would be a side effect during audition or playback.
                break

            case .date(let format):
                emit(formattedDate(format, now: now))

            case .uuid:
                emit(labels.uuid)

            case .random:
                emit(labels.random)

            case .counter(let name, _):
                // Peek only — auditioning or speaking a snippet must never advance a live counter.
                emit(String(counterStore.value(for: name)))

            case .caseStart(let transform):
                caseStack.append((transform: transform, start: outCount))

            case .caseEnd:
                if let open = caseStack.popLast() {
                    applyCase(open)
                }
            }
            i += 1
        }

        while let open = caseStack.popLast() {
            applyCase(open)
        }
        return out
    }

    private func formattedDate(_ format: String, now: Date) -> String {
        guard !format.isEmpty else { return "" }
        let result = DateFormatLibrary.format(
            format,
            now: now,
            locale: locale,
            timeZone: timeZone
        )
        return result.isEmpty ? format : result
    }
}
