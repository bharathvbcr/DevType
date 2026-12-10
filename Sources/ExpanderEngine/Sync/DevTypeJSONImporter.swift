import Foundation

/// Imports DevType JSON library exports (`SnippetDocument` v1–v3 or legacy `[SnippetModel]`)
/// into snippet groups for merge-based import. Secret records are always excluded so secret
/// values remain isolated in `SecretStore`.
public enum DevTypeJSONImporter {

    public struct ImportResult: Equatable {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var imageCount: Int
        public var sourcePath: String
        /// Items refused at the size boundary (`SnippetImporter.SnippetImportLimits`).
        public var skippedOversized: Int = 0
        /// Secret records present in the JSON envelope and excluded from merge import.
        public var skippedSecrets: Int = 0
        /// Image-only snippets whose local attachment could not be resolved on this Mac.
        public var skippedImages: Int = 0
    }

    public enum ImportError: LocalizedError, Equatable {
        case pathNotFound(String)
        case parseFailed(String, String)

        public var errorDescription: String? {
            switch self {
            case .pathNotFound(let p): return "Path not found: \(p)"
            case .parseFailed(let p, let detail): return "Failed to parse \(p): \(detail)"
            }
        }
    }

    private struct SchemaEnvelopeProbe: Decodable {
        let schemaVersion: Int?
        let hasCollection: Bool

        private enum CodingKeys: String, CodingKey {
            case schemaVersion, groups, snippets
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            hasCollection = container.contains(.groups) || container.contains(.snippets)
        }
    }

    // MARK: - Import entry

    /// Imports snippets from a DevType JSON export at `url`.
    /// `imageStore` validates referenced local image attachments (injectable for tests).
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
            throw ImportError.pathNotFound(url.path)
        }

        let standardized = url.standardizedFileURL
        try budget.registerFile(standardized)

        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: standardized) else {
            return ImportResult(
                groups: [],
                snippetCount: 0,
                imageCount: 0,
                sourcePath: standardized.path,
                skippedOversized: 1
            )
        }
        try budget.consumeBytes(data.count, from: standardized)

        let document: SnippetDocument
        do {
            document = try SnippetStore.decodeDocument(from: data)
        } catch {
            if let newerVersion = detectNewerSchemaVersion(in: data) {
                throw SnippetImporter.ImportError.newerSchemaVersion(
                    found: newerVersion,
                    supported: SnippetDocument.currentSchemaVersion
                )
            }
            throw ImportError.parseFailed(standardized.path, error.localizedDescription)
        }

        if document.schemaVersion > SnippetDocument.currentSchemaVersion {
            throw SnippetImporter.ImportError.newerSchemaVersion(
                found: document.schemaVersion,
                supported: SnippetDocument.currentSchemaVersion
            )
        }

        let skippedSecrets = document.secrets.count
        var groups: [SnippetGroup] = []
        var snippetCount = 0
        var imageCount = 0
        var skippedOversized = 0
        var skippedImages = 0

        for group in document.groups {
            try budget.consumeSnippets(group.snippets.count)

            var validSnippets: [SnippetModel] = []
            for var snippet in group.snippets {
                if SnippetImporter.SnippetImportLimits.isOversized(
                    trigger: snippet.triggerKeyword,
                    replacement: snippet.replacementText
                ) {
                    skippedOversized += 1
                    continue
                }

                if !snippet.imagePath.isEmpty {
                    if hasValidLocalImage(at: snippet.imagePath, in: imageStore) {
                        imageCount += 1
                    } else {
                        snippet.imagePath = ""
                        if snippet.replacementText.isEmpty {
                            skippedImages += 1
                            continue
                        }
                    }
                }

                validSnippets.append(snippet)
            }

            guard !validSnippets.isEmpty else { continue }
            var filteredGroup = group
            filteredGroup.snippets = validSnippets
            groups.append(filteredGroup)
            snippetCount += validSnippets.count
        }

        return ImportResult(
            groups: groups,
            snippetCount: snippetCount,
            imageCount: imageCount,
            sourcePath: standardized.path,
            skippedOversized: skippedOversized,
            skippedSecrets: skippedSecrets,
            skippedImages: skippedImages
        )
    }

    private static func detectNewerSchemaVersion(in data: Data) -> Int? {
        guard let probe = try? JSONDecoder().decode(SchemaEnvelopeProbe.self, from: data),
              probe.hasCollection,
              let version = probe.schemaVersion,
              version > SnippetDocument.currentSchemaVersion else {
            return nil
        }
        return version
    }

    private static func hasValidLocalImage(at imagePath: String, in imageStore: ImageAttachmentStore) -> Bool {
        guard let resolvedURL = imageStore.resolvedURL(forImagePath: imagePath) else {
            return false
        }
        guard ImageAttachmentStore.supportedExtensions.contains(resolvedURL.pathExtension.lowercased()) else {
            return false
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir),
              !isDir.boolValue else {
            return false
        }
        return true
    }
}
