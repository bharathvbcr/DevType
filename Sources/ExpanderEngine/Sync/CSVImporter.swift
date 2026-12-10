import Foundation

/// RFC 4180 CSV importer supporting DevType CSV round-trips, TextExpander 6+ CSV exports,
/// auto-detected header heuristics, bounded preview sampling, and explicit `CSVMapping`.
public enum CSVImporter {

    public struct ImportResult: Equatable {
        public let groups: [SnippetGroup]
        public let snippetCount: Int
        public let sourcePath: String
        public let skippedEmptyTrigger: Int
        public let skippedOversized: Int
        public let skippedImages: Int
    }

    public enum ImportError: LocalizedError, Equatable {
        case pathNotFound(String)
        case parseFailed(String)
        case invalidMapping

        public var errorDescription: String? {
            switch self {
            case .pathNotFound(let path):
                return "CSV file not found: \(path)"
            case .parseFailed(let path):
                return "Could not decode CSV text at: \(path)"
            case .invalidMapping:
                return "Both Trigger and Replacement columns must be assigned to distinct columns."
            }
        }
    }

    /// Leading characters guarded by `SnippetExporter.csvField` with a single leading apostrophe.
    private static let formulaLeadingCharacters: Set<Character> = ["=", "+", "-", "@", "\t", "\r"]

    /// Strips the single formula-injection guard apostrophe written by `SnippetExporter.csvField`.
    public static func stripFormulaGuardApostrophe(_ value: String) -> String {
        guard value.first == "'", value.count >= 2 else { return value }
        let secondIndex = value.index(after: value.startIndex)
        guard formulaLeadingCharacters.contains(value[secondIndex]) else { return value }
        return String(value[secondIndex...])
    }

    // MARK: - Bounded Preview

    public static func preview(
        at url: URL,
        delimiter: SnippetImporter.CSVMapping.Delimiter? = nil,
        hasHeaderRow: Bool? = nil,
        maxSampleRows: Int = 6,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> SnippetImporter.CSVPreviewSample {
        let budget = SnippetImporter.ResourceBudget(limits: limits)
        return try preview(
            at: url,
            delimiter: delimiter,
            hasHeaderRow: hasHeaderRow,
            maxSampleRows: maxSampleRows,
            budget: budget
        )
    }

    internal static func preview(
        at url: URL,
        delimiter: SnippetImporter.CSVMapping.Delimiter? = nil,
        hasHeaderRow: Bool? = nil,
        maxSampleRows: Int = 6,
        budget: SnippetImporter.ResourceBudget
    ) throws -> SnippetImporter.CSVPreviewSample {
        let text = try readBoundedCSVText(at: url, budget: budget)
        let chosenDelimiter = delimiter ?? detectDelimiter(in: text)
        let rows = parseRFC4180(text, delimiter: chosenDelimiter.character)
        let columnCount = rows.map(\.count).max() ?? 0

        let inference = inferMapping(rows: rows, delimiter: chosenDelimiter, explicitHasHeader: hasHeaderRow)
        let dataRows: ArraySlice<[String]>
        let headers: [String]
        if inference.mapping.hasHeaderRow, let firstRow = rows.first {
            headers = normalizedRow(firstRow, width: columnCount)
            dataRows = rows.dropFirst()
        } else {
            headers = (0..<columnCount).map { "Column \($0 + 1)" }
            dataRows = rows[...]
        }

        let boundedSampleCount = max(0, min(maxSampleRows, 50))
        let sampleRows = dataRows.prefix(boundedSampleCount).map { row in
            let padded = normalizedRow(row, width: columnCount)
            if inference.mapping.stripFormulaApostrophe {
                return padded.map(stripFormulaGuardApostrophe)
            }
            return padded
        }

        return SnippetImporter.CSVPreviewSample(
            fileName: url.lastPathComponent,
            totalRowCount: dataRows.count,
            columnCount: columnCount,
            headers: headers,
            sampleRows: Array(sampleRows),
            detectedDelimiter: chosenDelimiter,
            detectedPreset: inference.preset,
            suggestedMapping: inference.mapping
        )
    }

    // MARK: - Import

    public static func importFile(
        _ url: URL,
        mapping: SnippetImporter.CSVMapping? = nil,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        try importFile(url, mapping: mapping, budget: SnippetImporter.ResourceBudget(limits: limits))
    }

    internal static func importFile(
        _ url: URL,
        mapping explicitMapping: SnippetImporter.CSVMapping? = nil,
        budget: SnippetImporter.ResourceBudget
    ) throws -> ImportResult {
        if let explicitMapping, !explicitMapping.isValid {
            throw ImportError.invalidMapping
        }

        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ImportError.pathNotFound(url.path)
        }
        try budget.registerFile(url)

        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            return ImportResult(
                groups: [],
                snippetCount: 0,
                sourcePath: url.path,
                skippedEmptyTrigger: 0,
                skippedOversized: 1,
                skippedImages: 0
            )
        }
        try budget.consumeBytes(data.count, from: url)

