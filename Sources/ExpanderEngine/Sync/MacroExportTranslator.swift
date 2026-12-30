import Foundation

/// Target dialect for translating DevType dynamic macros during export.
public enum ExportMacroTarget: String, Equatable, Sendable {
    case espanso
    case textExpander
    case raycast
    case alfred
    case csv
    case tsv
    case macOSTextReplacement
}

/// Structured category for a DevType macro that could not be translated for an export target.
public enum ExportMacroLossKind: String, Equatable, Hashable, Sendable, CaseIterable {
    case fillIn
    case fillPart
    case fillConditional
    case caseTransform
    case counter
    case calc
    case uuid
    case random
    case nestedSnippet
    case shellScript
    case keyPress
    case selection
    case contextMacro
    case cursor
    case clipboard
    case date
    case dateModifier
    case regexCapture
}

/// One untranslatable or partially downgraded macro recorded during export.
/// Never carries secret values or filesystem paths.
public struct ExportMacroLoss: Equatable, Hashable, Sendable {
    public let kind: ExportMacroLossKind
    /// Human-readable macro label (e.g. `"%fillcond"`, `"%case"`, `"%counter"`).
    public let macroName: String
    /// Trigger of the snippet containing the macro, or empty for search-only snippets.
    public let snippetTrigger: String

    public init(kind: ExportMacroLossKind, macroName: String, snippetTrigger: String) {
        self.kind = kind
        self.macroName = macroName
        self.snippetTrigger = snippetTrigger
    }
}

/// Structured Espanso `vars:` entry emitted alongside a translated match replacement.
/// Matches `EspansoImporter.parseVar` in `EspansoImporter.swift`.
public struct EspansoExportVar: Equatable, Sendable {
    public struct FormField: Equatable, Sendable {
        public let name: String
        public let multiline: Bool
        public let defaultValue: String?
        public let choiceValues: [String]?

        public init(
            name: String,
            multiline: Bool = false,
            defaultValue: String? = nil,
            choiceValues: [String]? = nil
        ) {
            self.name = name
            self.multiline = multiline
            self.defaultValue = defaultValue
            self.choiceValues = choiceValues
        }
    }

    public enum Kind: Equatable, Sendable {
        case date(format: String, offsetSeconds: Int?, locale: String?)
        case clipboard
        case random(choices: [String])
        case choice(values: [String])
        case form(layout: String, fields: [FormField])
        case match(trigger: String)
        case shell(cmd: String)
        case script(args: [String])
    }

    public let name: String
    public let kind: Kind

    public init(name: String, kind: Kind) {
        self.name = name
        self.kind = kind
    }
}

/// Result of translating one snippet body for a target export format.
public struct MacroTranslationResult: Equatable, Sendable {
    public let text: String
    public let espansoVars: [EspansoExportVar]
    public let losses: [ExportMacroLoss]

    public var hasLosses: Bool { !losses.isEmpty }

    public init(
        text: String,
        espansoVars: [EspansoExportVar] = [],
        losses: [ExportMacroLoss] = []
    ) {
        self.text = text
        self.espansoVars = espansoVars
        self.losses = losses
    }
}

/// Shared, side-effect-free macro translator used by `SnippetExporter` and `LibraryExporter`.
///
/// Parses both `%...%` tokens (`MacroParser.parse`) and `{{...}}` Mustache tags
/// (`MustacheTagParser.parse`), translates supported macros into native target syntax,
/// preserves untranslatable macros verbatim, and records structured `ExportMacroLoss`
/// diagnostics. Never executes shell/script macros or mutates counters.
public enum MacroExportTranslator {

    /// Unified intermediate segment representing either literal text, a `%...%` `MacroToken`,
    /// or a `{{...}}` `MustacheTag` alongside its raw source text.
    private enum Segment {
        case text(String)
        case percent(MacroToken)
        case mustache(MustacheTag, raw: String)
    }

    public static func translate(
        _ content: String,
        for target: ExportMacroTarget,
        snippetTrigger: String = ""
    ) -> MacroTranslationResult {
        guard !content.isEmpty else {
            return MacroTranslationResult(text: "")
        }

        let segments = tokenize(content)
        switch target {
        case .espanso:
            return translateToEspanso(segments, snippetTrigger: snippetTrigger)
        case .textExpander:
            return translateToTextExpander(segments, snippetTrigger: snippetTrigger)
        case .raycast:
            return translateToRaycast(segments, snippetTrigger: snippetTrigger)
        case .alfred:
            return translateToAlfred(segments, snippetTrigger: snippetTrigger)
        case .csv, .tsv, .macOSTextReplacement:
            return translateLiteralWithLosses(
                original: content,
                segments: segments,
                snippetTrigger: snippetTrigger
            )
        }
    }

    // MARK: - Unified Tokenization

    private static func tokenize(_ content: String) -> [Segment] {
        let percentTokens = MacroParser.parse(content)
        var segments: [Segment] = []
        segments.reserveCapacity(percentTokens.count)

        for token in percentTokens {
            if case .text(let chunk) = token {
                appendMustacheSegments(from: chunk, into: &segments)
            } else {
                segments.append(.percent(token))
            }
        }
        return segments
    }

    /// Splits a plain-text chunk into literal `.text` and `.mustache` segments.
    /// Tracks nested `{{` / `}}` depth so transform tags like `{{upper:{{clipboard}}}}`
    /// are scanned as a single tag. Unknown `{{...}}` tags (e.g. Handlebars templates)
    /// are kept as literal `.text` without producing false-positive loss warnings.
    private static func appendMustacheSegments(from text: String, into segments: inout [Segment]) {
        guard text.contains("{{") else {
            if !text.isEmpty { segments.append(.text(text)) }
            return
        }

        var literal = ""
        var index = text.startIndex

        func flushLiteral() {
            if !literal.isEmpty {
                segments.append(.text(literal))
                literal = ""
            }
        }

        while index < text.endIndex {
            if text[index] == "{",
               let next = text.index(index, offsetBy: 1, limitedBy: text.endIndex),
               next < text.endIndex,
               text[next] == "{" {
                let bodyStart = text.index(after: next)
                if let closeStart = findMustacheClose(in: text, from: bodyStart) {
                    let body = String(text[bodyStart..<closeStart])
                    let tagEnd = text.index(closeStart, offsetBy: 2)
                    let raw = String(text[index..<tagEnd])
                    let parsed = MustacheTagParser.parse(body: body)
                    if case .unknown = parsed {
                        literal += raw
                    } else {
                        flushLiteral()
                        segments.append(.mustache(parsed, raw: raw))
                    }
                    index = tagEnd
                    continue
                }
            }
            literal.append(text[index])
            index = text.index(after: index)
        }
        flushLiteral()
    }

