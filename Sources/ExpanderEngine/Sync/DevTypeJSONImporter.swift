import Foundation

/// Imports DevType JSON library exports (`SnippetDocument` v1–v3 and legacy bare `[SnippetModel]` arrays).
///
/// Enforces bounded reads, `ResourceBudget` accounting, schema version checks,
/// secret exclusion (`document.secrets` never enters the preview or store),
/// and local image attachment validation.
public enum DevTypeJSONImporter {

    public struct ImportResult: Equatable {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var imageCount: Int
        public var sourcePath: String
        public var excludedSecretCount: Int = 0
        public var skippedMissingImage: Int = 0
        public var skippedOversized: Int = 0
        public var skippedEmptyTrigger: Int = 0
    }

    public enum ImportError: LocalizedError, Equatable {
        case fileNotFound(String)
        case oversizedFile(String)
        case newerSchemaVersion(Int)
        case parseFailed(String)

        public var errorDescription: String? {
            switch self {
            case .fileNotFound(let path):
                return "DevType JSON file not found: \(path)"
            case .oversizedFile(let path):
                return "DevType JSON file exceeds the maximum allowed size: \(path)"
            case .newerSchemaVersion(let version):
                return "DevType JSON library uses newer schema version \(version) (supported up to \(SnippetDocument.currentSchemaVersion))."
            case .parseFailed(let path):
                return "Could not decode DevType JSON library at: \(path)"
            }
        }
    }

    /// Public entry point for importing a DevType JSON file directly.
    public static func importFrom(
        _ url: URL,
        imageStore: ImageAttachmentStore = .shared,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        let budget = SnippetImporter.ResourceBudget(limits: limits)
        return try importFrom(url, imageStore: imageStore, budget: budget)
    }

    internal static func importFrom(
        _ url: URL,
        imageStore: ImageAttachmentStore,
        budget: SnippetImporter.ResourceBudget
    ) throws -> ImportResult {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw ImportError.fileNotFound(url.path)
        }

        try budget.registerFile(url)

        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            throw ImportError.oversizedFile(url.path)
        }
        try budget.consumeBytes(data.count, from: url)

        let document: SnippetDocument
        do {
            document = try SnippetStore.decodeDocument(from: data)
        } catch {
            throw ImportError.parseFailed(url.path)
        }

        guard document.schemaVersion <= SnippetDocument.currentSchemaVersion else {
            throw ImportError.newerSchemaVersion(document.schemaVersion)
        }

        var excludedSecretCount = document.secrets.count
        var skippedMissingImage = 0
        var skippedOversized = 0
        var skippedEmptyTrigger = 0
        var imageCount = 0
        var importedGroups: [SnippetGroup] = []

        for group in document.groups {
            var keptSnippets: [SnippetModel] = []
            for snippet in group.snippets {
                if snippet.isSecret {
                    excludedSecretCount += 1
                    continue
                }

                let trigger = snippet.triggerKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
                if trigger.isEmpty {
                    skippedEmptyTrigger += 1
                    continue
                }

                if SnippetImporter.SnippetImportLimits.isOversized(
                    trigger: snippet.triggerKeyword,
                    replacement: snippet.replacementText
                ) {
                    skippedOversized += 1
                    continue
                }

                var sanitized = snippet
                if !sanitized.imagePath.isEmpty {
                    if isAvailableImage(path: sanitized.imagePath, in: imageStore) {
                        imageCount += 1
                    } else {
                        skippedMissingImage += 1
                        if sanitized.replacementText.isEmpty && sanitized.aiTransform.isEmpty {
                            continue
                        }
                        sanitized.imagePath = ""
                    }
                }

                try budget.consumeSnippets(1)
                keptSnippets.append(sanitized)
            }

            guard !keptSnippets.isEmpty else { continue }
            var importedGroup = group
            if importedGroup.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                importedGroup.name = SnippetDocument.defaultGroupName
            }
            importedGroup.snippets = keptSnippets
            importedGroups.append(importedGroup)
        }

        let totalSnippets = importedGroups.reduce(0) { $0 + $1.snippets.count }
        return ImportResult(
            groups: importedGroups,
            snippetCount: totalSnippets,
            imageCount: imageCount,
            sourcePath: url.path,
            excludedSecretCount: excludedSecretCount,
            skippedMissingImage: skippedMissingImage,
            skippedOversized: skippedOversized,
            skippedEmptyTrigger: skippedEmptyTrigger
        )
    }

    private static func isAvailableImage(path: String, in imageStore: ImageAttachmentStore) -> Bool {
        guard let resolved = imageStore.resolvedURL(forImagePath: path) else {
            return false
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: resolved.path)
        guard attributes?[.type] as? FileAttributeType == .typeRegular else {
            return false
        }
        return FileManager.default.isReadableFile(atPath: resolved.path)
    }
}