        let text = try decodeCSVString(from: data, url: url)
        let delimiter = explicitMapping?.delimiter ?? detectDelimiter(in: text)
        let rows = parseRFC4180(text, delimiter: delimiter.character)
        guard !rows.isEmpty else {
            return ImportResult(
                groups: [],
                snippetCount: 0,
                sourcePath: url.path,
                skippedEmptyTrigger: 0,
                skippedOversized: 0,
                skippedImages: 0
            )
        }

        let inference = inferMapping(
            rows: rows,
            delimiter: delimiter,
            explicitHasHeader: explicitMapping?.hasHeaderRow
        )
        let activeMapping = explicitMapping ?? inference.mapping
        guard activeMapping.isValid else {
            throw ImportError.invalidMapping
        }

        let isDevTypeSchema = inference.preset == .devType && activeMapping.hasHeaderRow
        let devTypeHeaderIndex: [String: Int] = {
            guard isDevTypeSchema, let headerRow = rows.first else { return [:] }
            var map: [String: Int] = [:]
            for (index, rawHeader) in headerRow.enumerated() {
                let normalized = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if map[normalized] == nil {
                    map[normalized] = index
                }
            }
            return map
        }()

        let shouldStripFormula = activeMapping.stripFormulaApostrophe || isDevTypeSchema
        let dataRows = activeMapping.hasHeaderRow ? rows.dropFirst() : rows[...]

        var groupOrder: [String] = []
        var snippetsByGroup: [String: [SnippetModel]] = [:]
        var snippetCount = 0
        var skippedEmptyTrigger = 0
        var skippedOversized = 0
        var skippedImages = 0

        let defaultGroupName = fallbackGroupName(for: url)
        let isoFormatter = ISO8601DateFormatter()

        func cell(_ row: [String], at index: Int?) -> String {
            guard let index, row.indices.contains(index) else { return "" }
            let raw = row[index]
            return shouldStripFormula ? stripFormulaGuardApostrophe(raw) : raw
        }

        func devTypeCell(_ row: [String], named key: String) -> String? {
            guard let idx = devTypeHeaderIndex[key.lowercased()], row.indices.contains(idx) else {
                return nil
            }
            let raw = row[idx]
            return shouldStripFormula ? stripFormulaGuardApostrophe(raw) : raw
        }

        for row in dataRows {
            // Skip completely blank lines.
            if row.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                continue
            }

            let trigger = cell(row, at: activeMapping.triggerColumn)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trigger.isEmpty else {
                skippedEmptyTrigger += 1
                continue
            }

            let replacement = cell(row, at: activeMapping.replacementColumn)
            if SnippetImporter.SnippetImportLimits.isOversized(
                trigger: trigger,
                replacement: replacement
            ) {
                skippedOversized += 1
                continue
            }

            let rawTitle = cell(row, at: activeMapping.titleColumn)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let rawGroup = cell(row, at: activeMapping.groupColumn)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let groupName = rawGroup.isEmpty ? defaultGroupName : rawGroup

