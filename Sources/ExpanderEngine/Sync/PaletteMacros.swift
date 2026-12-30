// MARK: - §2: the macro catalogue
//
// The old `showMacroMenu` hardcoded nine `(title, rawToken)` tuples in a flat
// `NSMenu`. Every macro the engine gained after that menu was written — date
// arithmetic, case transforms, `%uuid%`, `%random:…%`, `%counter:…%`, the whole
// mustache half of the dual syntax — was invisible in the UI and therefore a
// dead feature. Nothing tied the menu to the parser, so the two drifted silently.
//
// This file is the fix: ONE table, with a live example provider per entry that
// runs the *real* engine (`MacroPreview`, `DynamicTemplateEngine`,
// `DateFormatLibrary`, `MacroRandom`) rather than a hardcoded sample string. If
// engine behaviour changes, the palette's examples change with it.
//
// Every token below was verified against source, not guessed:
//   • `MacroParser.delimitedKeywords`  — filltext, fillarea, fillpopup, filldate, fillpart,
//     snippet, key, date, random, counter, case, uuid   (`%keyword:body%`)
//   • `MacroParser.bareKeywords`       — `%fillpartend%`, `%caseend%`, `%uuid%`
//   • `MacroParser.parseDelimitedMacro` — `%@<offset>%` TextExpander date math
//   • `%|` and `%clipboard`            — no closing delimiter (TE quirk)
//   • `DateFormatLibrary.presets`      — the 16 named date formats
//   • `DateFormatLibrary.splitSpec`    — `iso:+1d` = preset + offset
//   • `MacroRandom.value(spec:)`       — `1-100`, `hex:8`, `a|b|c`
//   • `MacroCounterSpec.parse`         — `name`, `name:+5`
//   • `TextCaseTransform.named`        — upper / lower / title / sentence
//   • `HIDKeyPoster.parseKeySpec(_:)`         — enter, return, tab, shift-tab, escape,
//     space, up, down, left, right, backspace, delete, forward-delete, home, end,
//     pageup, pagedown (no Command/Control/Option/Fn chords, no function keys)
//   • `DynamicTemplateEngine` regexes  — {{date:…}}, {{time}}, {{clipboard}},
//     {{calc:…}}, {{uuid[:spec]}}, {{random[:spec]}}, {{counter[:spec]}},
//     {{upper:…}} / {{lower:…}} / {{title:…}} / {{sentence:…}}, {{cursor}}
//   • `MacroRenderer.resolveMustacheNested` — {{snippet:trigger}}

/// A stretch of `MacroDescriptor.token` the user is expected to type over.
///
/// §2: this is *data on the descriptor*, computed once when the catalogue is
/// built, so smart insertion never has to re-parse the inserted string to work
/// out what to select.
public struct MacroPlaceholder: Equatable {
    /// UTF-16 offset from the start of `MacroDescriptor.token`.
    public let offset: Int
    /// UTF-16 length. Zero means "put the caret here" (used for paired tokens).
    public let length: Int
}

/// Palette sections, in display order.
public enum MacroCategory: String, CaseIterable {
    case dateTime
    case cursorInput
    case fillIns
    case textTransforms
    case dynamic
    case context
    case keys
    case nested

    public var titleKey: String {
        switch self {
        case .dateTime: return "macro.category.date"
        case .cursorInput: return "macro.category.cursor"
        case .fillIns: return "macro.category.fill"
        case .textTransforms: return "macro.category.transform"
        case .dynamic: return "macro.category.dynamic"
        case .context: return "macro.category.context"
        case .keys: return "macro.category.keys"
        case .nested: return "macro.category.nested"
        }
    }
}

/// One row of the macro palette.
public struct MacroDescriptor {

    /// Template markers. `⟦` / `⟧` (U+27E6 / U+27E7) appear in no macro syntax
    /// DevType understands, so a template can mark its editable spans inline and
    /// the initializer turns them into `placeholders` exactly once.
    static let placeholderOpen: Character = "\u{27E6}"
    static let placeholderClose: Character = "\u{27E7}"

