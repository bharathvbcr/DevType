import Foundation

/// Imports Raycast snippet JSON arrays (`[{"name": ..., "text": ..., "keyword": ...}]`).
public enum RaycastJSONImporter {

    public struct ImportResult: Equatable {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var sourcePath: String
        public var skippedEmptyKeyword: Int
        public var dynamicPlaceholderCount: Int
        public var skippedOversized: Int
        public var diagnostics: [SnippetImporter.ImportDiagnostic]

        public init(
            groups: [SnippetGroup],
            snippetCount: Int,
            sourcePath: String,
            skippedEmptyKeyword: Int,
            dynamicPlaceholderCount: Int,
            skippedOversized: Int,
            diagnostics: [SnippetImporter.ImportDiagnostic] = []
        ) {
            self.groups = groups
            self.snippetCount = snippetCount
            self.sourcePath = sourcePath
            self.skippedEmptyKeyword = skippedEmptyKeyword
            self.dynamicPlaceholderCount = dynamicPlaceholderCount
            self.skippedOversized = skippedOversized
            self.diagnostics = diagnostics
        }
    }

    private struct RaycastSnippet: Decodable {
        let name: String?
        let text: String
        let keyword: String?
    }

    public static func importFile(
        _ url: URL,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        try importFile(url, budget: SnippetImporter.ResourceBudget(limits: limits))
    }

    internal static func importFile(
        _ url: URL,
        budget: SnippetImporter.ResourceBudget
    ) throws -> ImportResult {
        try budget.registerFile(url)
        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
        }
        try budget.consumeBytes(data.count, from: url)

        let entries: [RaycastSnippet]
        do {
            entries = try JSONDecoder().decode([RaycastSnippet].self, from: data)
        } catch {
            throw SnippetImporter.ImportError.malformedSource(url.path)
        }

        let stem = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let groupName = stem.isEmpty ? "Raycast" : stem

        var skippedEmptyKeyword = 0
        var dynamicPlaceholderCount = 0
        var skippedOversized = 0
        var snippets: [SnippetModel] = []
        var diagnostics: [SnippetImporter.ImportDiagnostic] = []

        for entry in entries {
            let rawTitle = (entry.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let trigger = (entry.keyword ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let adapted = DynamicPlaceholderAdapter.adapt(entry.text, dialect: .raycast)
            let isSearchOnly = trigger.isEmpty
            if isSearchOnly && adapted.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                skippedEmptyKeyword += 1
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: rawTitle,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .missingTrigger
                ))
                continue
            }

            let resolvedTitle = rawTitle.isEmpty
                ? (trigger.isEmpty ? derivedTitle(from: adapted.text) : trigger)
                : rawTitle
            if SnippetImporter.SnippetImportLimits.isOversized(
                trigger: trigger,
                replacement: adapted.text
            ) {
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
            if adapted.hasUnadaptedDynamicPlaceholder {
                dynamicPlaceholderCount += 1
            }

            let snippet = SnippetModel(
                title: resolvedTitle,
                triggerKeyword: trigger,
                replacementText: adapted.text,
                isCaseSensitive: false,
                requireWordBoundary: true,
                isPlainText: true,
                enabled: true,
                invocationMode: isSearchOnly ? .searchOnly : .typedAndSearch
            )
            snippets.append(snippet)

            var seenUnsupportedTokens: Set<String> = []
            for node in adapted.unsupportedNodes where seenUnsupportedTokens.insert(node.rawToken).inserted {
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: trigger,
                    title: resolvedTitle,
                    groupName: groupName,
                    severity: .downgraded,
                    reason: .unsupportedPlaceholder,
                    snippetID: snippet.id,
                    sourceToken: node.rawToken,
                    beforePreview: adapted.originalText,
                    afterPreview: adapted.text
                ))
            }

            var seenApproximateTokens: Set<String> = []
            for node in adapted.approximateNodes where seenApproximateTokens.insert(node.rawToken).inserted {
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: trigger,
                    title: resolvedTitle,
                    groupName: groupName,
                    severity: .downgraded,
                    reason: .placeholderApproximate,
                    snippetID: snippet.id,
                    sourceToken: node.rawToken,
                    beforePreview: adapted.originalText,
                    afterPreview: adapted.text
                ))
            }

            if adapted.nodes.contains(where: { $0.confidence == .exact }) {
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: trigger,
                    title: resolvedTitle,
                    groupName: groupName,
                    severity: .translated,
                    reason: .placeholderTranslated,
                    snippetID: snippet.id,
                    beforePreview: adapted.originalText,
                    afterPreview: adapted.text
                ))
            }
        }

        let groups = snippets.isEmpty ? [] : [SnippetGroup(name: groupName, snippets: snippets)]
        return ImportResult(
            groups: groups,
            snippetCount: snippets.count,
            sourcePath: url.path,
            skippedEmptyKeyword: skippedEmptyKeyword,
            dynamicPlaceholderCount: dynamicPlaceholderCount,
            skippedOversized: skippedOversized,
            diagnostics: diagnostics
        )
    }

    /// Derives a concise display title from the first non-blank line of a replacement body
    /// when an imported triggerless snippet carries neither a title nor a label.
    internal static func derivedTitle(from replacement: String) -> String {
        let firstLine = replacement
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        guard !firstLine.isEmpty else { return "" }
        return firstLine.count > 40 ? String(firstLine.prefix(40)) + "…" : firstLine
    }
}