            var label = ""
            var isCaseSensitive = false
            var requireWordBoundary = true
            var isPlainText = true
            var enabled = true
            var tags: [String] = []
            var includeApps: [String] = []
            var excludeApps: [String] = []
            var createdAt = Date()
            var updatedAt = createdAt

            if isDevTypeSchema {
                label = (devTypeCell(row, named: "label") ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let val = devTypeCell(row, named: "caseSensitive") {
                    isCaseSensitive = parseBool(val, defaultValue: false)
                }
                if let val = devTypeCell(row, named: "wordBoundary") {
                    requireWordBoundary = parseBool(val, defaultValue: true)
                }
                if let val = devTypeCell(row, named: "plainText") {
                    isPlainText = parseBool(val, defaultValue: true)
                }
                if let val = devTypeCell(row, named: "enabled") {
                    enabled = parseBool(val, defaultValue: true)
                }
                if let imagePath = devTypeCell(row, named: "imagePath"),
                   !imagePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Never import untrusted imagePath references from external CSV files.
                    skippedImages += 1
                }
                if let val = devTypeCell(row, named: "tags") {
                    tags = splitSemicolonList(val)
                }
                if let val = devTypeCell(row, named: "includeApps") {
                    includeApps = splitSemicolonList(val)
                }
                if let val = devTypeCell(row, named: "excludeApps") {
                    excludeApps = splitSemicolonList(val)
                }
                if let val = devTypeCell(row, named: "createdAt"), let parsed = isoFormatter.date(from: val) {
                    createdAt = parsed
                }
                if let val = devTypeCell(row, named: "updatedAt"), let parsed = isoFormatter.date(from: val) {
                    updatedAt = parsed
                }
            }

            try budget.consumeSnippets(1)

            let snippet = SnippetModel(
                title: rawTitle.isEmpty ? trigger : rawTitle,
                label: label,
                triggerKeyword: trigger,
                replacementText: replacement,
                isCaseSensitive: isCaseSensitive,
                requireWordBoundary: requireWordBoundary,
                isPlainText: isPlainText,
                enabled: enabled,
                imagePath: "",
                createdAt: createdAt,
                updatedAt: updatedAt,
                tags: tags,
                includeApps: includeApps,
                excludeApps: excludeApps
            )