    public let id: String
    public let category: MacroCategory
    /// Localization key for the display name (ignored when `literalName` is set).
    public let nameKey: String
    /// Name that comes from the engine rather than the string table (date presets).
    public let literalName: String?
    public let detailKey: String
    /// Optional single argument substituted into the localized detail string.
    public let detailArgument: String?
    /// The text actually inserted into the snippet body.
    public let token: String
    public let placeholders: [MacroPlaceholder]
    /// Extra untranslated search terms (syntax aliases, engine spec names).
    public let keywords: String

    private let exampleProvider: (String) -> String

    init(
        id: String,
        category: MacroCategory,
        nameKey: String = "",
        literalName: String? = nil,
        detailKey: String,
        detailArgument: String? = nil,
        template: String,
        keywords: String = "",
        example: @escaping (String) -> String = { _ in "" }
    ) {
        let parsed = Self.parseTemplate(template)
        self.id = id
        self.category = category
        self.nameKey = nameKey
        self.literalName = literalName
        self.detailKey = detailKey
        self.detailArgument = detailArgument
        self.token = parsed.token
        self.placeholders = parsed.placeholders
        self.keywords = keywords
        self.exampleProvider = example
    }

    /// Rendered by the real engine at display time; never a hardcoded string.
    public var example: String {
        exampleProvider(token).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func name(using loc: LocalizationManager) -> String {
        if let literalName { return literalName }
        return loc.s(nameKey)
    }

    public func detail(using loc: LocalizationManager) -> String {
        if let detailArgument { return loc.s(detailKey, detailArgument) }
        return loc.s(detailKey)
    }

    /// Splits `"%date:⟦iso⟧%"` into `("%date:iso%", [offset 6, length 3])`.
    private static func parseTemplate(_ template: String) -> (token: String, placeholders: [MacroPlaceholder]) {
        var token = ""
        var placeholders: [MacroPlaceholder] = []
        var openOffset: Int?
        for character in template {
            if character == placeholderOpen {
                openOffset = token.utf16.count
                continue
            }
            if character == placeholderClose {
                if let start = openOffset {
                    placeholders.append(MacroPlaceholder(offset: start, length: token.utf16.count - start))
                }
                openOffset = nil
                continue
            }
            token.append(character)
        }
        return (token, placeholders)
    }
}

// MARK: - Catalogue

enum PaletteMacroTable {

    /// Every macro the palette can insert, grouped by category in display order.
    static let all: [MacroDescriptor] = buildAll()

    static func descriptors(in category: MacroCategory) -> [MacroDescriptor] {
        all.filter { $0.category == category }
    }

    // MARK: Example providers
    //
    // All three are side-effect free. That is load-bearing: `MacroPreview` peeks
    // counters instead of advancing them, and `MacroRandom` / `uuidValue` are
    // pure. Rendering `{{counter:…}}` or `{{random:…}}` through
    // `DynamicTemplateEngine` would advance the live counter and poison
    // `MacroVolatileStore` for a real expansion happening in the same half
    // second, so those entries route around it.

    /// TextExpander-syntax example via the editor's own side-effect-free renderer.
    fileprivate static func teExample(_ token: String) -> String {
        MacroPreview.render(token)
    }

    /// Mustache-syntax example. `clipboardText: ""` is passed explicitly so the
    /// palette never reads `NSPasteboard` just to draw a row.
    fileprivate static func mustacheExample(_ token: String) -> String {
        DynamicTemplateEngine.shared.resolve(token, clipboardText: "").text
    }

    /// Counter values are *peeked*, never advanced.
    fileprivate static func counterExample(_ name: String) -> String {
        String(MacroCounterStore.shared.value(for: name))
    }

