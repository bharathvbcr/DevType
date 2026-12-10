import Foundation

/// Imports Espanso matches into DevType snippet groups.
/// Static matches, `image_path` matches, `form:` layouts, and built-in `vars:`
/// (`date`, `clipboard`, `random`, `choice`, `echo`) are translated into native
/// DevType snippets and macros; `shell`/`script` vars, unknown variable extensions,
/// HTML payloads, and regex triggers are skipped.
public enum EspansoImporter {

    public struct ImportResult {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        /// Matches imported as image snippets (`image_path`).
        public var imageCount: Int
        public var skippedVars: Int
        public var skippedForm: Int
        public var skippedHtml: Int
        public var skippedMarkdown: Int
        public var skippedImage: Int
        public var skippedRegex: Int
        public var skippedEmptyTrigger: Int
        public var sourcePath: String
        /// §3.8: `markdown:` matches imported as their literal Markdown source.
        public var markdownAsPlainCount: Int = 0
        /// Enhancement plan 1.4: `propagate_case` matches whose `uppercase_style` is `capitalize`
        /// or `capitalize_words` — imported with the default (`uppercase`) shapes instead.
        public var uppercaseStyleNotAdaptedCount: Int = 0
        /// §3.8: matches scoped with `apps:` / `exclude_apps:` mapped onto
        /// `SnippetModel.includeApps` / `excludeApps`.
        public var appScopedCount: Int = 0
        /// Espanso matches whose `form:` or supported `vars:` were translated into
        /// native DevType macros.
        public var translatedDynamicCount: Int = 0
        /// Items refused at the size boundary (`SnippetImporter.SnippetImportLimits`).
        public var skippedOversized: Int = 0
        /// §hardening: `imports:` entries refused because they pointed outside the
        /// importing file's directory (absolute paths, `..` escapes) or lacked a
        /// `.yml`/`.yaml` extension. Untrusted configs must not read arbitrary files.
        public var skippedUnsafeImports: Int = 0
        /// §robustness: files reached via `imports:` whose YAML failed to parse. The
        /// batch continues with the remaining imports; a broken top-level entry file
        /// still fails the import outright.
        public var skippedParseFailed: Int = 0
        /// Validated in-memory payloads. Kept internal so callers can only
        /// receive persistent references after the canonical promotion step.
        internal var stagedAttachments: [SnippetImporter.StagedAttachment] = []

        public var totalSkipped: Int {
            skippedVars + skippedForm + skippedHtml + skippedMarkdown
                + skippedImage + skippedRegex + skippedEmptyTrigger
                + skippedOversized
                + skippedUnsafeImports + skippedParseFailed
        }
    }

    public enum ImportError: LocalizedError {
        case pathNotFound(String)
        case noMatchFiles(String)
        case parseFailed(String, String)

        public var errorDescription: String? {
            switch self {
            case .pathNotFound(let p): return "Path not found: \(p)"
            case .noMatchFiles(let p): return "No Espanso match files found in: \(p)"
            case .parseFailed(let p, let detail): return "Failed to parse \(p): \(detail)"
            }
        }
    }

    // MARK: - Detection

    public static func detectConfigRoots() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates: [URL] = [
            home.appendingPathComponent("Library/Application Support/espanso"),
            home.appendingPathComponent(".config/espanso"),
        ]
        return candidates.filter { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    // MARK: - Import entry

    /// Import from an espanso root, `match/` folder, package directory, or single `.yml`/`.yaml`.
    /// `imageStore` receives copied `image_path` payloads (injectable for tests).
    public static func importFrom(
        _ url: URL,
        imageStore: ImageAttachmentStore = .shared,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        let budget = SnippetImporter.ResourceBudget(limits: limits)
        var result = try importFrom(
            url,
            imageStore: imageStore,
            budget: budget,
            stageAttachments: true
        )
        let promoted = try SnippetImporter.materializeAttachments(
            in: result.groups,
            attachments: result.stagedAttachments,
            imageStore: imageStore
        )
        result.groups = promoted.groups
        result.stagedAttachments = []
        return result
    }

    internal static func importFrom(
        _ url: URL,
        imageStore: ImageAttachmentStore,
        budget: SnippetImporter.ResourceBudget,
        stageAttachments: Bool
    ) throws -> ImportResult {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw ImportError.pathNotFound(url.path)
        }

        var accumulator = Accumulator(
            sourcePath: url.path,
            budget: budget,
            imageStore: imageStore
        )

        if !isDir.boolValue {
            guard isYAMLFile(url) else {
                throw ImportError.noMatchFiles(url.path)
            }
            try processFile(url, groupName: makeGroupName(for: url, packageRoot: nil), forceInclude: true, imageStore: imageStore, into: &accumulator)
            return try finish(accumulator, stageAttachments: stageAttachments)
        }

        // Package directory (has package.yml / _manifest.yml, or looks like a package tree).
        if looksLikePackageDirectory(url) {
            try importPackageDirectory(url, imageStore: imageStore, into: &accumulator)
            return try finish(accumulator, stageAttachments: stageAttachments)
        }

        // Espanso root → import match/
        let matchDir = url.appendingPathComponent("match", isDirectory: true)
        if fm.fileExists(atPath: matchDir.path) {
            try importMatchDirectory(matchDir, imageStore: imageStore, into: &accumulator)
            return try finish(accumulator, stageAttachments: stageAttachments)
        }

        // Already a match/ folder (or any folder of YAML match sets).
        try importMatchDirectory(url, imageStore: imageStore, into: &accumulator)
        return try finish(accumulator, stageAttachments: stageAttachments)
    }

