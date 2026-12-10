import Foundation

/// Imports DevType JSON libraries (`SnippetDocument` v1–v3 and legacy bare `[SnippetModel]`
/// arrays) while enforcing schema bounds, secret stripping, external image clearing, and
/// `SnippetImporter.ResourceBudget`.
public enum DevTypeJSONImporter {

    public struct ImportResult: Equatable {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var sourcePath: String
        public var skippedSecrets: Int
        public var clearedImagePaths: Int
        public var skippedEmptyTrigger: Int
        public var skippedOversized: Int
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

        // Reject newer schema versions before full decode so forward-incompatible files
        // always fail closed with a typed schema error.
        if let version = sniffSchemaVersion(in: data),
           version > SnippetDocument.currentSchemaVersion {
            throw SnippetImporter.ImportError.unsupportedSchemaVersion(version)
        }

        let document: SnippetDocument
        do {
            document = try SnippetStore.decodeDocument(from: data)
        } catch {
            throw SnippetImporter.ImportError.malformedSource(url.path)
        }

        if document.schemaVersion > SnippetDocument.currentSchemaVersion {
            throw SnippetImporter.ImportError.unsupportedSchemaVersion(document.schemaVersion)
        }

        var skippedSecrets = document.secrets.count
        var clearedImagePaths = 0
        var skippedEmptyTrigger = 0
        var skippedOversized = 0
        var importedGroups: [SnippetGroup] = []
        var totalSnippets = 0

        for group in document.groups {
            var sanitizedSnippets: [SnippetModel] = []
            for snippet in group.snippets {
                if snippet.isSecret {
                    skippedSecrets += 1
                    continue
                }
                if snippet.triggerKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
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
                    clearedImagePaths += 1
                    sanitized.imagePath = ""
                    // An image-only snippet has no text payload once its external image path is cleared.
                    if sanitized.replacementText.isEmpty {
                        continue
                    }
                }

                try budget.consumeSnippets(1)
                sanitizedSnippets.append(sanitized)
                totalSnippets += 1
            }

            if !sanitizedSnippets.isEmpty {
                var groupCopy = group
                groupCopy.snippets = sanitizedSnippets
                importedGroups.append(groupCopy)
            }
        }

        return ImportResult(
            groups: importedGroups,
            snippetCount: totalSnippets,
            sourcePath: url.path,
            skippedSecrets: skippedSecrets,
            clearedImagePaths: clearedImagePaths,
            skippedEmptyTrigger: skippedEmptyTrigger,
            skippedOversized: skippedOversized
        )
    }

    private static func sniffSchemaVersion(in data: Data) -> Int? {
        guard SnippetStore.firstNonWhitespaceByte(in: data) == UInt8(ascii: "{") else {
            return nil
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["schemaVersion"] as? Int else {
            return nil
        }
        return version
    }
}