    /// Deterministic, side-effect-free sample context used for palette live examples so
    /// drawing palette rows never queries `NSWorkspace`, `BrowserURLBridge`, or `NSUserName()`.
    private static let sampleContextSnapshot = ExpansionContextSnapshot(
        browserURL: "https://github.com/bharathvbcr/DevType/issues/42",
        appName: "Safari",
        appBundleID: "com.apple.Safari",
        windowTitle: "DevType — Issue #42",
        userFullName: "Ada Lovelace",
        userShortName: "ada"
    )

    /// Context-macro example rendered by the real engine against `sampleContextSnapshot`.
    fileprivate static func contextExample(_ token: String) -> String {
        let environment = MacroEnvironment(contextSnapshot: sampleContextSnapshot)
        return MacroRenderer.expand(
            content: token,
            clipboardText: "",
            environment: environment
        ).text
    }

    // MARK: Table

    private static func buildAll() -> [MacroDescriptor] {
        var result: [MacroDescriptor] = []
        result.append(contentsOf: dateTime())
        result.append(contentsOf: cursorInput())
        result.append(contentsOf: fillIns())
        result.append(contentsOf: textTransforms())
        result.append(contentsOf: dynamicValues())
        result.append(contentsOf: contextValues())
        result.append(contentsOf: keys())
        result.append(contentsOf: nested())
        return result
    }

    // MARK: Date & time

    private static func dateTime() -> [MacroDescriptor] {
        // The 16 named presets come straight from `DateFormatLibrary.presets`, so
        // adding a preset to the engine adds a palette row for free.
        var result: [MacroDescriptor] = DateFormatLibrary.presets.map { preset in
            MacroDescriptor(
                id: "date.preset.\(preset.id)",
                category: .dateTime,
                literalName: preset.title,
                detailKey: "macro.date.preset.detail",
                detailArgument: preset.title,
                template: "%date:\(preset.id)%",
                keywords: "date time \(preset.id) \(preset.title)",
                example: { PaletteMacroTable.teExample($0) }
            )
        }

        result.append(MacroDescriptor(
            id: "date.offset",
            category: .dateTime,
            nameKey: "macro.date.offset",
            detailKey: "macro.date.offset.detail",
            // `DateFormatLibrary.splitSpec` reads everything after the LAST colon
            // as the offset, so `iso:+1d` is preset `iso` shifted by one day.
            template: "%date:⟦iso⟧:⟦+1d⟧%",
            keywords: "date offset arithmetic tomorrow yesterday relative +1d -2w +1y -3M",
            example: { PaletteMacroTable.teExample($0) }
        ))
        result.append(MacroDescriptor(
            id: "date.teOffset",
            category: .dateTime,
            nameKey: "macro.date.teOffset",
            detailKey: "macro.date.teOffset.detail",
            // `%@<offset>%` — TextExpander writes the unit uppercase.
            template: "%@⟦+1D⟧%",
            keywords: "date offset textexpander tomorrow relative",
            example: { PaletteMacroTable.teExample($0) }
        ))
        result.append(MacroDescriptor(
            id: "date.pattern",
            category: .dateTime,
            nameKey: "macro.date.pattern",
            detailKey: "macro.date.pattern.detail",
            template: "%date:⟦yyyy-MM-dd⟧%",
            keywords: "date custom pattern dateformatter unicode",
            example: { PaletteMacroTable.teExample($0) }
        ))
        result.append(MacroDescriptor(
            id: "date.mustache",
            category: .dateTime,
            nameKey: "macro.date.mustache",
            detailKey: "macro.date.mustache.detail",
            template: "{{date}}",
            keywords: "date mustache",
            example: { PaletteMacroTable.mustacheExample($0) }
        ))
        result.append(MacroDescriptor(
            id: "date.mustacheFormat",
            category: .dateTime,
            nameKey: "macro.date.mustacheFormat",
            detailKey: "macro.date.mustacheFormat.detail",
            template: "{{date:⟦iso⟧}}",
            keywords: "date mustache preset iso us eu full",
            example: { PaletteMacroTable.mustacheExample($0) }
        ))
        result.append(MacroDescriptor(
            id: "date.mustacheOffset",
            category: .dateTime,
            nameKey: "macro.date.mustacheOffset",
            detailKey: "macro.date.mustacheOffset.detail",
            template: "{{date:⟦iso⟧:⟦+1d⟧}}",
            keywords: "date mustache offset arithmetic tomorrow",
            example: { PaletteMacroTable.mustacheExample($0) }
        ))
        result.append(MacroDescriptor(
            id: "time.mustache",
            category: .dateTime,
            nameKey: "macro.time.mustache",
            detailKey: "macro.time.mustache.detail",
            template: "{{time}}",
            keywords: "time clock mustache",
            example: { PaletteMacroTable.mustacheExample($0) }
        ))
        return result
    }