            if snippetsByGroup[groupName] == nil {
                groupOrder.append(groupName)
                snippetsByGroup[groupName] = []
            }
            snippetsByGroup[groupName]?.append(snippet)
            snippetCount += 1
        }

        let groups = groupOrder.compactMap { name -> SnippetGroup? in
            guard let items = snippetsByGroup[name], !items.isEmpty else { return nil }
            return SnippetGroup(name: name, snippets: items)
        }

        return ImportResult(
            groups: groups,
            snippetCount: snippetCount,
            sourcePath: url.path,
            skippedEmptyTrigger: skippedEmptyTrigger,
            skippedOversized: skippedOversized,
            skippedImages: skippedImages
        )
    }

    // MARK: - RFC 4180 Parser

    public static func parseRFC4180(_ text: String, delimiter: Character = ",") -> [[String]] {
        var input = text
        if input.hasPrefix("\u{FEFF}") {
            input.removeFirst()
        }
        guard !input.isEmpty else { return [] }

        var rows: [[String]] = []
        var currentRow: [String] = []
        var currentField = ""
        var inQuotes = false

        var index = input.startIndex
        while index < input.endIndex {
            let ch = input[index]
            if inQuotes {
                if ch == "\"" {
                    let next = input.index(after: index)
                    if next < input.endIndex, input[next] == "\"" {
                        currentField.append("\"")
                        index = input.index(after: next)
                        continue
                    } else {
                        inQuotes = false
                        index = next
                        continue
                    }
                } else {
                    currentField.append(ch)
                    index = input.index(after: index)
                }
            } else {
                if ch == "\"" && currentField.isEmpty {
                    inQuotes = true
                    index = input.index(after: index)
                } else if ch == delimiter {
                    currentRow.append(currentField)
                    currentField = ""
                    index = input.index(after: index)
                } else if ch == "\r\n" {
                    currentRow.append(currentField)
                    rows.append(currentRow)
                    currentRow = []
                    currentField = ""
                    index = input.index(after: index)
                } else if ch == "\n" || ch == "\r" {
                    currentRow.append(currentField)
                    rows.append(currentRow)
                    currentRow = []
                    currentField = ""
                    index = input.index(after: index)
                } else {
                    currentField.append(ch)
                    index = input.index(after: index)
                }
            }
        }

        if !currentField.isEmpty || !currentRow.isEmpty {
            currentRow.append(currentField)
            rows.append(currentRow)
        }

        return rows
    }

    // MARK: - Detection & Heuristics

    public static func detectDelimiter(in text: String) -> SnippetImporter.CSVMapping.Delimiter {
        var sample = text
        if sample.hasPrefix("\u{FEFF}") {
            sample.removeFirst()
        }
        let sampleLines = sample.split(whereSeparator: \.isNewline).prefix(5)
        let sampleText = sampleLines.joined(separator: "\n")

        var counts: [SnippetImporter.CSVMapping.Delimiter: Int] = [
            .comma: 0,
            .semicolon: 0,
            .tab: 0
        ]
        var inQuotes = false
        for ch in sampleText {
            if ch == "\"" {
                inQuotes.toggle()
            } else if !inQuotes {
                if ch == "," { counts[.comma, default: 0] += 1 }
                else if ch == ";" { counts[.semicolon, default: 0] += 1 }
                else if ch == "\t" { counts[.tab, default: 0] += 1 }
            }
        }

        if counts[.tab, default: 0] > counts[.comma, default: 0],
           counts[.tab, default: 0] >= counts[.semicolon, default: 0],
           counts[.tab, default: 0] > 0 {
            return .tab
        }
        if counts[.semicolon, default: 0] > counts[.comma, default: 0],
           counts[.semicolon, default: 0] > 0 {
            return .semicolon
        }
        return .comma
    }

    private struct MappingInference {
        let preset: SnippetImporter.CSVMapping.Preset
        let mapping: SnippetImporter.CSVMapping
    }

    private static let triggerHeaderNames: Set<String> = [
        "trigger", "keyword", "abbreviation", "abbrev", "shortcut", "snippet trigger"
    ]
    private static let replacementHeaderNames: Set<String> = [
        "replacement", "content", "expansion", "text", "body", "snippet", "value", "phrase", "plain text"
    ]
    private static let titleHeaderNames: Set<String> = [
        "title", "name", "label", "description"
    ]
    private static let groupHeaderNames: Set<String> = [
        "group", "folder", "category", "collection", "group name"
    ]

    private static func inferMapping(
        rows: [[String]],
        delimiter: SnippetImporter.CSVMapping.Delimiter,
        explicitHasHeader: Bool?
    ) -> MappingInference {
        guard let firstRow = rows.first else {
            return MappingInference(
                preset: .custom,
                mapping: SnippetImporter.CSVMapping(
                    triggerColumn: 0,
                    replacementColumn: 1,
                    titleColumn: nil,
                    groupColumn: nil,
                    delimiter: delimiter,
                    hasHeaderRow: explicitHasHeader ?? true,
                    stripFormulaApostrophe: false
                )
            )
        }

        let normalizedFirst = firstRow.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        // Exact DevType CSV schema check (matches SnippetExporter.csvColumns).
        let devTypeHeaders = SnippetExporter.csvColumns.map { $0.lowercased() }
        let isDevType = normalizedFirst.count >= 5
            && Array(normalizedFirst.prefix(5)) == Array(devTypeHeaders.prefix(5))
        if isDevType {
            return MappingInference(
                preset: .devType,
                mapping: SnippetImporter.CSVMapping(
                    triggerColumn: 1,
                    replacementColumn: 4,
                    titleColumn: 2,
                    groupColumn: 0,
                    delimiter: delimiter,
                    hasHeaderRow: explicitHasHeader ?? true,
                    stripFormulaApostrophe: true
                )
            )
        }

        // Check header keyword matches.
        var triggerIdx: Int?
        var replacementIdx: Int?
        var titleIdx: Int?
        var groupIdx: Int?

        for (index, header) in normalizedFirst.enumerated() {
            if triggerIdx == nil && triggerHeaderNames.contains(header) {
                triggerIdx = index
            } else if replacementIdx == nil && replacementHeaderNames.contains(header) {
                replacementIdx = index
            } else if titleIdx == nil && titleHeaderNames.contains(header) {
                titleIdx = index
            } else if groupIdx == nil && groupHeaderNames.contains(header) {
                groupIdx = index
            }
        }

        let looksLikeHeader = triggerIdx != nil || replacementIdx != nil || titleIdx != nil || groupIdx != nil
        let hasHeader = explicitHasHeader ?? looksLikeHeader

        let isTextExpanderHeader = hasHeader
            && normalizedFirst.contains("abbreviation")
            && (normalizedFirst.contains("content") || normalizedFirst.contains("expansion") || normalizedFirst.contains("plain text"))

        if let t = triggerIdx, let r = replacementIdx, t != r {
            return MappingInference(
                preset: isTextExpanderHeader ? .textExpander : .custom,
                mapping: SnippetImporter.CSVMapping(
                    triggerColumn: t,
                    replacementColumn: r,
                    titleColumn: titleIdx,
                    groupColumn: groupIdx,
                    delimiter: delimiter,
                    hasHeaderRow: hasHeader,
                    stripFormulaApostrophe: false
                )
            )
        }

        // Fallback positional guess: col 0 = trigger, col 1 = replacement, col 2 = title, col 3 = group.
        let columnCount = rows.map(\.count).max() ?? 0
        let fallbackTrigger = triggerIdx ?? 0
        let fallbackReplacement: Int = {
            if let r = replacementIdx, r != fallbackTrigger { return r }
            return fallbackTrigger == 0 ? (columnCount > 1 ? 1 : -1) : 0
        }()
        let fallbackTitle: Int? = {
            if let t = titleIdx, t != fallbackTrigger, t != fallbackReplacement { return t }
            return columnCount >= 3 ? 2 : nil
        }()
        let fallbackGroup: Int? = {
            if let g = groupIdx, g != fallbackTrigger, g != fallbackReplacement, g != fallbackTitle { return g }
            return columnCount >= 4 ? 3 : nil
        }()

        let preset: SnippetImporter.CSVMapping.Preset = (!hasHeader && (columnCount == 2 || columnCount == 3))
            ? .textExpander
            : .custom

        return MappingInference(
            preset: preset,
            mapping: SnippetImporter.CSVMapping(
                triggerColumn: fallbackTrigger,
                replacementColumn: fallbackReplacement,
                titleColumn: fallbackTitle,
                groupColumn: fallbackGroup,
                delimiter: delimiter,
                hasHeaderRow: hasHeader,
                stripFormulaApostrophe: false
            )
        )
    }

    // MARK: - Helpers

    private static func readBoundedCSVText(
        at url: URL,
        budget: SnippetImporter.ResourceBudget
    ) throws -> String {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ImportError.pathNotFound(url.path)
        }
        try budget.registerFile(url)
        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
        }
        try budget.consumeBytes(data.count, from: url)
        return try decodeCSVString(from: data, url: url)
    }

    private static func decodeCSVString(from data: Data, url: URL) throws -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return latin1
        }
        throw ImportError.parseFailed(url.path)
    }

    private static func normalizedRow(_ row: [String], width: Int) -> [String] {
        guard row.count < width else { return Array(row.prefix(width)) }
        return row + Array(repeating: "", count: width - row.count)
    }

    private static func fallbackGroupName(for url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? SnippetDocument.defaultGroupName : base
    }

    private static func parseBool(_ raw: String, defaultValue: Bool) -> Bool {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return defaultValue
        }
    }

    private static func splitSemicolonList(_ raw: String) -> [String] {
        raw.split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
