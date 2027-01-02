import Foundation

/// RFC 4180 CSV importer supporting DevType's 15-column export schema,
/// TextExpander 6+ CSV (headered or headerless 2–3 columns), and common generic headers.
public enum CSVImporter {

    public struct ImportResult: Equatable {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var sourcePath: String
        public var skippedEmptyTrigger: Int
        public var skippedOversized: Int
        public var clearedImagePaths: Int
        public var diagnostics: [SnippetImporter.ImportDiagnostic]
    }

    private enum Schema {
        case devType
        case generic(trigger: Int, replacement: Int, title: Int?, label: Int?, group: Int?)
        case headerlessTextExpander(hasLabel: Bool)
    }

    private struct DetectedTable {
        let delimiter: Character
        let rows: [[String]]
        let schema: Schema
    }

    private struct DelimiterScore: Comparable {
        let schemaTier: Int
        let allRowsConsistent: Int
        let consistentRowCount: Int
        let totalRowCount: Int
        let nonEmptyTriggerCount: Int
        let cleanTriggerCount: Int
        let cleanSecondCellCount: Int
        let columnCount: Int
        let extensionPreference: Int

        static func < (lhs: DelimiterScore, rhs: DelimiterScore) -> Bool {
            if lhs.schemaTier != rhs.schemaTier { return lhs.schemaTier < rhs.schemaTier }
            if lhs.allRowsConsistent != rhs.allRowsConsistent {
                return lhs.allRowsConsistent < rhs.allRowsConsistent
            }
            let lhsRatio = lhs.consistentRowCount * rhs.totalRowCount
            let rhsRatio = rhs.consistentRowCount * lhs.totalRowCount
            if lhsRatio != rhsRatio { return lhsRatio < rhsRatio }
            if lhs.nonEmptyTriggerCount != rhs.nonEmptyTriggerCount {
                return lhs.nonEmptyTriggerCount < rhs.nonEmptyTriggerCount
            }
            if lhs.cleanTriggerCount != rhs.cleanTriggerCount {
                return lhs.cleanTriggerCount < rhs.cleanTriggerCount
            }
            if lhs.cleanSecondCellCount != rhs.cleanSecondCellCount {
                return lhs.cleanSecondCellCount < rhs.cleanSecondCellCount
            }
            if lhs.columnCount != rhs.columnCount { return lhs.columnCount < rhs.columnCount }
            return lhs.extensionPreference < rhs.extensionPreference
        }
    }

    private struct MacroTranslation {
        let originalText: String
        let text: String
        let adapted: DynamicPlaceholderAdapter.Result
        let dateTranslation: TextExpanderDateTokenTranslator.TranslationResult
    }

    private static let candidateDelimiters: [Character] = ["\t", ",", ";"]
    private static let formulaLeadingCharacters: Set<Character> = ["=", "+", "-", "@", "\t", "\r"]

    private static let triggerHeaders: Set<String> = [
        "trigger", "keyword", "abbreviation", "abbrev", "shortcut"
    ]
    private static let replacementHeaders: Set<String> = [
        "replacement", "text", "snippet", "content", "expansion", "plain text", "plaintext", "body"
    ]
    private static let titleHeaders: Set<String> = ["title", "name"]
    private static let labelHeaders: Set<String> = ["label"]
    private static let groupHeaders: Set<String> = ["group", "folder", "category", "collection"]

    public static func importFile(
        _ url: URL,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        try importFile(url, budget: SnippetImporter.ResourceBudget(limits: limits))
    }

    static func importFile(
        _ url: URL,
        budget: SnippetImporter.ResourceBudget
    ) throws -> ImportResult {
        try budget.registerFile(url)
        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
        }
        try budget.consumeBytes(data.count, from: url)