    // MARK: Cursor & input

    private static func cursorInput() -> [MacroDescriptor] {
        [
            MacroDescriptor(
                id: "cursor.te",
                category: .cursorInput,
                nameKey: "editor.macro.cursor",
                detailKey: "macro.cursor.detail",
                // No closing delimiter — `MacroParser` matches the bare prefix `%|`.
                template: "%|",
                keywords: "cursor caret position textexpander"
            ),
            MacroDescriptor(
                id: "cursor.mustache",
                category: .cursorInput,
                nameKey: "macro.cursor.mustache",
                detailKey: "macro.cursor.mustache.detail",
                template: "{{cursor}}",
                keywords: "cursor caret position mustache"
            ),
            MacroDescriptor(
                id: "clipboard.te",
                category: .cursorInput,
                nameKey: "editor.macro.clipboard",
                detailKey: "macro.clipboard.detail",
                // Also no closing delimiter (documented TextExpander quirk).
                template: "%clipboard",
                keywords: "clipboard paste pasteboard textexpander",
                example: { PaletteMacroTable.teExample($0) }
            ),
            MacroDescriptor(
                id: "clipboard.mustache",
                category: .cursorInput,
                nameKey: "macro.clipboard.mustache",
                detailKey: "macro.clipboard.mustache.detail",
                template: "{{clipboard}}",
                keywords: "clipboard paste pasteboard mustache"
            )
        ]
    }

    // MARK: Fill-ins

    private static func fillIns() -> [MacroDescriptor] {
        [
            MacroDescriptor(
                id: "fill.text",
                category: .fillIns,
                nameKey: "editor.macro.filltext",
                detailKey: "macro.filltext.detail",
                template: FillInBuilder.fillText(name: "⟦Field⟧", defaultValue: ""),
                keywords: "fill filltext input single line prompt",
                example: { PaletteMacroTable.teExample($0) }
            ),
            MacroDescriptor(
                id: "fill.textDefault",
                category: .fillIns,
                nameKey: "macro.filltextDefault",
                detailKey: "macro.filltextDefault.detail",
                template: FillInBuilder.fillText(name: "⟦Field⟧", defaultValue: "⟦Value⟧"),
                keywords: "fill filltext default prefilled input",
                example: { PaletteMacroTable.teExample($0) }
            ),
            MacroDescriptor(
                id: "fill.area",
                category: .fillIns,
                nameKey: "editor.macro.fillarea",
                detailKey: "macro.fillarea.detail",
                template: FillInBuilder.fillArea(name: "⟦Details⟧", defaultValue: ""),
                keywords: "fill fillarea multiline textarea input",
                example: { PaletteMacroTable.teExample($0) }
            ),
            MacroDescriptor(
                id: "fill.popup",
                category: .fillIns,
                nameKey: "editor.macro.fillpopup",
                detailKey: "macro.fillpopup.detail",
                // Everything between `name=` and `default=` is an option, per
                // `MacroParser.makeToken`.
                template: FillInBuilder.fillPopup(
                    name: "⟦Choice⟧",
                    options: ["⟦Option A⟧", "⟦Option B⟧"],
                    defaultValue: "⟦Option A⟧"
                ),
                keywords: "fill fillpopup menu choice options select",
                example: { PaletteMacroTable.teExample($0) }
            ),
            MacroDescriptor(
                id: "fill.date",
                category: .fillIns,
                nameKey: "editor.macro.filldate",
                detailKey: "macro.filldate.detail",
                template: FillInBuilder.fillDate(name: "⟦Date⟧", format: "iso", defaultValue: ""),
                keywords: "fill filldate date calendar picker due schedule",
                example: { PaletteMacroTable.teExample($0) }
            ),
            MacroDescriptor(
                id: "fill.part",
                category: .fillIns,
                nameKey: "editor.macro.fillpart",
                detailKey: "macro.fillpart.detail",
                // Paired token. The empty `⟦⟧` is a caret stop between the two
                // markers, so Tab lands the user where the body actually goes.
                template: fillPartToken(),
                keywords: "fill fillpart optional section toggle fillpartend"
            )
        ]
    }