    private static func finish(
        _ accumulator: Accumulator,
        stageAttachments: Bool
    ) throws -> ImportResult {
        var result = accumulator.makeResult()
        guard !stageAttachments, !result.stagedAttachments.isEmpty else { return result }
        let promoted = try SnippetImporter.materializeAttachments(
            in: result.groups,
            attachments: result.stagedAttachments,
            imageStore: accumulator.imageStore
        )
        result.groups = promoted.groups
        result.stagedAttachments = []
        return result
    }

    // MARK: - Directory walks

    private static func importMatchDirectory(_ matchDir: URL, imageStore: ImageAttachmentStore, into accumulator: inout Accumulator) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: matchDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw ImportError.noMatchFiles(matchDir.path)
        }

        var seedFiles: [URL] = []
        for case let fileURL as URL in enumerator {
            try accumulator.budget.registerFile(fileURL)
            guard isYAMLFile(fileURL) else { continue }
            let name = fileURL.lastPathComponent
            // Underscore-prefixed files are not auto-loaded (reached only via imports:).
            if name.hasPrefix("_") { continue }
            // package.yml / _manifest.yml are metadata, not match sets.
            if name == "package.yml" || name == "package.yaml" { continue }
            seedFiles.append(fileURL.standardizedFileURL)
        }

        guard !seedFiles.isEmpty else {
            throw ImportError.noMatchFiles(matchDir.path)
        }

        for file in seedFiles.sorted(by: { $0.path < $1.path }) {
            let packageRoot = enclosingPackageRoot(of: file, under: matchDir)
            let name: String
            if let packageRoot {
                name = try packageTitle(from: packageRoot, accumulator: &accumulator)
                    ?? packageRoot.lastPathComponent
            } else {
                name = makeGroupName(for: file, packageRoot: nil)
            }
            try processFile(file, groupName: name, forceInclude: false, imageStore: imageStore, into: &accumulator)
        }

        if accumulator.groups.isEmpty && accumulator.snippetCount == 0 && accumulator.totalSkipped == 0 {
            throw ImportError.noMatchFiles(matchDir.path)
        }
    }

    private static func importPackageDirectory(_ packageDir: URL, imageStore: ImageAttachmentStore, into accumulator: inout Accumulator) throws {
        let title = try packageTitle(from: packageDir, accumulator: &accumulator)
            ?? packageDir.lastPathComponent
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: packageDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw ImportError.noMatchFiles(packageDir.path)
        }

        var seedFiles: [URL] = []
        for case let fileURL as URL in enumerator {
            try accumulator.budget.registerFile(fileURL)
            guard isYAMLFile(fileURL) else { continue }
            let name = fileURL.lastPathComponent
            if name.hasPrefix("_") { continue }
            if name == "package.yml" || name == "package.yaml" { continue }
            seedFiles.append(fileURL.standardizedFileURL)
        }

        // package.yml itself may contain matches.
        for candidate in ["package.yml", "package.yaml"] {
            let pkg = packageDir.appendingPathComponent(candidate)
            if fm.fileExists(atPath: pkg.path) {
                try accumulator.budget.registerFile(pkg)
                seedFiles.append(pkg.standardizedFileURL)
            }
        }

        seedFiles = Array(Set(seedFiles.map(\.path))).map { URL(fileURLWithPath: $0) }.sorted { $0.path < $1.path }
        guard !seedFiles.isEmpty else {
            throw ImportError.noMatchFiles(packageDir.path)
        }

        for file in seedFiles {
            try processFile(file, groupName: title, forceInclude: true, imageStore: imageStore, into: &accumulator)
        }
    }

    // MARK: - File processing

    private static func processFile(
        _ fileURL: URL,
        groupName: String,
        forceInclude: Bool,
        imageStore: ImageAttachmentStore,
        into accumulator: inout Accumulator
    ) throws {
        let standardized = fileURL.standardizedFileURL
        try accumulator.budget.registerFile(standardized)
        if accumulator.visited.contains(standardized.path) { return }
        accumulator.visited.insert(standardized.path)

        let name = standardized.lastPathComponent
        if !forceInclude, name.hasPrefix("_") { return }

        // Import files are untrusted input: skip absurdly large sources instead of
        // ballooning memory in the YAML parser. Counted so the user is told.
        guard let sourceData = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: standardized) else {
            accumulator.skippedOversized += 1
            return
        }
        try accumulator.budget.consumeBytes(sourceData.count, from: standardized)

        let root: [String: Any]
        do {
            root = try loadYAMLDictionary(data: sourceData)
        } catch {
            throw ImportError.parseFailed(standardized.path, error.localizedDescription)
        }

        // Resolve imports first (relative to this file's directory).
        if let imports = root["imports"] as? [Any] {
            let baseDir = standardized.deletingLastPathComponent()
            for entry in imports {
                guard let raw = entry as? String, !raw.isEmpty else { continue }
                // §hardening: import files are untrusted input. An `imports:` entry may
                // only name a YAML file inside this file's directory — absolute targets
                // and `..` escapes would let an untrusted package read any user-readable
                // file, so they are refused and counted instead of followed.
                guard isImportableYAMLName(raw),
                      let importedURL = containedURL(raw, relativeTo: baseDir) else {
                    accumulator.skippedUnsafeImports += 1
                    continue
                }
                // Imports may target underscore-prefixed private match sets.
                guard FileManager.default.fileExists(atPath: importedURL.path) else { continue }
                let importedGroup = makeGroupName(for: importedURL, packageRoot: nil)
                do {
                    try processFile(importedURL, groupName: importedGroup, forceInclude: true, imageStore: imageStore, into: &accumulator)
                } catch let limitError as SnippetImporter.ImportError {
                    throw limitError
                } catch {
                    // §robustness: one malformed imported file must not abort the whole
                    // batch — skip it, count it, keep processing siblings. The top-level
                    // entry file keeps its throwing contract (see `importFrom`).
                    accumulator.skippedParseFailed += 1
                }
            }
        }

        let matches = root["matches"] as? [Any] ?? []
        guard !matches.isEmpty else { return }

        let baseDir = standardized.deletingLastPathComponent()
        var snippets: [SnippetModel] = accumulator.pendingSnippets[groupName] ?? []
        for entry in matches {
            guard let match = entry as? [String: Any] else {
                try accumulator.budget.consumeSnippets()
                accumulator.skippedVars += 1
                continue
            }
            try appendSnippets(
                from: match,
                baseDir: baseDir,
                imageStore: imageStore,
                into: &snippets,
                counters: &accumulator
            )
        }
        accumulator.pendingSnippets[groupName] = snippets
    }

    private static func appendSnippets(
        from match: [String: Any],
        baseDir: URL,
        imageStore: ImageAttachmentStore,
        into snippets: inout [SnippetModel],
        counters: inout Accumulator
    ) throws {
        let declaredTriggerCount: Int
        if let rawTriggers = match["triggers"] as? [Any] {
            declaredTriggerCount = max(1, rawTriggers.count)
        } else {
            declaredTriggerCount = 1
        }
        try counters.budget.consumeSnippets(declaredTriggerCount)
        if match["regex"] != nil {
            counters.skippedRegex += 1
            return
        }
        if match["html"] != nil {
            // HTML is a rendered payload, not source text the user typed — importing the raw
            // markup would inject angle brackets into plain-text fields.
            counters.skippedHtml += 1
            return
        }
        if let rawImagePath = match["image_path"] as? String, !rawImagePath.isEmpty {
            try appendImageSnippets(
                from: match,
                rawImagePath: rawImagePath,
                baseDir: baseDir,
                imageStore: imageStore,
                into: &snippets,
                counters: &counters
            )
            return
        }

        // §3.8: `markdown:` is source text the user typed, so import it verbatim as plain text
        // (the same downgrade the TextExpander importer applies to rich text) instead of
        // dropping the match entirely.
        var importedMarkdown = false
        var translatedDynamic = false
        var payload: String
        if match["form"] != nil {
            guard let translatedForm = translateForm(from: match) else {
                counters.skippedForm += 1
                return
            }
            payload = translatedForm
            translatedDynamic = true
        } else if let replace = match["replace"] as? String {
            payload = replace
        } else if let markdown = match["markdown"] as? String {
            payload = markdown
            importedMarkdown = true
        } else {
            // No static or translatable payload (and not already counted above).
            counters.skippedVars += 1
            return
        }

        if let rawVars = match["vars"] {
            guard let vars = rawVars as? [Any] else {
                counters.skippedVars += 1
                return
            }
            if !vars.isEmpty {
                guard let translatedPayload = translateVars(vars, in: payload) else {
                    counters.skippedVars += 1
                    return
                }
                payload = translatedPayload
                translatedDynamic = true
            }
        }

        // §3.8: the old rule rejected the match on **any** `{{`, including literal braces the
        // user wanted. Only an actual Espanso variable reference — `{{identifier}}` naming
        // something DevType cannot resolve — is a reason to skip.
        if containsUnresolvableEspansoVariable(payload) {
            counters.skippedVars += 1
            return
        }

        let triggers = collectTriggers(from: match)
        if triggers.isEmpty {
            counters.skippedEmptyTrigger += 1
            return
        }

        let label = (match["label"] as? String) ?? ""
        // §3.8: `word` / `left_word` / `right_word` → requireWordBoundary.
        let word = boolValue(match["word"])
        let leftWord = boolValue(match["left_word"])
        let rightWord = boolValue(match["right_word"])
        let requireWordBoundary = word || leftWord || rightWord
        // §3.8 / enhancement plan 1.4: `propagate_case` implies case-insensitive matching and maps
        // onto `SnippetModel.propagateCase`, whose shapes are Espanso's under its default
        // `uppercase_style: uppercase`. The two other styles change how a one-letter or Capitalized
        // trigger shapes the output (`capitalize`, `capitalize_words`); DevType has no equivalent,
        // so those are counted and reported rather than adapted silently.
        let propagateCase = boolValue(match["propagate_case"])
        if propagateCase, let style = match["uppercase_style"] as? String,
           Self.unadaptedUppercaseStyles.contains(style) {
            counters.uppercaseStyleNotAdaptedCount += 1
        }
        // §3.8: `apps:` / `exclude_apps:` → SnippetModel.includeApps / excludeApps (§4.4).
        let includeApps = stringList(match["apps"])
        let excludeApps = stringList(match["exclude_apps"])
        if !includeApps.isEmpty || !excludeApps.isEmpty { counters.appScopedCount += 1 }
        // §3.8: `search_terms:` are exactly DevType tags.
        let tags = stringList(match["search_terms"])
        let replacement = payload.replacingOccurrences(of: "$|$", with: "{{cursor}}")

        var addedAny = false
        for trigger in triggers {
            let trimmed = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                counters.skippedEmptyTrigger += 1
                continue
            }
            if SnippetImporter.SnippetImportLimits.isOversized(
                trigger: trimmed, replacement: replacement
            ) {
                counters.skippedOversized += 1
                continue
            }
            let title = label.isEmpty ? trimmed : label
            snippets.append(SnippetModel(
                title: title,
                label: label,
                triggerKeyword: trimmed,
                replacementText: replacement,
                isCaseSensitive: false,
                propagateCase: propagateCase,
                requireWordBoundary: requireWordBoundary,
                isPlainText: true,
                enabled: true,
                tags: tags,
                includeApps: includeApps,
                excludeApps: excludeApps
            ))
            counters.snippetCount += 1
            addedAny = true
        }
        if addedAny && importedMarkdown {
            counters.markdownAsPlainCount += 1
        }
        if addedAny && translatedDynamic {
            counters.translatedDynamicCount += 1
        }
    }

    // MARK: - Form & variable translation

    /// Escapes `%` as `%%` so `MacroParser.scanBody` parses fill-in names, options, and defaults safely.
    private static func escapeMacroBody(_ raw: String) -> String {
        raw.replacingOccurrences(of: "%", with: "%%")
    }

    /// Translates an Espanso `form:` layout and optional `form_fields:` metadata into DevType
    /// `%filltext:`, `%fillarea:`, and `%fillpopup:` fill-in macros.
    static func translateForm(from match: [String: Any]) -> String? {
        guard let layout = match["form"] as? String, !layout.isEmpty else { return nil }
        guard let regex = espansoFormFieldRegex else { return layout }
        let formFields = match["form_fields"] as? [String: Any] ?? [:]

        let ns = layout as NSString
        let matches = regex.matches(in: layout, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return layout }

        var output = ""
        var cursor = 0
        for item in matches where item.numberOfRanges >= 2 {
            let fullRange = item.range(at: 0)
            if fullRange.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: fullRange.location - cursor))
            }
            let rawName = ns.substring(with: item.range(at: 1))
            let fieldName = rawName.trimmingCharacters(in: .whitespaces)
            guard !fieldName.isEmpty else { return nil }

            let fieldConfig = (formFields[fieldName] as? [String: Any])
                ?? (formFields[rawName] as? [String: Any])
            let defaultValue = scalarString(fieldConfig?["default"]) ?? ""
            let fieldType = (fieldConfig?["type"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? "text"
            let multiline = boolValue(fieldConfig?["multiline"])

            let escapedName = escapeMacroBody(fieldName)
            let escapedDefault = escapeMacroBody(defaultValue)

            if fieldType == "choice" || fieldType == "list" {
                let values = extractChoiceValues(fieldConfig?["values"])
                if !values.isEmpty {
                    var body = "name=\(escapedName)"
                    for option in values {
                        body += ":\(escapeMacroBody(option))"
                    }
                    if !escapedDefault.isEmpty {
                        body += ":default=\(escapedDefault)"
                    }
                    output += "%fillpopup:\(body)%"
                } else if multiline {
                    output += escapedDefault.isEmpty
                        ? "%fillarea:name=\(escapedName)%"
                        : "%fillarea:name=\(escapedName):default=\(escapedDefault)%"
                } else {
                    output += escapedDefault.isEmpty
                        ? "%filltext:name=\(escapedName)%"
                        : "%filltext:name=\(escapedName):default=\(escapedDefault)%"
                }
            } else if multiline {
                output += escapedDefault.isEmpty
                    ? "%fillarea:name=\(escapedName)%"
                    : "%fillarea:name=\(escapedName):default=\(escapedDefault)%"
            } else {
                output += escapedDefault.isEmpty
                    ? "%filltext:name=\(escapedName)%"
                    : "%filltext:name=\(escapedName):default=\(escapedDefault)%"
            }

            cursor = fullRange.location + fullRange.length
        }
        if cursor < ns.length {
            output += ns.substring(from: cursor)
        }
        return output
    }

    /// Translates supported Espanso `vars:` entries (`date`, `clipboard`, `random`, `choice`, `echo`)
    /// into native DevType macros and substitutes their `{{name}}` placeholders in `payload`.
    /// Returns `nil` if any variable is unsupported or code-executing (`shell`, `script`, `match`, etc.).
    static func translateVars(_ vars: [Any], in payload: String) -> String? {
        var replacements: [String: String] = [:]
        for entry in vars {
            guard let dict = entry as? [String: Any],
                  let rawName = dict["name"] as? String,
                  let rawType = dict["type"] as? String else {
                return nil
            }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            let type = rawType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty, !type.isEmpty else { return nil }
            let params = dict["params"] as? [String: Any] ?? [:]

            switch type {
            case "date":
                guard let dateMacro = translateDateVar(params: params) else { return nil }
                replacements[name] = dateMacro
            case "clipboard":
                replacements[name] = "{{clipboard}}"
            case "random":
                let choices = extractChoiceValues(params["choices"])
                guard !choices.isEmpty else { return nil }
                if choices.count == 1 {
                    replacements[name] = choices[0]
                } else {
                    guard choices.allSatisfy({ !$0.contains("|") && !$0.contains("}}") }) else {
                        return nil
                    }
                    replacements[name] = "{{random:\(choices.joined(separator: "|"))}}"
                }
            case "choice":
                let values = extractChoiceValues(params["values"])
                guard !values.isEmpty else { return nil }
                var body = "name=\(escapeMacroBody(name))"
                for value in values {
                    body += ":\(escapeMacroBody(value))"
                }
                replacements[name] = "%fillpopup:\(body)%"
            case "echo":
                guard let echoed = scalarString(params["echo"]) else { return nil }
                replacements[name] = echoed
            default:
                // Never execute or partially translate `shell`, `script`, `match`, or unknown extensions.
                return nil
            }
        }

        guard payload.contains("{{"), let regex = espansoSimpleVarRegex else {
            return payload
        }
        let ns = payload as NSString
        let matches = regex.matches(in: payload, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return payload }

        var output = ""
        var cursor = 0
        for item in matches where item.numberOfRanges >= 2 {
            let fullRange = item.range(at: 0)
            if fullRange.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: fullRange.location - cursor))
            }
            let varName = ns.substring(with: item.range(at: 1))
            if let replacement = replacements[varName] {
                output += replacement
            } else {
                output += ns.substring(with: fullRange)
            }
            cursor = fullRange.location + fullRange.length
        }
        if cursor < ns.length {
            output += ns.substring(from: cursor)
        }
        return output
    }

    private static func translateDateVar(params: [String: Any]) -> String? {
        var unicodeFormat: String?
        if let rawFormat = params["format"] {
            guard let formatString = rawFormat as? String else { return nil }
            if !formatString.isEmpty {
                guard let converted = convertStrftimeToDateFormat(formatString),
                      !converted.contains("}}") else {
                    return nil
                }
                unicodeFormat = converted
            }
        }

        var offsetSpec: String?
        if let rawOffset = params["offset"] {
            guard let seconds = intValue(rawOffset) else { return nil }
            if seconds != 0 {
                guard let formatted = formatDateOffset(seconds: seconds) else { return nil }
                offsetSpec = formatted
            }
        }

        switch (unicodeFormat, offsetSpec) {
        case (nil, nil):
            return "{{date}}"
        case (let fmt?, nil):
            return "{{date:\(fmt)}}"
        case (nil, let off?):
            return "{{date:\(off)}}"
        case (let fmt?, let off?):
            return "{{date:\(fmt):\(off)}}"
        }
    }

    /// Converts an Espanso `strftime` format string into a Unicode `DateFormatter` pattern.
    /// Returns `nil` when the string contains an unsupported `%` specifier.
    static func convertStrftimeToDateFormat(_ strftime: String) -> String? {
        var result = ""
        var pendingLetters = ""

        func flushLetters() {
            if !pendingLetters.isEmpty {
                result += "'\(pendingLetters)'"
                pendingLetters = ""
            }
        }

        var index = strftime.startIndex
        while index < strftime.endIndex {
            let ch = strftime[index]
            if ch != "%" {
                if ch == "'" {
                    flushLetters()
                    result += "''"
                } else if ch.isASCII && ch.isLetter {
                    pendingLetters.append(ch)
                } else {
                    flushLetters()
                    result.append(ch)
                }
                index = strftime.index(after: index)
                continue
            }

            flushLetters()
            index = strftime.index(after: index)
            guard index < strftime.endIndex else { return nil }

            var flag: Character?
            if strftime[index] == "-" || strftime[index] == "_" || strftime[index] == "0" {
                flag = strftime[index]
                index = strftime.index(after: index)
                guard index < strftime.endIndex else { return nil }
            }

            let spec = strftime[index]
            index = strftime.index(after: index)

            let unpadded = (flag == "-" || flag == "_")
            switch spec {
            case "Y": result += "yyyy"
            case "y": result += "yy"
            case "m": result += unpadded ? "M" : "MM"
            case "B": result += "MMMM"
            case "b", "h": result += "MMM"
            case "d": result += unpadded ? "d" : "dd"
            case "e": result += "d"
            case "A": result += "EEEE"
            case "a": result += "EEE"
            case "H": result += unpadded ? "H" : "HH"
            case "k": result += "H"
            case "I": result += unpadded ? "h" : "hh"
            case "l": result += "h"
            case "M": result += unpadded ? "m" : "mm"
            case "S": result += unpadded ? "s" : "ss"
            case "p", "P": result += "a"
            case "Z": result += "zzz"
            case "z": result += "Z"
            case "j": result += "DDD"
            case "F": result += "yyyy-MM-dd"
            case "T": result += "HH:mm:ss"
            case "R": result += "HH:mm"
            case "D": result += "MM/dd/yy"
            case "r": result += "hh:mm:ss a"
            case "%":
                guard flag == nil else { return nil }
                result += "%"
            default:
                return nil
            }
        }
        flushLetters()
        return result
    }

    /// Converts an Espanso numeric date offset (in seconds) into DevType `DateOffset` syntax.
    private static func formatDateOffset(seconds: Int) -> String? {
        guard seconds != 0 else { return "" }
        let sign = seconds < 0 ? "-" : "+"
        let magnitude = seconds.magnitude
        let days = magnitude / 86_400
        // `DateOffset.parse` accepts at most 6 digits per component.
        guard days <= 999_999 else { return nil }
        var remainder = magnitude % 86_400
        let hours = remainder / 3_600
        remainder %= 3_600
        let minutes = remainder / 60
        let secs = remainder % 60

        var parts = ""
        if days > 0 { parts += "\(sign)\(days)d" }
        if hours > 0 { parts += "\(sign)\(hours)h" }
        if minutes > 0 { parts += "\(sign)\(minutes)m" }
        if secs > 0 { parts += "\(sign)\(secs)s" }
        return parts
    }

    private static func extractChoiceValues(_ raw: Any?) -> [String] {
        if let str = raw as? String {
            return str.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let list = raw as? [Any] {
            var values: [String] = []
            for item in list {
                if let dict = item as? [String: Any] {
                    if let id = scalarString(dict["id"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !id.isEmpty {
                        values.append(id)
                    } else if let label = scalarString(dict["label"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !label.isEmpty {
                        values.append(label)
                    }
                } else if let text = scalarString(item)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty {
                    values.append(text)
                }
            }
            return values
        }
        return []
    }

    private static func scalarString(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let b = value as? Bool { return b ? "true" : "false" }
        if let i = value as? Int { return String(i) }
        if let d = value as? Double { return String(d) }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    private static func intValue(_ value: Any) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double {
            guard d.isFinite, d.rounded(.towardZero) == d,
                  d >= Double(Int.min), d < Double(Int.max) else { return nil }
            return Int(d)
        }
        if let n = value as? NSNumber {
            // Reject booleans masquerading as NSNumber.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let d = n.doubleValue
            guard d.isFinite, d.rounded(.towardZero) == d else { return nil }
            return n.intValue
        }
        if let s = value as? String {
            return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    /// §3.8: Espanso variable syntax is `{{name}}` / `{{name.field}}` / `{{form.field}}`.
    ///
    /// Literal text such as `{{ hello }}`, `{{1}}`, or a Handlebars snippet the user is
    /// deliberately expanding is **not** variable syntax and must survive the import. DevType's
    /// own mustache tags are also fine — they resolve at expansion time.
    static func containsUnresolvableEspansoVariable(_ text: String) -> Bool {
        guard text.contains("{{"), let regex = espansoVariableRegex else { return false }
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        for match in matches where match.numberOfRanges >= 2 {
            let identifier = ns.substring(with: match.range(at: 1)).lowercased()
            let root = identifier.components(separatedBy: ".").first ?? identifier
            if !devTypeResolvableTags.contains(root) { return true }
        }
        return false
    }

    /// Tags DevType's own template engine resolves (`DynamicTemplateEngine` / `MacroRenderer`).
    /// Espanso `uppercase_style` values with no DevType shape (its default `uppercase` maps exactly).
    private static let unadaptedUppercaseStyles: Set<String> = ["capitalize", "capitalize_words"]

    private static let devTypeResolvableTags: Set<String> = [
        "cursor", "clipboard", "date", "time", "calc", "snippet",
        "uuid", "random", "counter", "upper", "lower", "title", "sentence",
    ]

    /// `{{ident}}` / `{{ident.field}}` / `{{ident:arg}}` — no spaces, identifier-shaped.
    private static let espansoVariableRegex = try? NSRegularExpression(
        pattern: "\\{\\{([A-Za-z_][A-Za-z0-9_]*(?:\\.[A-Za-z0-9_]+)*)(?::[^{}]*)?\\}\\}",
        options: []
    )

    /// `{{ident}}` — simple variable reference replaced by `translateVars`.
    private static let espansoSimpleVarRegex = try? NSRegularExpression(
        pattern: "\\{\\{([A-Za-z_][A-Za-z0-9_]*)\\}\\}",
        options: []
    )

    /// `[[field]]` — Espanso form placeholder replaced by `translateForm`.
    private static let espansoFormFieldRegex = try? NSRegularExpression(
        pattern: "\\[\\[([^\\[\\]\\r\\n]+)\\]\\]",
        options: []
    )

    /// Accepts a YAML scalar or sequence and normalizes to a trimmed, non-empty string list.
    private static func stringList(_ value: Any?) -> [String] {
        if let single = value as? String {
            let trimmed = single.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }
        if let list = value as? [Any] {
            return list.compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        return []
    }

    /// Imports an `image_path` match as an image snippet: the image file is copied
    /// into the attachment store so the snippet survives the original config.
    private static func appendImageSnippets(
        from match: [String: Any],
        rawImagePath: String,
        baseDir: URL,
        imageStore: ImageAttachmentStore,
        into snippets: inout [SnippetModel],
        counters: inout Accumulator
    ) throws {
        // A match with no valid trigger can never produce a snippet. Validate
        // that first so image-only/no-trigger input performs zero image I/O.
        let triggers = collectTriggers(from: match)
        if triggers.isEmpty {
            counters.skippedEmptyTrigger += 1
            return
        }
        var validTriggers: [String] = []
        for trigger in triggers {
            let trimmed = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                counters.skippedEmptyTrigger += 1
                continue
            }
            guard !SnippetImporter.SnippetImportLimits.isOversized(
                trigger: trimmed,
                replacement: ""
            ) else {
                counters.skippedOversized += 1
                continue
            }
            validTriggers.append(trimmed)
        }
        guard !validTriggers.isEmpty else { return }

        // §hardening: same confinement as `imports:` — an untrusted config may only
        // pull images from inside its own tree. Absolute paths and `..` escapes used
        // to copy arbitrary user-readable files into the store (an exfiltration
        // primitive); they now count as skipped images like any other failure.
        guard let imageURL = containedURL(rawImagePath, relativeTo: baseDir) else {
            counters.skippedImage += 1
            return
        }

        let sourceKey = imageURL.standardizedFileURL.resolvingSymlinksInPath().path
        let staged: SnippetImporter.StagedAttachment
        if let cached = counters.stagedAttachmentBySource[sourceKey] {
            staged = cached
        } else {
            try counters.budget.registerFile(imageURL)
            let prepared: ImageAttachmentStore.PreparedImage
            do {
                prepared = try imageStore.prepareImage(from: imageURL)
            } catch {
                counters.skippedImage += 1
                return
            }
            try counters.budget.consumeBytes(prepared.data.count, from: imageURL)
            staged = SnippetImporter.StagedAttachment(
                token: "devtype-import-stage:\(UUID().uuidString)",
                image: prepared
            )
            counters.stagedAttachmentBySource[sourceKey] = staged
            counters.stagedAttachments.append(staged)
        }

        let label = (match["label"] as? String) ?? ""
        let word = boolValue(match["word"])
        let leftWord = boolValue(match["left_word"])
        let rightWord = boolValue(match["right_word"])
        let requireWordBoundary = word || leftWord || rightWord
        // §3.8: same metadata translation as the text path.
        let includeApps = stringList(match["apps"])
        let excludeApps = stringList(match["exclude_apps"])
        if !includeApps.isEmpty || !excludeApps.isEmpty { counters.appScopedCount += 1 }
        let tags = stringList(match["search_terms"])

        for trimmed in validTriggers {
            let title = label.isEmpty ? trimmed : label
            snippets.append(SnippetModel(
                title: title,
                label: label,
                triggerKeyword: trimmed,
                replacementText: "",
                isCaseSensitive: false,
                requireWordBoundary: requireWordBoundary,
                isPlainText: true,
                enabled: true,
                imagePath: staged.token,
                tags: tags,
                includeApps: includeApps,
                excludeApps: excludeApps
            ))
            counters.snippetCount += 1
        }
        counters.imageCount += 1
    }

    // MARK: - Helpers

    /// `imports:` targets must be YAML match files — anything else is refused
    /// outright rather than parsed opportunistically.
    private static func isImportableYAMLName(_ raw: String) -> Bool {
        let ext = (raw as NSString).pathExtension.lowercased()
        return ext == "yml" || ext == "yaml"
    }

    /// §hardening: resolves an untrusted relative reference (an `imports:` entry or
    /// an Espanso `image_path`) against `root` — the importing file's directory —
    /// and returns `nil` for anything that would read outside it.
    ///
    /// Refused: absolute targets (a leading `/`), and any target whose resolved
    /// standardized location does not sit strictly below `root` (which covers every
    /// surviving `..` after standardization). Symlinks are resolved on both sides
    /// first so a symlinked directory inside the config cannot smuggle a path out.
    /// Plain relative references — including subdirectories — resolve exactly as
    /// they always did.
    private static func containedURL(_ raw: String, relativeTo root: URL) -> URL? {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.hasPrefix("\\") else { return nil }

        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        let candidate = root.appendingPathComponent(raw).standardizedFileURL
        let candidatePath = candidate.resolvingSymlinksInPath().path

        // Component-wise prefix compare so `/root-evil` can never pass a `/root`
        // check, and the target must be *inside* the root, not the root itself.
        let rootParts = (rootPath as NSString).pathComponents
        let candidateParts = (candidatePath as NSString).pathComponents
        guard candidateParts.count > rootParts.count,
              Array(candidateParts.prefix(rootParts.count)) == rootParts else {
            return nil
        }
        return URL(fileURLWithPath: candidatePath)
    }

    private static func collectTriggers(from match: [String: Any]) -> [String] {
        if let triggers = match["triggers"] as? [Any] {
            return triggers.compactMap { $0 as? String }
        }
        if let trigger = match["trigger"] as? String {
            return [trigger]
        }
        return []
    }

    private static func boolValue(_ value: Any?) -> Bool {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String {
            return ["true", "yes", "1"].contains(s.lowercased())
        }
        return false
    }

    private static func isYAMLFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "yml" || ext == "yaml"
    }

    private static func looksLikePackageDirectory(_ url: URL) -> Bool {
        let fm = FileManager.default
        let manifest = url.appendingPathComponent("_manifest.yml")
        let packageYml = url.appendingPathComponent("package.yml")
        let packageYaml = url.appendingPathComponent("package.yaml")
        return fm.fileExists(atPath: manifest.path)
            || fm.fileExists(atPath: packageYml.path)
            || fm.fileExists(atPath: packageYaml.path)
    }

    private static func enclosingPackageRoot(of file: URL, under matchDir: URL) -> URL? {
        // match/packages/<name>/<ver>/...
        let packages = matchDir.appendingPathComponent("packages", isDirectory: true).standardizedFileURL
        let path = file.standardizedFileURL.path
        let packagesPath = packages.path
        guard path.hasPrefix(packagesPath + "/") else { return nil }

        var current = file.deletingLastPathComponent()
        while current.path.hasPrefix(packagesPath) && current.path != packagesPath {
            if looksLikePackageDirectory(current) { return current }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    /// Directory names that carry no meaning for a user-facing group label.
    private static let genericContainerDirectories: Set<String> = [
        "match", "matches", "espanso", "config", "packages", ".config", "yml", "yaml",
    ]

    /// §3.8: the fallback used to be the bare file basename, so `match/work/base.yml` and
    /// `match/home/base.yml` produced the same group name and merged — destructively, once
    /// `SnippetStore.importGroups` replaced the same-named group wholesale (§1.10). Qualify the
    /// name with the parent directory unless that directory is a generic container.
    private static func makeGroupName(for file: URL, packageRoot: URL?) -> String {
        if let packageRoot {
            return packageRoot.lastPathComponent
        }
        let base = file.deletingPathExtension().lastPathComponent
        let parent = file.deletingLastPathComponent().lastPathComponent
        guard !parent.isEmpty,
              parent != "/",
              parent != base,
              !genericContainerDirectories.contains(parent.lowercased())
        else {
            return base
        }
        return "\(parent)/\(base)"
    }

    private static func packageTitle(
        from packageRoot: URL,
        accumulator: inout Accumulator
    ) throws -> String? {
        let rootPath = packageRoot.standardizedFileURL.resolvingSymlinksInPath().path
        if accumulator.inspectedPackageRoots.contains(rootPath) {
            return accumulator.packageTitles[rootPath]
        }
        accumulator.inspectedPackageRoots.insert(rootPath)

        let manifest = packageRoot.appendingPathComponent("_manifest.yml")
        guard FileManager.default.fileExists(atPath: manifest.path) else {
            return nil
        }
        try accumulator.budget.registerFile(manifest)
        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: manifest) else {
            accumulator.skippedOversized += 1
            return nil
        }
        try accumulator.budget.consumeBytes(data.count, from: manifest)
        guard let dict = try? loadYAMLDictionary(data: data) else { return nil }
        if let title = dict["title"] as? String, !title.isEmpty {
            accumulator.packageTitles[rootPath] = title
            return title
        }
        if let name = dict["name"] as? String, !name.isEmpty {
            accumulator.packageTitles[rootPath] = name
            return name
        }
        return nil
    }

    /// Every YAML document an import reads comes through here, match files and package
    /// manifests alike. `BoundedYAML` owns why this is not `Yams.load`.
    private static func loadYAMLDictionary(data: Data) throws -> [String: Any] {
        try BoundedYAML.loadDictionary(data: data)
    }

    // MARK: - Accumulator

    private struct Accumulator {
        var sourcePath: String
        let budget: SnippetImporter.ResourceBudget
        let imageStore: ImageAttachmentStore
        var visited: Set<String> = []
        var pendingSnippets: [String: [SnippetModel]] = [:]
        var stagedAttachments: [SnippetImporter.StagedAttachment] = []
        var stagedAttachmentBySource: [String: SnippetImporter.StagedAttachment] = [:]
        var inspectedPackageRoots: Set<String> = []
        var packageTitles: [String: String] = [:]
        var snippetCount = 0
        var imageCount = 0
        var skippedVars = 0
        var skippedForm = 0
        var skippedHtml = 0
        var skippedMarkdown = 0
        var skippedImage = 0
        var skippedRegex = 0
        var skippedEmptyTrigger = 0
        // §3.8
        var markdownAsPlainCount = 0
        var uppercaseStyleNotAdaptedCount = 0
        var appScopedCount = 0
        var translatedDynamicCount = 0
        var skippedOversized = 0
        // §hardening
        var skippedUnsafeImports = 0
        var skippedParseFailed = 0

        var totalSkipped: Int {
            skippedVars + skippedForm + skippedHtml + skippedMarkdown
                + skippedImage + skippedRegex + skippedEmptyTrigger
                + skippedOversized
                + skippedUnsafeImports + skippedParseFailed
        }

        var groups: [SnippetGroup] {
            pendingSnippets.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                .compactMap { name -> SnippetGroup? in
                    guard let snippets = pendingSnippets[name], !snippets.isEmpty else { return nil }
                    return SnippetGroup(name: name, snippets: snippets)
                }
        }

        func makeResult() -> ImportResult {
            ImportResult(
                groups: groups,
                snippetCount: snippetCount,
                imageCount: imageCount,
                skippedVars: skippedVars,
                skippedForm: skippedForm,
                skippedHtml: skippedHtml,
                skippedMarkdown: skippedMarkdown,
                skippedImage: skippedImage,
                skippedRegex: skippedRegex,
                skippedEmptyTrigger: skippedEmptyTrigger,
                sourcePath: sourcePath,
                markdownAsPlainCount: markdownAsPlainCount,
                uppercaseStyleNotAdaptedCount: uppercaseStyleNotAdaptedCount,
                appScopedCount: appScopedCount,
                translatedDynamicCount: translatedDynamicCount,
                skippedOversized: skippedOversized,
                skippedUnsafeImports: skippedUnsafeImports,
                skippedParseFailed: skippedParseFailed,
                stagedAttachments: stagedAttachments
            )
        }
    }
}
