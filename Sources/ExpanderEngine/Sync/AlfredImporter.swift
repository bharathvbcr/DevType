import Foundation

/// Imports Alfred `.alfredsnippets` ZIP archives safely in memory.
public enum AlfredImporter {

    public struct ImportResult: Equatable {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var sourcePath: String
        public var skippedEmptyKeyword: Int
        public var dynamicPlaceholderCount: Int
        public var skippedOversized: Int
        public var skippedMalformedEntries: Int
        public var diagnostics: [SnippetImporter.ImportDiagnostic]
    }

    private struct AlfredSnippetEnvelope: Decodable {
        let alfredsnippet: AlfredSnippetPayload
    }

    private struct AlfredSnippetPayload: Decodable {
        let snippet: String
        let dontautoexpand: Bool?
        let uid: String?
        let name: String?
        let keyword: String?
    }

    public static func importArchive(
        _ url: URL,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        try importArchive(url, budget: SnippetImporter.ResourceBudget(limits: limits))
    }

    internal static func importArchive(
        _ url: URL,
        budget: SnippetImporter.ResourceBudget
    ) throws -> ImportResult {
        try budget.registerFile(url)
        guard let archiveData = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
        }
        try budget.consumeBytes(archiveData.count, from: url)

        let entries = try InMemoryZipReader.readEntries(
            from: archiveData,
            sourcePath: url.path,
            budget: budget
        )

        var keywordPrefix = ""
        var keywordSuffix = ""
        if let plistEntry = entries.first(where: { isInfoPlist($0.name) }) {
            let parsed = parseInfoPlist(plistEntry.data)
            keywordPrefix = parsed.prefix
            keywordSuffix = parsed.suffix
        }

        let stem = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let groupName = stem.isEmpty ? "Alfred" : stem

        let decoder = JSONDecoder()
        var snippets: [SnippetModel] = []
        var skippedEmptyKeyword = 0
        var dynamicPlaceholderCount = 0
        var skippedOversized = 0
        var skippedMalformedEntries = 0
        var diagnostics: [SnippetImporter.ImportDiagnostic] = []

        for entry in entries {
            guard isSnippetJSON(entry.name) else { continue }

            let payload: AlfredSnippetPayload
            do {
                payload = try decoder.decode(AlfredSnippetEnvelope.self, from: entry.data).alfredsnippet
            } catch {
                skippedMalformedEntries += 1
                let entryName = entry.name.split(separator: "/").last.map(String.init) ?? entry.name
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: entryName,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .malformedImportFile
                ))
                continue
            }

            let title = (payload.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawKeyword = (payload.keyword ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawKeyword.isEmpty else {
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

            let trigger = keywordPrefix + rawKeyword + keywordSuffix
            let resolvedTitle = title.isEmpty ? trigger : title
            let adapted = DynamicPlaceholderAdapter.adapt(payload.snippet)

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

            let enabled = !(payload.dontautoexpand ?? false)
            snippets.append(SnippetModel(
                title: resolvedTitle,
                triggerKeyword: trigger,
                replacementText: adapted.text,
                isCaseSensitive: false,
                requireWordBoundary: true,
                isPlainText: true,
                enabled: enabled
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
            skippedMalformedEntries: skippedMalformedEntries,
            diagnostics: diagnostics
        )
    }

    private static func isIgnoredResourceFork(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        if components.first == "__MACOSX" { return true }
        if let last = components.last, last.hasPrefix("._") { return true }
        return false
    }

    private static func isInfoPlist(_ path: String) -> Bool {
        guard !isIgnoredResourceFork(path) else { return false }
        let fileName = path.split(separator: "/").last.map(String.init) ?? path
        return fileName.lowercased() == "info.plist"
    }

    private static func isSnippetJSON(_ path: String) -> Bool {
        guard !isIgnoredResourceFork(path) else { return false }
        return path.lowercased().hasSuffix(".json")
    }

    private static func parseInfoPlist(_ data: Data) -> (prefix: String, suffix: String) {
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any] else {
            return ("", "")
        }
        let prefix = plist["snippetkeywordprefix"] as? String ?? ""
        let suffix = plist["snippetkeywordsuffix"] as? String ?? ""
        return (prefix, suffix)
    }
}