    /// Palette placeholder content has no structural markers, so this cannot throw
    /// for the constant the catalogue passes. A throw means the constant drifted.
    private static func fillPartToken() -> String {
        do {
            return try FillInBuilder.fillPart(
                name: "⟦Section⟧",
                defaultFlag: "⟦yes⟧",
                content: "\n⟦⟧\n"
            )
        } catch {
            preconditionFailure("palette fill-part content has no structural markers")
        }
    }

    // MARK: Text transforms

    private static func textTransforms() -> [MacroDescriptor] {
        // Sample bodies are chosen so the rendered example actually demonstrates each transform.
        let defaultSample = "sample text"
        var result: [MacroDescriptor] = []
        let transforms: [(transform: TextCaseTransform, nameKey: String, sample: String, extraKeywords: String)] = [
            (.upper, "macro.case.upper", defaultSample, ""),
            (.lower, "macro.case.lower", defaultSample, ""),
            (.title, "macro.case.title", defaultSample, ""),
            (.sentence, "macro.case.sentence", defaultSample, ""),
            (.snake, "palette.tool.snake", defaultSample, ""),
            (.kebab, "palette.tool.kebab", defaultSample, ""),
            (.camel, "palette.tool.camel", defaultSample, ""),
            (.pascal, "palette.tool.pascal", defaultSample, ""),
            (.trim, "macro.case.trim", "  sample text  ", " whitespace strip"),
            (.percentEncoded, "macro.case.percentEncoded", defaultSample, " percent-encode urlencode url encode query"),
            (.jsonEncoded, "macro.case.jsonEncoded", "say \"hi\"", " json-encode json escape string")
        ]
        for entry in transforms {
            // TextExpander block form: `%case:upper%…%caseend%`.
            result.append(MacroDescriptor(
                id: "case.te.\(entry.transform.rawValue)",
                category: .textTransforms,
                nameKey: entry.nameKey,
                detailKey: "macro.case.detail",
                template: "%case:\(entry.transform.rawValue)%⟦\(entry.sample)⟧%caseend%",
                keywords: "case \(entry.transform.rawValue) transform textexpander caseend\(entry.extraKeywords)",
                example: { PaletteMacroTable.teExample($0) }
            ))
        }
        for entry in transforms {
            // Mustache inline form: `{{upper:…}}`.
            result.append(MacroDescriptor(
                id: "case.mustache.\(entry.transform.rawValue)",
                category: .textTransforms,
                nameKey: entry.nameKey,
                detailKey: "macro.mustacheCase.detail",
                template: "{{\(entry.transform.rawValue):⟦\(entry.sample)⟧}}",
                keywords: "case \(entry.transform.rawValue) transform mustache\(entry.extraKeywords)",
                example: { PaletteMacroTable.mustacheExample($0) }
            ))
        }
        return result
    }

    // MARK: Dynamic values

