import Foundation

/// Imports Raycast JSON snippet exports (`[{"name": ..., "text": ..., "keyword": ...}]`).
///
/// Maps Raycast dynamic placeholders `{cursor}` -> `{{cursor}}` and `{clipboard}` -> `{{clipboard}}`.
public enum RaycastImporter {

    public struct ImportResult: Equatable {
        public let groups: [SnippetGroup]
        public let snippetCount: Int
        public let sourcePath: String
        public let skippedEmptyTrigger: Int
        public let skippedOversized: Int
    }

    public enum ImportError: LocalizedError, Equatable {
        case pathNotFound(String)
        case parseFailed(String)

        public var errorDescription: String? {
            switch self {
            case .pathNotFound(let path):
                return "Raycast JSON file not found: \(path)"
            case .parseFailed(let path):
                return "Could not decode Raycast JSON at: \(path)"
            }
        }
    }

    private struct RaycastSnippetPayload: Decodable {
        let name: String?
        let text: String
        let keyword: String?
    }

    /// Sniffs whether `data` is a Raycast JSON snippet export array.
    /// Requires a JSON array whose objects contain `"text"` (distinguishing from arbitrary arrays).
    internal static func canDecode(_ data: Data) -> Bool {
        guard SnippetStore.firstNonWhitespaceByte(in: data) == UInt8(ascii: "[") else {
            return false
        }
        guard let decoded = try? JSONDecoder().decode([RaycastSnippetPayload].self, from: data) else {
            return false
        }
        return !decoded.isEmpty
    }

    /// Converts Raycast placeholders to DevType Mustache macro syntax.
    public static func convertMacros(in text: String) -> String {
        text
            .replacingOccurrences(of: "{cursor}", with: "{{cursor}}")
            .replacingOccurrences(of: "{clipboard}", with: "{{clipboard}}")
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
                skippedOversized: 1
            )
        }
        try budget.consumeBytes(data.count, from: url)

        let payloads: [RaycastSnippetPayload]
        do {
            payloads = try JSONDecoder().decode([RaycastSnippetPayload].self, from: data)
        } catch {
            throw ImportError.parseFailed(url.path)
        }

        var snippets: [SnippetModel] = []
        var skippedEmptyTrigger = 0
        var skippedOversized = 0

        for entry in payloads {
            let trigger = (entry.keyword ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trigger.isEmpty else {
                skippedEmptyTrigger += 1
                continue
            }

            let replacement = convertMacros(in: entry.text)
            if SnippetImporter.SnippetImportLimits.isOversized(
                trigger: trigger,
                replacement: replacement
            ) {
                skippedOversized += 1
                continue
            }

            try budget.consumeSnippets(1)
            let title = (entry.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            snippets.append(
                SnippetModel(
                    title: title.isEmpty ? trigger : title,
                    triggerKeyword: trigger,
                    replacementText: replacement,
                    isCaseSensitive: false,
                    requireWordBoundary: true,
                    isPlainText: true,
                    enabled: true
                )
            )
        }

        let groups: [SnippetGroup] = snippets.isEmpty
            ? []
            : [SnippetGroup(name: "Raycast", snippets: snippets)]

        return ImportResult(
            groups: groups,
            snippetCount: snippets.count,
            sourcePath: url.path,
            skippedEmptyTrigger: skippedEmptyTrigger,
            skippedOversized: skippedOversized
        )
    }
}
