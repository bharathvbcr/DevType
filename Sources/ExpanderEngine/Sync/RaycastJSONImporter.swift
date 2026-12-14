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
            let title = (entry.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let trigger = (entry.keyword ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trigger.isEmpty else {
                skippedEmptyKeyword += 1
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: title,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .missingTrigger
                ))
                continue
            }

            let resolvedTitle = title.isEmpty ? trigger : title
            let adapted = DynamicPlaceholderAdapter.adapt(entry.text)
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
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: trigger,
                    title: resolvedTitle,
                    groupName: groupName,
                    severity: .downgraded,
                    reason: .dynamicPlaceholderNotAdapted
                ))
            }
            if adapted.didAdaptPlaceholder {
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: trigger,
                    title: resolvedTitle,
                    groupName: groupName,
                    severity: .translated,
                    reason: .variableTranslated
                ))
            }

            snippets.append(SnippetModel(
                title: resolvedTitle,
                triggerKeyword: trigger,
                replacementText: adapted.text,
                isCaseSensitive: false,
                requireWordBoundary: true,
                isPlainText: true,
                enabled: true
            ))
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
}