    private static func dynamicValues() -> [MacroDescriptor] {
        [
            MacroDescriptor(
                id: "uuid.te",
                category: .dynamic,
                nameKey: "macro.uuid",
                detailKey: "macro.uuid.detail",
                template: "%uuid%",
                keywords: "uuid guid identifier random id",
                example: { _ in MacroEnvironment.default.uuidValue(spec: "") }
            ),
            MacroDescriptor(
                id: "uuid.short",
                category: .dynamic,
                nameKey: "macro.uuidShort",
                detailKey: "macro.uuidShort.detail",
                template: "%uuid:⟦short⟧%",
                keywords: "uuid short lower compact identifier id",
                example: { _ in MacroEnvironment.default.uuidValue(spec: "short") }
            ),
            MacroDescriptor(
                id: "uuid.mustache",
                category: .dynamic,
                nameKey: "macro.uuid",
                detailKey: "macro.uuid.detail",
                template: "{{uuid}}",
                keywords: "uuid guid identifier mustache",
                example: { _ in MacroEnvironment.default.uuidValue(spec: "") }
            ),
            MacroDescriptor(
                id: "random.range",
                category: .dynamic,
                nameKey: "macro.randomRange",
                detailKey: "macro.randomRange.detail",
                template: "%random:⟦1-100⟧%",
                keywords: "random number range integer",
                example: { _ in MacroRandom.value(spec: "1-100") }
            ),
            MacroDescriptor(
                id: "random.hex",
                category: .dynamic,
                nameKey: "macro.randomHex",
                detailKey: "macro.randomHex.detail",
                template: "%random:hex:⟦8⟧%",
                keywords: "random hex alnum digits letters token string",
                example: { _ in MacroRandom.value(spec: "hex:8") }
            ),
            MacroDescriptor(
                id: "random.choice",
                category: .dynamic,
                nameKey: "macro.randomChoice",
                detailKey: "macro.randomChoice.detail",
                template: "%random:⟦alpha|beta|gamma⟧%",
                keywords: "random choice pick option list pipe",
                example: { _ in MacroRandom.value(spec: "alpha|beta|gamma") }
            ),
            MacroDescriptor(
                id: "random.mustache",
                category: .dynamic,
                nameKey: "macro.randomRange",
                detailKey: "macro.randomRange.detail",
                template: "{{random:⟦1-100⟧}}",
                keywords: "random number range mustache",
                example: { _ in MacroRandom.value(spec: "1-100") }
            ),
            MacroDescriptor(
                id: "counter.te",
                category: .dynamic,
                nameKey: "macro.counter",
                detailKey: "macro.counter.detail",
                template: "%counter:⟦invoice⟧%",
                keywords: "counter increment sequence number invoice",
                example: { _ in PaletteMacroTable.counterExample("invoice") }
            ),
            MacroDescriptor(
                id: "counter.step",
                category: .dynamic,
                nameKey: "macro.counterStep",
                detailKey: "macro.counterStep.detail",
                // `MacroCounterSpec.parse` reads a trailing `:+N` / `:-N` as the step.
                template: "%counter:⟦invoice⟧:⟦+5⟧%",
                keywords: "counter step increment sequence",
                example: { _ in PaletteMacroTable.counterExample("invoice") }
            ),
            MacroDescriptor(
                id: "counter.mustache",
                category: .dynamic,
                nameKey: "macro.counter",
                detailKey: "macro.counter.detail",
                template: "{{counter:⟦invoice⟧}}",
                keywords: "counter increment sequence mustache",
                example: { _ in PaletteMacroTable.counterExample("invoice") }
            ),
            MacroDescriptor(
                id: "calc.mustache",
                category: .dynamic,
                nameKey: "macro.calc",
                detailKey: "macro.calc.detail",
                template: "{{calc: ⟦12 * 4⟧}}",
                keywords: "calc calculate math arithmetic sum mustache",
                example: { PaletteMacroTable.mustacheExample($0) }
            )
        ]
    }

    // MARK: App, browser & user context