    private static func findMustacheClose(in text: String, from start: String.Index) -> String.Index? {
        var depth = 1
        var cursor = start
        while cursor < text.endIndex {
            let next = text.index(after: cursor)
            if next < text.endIndex {
                if text[cursor] == "{", text[next] == "{" {
                    depth += 1
                    cursor = text.index(after: next)
                    continue
                }
                if text[cursor] == "}", text[next] == "}" {
                    depth -= 1
                    if depth == 0 {
                        return cursor
                    }
                    cursor = text.index(after: next)
                    continue
                }
            }
            cursor = next
        }
        return nil
    }

    // MARK: - Espanso Translation

    private static func translateToEspanso(
        _ segments: [Segment],
        snippetTrigger: String
    ) -> MacroTranslationResult {
        var output = ""
        var vars: [EspansoExportVar] = []
        var usedVarNames: Set<String> = []
        var losses: [ExportMacroLoss] = []
        var clipboardVarName: String?

        // Form accumulation: if the snippet contains fillText or fillArea, collect all fill-ins
        // into a single Espanso `form` variable so `{{form.field}}` round-trips cleanly.
        let hasTextOrAreaFill = segments.contains { seg in
            if case .percent(let tok) = seg {
                switch tok {
                case .fillText, .fillArea: return true
                default: return false
                }
            }
            return false
        }
        var formFields: [EspansoExportVar.FormField] = []
        var usedFormFieldNames: Set<String> = []
        var formLayoutParts: [String] = []
        var formVarName: String?

        func nextVarName(base: String) -> String {
            let clean = sanitizeIdentifier(base, fallback: "var")
            if usedVarNames.insert(clean).inserted {
                return clean
            }
            var suffix = 2
            while !usedVarNames.insert("\(clean)_\(suffix)").inserted {
                suffix += 1
            }
            return "\(clean)_\(suffix)"
        }

        func nextFormFieldName(base: String) -> String {
            let clean = sanitizeIdentifier(base, fallback: "field")
            if usedFormFieldNames.insert(clean).inserted {
                return clean
            }
            var suffix = 2
            while !usedFormFieldNames.insert("\(clean)_\(suffix)").inserted {
                suffix += 1
            }
            return "\(clean)_\(suffix)"
        }

        func ensureClipboardVar() -> String {
            if let existing = clipboardVarName {
                return existing
            }
            let name = nextVarName(base: "clipboard")
            clipboardVarName = name
            vars.append(EspansoExportVar(name: name, kind: .clipboard))
            return name
        }

        func appendEspansoDate(spec: String, isTimeOnly: Bool = false) {
            let parsed: ParsedDateSpec
            if isTimeOnly {
                parsed = ParsedDateSpec(format: "time")
            } else {
                parsed = DateFormatLibrary.parseSpec(spec)
            }
            let resolved = StrftimeDateFormatConverter.resolvePresetToUTS35(parsed.format)
            let converted = StrftimeDateFormatConverter.convertDateFormatToStrftime(
                resolved.pattern,
                dialect: .espanso
            )
            var offsetSec: Int?
            if let offset = parsed.offset, !offset.isZero {
                let convertedOffset = StrftimeDateFormatConverter.offsetSeconds(from: offset)
                offsetSec = convertedOffset.seconds
            }
            if parsed.timeZoneIdentifier != nil {
                losses.append(ExportMacroLoss(
                    kind: .dateModifier,
                    macroName: "date timezone",
                    snippetTrigger: snippetTrigger
                ))
            }
            let varName = nextVarName(base: isTimeOnly ? "time" : "date")
            vars.append(EspansoExportVar(
                name: varName,
                kind: .date(
                    format: converted.pattern,
                    offsetSeconds: offsetSec,
                    locale: parsed.localeIdentifier
                )
            ))
            output += "{{\(varName)}}"
        }

        func appendEspansoRandom(spec: String, rawLiteral: String) {
            let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("|") {
                let choices = trimmed.components(separatedBy: "|")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                if !choices.isEmpty {
                    let varName = nextVarName(base: "random")
                    vars.append(EspansoExportVar(name: varName, kind: .random(choices: choices)))
                    output += "{{\(varName)}}"
                    return
                }
            }
            output += rawLiteral
            losses.append(ExportMacroLoss(
                kind: .random,
                macroName: "%random",
                snippetTrigger: snippetTrigger
            ))
        }

        func appendEspansoMatch(trigger: String, rawLiteral: String) {
            let trimmed = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                output += rawLiteral
                losses.append(ExportMacroLoss(
                    kind: .nestedSnippet,
                    macroName: "%snippet",
                    snippetTrigger: snippetTrigger
                ))
                return
            }
            let varName = nextVarName(base: "match")
            vars.append(EspansoExportVar(name: varName, kind: .match(trigger: trimmed)))
            output += "{{\(varName)}}"
        }

