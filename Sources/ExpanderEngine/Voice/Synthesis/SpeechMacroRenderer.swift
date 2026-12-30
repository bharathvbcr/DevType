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
        public let selection: String
        public let url: String
        public let app: String
        public let appID: String
        public let window: String
        public let user: String
        public let username: String

        public init(
            clipboard: String = "clipboard",
            uuid: String = "UUID",
            random: String = "random value",
            selection: String = "selection",
            url: String = "URL",
            app: String = "application",
            appID: String = "application identifier",
            window: String = "window title",
            user: String = "user name",
            username: String = "username"
        ) {
            self.clipboard = clipboard
            self.uuid = uuid
            self.random = random
            self.selection = selection
            self.url = url
            self.app = app
            self.appID = appID
            self.window = window
            self.user = user
            self.username = username
        }

        public static func localized(using localization: LocalizationManager = .shared) -> Labels {
            Labels(
                clipboard: localization.s("voice.speech.macro.clipboard"),
                uuid: localization.s("voice.speech.macro.uuid"),
                random: localization.s("voice.speech.macro.random"),
                selection: localization.s("voice.speech.macro.selection"),
                url: localization.s("voice.speech.macro.url"),
                app: localization.s("voice.speech.macro.app"),
                appID: localization.s("voice.speech.macro.appID"),
                window: localization.s("voice.speech.macro.window"),
                user: localization.s("voice.speech.macro.user"),
                username: localization.s("voice.speech.macro.username")
            )
        }
    }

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

    /// Walks tokens from `MacroParser.parse`, builds a `MacroDocument` preserving literal
    /// provenance, and evaluates Mustache tags and case transforms without side effects.
    /// Returns `""` when the content is past the template size or work limit; callers that
    /// must tell that apart from content with nothing speakable use `renderWithinLimits`.
    public func render(_ content: String, now: Date = Date()) -> String {
        renderWithinLimits(content, now: now) ?? ""
    }

    /// `render`, but `nil` when the content exceeds `MacroDocument`'s size or work limit
    /// (more than `maximumUTF16` UTF-16 units, more than `maximumOperations` tokens, or a
    /// document failure while evaluating), so the speech gate can report it instead of
    /// treating it as empty text.
    public func renderWithinLimits(_ content: String, now: Date = Date()) -> String? {
        guard content.utf16.prefix(MacroDocument.maximumUTF16 + 1).count <= MacroDocument.maximumUTF16 else {
            return nil
        }
        let tokens = MacroParser.parse(content)
        guard tokens.count <= MacroDocument.maximumOperations else {
            return nil
        }
        let labels = labelsProvider()

        // Bracket-match `%fillpart...%` ... `%fillpartend%` and `%fillcond...%` ... `%fillcondend%`
        // pairs in one linear pass.
        var endsByStart: [Int: Int] = [:]
        var openStarts: [Int] = []
        var condEndsByStart: [Int: Int] = [:]
        var openCondStarts: [Int] = []
        var firstBranchByCondStart: [Int: String] = [:]
        for (index, token) in tokens.enumerated() {
            switch token {
            case .fillPartStart:
                openStarts.append(index)
            case .fillPartEnd:
                if let start = openStarts.popLast() {
                    endsByStart[start] = index
                }
            case .fillCondStart:
                openCondStarts.append(index)
            case .fillBranch(let name):
                if let start = openCondStarts.last, firstBranchByCondStart[start] == nil, !name.isEmpty {
                    firstBranchByCondStart[start] = name
                }
            case .fillCondEnd:
                if let start = openCondStarts.popLast() {
                    condEndsByStart[start] = index
                }
            case .text, .fillText, .fillArea, .fillPopup, .fillDate, .snippet, .clipboard, .selection,
                 .key, .cursor, .date, .textExpanderDateToken, .dateOffset, .uuid, .random,
                 .counter, .caseStart, .caseChainStart, .caseEnd, .shell, .script,
                 .url, .app, .appID, .window, .user, .username:
                break
            }
        }

        var document = MacroDocument()
        var i = 0
        var effectiveDate = now
        var caseStack: [(transforms: [TextCaseTransform], start: Int)] = []
        var condStack: [(selectedBranch: String, branchActive: Bool)] = []

        while i < tokens.count, document.failure == nil {
            let token = tokens[i]
            switch token {
            case .fillCondStart(_, let options, let defaultValue, _):
                let parentActive = condStack.last?.branchActive ?? true
                if !parentActive {
                    if let end = condEndsByStart[i] {
                        i = end + 1
                    } else {
                        i = tokens.count
                    }
                    continue
                }
                let selected = !defaultValue.isEmpty
                    ? defaultValue
                    : (options.first ?? firstBranchByCondStart[i] ?? "")
                condStack.append((selectedBranch: selected, branchActive: false))
                i += 1
                continue

            case .fillBranch(let name):
                if !condStack.isEmpty {
                    let idx = condStack.count - 1
                    let parentActive = idx == 0 ? true : condStack[idx - 1].branchActive
                    condStack[idx].branchActive = parentActive && name == condStack[idx].selectedBranch
                }
                i += 1
                continue

            case .fillCondEnd:
                _ = condStack.popLast()
                i += 1
                continue

            case .fillPartStart(_, let defaultOn, _):
                let parentActive = condStack.last?.branchActive ?? true
                if !parentActive || !defaultOn {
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
                i += 1
                continue

            default:
                break
            }

            guard condStack.last?.branchActive ?? true else {
                i += 1
                continue
            }

            switch token {
            case .text(let s):
                document.append(s)

            case .fillText(let name, let defaultValue, _), .fillArea(let name, let defaultValue, _):
                document.append(defaultValue.isEmpty ? name : defaultValue, literal: true)

            case .fillPopup(let name, let options, let defaultValue, _):
                if !defaultValue.isEmpty {
                    document.append(defaultValue, literal: true)
                } else if let first = options.first, !first.isEmpty {
                    document.append(first, literal: true)
                } else {
                    document.append(name, literal: true)
                }

            case .fillDate(_, let format, let defaultValue, _):
                let date = DateFormatLibrary.resolveFillDate(
                    defaultSpec: defaultValue,
                    format: format,
                    now: now,
                    locale: locale,
                    timeZone: timeZone
                )
                let formatted = DateFormatLibrary.formatFillDate(
                    date,
                    format: format,
                    locale: locale,
                    timeZone: timeZone
                )
                document.append(formatted, literal: true)

            case .fillPartStart, .fillPartEnd, .fillCondStart, .fillBranch, .fillCondEnd:
                break

            case .snippet(let abbreviation):
                document.append(abbreviation, literal: true)

            case .clipboard:
                document.append(labels.clipboard, literal: true)

            case .selection:
                document.append(labels.selection, literal: true)

            case .key:
                break

            case .cursor:
                break

            case .shell, .script:
                // Never executed and never read aloud: speaking the command text would disclose it,
                // and running it would be a side effect during audition or playback.
                break

            case .date(let format):
                document.append(formattedDate(format, now: now), literal: true)

            case .textExpanderDateToken(_, let pattern):
                let formatted = DateFormatLibrary.formatter(
                    pattern: pattern,
                    locale: locale,
                    timeZone: timeZone
                ).string(from: effectiveDate)
                document.append(formatted, literal: true)

            case .dateOffset(let spec):
                if let offset = DateOffset.parse(spec) {
                    effectiveDate = offset.apply(
                        to: effectiveDate,
                        calendar: DateFormatLibrary.arithmeticCalendar(locale: locale, timeZone: timeZone)
                    )
                }

            case .uuid:
                document.append(labels.uuid, literal: true)

            case .random:
                document.append(labels.random, literal: true)

            case .counter(let name, _):
                // Peek only — auditioning or speaking a snippet must never advance a live counter.
                document.append(String(counterStore.value(for: name)), literal: true)

            case .caseStart(let transform):
                caseStack.append((transforms: [transform], start: document.length))

            case .caseChainStart(let transforms):
                caseStack.append((transforms: transforms, start: document.length))

            case .caseEnd:
                if let open = caseStack.popLast() {
                    document.addCase(open.transforms, from: open.start)
                }

            case .url:
                document.append(labels.url, literal: true)

            case .app:
                document.append(labels.app, literal: true)

            case .appID:
                document.append(labels.appID, literal: true)

            case .window:
                document.append(labels.window, literal: true)

            case .user:
                document.append(labels.user, literal: true)

            case .username:
                document.append(labels.username, literal: true)
            }
            i += 1
        }

        while document.failure == nil, let open = caseStack.popLast() {
            document.addCase(open.transforms, from: open.start)
        }

        let evaluator = SpeechMustacheEvaluator(
            labels: labels,
            counterStore: counterStore,
            locale: locale,
            timeZone: timeZone,
            now: now
        )
        document.evaluate(using: evaluator)
        return document.failure == nil ? document.text : nil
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

    private struct SpeechMustacheEvaluator: MustacheTagEvaluator {
        let labels: Labels
        let counterStore: MacroCounterStore
        let locale: Locale
        let timeZone: TimeZone
        let now: Date

        func evaluate(
            _ tag: MustacheTag,
            in document: MacroDocument,
            occurrence: Int
        ) -> MustacheTagEvaluation {
            switch tag {
            case .cursor, .shell, .script:
                return .replace(MacroDocument())
            case .clipboard:
                return .replace(MacroDocument(labels.clipboard, literal: true))
            case .selection:
                return .replace(MacroDocument(labels.selection, literal: true))
            case .uuid:
                return .replace(MacroDocument(labels.uuid, literal: true))
            case .random:
                return .replace(MacroDocument(labels.random, literal: true))
            case .date(let spec):
                let value = spec.map {
                    DateFormatLibrary.format($0, now: now, locale: locale, timeZone: timeZone)
                } ?? DateFormatLibrary.formatter(
                    dateStyle: .medium,
                    timeStyle: .none,
                    locale: locale,
                    timeZone: timeZone
                ).string(from: now)
                return .replace(MacroDocument(value, literal: true))
            case .time:
                let value = DateFormatLibrary.formatter(
                    dateStyle: .none,
                    timeStyle: .medium,
                    locale: locale,
                    timeZone: timeZone
                ).string(from: now)
                return .replace(MacroDocument(value, literal: true))
            case .calc(let expression):
                guard let expression, let value = SafeMathParser.evaluate(expression) else {
                    return .unchanged
                }
                return .replace(MacroDocument(SafeMathParser.format(value), literal: true))
            case .counter(let name, _):
                // Peek only — auditioning or speaking a snippet must never advance a live counter.
                return .replace(MacroDocument(String(counterStore.value(for: name)), literal: true))
            case .transform(let transform, let innerRange):
                let replacement = document.slice(innerRange).transformed(transform, locale: locale)
                return .replace(replacement, mapsInteriorCursors: true)
            case .transformChain(let transforms, let innerRange):
                let replacement = document.slice(innerRange).transformed(transforms, locale: locale)
                return .replace(replacement, mapsInteriorCursors: true)
            case .snippet(let abbreviation):
                return .replace(MacroDocument(abbreviation, literal: true))
            case .url:
                return .replace(MacroDocument(labels.url, literal: true))
            case .app:
                return .replace(MacroDocument(labels.app, literal: true))
            case .appID:
                return .replace(MacroDocument(labels.appID, literal: true))
            case .window:
                return .replace(MacroDocument(labels.window, literal: true))
            case .user:
                return .replace(MacroDocument(labels.user, literal: true))
            case .username:
                return .replace(MacroDocument(labels.username, literal: true))
            case .capture, .unknown:
                return .unchanged
            }
        }
    }
}