    private static func contextValues() -> [MacroDescriptor] {
        [
            MacroDescriptor(
                id: "context.url",
                category: .context,
                nameKey: "macro.context.url",
                detailKey: "macro.context.url.detail",
                template: "{{url}}",
                keywords: "url browser tab link page address mustache",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.urlHost",
                category: .context,
                nameKey: "macro.context.urlHost",
                detailKey: "macro.context.urlHost.detail",
                template: "{{url:host}}",
                keywords: "url host domain site browser mustache",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.urlPath",
                category: .context,
                nameKey: "macro.context.urlPath",
                detailKey: "macro.context.urlPath.detail",
                template: "{{url:path}}",
                keywords: "url path route browser mustache",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.app",
                category: .context,
                nameKey: "macro.context.app",
                detailKey: "macro.context.app.detail",
                template: "{{app}}",
                keywords: "app application frontmost active name mustache",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.appID",
                category: .context,
                nameKey: "macro.context.appID",
                detailKey: "macro.context.appID.detail",
                template: "{{app_id}}",
                keywords: "app_id bundle id identifier application mustache",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.window",
                category: .context,
                nameKey: "macro.context.window",
                detailKey: "macro.context.window.detail",
                template: "{{window}}",
                keywords: "window title active frontmost mustache",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.user",
                category: .context,
                nameKey: "macro.context.user",
                detailKey: "macro.context.user.detail",
                template: "{{user}}",
                keywords: "user full name macos account mustache",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.username",
                category: .context,
                nameKey: "macro.context.username",
                detailKey: "macro.context.username.detail",
                template: "{{username}}",
                keywords: "username short user login handle macos mustache",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.url.te",
                category: .context,
                nameKey: "macro.context.url",
                detailKey: "macro.context.url.detail",
                template: "%url%",
                keywords: "url browser tab link page address textexpander",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.app.te",
                category: .context,
                nameKey: "macro.context.app",
                detailKey: "macro.context.app.detail",
                template: "%app%",
                keywords: "app application frontmost active name textexpander",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.appID.te",
                category: .context,
                nameKey: "macro.context.appID",
                detailKey: "macro.context.appID.detail",
                template: "%app_id%",
                keywords: "app_id bundle id identifier application textexpander",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.window.te",
                category: .context,
                nameKey: "macro.context.window",
                detailKey: "macro.context.window.detail",
                template: "%window%",
                keywords: "window title active frontmost textexpander",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.user.te",
                category: .context,
                nameKey: "macro.context.user",
                detailKey: "macro.context.user.detail",
                template: "%user%",
                keywords: "user full name macos account textexpander",
                example: { PaletteMacroTable.contextExample($0) }
            ),
            MacroDescriptor(
                id: "context.username.te",
                category: .context,
                nameKey: "macro.context.username",
                detailKey: "macro.context.username.detail",
                template: "%username%",
                keywords: "username short user login handle macos textexpander",
                example: { PaletteMacroTable.contextExample($0) }
            )
        ]
    }

    // MARK: Inline keys