        func appendEspansoShell(command: String, rawLiteral: String) {
            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                output += rawLiteral
                losses.append(ExportMacroLoss(
                    kind: .shellScript,
                    macroName: "%shell",
                    snippetTrigger: snippetTrigger
                ))
                return
            }
            let varName = nextVarName(base: "shell")
            vars.append(EspansoExportVar(name: varName, kind: .shell(cmd: trimmed)))
            output += "{{\(varName)}}"
        }

        func appendEspansoScript(command: String, rawLiteral: String) {
            let args = splitPosixCommandArgs(command)
            guard !args.isEmpty else {
                output += rawLiteral
                losses.append(ExportMacroLoss(
                    kind: .shellScript,
                    macroName: "%script",
                    snippetTrigger: snippetTrigger
                ))
                return
            }
            let varName = nextVarName(base: "script")
            vars.append(EspansoExportVar(name: varName, kind: .script(args: args)))
            output += "{{\(varName)}}"
        }

        var activeTEDateOffset: DateOffset?

        for segment in segments {
            switch segment {
            case .text(let literal):
                output += literal

            case .percent(let token):
                switch token {
                case .text(let literal):
                    output += literal
                case .cursor:
                    output += "$|$"
                case .clipboard:
                    let varName = ensureClipboardVar()
                    output += "{{\(varName)}}"
                case .date(let format):
                    appendEspansoDate(spec: format)
                case .dateOffset(let spec):
                    activeTEDateOffset = DateOffset.parse(spec)
                case .textExpanderDateToken(_, let pattern):
                    var effectiveSpec = pattern
                    if let offset = activeTEDateOffset, !offset.isZero {
                        effectiveSpec += ":" + StrftimeDateFormatConverter.formatDateOffset(offset)
                    }
                    appendEspansoDate(spec: effectiveSpec)
                case .random(let spec):
                    appendEspansoRandom(spec: spec, rawLiteral: reconstructPercentToken(token))
                case .snippet(let abbreviation):
                    appendEspansoMatch(trigger: abbreviation, rawLiteral: reconstructPercentToken(token))
                case .shell(let command):
                    appendEspansoShell(command: command, rawLiteral: reconstructPercentToken(token))
                case .script(let command):
                    appendEspansoScript(command: command, rawLiteral: reconstructPercentToken(token))
                case .fillText(let name, let defaultValue, _):
                    let rootName = formVarName ?? {
                        let n = nextVarName(base: "form")
                        formVarName = n
                        return n
                    }()
                    let fieldName = nextFormFieldName(base: name.isEmpty ? "field" : name)
                    formFields.append(EspansoExportVar.FormField(
                        name: fieldName,
                        multiline: false,
                        defaultValue: defaultValue.isEmpty ? nil : defaultValue
                    ))
                    formLayoutParts.append("\(name.isEmpty ? fieldName : name): [[\(fieldName)]]")
                    output += "{{\(rootName).\(fieldName)}}"
                case .fillArea(let name, let defaultValue, _):
                    let rootName = formVarName ?? {
                        let n = nextVarName(base: "form")
                        formVarName = n
                        return n
                    }()
                    let fieldName = nextFormFieldName(base: name.isEmpty ? "field" : name)
                    formFields.append(EspansoExportVar.FormField(
                        name: fieldName,
                        multiline: true,
                        defaultValue: defaultValue.isEmpty ? nil : defaultValue
                    ))
                    formLayoutParts.append("\(name.isEmpty ? fieldName : name): [[\(fieldName)]]")
                    output += "{{\(rootName).\(fieldName)}}"
                case .fillPopup(let name, let options, let defaultValue, _):
                    guard !options.isEmpty else {
                        output += reconstructPercentToken(token)
                        losses.append(ExportMacroLoss(
                            kind: .fillIn,
                            macroName: "%fillpopup",
                            snippetTrigger: snippetTrigger
                        ))
                        break
                    }
                    if hasTextOrAreaFill {
                        let rootName = formVarName ?? {
                            let n = nextVarName(base: "form")
                            formVarName = n
                            return n
                        }()
                        let fieldName = nextFormFieldName(base: name.isEmpty ? "choice" : name)
                        formFields.append(EspansoExportVar.FormField(
                            name: fieldName,
                            multiline: false,
                            defaultValue: defaultValue.isEmpty ? nil : defaultValue,
                            choiceValues: options
                        ))
                        formLayoutParts.append("\(name.isEmpty ? fieldName : name): [[\(fieldName)]]")
                        output += "{{\(rootName).\(fieldName)}}"
                    } else {
                        let varName = nextVarName(base: name.isEmpty ? "choice" : name)
                        vars.append(EspansoExportVar(name: varName, kind: .choice(values: options)))
                        output += "{{\(varName)}}"
                    }
                case .fillPartStart, .fillPartEnd:
                    output += reconstructPercentToken(token)
                    if case .fillPartStart = token {
                        losses.append(ExportMacroLoss(
                            kind: .fillPart,
                            macroName: "%fillpart",
                            snippetTrigger: snippetTrigger
                        ))
                    }
                case .fillCondStart, .fillBranch, .fillCondEnd:
                    output += reconstructPercentToken(token)
                    if case .fillCondStart = token {
                        losses.append(ExportMacroLoss(
                            kind: .fillConditional,
                            macroName: "%fillcond",
                            snippetTrigger: snippetTrigger
                        ))
                    }
                case .caseStart, .caseChainStart, .caseEnd:
                    output += reconstructPercentToken(token)
                    if case .caseEnd = token {
                        break
                    }
                    losses.append(ExportMacroLoss(
                        kind: .caseTransform,
                        macroName: "%case",
                        snippetTrigger: snippetTrigger
                    ))
                case .counter:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .counter,
                        macroName: "%counter",
                        snippetTrigger: snippetTrigger
                    ))
                case .uuid:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .uuid,
                        macroName: "%uuid",
                        snippetTrigger: snippetTrigger
                    ))
                case .key:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .keyPress,
                        macroName: "%key",
                        snippetTrigger: snippetTrigger
                    ))
                case .selection:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .selection,
                        macroName: "%selection",
                        snippetTrigger: snippetTrigger
                    ))
                case .url, .app, .appID, .window, .user, .username:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .contextMacro,
                        macroName: percentContextMacroName(token),
                        snippetTrigger: snippetTrigger
                    ))
                }

            case .mustache(let tag, let raw):
                switch tag {
                case .cursor:
                    output += "$|$"
                case .clipboard:
                    let varName = ensureClipboardVar()
                    output += "{{\(varName)}}"
                case .date(let spec):
                    appendEspansoDate(spec: spec ?? "")
                case .time:
                    appendEspansoDate(spec: "time", isTimeOnly: true)
                case .random(let spec):
                    appendEspansoRandom(spec: spec ?? "", rawLiteral: raw)
                case .snippet(let abbreviation):
                    appendEspansoMatch(trigger: abbreviation, rawLiteral: raw)
                case .shell(let command):
                    appendEspansoShell(command: command ?? "", rawLiteral: raw)
                case .script(let command):
                    appendEspansoScript(command: command ?? "", rawLiteral: raw)
                case .selection:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .selection,
                        macroName: "{{selection}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .calc:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .calc,
                        macroName: "{{calc}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .uuid:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .uuid,
                        macroName: "{{uuid}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .counter:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .counter,
                        macroName: "{{counter}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .transform, .transformChain:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .caseTransform,
                        macroName: "%case",
                        snippetTrigger: snippetTrigger
                    ))
                case .capture:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .regexCapture,
                        macroName: raw,
                        snippetTrigger: snippetTrigger
                    ))
                case .url, .app, .appID, .window, .user, .username:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .contextMacro,
                        macroName: mustacheContextMacroName(tag),
                        snippetTrigger: snippetTrigger
                    ))
                case .unknown:
                    output += raw
                }
            }
        }

        if let formVarName, !formFields.isEmpty {
            let layout = formLayoutParts.joined(separator: "\n")
            vars.append(EspansoExportVar(
                name: formVarName,
                kind: .form(layout: layout, fields: formFields)
            ))
        }

        return MacroTranslationResult(text: output, espansoVars: vars, losses: losses)
    }

    // MARK: - TextExpander Translation

    private static func translateToTextExpander(
        _ segments: [Segment],
        snippetTrigger: String
    ) -> MacroTranslationResult {
        var output = ""
        var losses: [ExportMacroLoss] = []
        var activeOffsetSpec: String?

        func appendTEDate(spec: String, isTimeOnly: Bool = false) {
            let parsed = isTimeOnly ? ParsedDateSpec(format: "time") : DateFormatLibrary.parseSpec(spec)
            let resolved = StrftimeDateFormatConverter.resolvePresetToUTS35(parsed.format)
            let converted = StrftimeDateFormatConverter.convertDateFormatToStrftime(
                resolved.pattern,
                dialect: .textExpander
            )
            if parsed.timeZoneIdentifier != nil || parsed.localeIdentifier != nil {
                losses.append(ExportMacroLoss(
                    kind: .dateModifier,
                    macroName: "date modifier",
                    snippetTrigger: snippetTrigger
                ))
            }
            if let offset = parsed.offset, !offset.isZero {
                let offsetSpec = StrftimeDateFormatConverter.formatDateOffset(offset, uppercaseUnits: true)
                if activeOffsetSpec != offsetSpec {
                    output += "%@\(offsetSpec)%"
                    activeOffsetSpec = offsetSpec
                }
            } else if activeOffsetSpec != nil {
                output += "%@+0D%"
                activeOffsetSpec = nil
            }
            output += converted.pattern
        }

        for segment in segments {
            switch segment {
            case .text(let literal):
                output += literal

            case .percent(let token):
                switch token {
                case .text(let literal):
                    output += literal
                case .cursor:
                    output += "%|"
                case .clipboard:
                    output += "%clipboard"
                case .snippet(let abbreviation):
                    output += "%snippet:\(abbreviation)%"
                case .key(let keyName):
                    output += "%key:\(keyName)%"
                case .fillText, .fillArea, .fillPopup, .fillPartStart, .fillPartEnd:
                    output += reconstructPercentToken(token)
                case .date(let format):
                    appendTEDate(spec: format)
                case .dateOffset(let spec):
                    output += "%@\(spec)%"
                    activeOffsetSpec = spec
                case .textExpanderDateToken(let rawToken, _):
                    output += rawToken
                case .fillCondStart, .fillBranch, .fillCondEnd:
                    output += reconstructPercentToken(token)
                    if case .fillCondStart = token {
                        losses.append(ExportMacroLoss(
                            kind: .fillConditional,
                            macroName: "%fillcond",
                            snippetTrigger: snippetTrigger
                        ))
                    }
                case .caseStart, .caseChainStart, .caseEnd:
                    output += reconstructPercentToken(token)
                    if case .caseEnd = token { break }
                    losses.append(ExportMacroLoss(
                        kind: .caseTransform,
                        macroName: "%case",
                        snippetTrigger: snippetTrigger
                    ))
                case .counter:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .counter,
                        macroName: "%counter",
                        snippetTrigger: snippetTrigger
                    ))
                case .uuid:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .uuid,
                        macroName: "%uuid",
                        snippetTrigger: snippetTrigger
                    ))
                case .random:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .random,
                        macroName: "%random",
                        snippetTrigger: snippetTrigger
                    ))
                case .shell:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .shellScript,
                        macroName: "%shell",
                        snippetTrigger: snippetTrigger
                    ))
                case .script:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .shellScript,
                        macroName: "%script",
                        snippetTrigger: snippetTrigger
                    ))
                case .selection:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .selection,
                        macroName: "%selection",
                        snippetTrigger: snippetTrigger
                    ))
                case .url, .app, .appID, .window, .user, .username:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .contextMacro,
                        macroName: percentContextMacroName(token),
                        snippetTrigger: snippetTrigger
                    ))
                }

            case .mustache(let tag, let raw):
                switch tag {
                case .cursor:
                    output += "%|"
                case .clipboard:
                    output += "%clipboard"
                case .snippet(let abbreviation):
                    output += "%snippet:\(abbreviation)%"
                case .date(let spec):
                    appendTEDate(spec: spec ?? "")
                case .time:
                    appendTEDate(spec: "time", isTimeOnly: true)
                case .selection:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .selection,
                        macroName: "{{selection}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .calc:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .calc,
                        macroName: "{{calc}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .uuid:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .uuid,
                        macroName: "{{uuid}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .random:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .random,
                        macroName: "{{random}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .counter:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .counter,
                        macroName: "{{counter}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .transform, .transformChain:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .caseTransform,
                        macroName: "%case",
                        snippetTrigger: snippetTrigger
                    ))
                case .shell:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .shellScript,
                        macroName: "{{shell}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .script:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .shellScript,
                        macroName: "{{script}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .capture:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .regexCapture,
                        macroName: raw,
                        snippetTrigger: snippetTrigger
                    ))
                case .url, .app, .appID, .window, .user, .username:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .contextMacro,
                        macroName: mustacheContextMacroName(tag),
                        snippetTrigger: snippetTrigger
                    ))
                case .unknown:
                    output += raw
                }
            }
        }

        return MacroTranslationResult(text: output, losses: losses)
    }

    // MARK: - Raycast Translation

    private static func translateToRaycast(
        _ segments: [Segment],
        snippetTrigger: String
    ) -> MacroTranslationResult {
        var output = ""
        var losses: [ExportMacroLoss] = []
        var activeTEDateOffset: DateOffset?

        func appendRaycastDate(spec: String?, isTimeOnly: Bool = false) {
            if isTimeOnly {
                output += "{time}"
                return
            }
            guard let spec, !spec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                output += "{date}"
                return
            }
            let parsed = DateFormatLibrary.parseSpec(spec)
            if parsed.localeIdentifier != nil {
                losses.append(ExportMacroLoss(
                    kind: .dateModifier,
                    macroName: "date locale",
                    snippetTrigger: snippetTrigger
                ))
            }
            let trimmedFormat = parsed.format.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerFormat = trimmedFormat.lowercased()

            var attrs: [String] = []
            if !trimmedFormat.isEmpty {
                switch lowerFormat {
                case "short", "medium", "long", "full":
                    if parsed.offset == nil, parsed.timeZoneIdentifier == nil {
                        output += "{date:\(lowerFormat)}"
                        return
                    }
                    attrs.append("format=\"\(lowerFormat)\"")
                case "time":
                    if parsed.offset == nil, parsed.timeZoneIdentifier == nil {
                        output += "{time}"
                        return
                    }
                    attrs.append("format=\"medium\"")
                case "timeshort":
                    if parsed.offset == nil, parsed.timeZoneIdentifier == nil {
                        output += "{time:short}"
                        return
                    }
                    attrs.append("format=\"short\"")
                default:
                    let resolved = StrftimeDateFormatConverter.resolvePresetToUTS35(trimmedFormat).pattern
                    attrs.append("format=\"\(escapeDoubleQuotes(resolved))\"")
                }
            }
            if let offset = parsed.offset, !offset.isZero {
                let offsetSpec = StrftimeDateFormatConverter.formatDateOffset(offset)
                attrs.append("offset=\"\(offsetSpec)\"")
            }
            if let tz = parsed.timeZoneIdentifier {
                attrs.append("timezone=\"\(escapeDoubleQuotes(tz))\"")
            }

            let keyword = (lowerFormat == "time" || lowerFormat == "timeshort") ? "time" : "date"
            if attrs.isEmpty {
                output += "{\(keyword)}"
            } else {
                output += "{\(keyword) \(attrs.joined(separator: " "))}"
            }
        }

        func appendRaycastArgument(name: String, defaultValue: String, options: [String]? = nil) {
            var attrs: [String] = []
            let resolvedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !resolvedName.isEmpty {
                attrs.append("name=\"\(escapeDoubleQuotes(resolvedName))\"")
            }
            if let options, !options.isEmpty {
                let joined = options.map { $0.replacingOccurrences(of: ",", with: " ") }.joined(separator: ", ")
                attrs.append("options=\"\(escapeDoubleQuotes(joined))\"")
            }
            if !defaultValue.isEmpty {
                attrs.append("default=\"\(escapeDoubleQuotes(defaultValue))\"")
            }
            if attrs.isEmpty {
                output += "{argument}"
            } else {
                output += "{argument \(attrs.joined(separator: " "))}"
            }
        }

        for segment in segments {
            switch segment {
            case .text(let literal):
                output += literal

            case .percent(let token):
                switch token {
                case .text(let literal):
                    output += literal
                case .cursor:
                    output += "{cursor}"
                case .clipboard:
                    output += "{clipboard}"
                case .selection:
                    output += "{selection}"
                case .date(let format):
                    appendRaycastDate(spec: format)
                case .dateOffset(let spec):
                    activeTEDateOffset = DateOffset.parse(spec)
                case .textExpanderDateToken(_, let pattern):
                    var effectiveSpec = pattern
                    if let offset = activeTEDateOffset, !offset.isZero {
                        effectiveSpec += ":" + StrftimeDateFormatConverter.formatDateOffset(offset)
                    }
                    appendRaycastDate(spec: effectiveSpec)
                case .uuid(let spec):
                    let lower = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    output += (lower == "lower" || lower == "lowercase") ? "{uuid | lowercase}" : "{uuid}"
                case .fillText(let name, let defaultValue, _),
                     .fillArea(let name, let defaultValue, _):
                    appendRaycastArgument(name: name, defaultValue: defaultValue)
                case .fillPopup(let name, let options, let defaultValue, _):
                    appendRaycastArgument(name: name, defaultValue: defaultValue, options: options)
                case .snippet(let abbreviation):
                    output += "{snippet name=\"\(escapeDoubleQuotes(abbreviation))\"}"
                case .fillPartStart, .fillPartEnd:
                    output += reconstructPercentToken(token)
                    if case .fillPartStart = token {
                        losses.append(ExportMacroLoss(
                            kind: .fillPart,
                            macroName: "%fillpart",
                            snippetTrigger: snippetTrigger
                        ))
                    }
                case .fillCondStart, .fillBranch, .fillCondEnd:
                    output += reconstructPercentToken(token)
                    if case .fillCondStart = token {
                        losses.append(ExportMacroLoss(
                            kind: .fillConditional,
                            macroName: "%fillcond",
                            snippetTrigger: snippetTrigger
                        ))
                    }
                case .caseStart, .caseChainStart, .caseEnd:
                    output += reconstructPercentToken(token)
                    if case .caseEnd = token { break }
                    losses.append(ExportMacroLoss(
                        kind: .caseTransform,
                        macroName: "%case",
                        snippetTrigger: snippetTrigger
                    ))
                case .counter:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .counter,
                        macroName: "%counter",
                        snippetTrigger: snippetTrigger
                    ))
                case .random:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .random,
                        macroName: "%random",
                        snippetTrigger: snippetTrigger
                    ))
                case .shell:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .shellScript,
                        macroName: "%shell",
                        snippetTrigger: snippetTrigger
                    ))
                case .script:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .shellScript,
                        macroName: "%script",
                        snippetTrigger: snippetTrigger
                    ))
                case .key:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .keyPress,
                        macroName: "%key",
                        snippetTrigger: snippetTrigger
                    ))
                case .url, .app, .appID, .window, .user, .username:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .contextMacro,
                        macroName: percentContextMacroName(token),
                        snippetTrigger: snippetTrigger
                    ))
                }

            case .mustache(let tag, let raw):
                switch tag {
                case .cursor:
                    output += "{cursor}"
                case .clipboard:
                    output += "{clipboard}"
                case .selection:
                    output += "{selection}"
                case .date(let spec):
                    appendRaycastDate(spec: spec)
                case .time:
                    appendRaycastDate(spec: nil, isTimeOnly: true)
                case .uuid(let spec):
                    let lower = (spec ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    output += (lower == "lower" || lower == "lowercase") ? "{uuid | lowercase}" : "{uuid}"
                case .snippet(let abbreviation):
                    output += "{snippet name=\"\(escapeDoubleQuotes(abbreviation))\"}"
                case .calc:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .calc,
                        macroName: "{{calc}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .random:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .random,
                        macroName: "{{random}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .counter:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .counter,
                        macroName: "{{counter}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .transform, .transformChain:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .caseTransform,
                        macroName: "%case",
                        snippetTrigger: snippetTrigger
                    ))
                case .shell:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .shellScript,
                        macroName: "{{shell}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .script:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .shellScript,
                        macroName: "{{script}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .capture:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .regexCapture,
                        macroName: raw,
                        snippetTrigger: snippetTrigger
                    ))
                case .url, .app, .appID, .window, .user, .username:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .contextMacro,
                        macroName: mustacheContextMacroName(tag),
                        snippetTrigger: snippetTrigger
                    ))
                case .unknown:
                    output += raw
                }
            }
        }

        return MacroTranslationResult(text: output, losses: losses)
    }

    // MARK: - Alfred Translation

    private static func translateToAlfred(
        _ segments: [Segment],
        snippetTrigger: String
    ) -> MacroTranslationResult {
        var output = ""
        var losses: [ExportMacroLoss] = []
        var activeTEDateOffset: DateOffset?

        func appendAlfredDate(spec: String?, isTimeOnly: Bool = false) {
            if isTimeOnly {
                output += "{time}"
                return
            }
            guard let spec, !spec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                output += "{date}"
                return
            }
            let parsed = DateFormatLibrary.parseSpec(spec)
            if parsed.timeZoneIdentifier != nil || parsed.localeIdentifier != nil {
                losses.append(ExportMacroLoss(
                    kind: .dateModifier,
                    macroName: "date modifier",
                    snippetTrigger: snippetTrigger
                ))
            }

            let trimmedFormat = parsed.format.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerFormat = trimmedFormat.lowercased()
            let offsetPart = parsed.offset.flatMap { $0.isZero ? nil : " " + StrftimeDateFormatConverter.formatDateOffset($0) } ?? ""

            switch lowerFormat {
            case "":
                output += "{date\(offsetPart)}"
            case "short", "medium", "long", "full":
                output += "{date\(offsetPart):\(lowerFormat)}"
            case "time":
                output += offsetPart.isEmpty ? "{time}" : "{time\(offsetPart):medium}"
            case "timeshort":
                output += "{time\(offsetPart):short}"
            default:
                let resolved = StrftimeDateFormatConverter.resolvePresetToUTS35(trimmedFormat).pattern
                output += "{date\(offsetPart):\(resolved)}"
            }
        }

        func appendAlfredRandom(spec: String, rawLiteral: String) {
            let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("|") {
                let choices = trimmed.components(separatedBy: "|")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                if !choices.isEmpty {
                    let joined = choices.map { $0.replacingOccurrences(of: ",", with: " ") }.joined(separator: ", ")
                    output += "{random:\(joined)}"
                    return
                }
            }
            output += rawLiteral
            losses.append(ExportMacroLoss(
                kind: .random,
                macroName: "%random",
                snippetTrigger: snippetTrigger
            ))
        }

        for segment in segments {
            switch segment {
            case .text(let literal):
                output += literal

            case .percent(let token):
                switch token {
                case .text(let literal):
                    output += literal
                case .cursor:
                    output += "{cursor}"
                case .clipboard:
                    output += "{clipboard}"
                case .date(let format):
                    appendAlfredDate(spec: format)
                case .dateOffset(let spec):
                    activeTEDateOffset = DateOffset.parse(spec)
                case .textExpanderDateToken(_, let pattern):
                    var effectiveSpec = pattern
                    if let offset = activeTEDateOffset, !offset.isZero {
                        effectiveSpec += ":" + StrftimeDateFormatConverter.formatDateOffset(offset)
                    }
                    appendAlfredDate(spec: effectiveSpec)
                case .uuid:
                    output += "{random:uuid}"
                case .random(let spec):
                    appendAlfredRandom(spec: spec, rawLiteral: reconstructPercentToken(token))
                case .snippet(let abbreviation):
                    output += "{snippet:\(abbreviation)}"
                case .fillText, .fillArea, .fillPopup:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .fillIn,
                        macroName: percentFillInMacroName(token),
                        snippetTrigger: snippetTrigger
                    ))
                case .fillPartStart, .fillPartEnd:
                    output += reconstructPercentToken(token)
                    if case .fillPartStart = token {
                        losses.append(ExportMacroLoss(
                            kind: .fillPart,
                            macroName: "%fillpart",
                            snippetTrigger: snippetTrigger
                        ))
                    }
                case .fillCondStart, .fillBranch, .fillCondEnd:
                    output += reconstructPercentToken(token)
                    if case .fillCondStart = token {
                        losses.append(ExportMacroLoss(
                            kind: .fillConditional,
                            macroName: "%fillcond",
                            snippetTrigger: snippetTrigger
                        ))
                    }
                case .caseStart, .caseChainStart, .caseEnd:
                    output += reconstructPercentToken(token)
                    if case .caseEnd = token { break }
                    losses.append(ExportMacroLoss(
                        kind: .caseTransform,
                        macroName: "%case",
                        snippetTrigger: snippetTrigger
                    ))
                case .counter:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .counter,
                        macroName: "%counter",
                        snippetTrigger: snippetTrigger
                    ))
                case .shell:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .shellScript,
                        macroName: "%shell",
                        snippetTrigger: snippetTrigger
                    ))
                case .script:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .shellScript,
                        macroName: "%script",
                        snippetTrigger: snippetTrigger
                    ))
                case .key:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .keyPress,
                        macroName: "%key",
                        snippetTrigger: snippetTrigger
                    ))
                case .selection:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .selection,
                        macroName: "%selection",
                        snippetTrigger: snippetTrigger
                    ))
                case .url, .app, .appID, .window, .user, .username:
                    output += reconstructPercentToken(token)
                    losses.append(ExportMacroLoss(
                        kind: .contextMacro,
                        macroName: percentContextMacroName(token),
                        snippetTrigger: snippetTrigger
                    ))
                }

            case .mustache(let tag, let raw):
                switch tag {
                case .cursor:
                    output += "{cursor}"
                case .clipboard:
                    output += "{clipboard}"
                case .date(let spec):
                    appendAlfredDate(spec: spec)
                case .time:
                    appendAlfredDate(spec: nil, isTimeOnly: true)
                case .uuid:
                    output += "{random:uuid}"
                case .random(let spec):
                    appendAlfredRandom(spec: spec ?? "", rawLiteral: raw)
                case .snippet(let abbreviation):
                    output += "{snippet:\(abbreviation)}"
                case .selection:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .selection,
                        macroName: "{{selection}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .calc:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .calc,
                        macroName: "{{calc}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .counter:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .counter,
                        macroName: "{{counter}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .transform, .transformChain:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .caseTransform,
                        macroName: "%case",
                        snippetTrigger: snippetTrigger
                    ))
                case .shell:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .shellScript,
                        macroName: "{{shell}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .script:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .shellScript,
                        macroName: "{{script}}",
                        snippetTrigger: snippetTrigger
                    ))
                case .capture:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .regexCapture,
                        macroName: raw,
                        snippetTrigger: snippetTrigger
                    ))
                case .url, .app, .appID, .window, .user, .username:
                    output += raw
                    losses.append(ExportMacroLoss(
                        kind: .contextMacro,
                        macroName: mustacheContextMacroName(tag),
                        snippetTrigger: snippetTrigger
                    ))
                case .unknown:
                    output += raw
                }
            }
        }

        return MacroTranslationResult(text: output, losses: losses)
    }

    // MARK: - Literal Formats (CSV / TSV / macOS Text Replacements)

    private static func translateLiteralWithLosses(
        original: String,
        segments: [Segment],
        snippetTrigger: String
    ) -> MacroTranslationResult {
        var losses: [ExportMacroLoss] = []

        for segment in segments {
            switch segment {
            case .text:
                continue
            case .percent(let token):
                if let loss = literalLoss(for: token, snippetTrigger: snippetTrigger) {
                    losses.append(loss)
                }
            case .mustache(let tag, let raw):
                if let loss = literalLoss(for: tag, raw: raw, snippetTrigger: snippetTrigger) {
                    losses.append(loss)
                }
            }
        }

        return MacroTranslationResult(text: original, losses: losses)
    }

    private static func literalLoss(for token: MacroToken, snippetTrigger: String) -> ExportMacroLoss? {
        switch token {
        case .text, .fillPartEnd, .fillBranch, .fillCondEnd, .caseEnd:
            return nil
        case .cursor:
            return ExportMacroLoss(kind: .cursor, macroName: "%|", snippetTrigger: snippetTrigger)
        case .clipboard:
            return ExportMacroLoss(kind: .clipboard, macroName: "%clipboard", snippetTrigger: snippetTrigger)
        case .selection:
            return ExportMacroLoss(kind: .selection, macroName: "%selection", snippetTrigger: snippetTrigger)
        case .date, .textExpanderDateToken, .dateOffset:
            return ExportMacroLoss(kind: .date, macroName: "%date", snippetTrigger: snippetTrigger)
        case .fillText, .fillArea, .fillPopup:
            return ExportMacroLoss(kind: .fillIn, macroName: percentFillInMacroName(token), snippetTrigger: snippetTrigger)
        case .fillPartStart:
            return ExportMacroLoss(kind: .fillPart, macroName: "%fillpart", snippetTrigger: snippetTrigger)
        case .fillCondStart:
            return ExportMacroLoss(kind: .fillConditional, macroName: "%fillcond", snippetTrigger: snippetTrigger)
        case .caseStart, .caseChainStart:
            return ExportMacroLoss(kind: .caseTransform, macroName: "%case", snippetTrigger: snippetTrigger)
        case .counter:
            return ExportMacroLoss(kind: .counter, macroName: "%counter", snippetTrigger: snippetTrigger)
        case .uuid:
            return ExportMacroLoss(kind: .uuid, macroName: "%uuid", snippetTrigger: snippetTrigger)
        case .random:
            return ExportMacroLoss(kind: .random, macroName: "%random", snippetTrigger: snippetTrigger)
        case .snippet:
            return ExportMacroLoss(kind: .nestedSnippet, macroName: "%snippet", snippetTrigger: snippetTrigger)
        case .shell:
            return ExportMacroLoss(kind: .shellScript, macroName: "%shell", snippetTrigger: snippetTrigger)
        case .script:
            return ExportMacroLoss(kind: .shellScript, macroName: "%script", snippetTrigger: snippetTrigger)
        case .key:
            return ExportMacroLoss(kind: .keyPress, macroName: "%key", snippetTrigger: snippetTrigger)
        case .url, .app, .appID, .window, .user, .username:
            return ExportMacroLoss(kind: .contextMacro, macroName: percentContextMacroName(token), snippetTrigger: snippetTrigger)
        }
    }

    private static func literalLoss(for tag: MustacheTag, raw: String, snippetTrigger: String) -> ExportMacroLoss? {
        switch tag {
        case .unknown:
            return nil
        case .cursor:
            return ExportMacroLoss(kind: .cursor, macroName: "{{cursor}}", snippetTrigger: snippetTrigger)
        case .clipboard:
            return ExportMacroLoss(kind: .clipboard, macroName: "{{clipboard}}", snippetTrigger: snippetTrigger)
        case .selection:
            return ExportMacroLoss(kind: .selection, macroName: "{{selection}}", snippetTrigger: snippetTrigger)
        case .date:
            return ExportMacroLoss(kind: .date, macroName: "{{date}}", snippetTrigger: snippetTrigger)
        case .time:
            return ExportMacroLoss(kind: .date, macroName: "{{time}}", snippetTrigger: snippetTrigger)
        case .calc:
            return ExportMacroLoss(kind: .calc, macroName: "{{calc}}", snippetTrigger: snippetTrigger)
        case .uuid:
            return ExportMacroLoss(kind: .uuid, macroName: "{{uuid}}", snippetTrigger: snippetTrigger)
        case .random:
            return ExportMacroLoss(kind: .random, macroName: "{{random}}", snippetTrigger: snippetTrigger)
        case .counter:
            return ExportMacroLoss(kind: .counter, macroName: "{{counter}}", snippetTrigger: snippetTrigger)
        case .transform, .transformChain:
            return ExportMacroLoss(kind: .caseTransform, macroName: "%case", snippetTrigger: snippetTrigger)
        case .shell:
            return ExportMacroLoss(kind: .shellScript, macroName: "{{shell}}", snippetTrigger: snippetTrigger)
        case .script:
            return ExportMacroLoss(kind: .shellScript, macroName: "{{script}}", snippetTrigger: snippetTrigger)
        case .snippet:
            return ExportMacroLoss(kind: .nestedSnippet, macroName: "{{snippet}}", snippetTrigger: snippetTrigger)
        case .capture:
            return ExportMacroLoss(kind: .regexCapture, macroName: raw, snippetTrigger: snippetTrigger)
        case .url, .app, .appID, .window, .user, .username:
            return ExportMacroLoss(kind: .contextMacro, macroName: mustacheContextMacroName(tag), snippetTrigger: snippetTrigger)
        }
    }

    // MARK: - Helpers

    private static func reconstructPercentToken(_ token: MacroToken) -> String {
        switch token {
        case .text(let s):
            return s
        case .cursor:
            return "%|"
        case .clipboard:
            return "%clipboard"
        case .selection:
            return "%selection"
        case .key(let key):
            return "%key:\(key)%"
        case .snippet(let abbrev):
            return "%snippet:\(escapePercent(abbrev))%"
        case .date(let format):
            return "%date:\(escapePercent(format))%"
        case .textExpanderDateToken(let raw, _):
            return raw
        case .dateOffset(let spec):
            return "%@\(spec)%"
        case .fillText(let name, let defaultValue, let remember):
            return FillInBuilder.fillText(name: name, defaultValue: defaultValue, rememberLastValue: remember)
        case .fillArea(let name, let defaultValue, let remember):
            return FillInBuilder.fillArea(name: name, defaultValue: defaultValue, rememberLastValue: remember)
        case .fillPopup(let name, let options, let defaultValue, let remember):
            return FillInBuilder.fillPopup(
                name: name,
                options: options,
                defaultValue: defaultValue,
                rememberLastValue: remember
            )
        case .fillPartStart(let name, let defaultOn, let remember):
            var body = "name=\(name)"
            if remember { body += ":remember=yes" }
            body += ":default=\(defaultOn ? "yes" : "no")"
            return "%fillpart:\(body)%"
        case .fillPartEnd:
            return "%fillpartend%"
        case .fillCondStart(let name, let options, let defaultValue, let remember):
            var body = "name=\(name)"
            if remember { body += ":remember=yes" }
            for option in options { body += ":\(option)" }
            if !defaultValue.isEmpty { body += ":default=\(defaultValue)" }
            return "%fillcond:\(body)%"
        case .fillBranch(let name):
            return "%fillbranch:\(name)%"
        case .fillCondEnd:
            return "%fillcondend%"
        case .uuid(let spec):
            return spec.isEmpty ? "%uuid%" : "%uuid:\(spec)%"
        case .random(let spec):
            return "%random:\(escapePercent(spec))%"
        case .counter(let name, let step):
            return step == 1 ? "%counter:\(name)%" : "%counter:\(name):\(step)%"
        case .caseStart(let transform):
            return "%case:\(transform.rawValue)%"
        case .caseChainStart(let transforms):
            return "%case:\(transforms.map(\.rawValue).joined(separator: " | "))%"
        case .caseEnd:
            return "%caseend%"
        case .shell(let command):
            return "%shell:\(escapePercent(command))%"
        case .script(let command):
            return "%script:\(escapePercent(command))%"
        case .url(let spec):
            return spec.map { "%url:\($0)%" } ?? "%url%"
        case .app:
            return "%app%"
        case .appID:
            return "%app_id%"
        case .window:
            return "%window%"
        case .user:
            return "%user%"
        case .username:
            return "%username%"
        }
    }

    private static func escapePercent(_ text: String) -> String {
        text.replacingOccurrences(of: "%", with: "%%")
    }

    private static func escapeDoubleQuotes(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func sanitizeIdentifier(_ raw: String, fallback: String) -> String {
        var result = ""
        for scalar in raw.unicodeScalars {
            if scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_") {
                result.unicodeScalars.append(scalar)
            } else if !result.isEmpty && !result.hasSuffix("_") {
                result.append("_")
            }
        }
        result = result.trimmingCharacters(in: CharacterSet(charactersIn: "_")).lowercased()
        guard !result.isEmpty else { return fallback }
        if let first = result.first, first.isNumber {
            result = "\(fallback)_\(result)"
        }
        return result
    }

    private static func percentFillInMacroName(_ token: MacroToken) -> String {
        switch token {
        case .fillText: return "%filltext"
        case .fillArea: return "%fillarea"
        case .fillPopup: return "%fillpopup"
        default: return "%fillin"
        }
    }

    private static func percentContextMacroName(_ token: MacroToken) -> String {
        switch token {
        case .url: return "%url"
        case .app: return "%app"
        case .appID: return "%app_id"
        case .window: return "%window"
        case .user: return "%user"
        case .username: return "%username"
        default: return "%context"
        }
    }

    private static func mustacheContextMacroName(_ tag: MustacheTag) -> String {
        switch tag {
        case .url: return "{{url}}"
        case .app: return "{{app}}"
        case .appID: return "{{app_id}}"
        case .window: return "{{window}}"
        case .user: return "{{user}}"
        case .username: return "{{username}}"
        default: return "{{context}}"
        }
    }

    /// Deterministically splits a POSIX-style script command line into an argv array without
    /// invoking any shell. Supports single quotes, double quotes, and backslash escapes.
    static func splitPosixCommandArgs(_ command: String) -> [String] {
        var args: [String] = []
        var current = ""
        var hasToken = false
        var inSingleQuote = false
        var inDoubleQuote = false
        var index = command.startIndex

        while index < command.endIndex {
            let ch = command[index]
            if inSingleQuote {
                if ch == "'" {
                    inSingleQuote = false
                } else {
                    current.append(ch)
                }
                index = command.index(after: index)
                continue
            }
            if inDoubleQuote {
                if ch == "\\" {
                    let next = command.index(after: index)
                    if next < command.endIndex {
                        current.append(command[next])
                        index = command.index(after: next)
                        continue
                    }
                } else if ch == "\"" {
                    inDoubleQuote = false
                    index = command.index(after: index)
                    continue
                }
                current.append(ch)
                index = command.index(after: index)
                continue
            }
            if ch == "\\" {
                let next = command.index(after: index)
                if next < command.endIndex {
                    current.append(command[next])
                    hasToken = true
                    index = command.index(after: next)
                    continue
                }
            }
            if ch == "'" {
                inSingleQuote = true
                hasToken = true
                index = command.index(after: index)
                continue
            }
            if ch == "\"" {
                inDoubleQuote = true
                hasToken = true
                index = command.index(after: index)
                continue
            }
            if ch.isWhitespace {
                if hasToken {
                    args.append(current)
                    current = ""
                    hasToken = false
                }
                index = command.index(after: index)
                continue
            }
            current.append(ch)
            hasToken = true
            index = command.index(after: index)
        }

        if hasToken {
            args.append(current)
        }
        return args
    }
}
