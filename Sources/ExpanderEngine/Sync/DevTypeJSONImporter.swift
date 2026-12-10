import Foundation

/// Imports DevType JSON exports produced by `LibraryExporter` / `SnippetStore.exportLibraryData`.
///
/// Security boundaries:
/// - Enforces `SnippetImportLimits.boundedSourceData(at:)` and `ResourceBudget`.
/// - Never imports secret shells (`document.secrets`, `snippet.isSecret`, or `SnippetDocument.secretGroupID`).
/// - Never imports untrusted external `imagePath` references.
public enum DevTypeJSONImporter {

    public struct ImportResult: Equatable {
        public let groups: [SnippetGroup]
        public let snippetCount: Int
        public let sourcePath: String
        public let skippedEmptyTrigger: Int
        public let skippedOversized: Int
        public let skippedSecrets: Int
        public let skippedImages: Int
    }

    public enum ImportError: LocalizedError, Equatable {
        case pathNotFound(String)
        case parseFailed(String)

        public var errorDescription: String? {
            switch self {
            case .pathNotFound(let path):
                return "DevType JSON file not found: \(path)"
            case .parseFailed(let path):
                return "Could not decode DevType JSON at: \(path)"
            }
        }
    }

    /// Sniffs whether `data` decodes as a DevType `SnippetDocument`.
    internal static func canDecode(_ data: Data) -> Bool {
        (try? SnippetStore.decodeDocument(from: data)) != nil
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
                skippedSecrets: 0,
                skippedImages: 0
            )
        }
        try budget.consumeBytes(data.count, from: url)

        let document: SnippetDocument
        do {
            document = try SnippetStore.decodeDocument(from: data)
        } catch {
            throw ImportError.parseFailed(url.path)
        }

        var importedGroups: [SnippetGroup] = []
        var snippetCount = 0
        var skippedEmptyTrigger = 0
        var skippedOversized = 0
        var skippedSecrets = document.secrets.count
        var skippedImages = 0

        for group in document.groups {
            if group.id == SnippetDocument.secretGroupID {
                skippedSecrets += group.snippets.count
                continue
            }

            var accepted: [SnippetModel] = []
            for snippet in group.snippets {
                if snippet.isSecret {
                    skippedSecrets += 1
                    continue
                }

                let trigger = snippet.triggerKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trigger.isEmpty else {
                    skippedEmptyTrigger += 1
                    continue
                }

                if SnippetImporter.SnippetImportLimits.isOversized(
                    trigger: trigger,
                    replacement: snippet.replacementText
                ) {
                    skippedOversized += 1
                    continue
                }

                // Never import untrusted imagePath references from external JSON files.
                var sanitizedImagePath = ""
                if !snippet.imagePath.isEmpty {
                    skippedImages += 1
                    sanitizedImagePath = ""
                }

                try budget.consumeSnippets(1)
                let sanitized = SnippetModel(
                    id: snippet.id,
                    title: snippet.title,
                    label: snippet.label,
                    triggerKeyword: trigger,
                    replacementText: snippet.replacementText,
                    isCaseSensitive: snippet.isCaseSensitive,
                    propagateCase: snippet.propagateCase,
                    requireWordBoundary: snippet.requireWordBoundary,
                    isPlainText: snippet.isPlainText,
                    enabled: snippet.enabled,
                    imagePath: sanitizedImagePath,
                    createdAt: snippet.createdAt,
                    updatedAt: snippet.updatedAt,
                    usageCount: 0,
                    tags: snippet.tags,
                    includeApps: snippet.includeApps,
                    excludeApps: snippet.excludeApps,
                    aiTransform: snippet.aiTransform,
                    isSecret: false
                )
                accepted.append(sanitized)
                snippetCount += 1
            }

            guard !accepted.isEmpty else { continue }
            let groupName = group.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? SnippetDocument.defaultGroupName
                : group.name
            importedGroups.append(
                SnippetGroup(
                    id: group.id,
                    name: groupName,
                    enabled: group.enabled,
                    symbol: group.symbol,
                    colorHex: group.colorHex,
                    includeApps: group.includeApps,
                    excludeApps: group.excludeApps,
                    snippets: accepted
                )
            )
        }

        return ImportResult(
            groups: importedGroups,
            snippetCount: snippetCount,
            sourcePath: url.path,
            skippedEmptyTrigger: skippedEmptyTrigger,
            skippedOversized: skippedOversized,
            skippedSecrets: skippedSecrets,
            skippedImages: skippedImages
        )
    }
}