    private static func keys() -> [MacroDescriptor] {
        // Names accepted by `HIDKeyPoster.parseKeySpec(_:)`.
        [
            MacroDescriptor(
                id: "key.enter",
                category: .keys,
                nameKey: "editor.macro.keyEnter",
                detailKey: "macro.key.detail",
                template: "%key:enter%",
                keywords: "key enter return newline send"
            ),
            MacroDescriptor(
                id: "key.tab",
                category: .keys,
                nameKey: "editor.macro.keyTab",
                detailKey: "macro.key.detail",
                template: "%key:tab%",
                keywords: "key tab next field form"
            ),
            MacroDescriptor(
                id: "key.shiftTab",
                category: .keys,
                nameKey: "macro.keyShiftTab",
                detailKey: "macro.key.detail",
                template: "%key:shift-tab%",
                keywords: "key shift tab previous back field form"
            ),
            MacroDescriptor(
                id: "key.escape",
                category: .keys,
                nameKey: "macro.keyEscape",
                detailKey: "macro.key.detail",
                template: "%key:escape%",
                keywords: "key escape esc dismiss"
            ),
            MacroDescriptor(
                id: "key.space",
                category: .keys,
                nameKey: "macro.keySpace",
                detailKey: "macro.key.detail",
                template: "%key:space%",
                keywords: "key space bar"
            ),
            MacroDescriptor(
                id: "key.up",
                category: .keys,
                nameKey: "macro.keyUp",
                detailKey: "macro.key.detail",
                template: "%key:up%",
                keywords: "key up arrow cursor move"
            ),
            MacroDescriptor(
                id: "key.down",
                category: .keys,
                nameKey: "macro.keyDown",
                detailKey: "macro.key.detail",
                template: "%key:down%",
                keywords: "key down arrow cursor move"
            ),
            MacroDescriptor(
                id: "key.left",
                category: .keys,
                nameKey: "macro.keyLeft",
                detailKey: "macro.key.detail",
                template: "%key:left%",
                keywords: "key left arrow cursor move"
            ),
            MacroDescriptor(
                id: "key.right",
                category: .keys,
                nameKey: "macro.keyRight",
                detailKey: "macro.key.detail",
                template: "%key:right%",
                keywords: "key right arrow cursor move"
            ),
            MacroDescriptor(
                id: "key.backspace",
                category: .keys,
                nameKey: "macro.keyBackspace",
                detailKey: "macro.key.detail",
                template: "%key:backspace%",
                keywords: "key backspace delete erase"
            ),
            MacroDescriptor(
                id: "key.forwardDelete",
                category: .keys,
                nameKey: "macro.keyForwardDelete",
                detailKey: "macro.key.detail",
                template: "%key:forward-delete%",
                keywords: "key forward delete del erase"
            ),
            MacroDescriptor(
                id: "key.home",
                category: .keys,
                nameKey: "macro.keyHome",
                detailKey: "macro.key.detail",
                template: "%key:home%",
                keywords: "key home start line beginning"
            ),
            MacroDescriptor(
                id: "key.end",
                category: .keys,
                nameKey: "macro.keyEnd",
                detailKey: "macro.key.detail",
                template: "%key:end%",
                keywords: "key end finish line"
            ),
            MacroDescriptor(
                id: "key.pageUp",
                category: .keys,
                nameKey: "macro.keyPageUp",
                detailKey: "macro.key.detail",
                template: "%key:pageup%",
                keywords: "key page up scroll"
            ),
            MacroDescriptor(
                id: "key.pageDown",
                category: .keys,
                nameKey: "macro.keyPageDown",
                detailKey: "macro.key.detail",
                template: "%key:pagedown%",
                keywords: "key page down scroll"
            )
        ]
    }

    // MARK: Nested snippets

    private static func nested() -> [MacroDescriptor] {
        [
            MacroDescriptor(
                id: "snippet.te",
                category: .nested,
                nameKey: "editor.macro.nested",
                detailKey: "macro.nested.detail",
                template: "%snippet:⟦TRIGGER⟧%",
                keywords: "snippet nested include reference trigger",
                example: { PaletteMacroTable.teExample($0) }
            ),
            MacroDescriptor(
                id: "snippet.mustache",
                category: .nested,
                nameKey: "editor.macro.nested",
                detailKey: "macro.nested.detail",
                template: "{{snippet:⟦trigger⟧}}",
                keywords: "snippet nested include reference mustache"
            )
        ]
    }
}

extension CommandPaletteCatalog {
    /// Macro rows the snippet editor inserts. Command rows live on this same type,
    /// so the editor menu and the ⌘/ palette are not two catalogues that can drift.
    public static var macros: [MacroDescriptor] { PaletteMacroTable.all }

    public static func macros(in category: MacroCategory) -> [MacroDescriptor] {
        PaletteMacroTable.descriptors(in: category)
    }
}