        guard var text = String(data: data, encoding: .utf8) else {
            throw SnippetImporter.ImportError.malformedSource(url.path)
        }
        // Strip UTF-8 BOM when present.
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }

        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ImportResult(
                groups: [],
                snippetCount: 0,
                sourcePath: url.path,
                skippedEmptyTrigger: 0,
                skippedOversized: 0,
                clearedImagePaths: 0,
                diagnostics: []
            )
        }

        guard let detected = detectTable(in: text, pathExtension: url.pathExtension.lowercased()) else {
            throw SnippetImporter.ImportError.malformedSource(url.path)
        }
        let nonEmptyRows = detected.rows
        let schema = detected.schema

        let stem = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackGroupName = stem.isEmpty ? SnippetDocument.defaultGroupName : stem
        let isoFormatter = ISO8601DateFormatter()

        var groupOrder: [String] = []
        var snippetsByGroup: [String: [SnippetModel]] = [:]
        var skippedEmptyTrigger = 0
        var skippedOversized = 0
        var clearedImagePaths = 0
        var diagnostics: [SnippetImporter.ImportDiagnostic] = []
        var totalSnippets = 0

        let dataRows: ArraySlice<[String]>
        switch schema {
        case .devType, .generic:
            dataRows = nonEmptyRows.dropFirst()
        case .headerlessTextExpander:
            dataRows = nonEmptyRows[...]
        }

        for row in dataRows {
            switch schema {
            case .devType:
                let groupNameRaw = unescapeDevTypeField(cell(row, at: 0))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let groupName = groupNameRaw.isEmpty ? SnippetDocument.defaultGroupName : groupNameRaw
                let trigger = unescapeDevTypeField(cell(row, at: 1))
                let trimmedTrigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = unescapeDevTypeField(cell(row, at: 2))
                let label = unescapeDevTypeField(cell(row, at: 3))
                let replacement = unescapeDevTypeField(cell(row, at: 4))
                let diagnosticTitle = !label.isEmpty ? label : title
                let caseSensitive = parseBool(unescapeDevTypeField(cell(row, at: 5)), defaultValue: false)
                let wordBoundary = parseBool(unescapeDevTypeField(cell(row, at: 6)), defaultValue: true)
                let plainText = parseBool(unescapeDevTypeField(cell(row, at: 7)), defaultValue: true)
                let enabled = parseBool(unescapeDevTypeField(cell(row, at: 8)), defaultValue: true)
                let imagePath = unescapeDevTypeField(cell(row, at: 9))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let isSearchOnly = trimmedTrigger.isEmpty
                if isSearchOnly && replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && imagePath.isEmpty {
                    skippedEmptyTrigger += 1
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: diagnosticTitle,
                        groupName: groupName,
                        severity: .skipped,
                        reason: .missingTrigger
                    ))
                    continue
                }
                let effectiveTrigger = isSearchOnly ? "" : trigger
                let tags = parseSemicolonList(unescapeDevTypeField(cell(row, at: 10)))
                let includeApps = parseSemicolonList(unescapeDevTypeField(cell(row, at: 11)))
                let excludeApps = parseSemicolonList(unescapeDevTypeField(cell(row, at: 12)))
                let createdAt = isoFormatter.date(from: unescapeDevTypeField(cell(row, at: 13))) ?? Date()
                let updatedAt = isoFormatter.date(from: unescapeDevTypeField(cell(row, at: 14))) ?? createdAt

                if SnippetImporter.SnippetImportLimits.isOversized(trigger: effectiveTrigger, replacement: replacement) {
                    skippedOversized += 1
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: effectiveTrigger,
                        title: diagnosticTitle.isEmpty ? effectiveTrigger : diagnosticTitle,
                        groupName: groupName,
                        severity: .skipped,
                        reason: .oversizedItem
                    ))
                    continue
                }
                if !imagePath.isEmpty {
                    clearedImagePaths += 1
                    let isImageOnly = replacement.isEmpty
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: effectiveTrigger,
                        title: diagnosticTitle.isEmpty ? effectiveTrigger : diagnosticTitle,
                        groupName: groupName,
                        severity: isImageOnly ? .skipped : .downgraded,
                        reason: .externalImageCleared
                    ))
                    if isImageOnly {
                        continue
                    }
                }

                try budget.consumeSnippets(1)
                let snippet = SnippetModel(
                    title: title.isEmpty && isSearchOnly ? RaycastJSONImporter.derivedTitle(from: replacement) : title,
                    label: label,
                    triggerKeyword: effectiveTrigger,
                    replacementText: replacement,
                    isCaseSensitive: caseSensitive,
                    requireWordBoundary: wordBoundary,
                    isPlainText: plainText,
                    enabled: enabled,
                    imagePath: "",
                    createdAt: createdAt,
                    updatedAt: updatedAt,
                    tags: tags,
                    includeApps: includeApps,
                    excludeApps: excludeApps,
                    invocationMode: isSearchOnly ? .searchOnly : .typedAndSearch
                )
                if snippetsByGroup[groupName] == nil {
                    groupOrder.append(groupName)
                }
                snippetsByGroup[groupName, default: []].append(snippet)
                totalSnippets += 1

            case .generic(let triggerIdx, let replacementIdx, let titleIdx, let labelIdx, let groupIdx):
                let trigger = cell(row, at: triggerIdx).trimmingCharacters(in: .whitespacesAndNewlines)
                let title = titleIdx.map { cell(row, at: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                let label = labelIdx.map { cell(row, at: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                let rawGroup = groupIdx.map { cell(row, at: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                let groupName = rawGroup.isEmpty ? fallbackGroupName : rawGroup
                let diagnosticTitle = title.isEmpty ? label : title
                let rawReplacement = cell(row, at: replacementIdx)
                let isSearchOnly = trigger.isEmpty
                if isSearchOnly && rawReplacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    skippedEmptyTrigger += 1
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: diagnosticTitle,
                        groupName: groupName,
                        severity: .skipped,
                        reason: .missingTrigger
                    ))
                    continue
                }
                let translation = translateCompetitorMacros(in: rawReplacement)
                let replacement = translation.text
                let resolvedTitle = title.isEmpty
                    ? (label.isEmpty ? (trigger.isEmpty ? RaycastJSONImporter.derivedTitle(from: replacement) : trigger) : label)
                    : title
                if SnippetImporter.SnippetImportLimits.isOversized(trigger: trigger, replacement: replacement) {
                    skippedOversized += 1
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: trigger,
                        title: resolvedTitle,
                        groupName: groupName,
                        severity: .skipped,
                        reason: .oversizedItem
                    ))
                    continue
                }
                try budget.consumeSnippets(1)

                let snippet = SnippetModel(
                    title: resolvedTitle,
                    label: label,
                    triggerKeyword: trigger,
                    replacementText: replacement,
                    invocationMode: isSearchOnly ? .searchOnly : .typedAndSearch
                )
                appendPlaceholderDiagnostics(
                    from: translation,
                    for: snippet,
                    groupName: groupName,
                    into: &diagnostics
                )
                if snippetsByGroup[groupName] == nil {
                    groupOrder.append(groupName)
                }
                snippetsByGroup[groupName, default: []].append(snippet)
                totalSnippets += 1

            case .headerlessTextExpander(let hasLabel):
                let trigger = cell(row, at: 0).trimmingCharacters(in: .whitespacesAndNewlines)
                let rawReplacement = cell(row, at: 1)
                let label = hasLabel ? cell(row, at: 2).trimmingCharacters(in: .whitespacesAndNewlines) : ""
                let isSearchOnly = trigger.isEmpty
                if isSearchOnly && rawReplacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    skippedEmptyTrigger += 1
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: label,
                        groupName: fallbackGroupName,
                        severity: .skipped,
                        reason: .missingTrigger
                    ))
                    continue
                }
                let translation = translateCompetitorMacros(in: rawReplacement)
                let replacement = translation.text
                let resolvedTitle = label.isEmpty
                    ? (trigger.isEmpty ? RaycastJSONImporter.derivedTitle(from: replacement) : trigger)
                    : label
                if SnippetImporter.SnippetImportLimits.isOversized(trigger: trigger, replacement: replacement) {
                    skippedOversized += 1
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: trigger,
                        title: resolvedTitle,
                        groupName: fallbackGroupName,
                        severity: .skipped,
                        reason: .oversizedItem
                    ))
                    continue
                }
                try budget.consumeSnippets(1)

                let snippet = SnippetModel(
                    title: resolvedTitle,
                    label: label,
                    triggerKeyword: trigger,
                    replacementText: replacement,
                    invocationMode: isSearchOnly ? .searchOnly : .typedAndSearch
                )
                appendPlaceholderDiagnostics(
                    from: translation,
                    for: snippet,
                    groupName: fallbackGroupName,
                    into: &diagnostics
                )
                if snippetsByGroup[fallbackGroupName] == nil {
                    groupOrder.append(fallbackGroupName)
                }
                snippetsByGroup[fallbackGroupName, default: []].append(snippet)
                totalSnippets += 1
            }
        }

        let groups = groupOrder.compactMap { name -> SnippetGroup? in
            guard let snippets = snippetsByGroup[name], !snippets.isEmpty else { return nil }
            return SnippetGroup(name: name, snippets: snippets)
        }

        return ImportResult(
            groups: groups,
            snippetCount: totalSnippets,
            sourcePath: url.path,
            skippedEmptyTrigger: skippedEmptyTrigger,
            skippedOversized: skippedOversized,
            clearedImagePaths: clearedImagePaths,
            diagnostics: diagnostics
        )
    }

    // MARK: - Delimiter & Schema Detection

    /// Returns `true` when `.txt` content parses as a valid tabular snippet export
    /// (explicit recognized header for any supported delimiter, or consistent tab-delimited
    /// 2–3 column rows) while rejecting plain prose text files.
    static func canImportTabularText(_ text: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let detected = detectTable(in: text, pathExtension: "txt"),
              let firstRow = detected.rows.first else {
            return false
        }

        switch detected.schema {
        case .devType, .generic:
            return firstRow.count >= 2
        case .headerlessTextExpander:
            guard detected.delimiter == "\t" else { return false }
            let expectedColumns = firstRow.count
            guard detected.rows.allSatisfy({ $0.count == expectedColumns }) else {
                return false
            }
            return detected.rows.contains { row in
                !cell(row, at: 0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !cell(row, at: 1).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }

    private static func detectTable(in text: String, pathExtension: String) -> DetectedTable? {
        var best: (table: DetectedTable, score: DelimiterScore)?

        for delimiter in candidateDelimiters {
            guard let parsedRows = try? parseRFC4180(text, delimiter: delimiter) else {
                continue
            }
            let nonEmptyRows = parsedRows.filter { row in
                row.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }
            guard let firstRow = nonEmptyRows.first,
                  let schema = detectSchema(firstRow: firstRow) else {
                continue
            }

            let score = scoreCandidate(
                delimiter: delimiter,
                rows: nonEmptyRows,
                schema: schema,
                pathExtension: pathExtension
            )
            let table = DetectedTable(delimiter: delimiter, rows: nonEmptyRows, schema: schema)
            if let currentBest = best {
                if score > currentBest.score {
                    best = (table, score)
                }
            } else {
                best = (table, score)
            }
        }

        return best?.table
    }

    private static func scoreCandidate(
        delimiter: Character,
        rows: [[String]],
        schema: Schema,
        pathExtension: String
    ) -> DelimiterScore {
        let expectedColumns = rows.first?.count ?? 0
        let consistentRowCount = rows.reduce(into: 0) { count, row in
            if row.count == expectedColumns { count += 1 }
        }
        let allRowsConsistent = consistentRowCount == rows.count ? 1 : 0

        let schemaTier: Int
        switch schema {
        case .devType:
            schemaTier = 3
        case .generic:
            schemaTier = 2
        case .headerlessTextExpander:
            schemaTier = 1
        }

        let nonEmptyTriggerCount: Int
        let cleanTriggerCount: Int
        let cleanSecondCellCount: Int
        if case .headerlessTextExpander = schema {
            var nonEmptyTriggers = 0
            var cleanTriggers = 0
            var cleanSecondCells = 0
            for row in rows {
                let rawTrigger = cell(row, at: 0)
                let trimmedTrigger = rawTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedTrigger.isEmpty {
                    nonEmptyTriggers += 1
                    if trimmedTrigger.rangeOfCharacter(from: .whitespacesAndNewlines) == nil {
                        cleanTriggers += 1
                    }
                }
                if row.count >= 2 && !row[1].hasPrefix(" ") {
                    cleanSecondCells += 1
                }
            }
            nonEmptyTriggerCount = nonEmptyTriggers
            cleanTriggerCount = cleanTriggers
            cleanSecondCellCount = cleanSecondCells
        } else {
            nonEmptyTriggerCount = 0
            cleanTriggerCount = 0
            cleanSecondCellCount = 0
        }

        let extensionPreference: Int
        if pathExtension == "tsv" || pathExtension == "txt" {
            switch delimiter {
            case "\t": extensionPreference = 3
            case ",": extensionPreference = 2
            default: extensionPreference = 1
            }
        } else {
            switch delimiter {
            case ",": extensionPreference = 3
            case ";": extensionPreference = 2
            default: extensionPreference = 1
            }
        }

        return DelimiterScore(
            schemaTier: schemaTier,
            allRowsConsistent: allRowsConsistent,
            consistentRowCount: consistentRowCount,
            totalRowCount: max(1, rows.count),
            nonEmptyTriggerCount: nonEmptyTriggerCount,
            cleanTriggerCount: cleanTriggerCount,
            cleanSecondCellCount: cleanSecondCellCount,
            columnCount: expectedColumns,
            extensionPreference: extensionPreference
        )
    }

    // MARK: - Competitor Macro Translation

    private static func translateCompetitorMacros(in rawReplacement: String) -> MacroTranslation {
        let adapted = DynamicPlaceholderAdapter.adapt(rawReplacement, dialect: .typinator)
        let dateTranslation = TextExpanderDateTokenTranslator.translate(adapted.text)
        return MacroTranslation(
            originalText: rawReplacement,
            text: dateTranslation.text,
            adapted: adapted,
            dateTranslation: dateTranslation
        )
    }

    private static func appendPlaceholderDiagnostics(
        from translation: MacroTranslation,
        for snippet: SnippetModel,
        groupName: String,
        into diagnostics: inout [SnippetImporter.ImportDiagnostic]
    ) {
        if translation.adapted.hasExecutableScript {
            diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: snippet.triggerKeyword,
                title: snippet.title,
                groupName: groupName,
                severity: .needsReview,
                reason: .executableRequiresApproval,
                snippetID: snippet.id
            ))
        }

        var seenUnsupportedTokens: Set<String> = []
        for node in translation.adapted.unsupportedNodes
            where seenUnsupportedTokens.insert(node.rawToken).inserted {
            diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: snippet.triggerKeyword,
                title: snippet.title,
                groupName: groupName,
                severity: .downgraded,
                reason: .unsupportedPlaceholder,
                snippetID: snippet.id,
                sourceToken: node.rawToken,
                beforePreview: translation.originalText,
                afterPreview: translation.text
            ))
        }
        for token in translation.dateTranslation.unsupportedTokens
            where seenUnsupportedTokens.insert(token).inserted {
            diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: snippet.triggerKeyword,
                title: snippet.title,
                groupName: groupName,
                severity: .downgraded,
                reason: .unsupportedPlaceholder,
                snippetID: snippet.id,
                sourceToken: token,
                beforePreview: translation.originalText,
                afterPreview: translation.text
            ))
        }

        var seenApproximateTokens: Set<String> = []
        for node in translation.adapted.approximateNodes
            where seenApproximateTokens.insert(node.rawToken).inserted {
            diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: snippet.triggerKeyword,
                title: snippet.title,
                groupName: groupName,
                severity: .downgraded,
                reason: .placeholderApproximate,
                snippetID: snippet.id,
                sourceToken: node.rawToken,
                beforePreview: translation.originalText,
                afterPreview: translation.text
            ))
        }

        let didTranslateExact = translation.adapted.nodes.contains { $0.confidence == .exact }
            || translation.dateTranslation.didTranslate
        if didTranslateExact {
            diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: snippet.triggerKeyword,
                title: snippet.title,
                groupName: groupName,
                severity: .translated,
                reason: .placeholderTranslated,
                snippetID: snippet.id,
                beforePreview: translation.originalText,
                afterPreview: translation.text
            ))
        }
    }

    // MARK: - Schema detection

    private static func detectSchema(firstRow: [String]) -> Schema? {
        let normalized = firstRow.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let devTypeHeader = SnippetExporter.csvColumns.map { $0.lowercased() }
        if normalized == devTypeHeader {
            return .devType
        }

        let triggerIdx = normalized.firstIndex { triggerHeaders.contains($0) }
        let replacementIdx = normalized.firstIndex { replacementHeaders.contains($0) }
        if let triggerIdx, let replacementIdx, triggerIdx != replacementIdx {
            let titleIdx = normalized.firstIndex { titleHeaders.contains($0) }
            let labelIdx = normalized.firstIndex { labelHeaders.contains($0) }
            let groupIdx = normalized.firstIndex { groupHeaders.contains($0) }
            return .generic(
                trigger: triggerIdx,
                replacement: replacementIdx,
                title: titleIdx,
                label: labelIdx,
                group: groupIdx
            )
        }

        if firstRow.count == 2 || firstRow.count == 3 {
            return .headerlessTextExpander(hasLabel: firstRow.count == 3)
        }

        return nil
    }

    // MARK: - Field helpers

    private static func cell(_ row: [String], at index: Int) -> String {
        index < row.count ? row[index] : ""
    }

    /// Reverses `SnippetExporter.csvField`'s formula-injection leading apostrophe.
    static func unescapeDevTypeField(_ value: String) -> String {
        guard value.first == "'", let second = value.dropFirst().first,
              formulaLeadingCharacters.contains(second) else {
            return value
        }
        return String(value.dropFirst())
    }

    private static func parseBool(_ raw: String, defaultValue: Bool) -> Bool {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return defaultValue
        }
    }

    private static func parseSemicolonList(_ raw: String) -> [String] {
        raw.split(separator: ";", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: - RFC 4180 Parser

    private enum ParseError: Error {
        case unclosedQuote
        case unexpectedCharacterAfterQuote
    }

    /// Swift folds CR LF into one `Character` ("\r\n"), which equals neither "\r" nor "\n".
    /// Without this, every CRLF file -- RFC 4180's own line ending and what
    /// `SnippetExporter.csv` writes -- parses as a single row.
    private static func isLineBreak(_ ch: Character) -> Bool {
        ch == "\r\n" || ch == "\n" || ch == "\r"
    }

    /// Parses RFC 4180 CSV/TSV text supporting quoted fields, doubled quotes (`""`),
    /// multiline quoted values, and CRLF / LF / CR line endings.
    static func parseRFC4180(_ input: String, delimiter: Character = ",") throws -> [[String]] {
        var rows: [[String]] = []
        var currentRow: [String] = []
        var currentField = ""
        var inQuotes = false
        var atFieldStart = true
        var index = input.startIndex

        while index < input.endIndex {
            let ch = input[index]

            if inQuotes {
                if ch == "\"" {
                    let next = input.index(after: index)
                    if next < input.endIndex && input[next] == "\"" {
                        currentField.append("\"")
                        index = input.index(after: next)
                        continue
                    }
                    inQuotes = false
                    index = next
                    // After closing quote, only delimiter, newline, or EOF is valid in RFC 4180.
                    if index < input.endIndex {
                        let trailing = input[index]
                        if trailing != delimiter && !isLineBreak(trailing) {
                            throw ParseError.unexpectedCharacterAfterQuote
                        }
                    }
                    continue
                }
                currentField.append(ch)
                index = input.index(after: index)
                continue
            }

            if atFieldStart && ch == "\"" {
                inQuotes = true
                atFieldStart = false
                index = input.index(after: index)
                continue
            }

            if ch == delimiter {
                currentRow.append(currentField)
                currentField = ""
                atFieldStart = true
                index = input.index(after: index)
                continue
            }

            if isLineBreak(ch) {
                currentRow.append(currentField)
                currentField = ""
                rows.append(currentRow)
                currentRow = []
                atFieldStart = true
                let next = input.index(after: index)
                if ch == "\r" && next < input.endIndex && input[next] == "\n" {
                    index = input.index(after: next)
                } else {
                    index = next
                }
                continue
            }

            currentField.append(ch)
            atFieldStart = false
            index = input.index(after: index)
        }

        if inQuotes {
            throw ParseError.unclosedQuote
        }

        if !atFieldStart || !currentRow.isEmpty {
            currentRow.append(currentField)
            rows.append(currentRow)
        }

        return rows
    }
}
