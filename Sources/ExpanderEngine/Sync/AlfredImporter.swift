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

        public init(
            groups: [SnippetGroup],
            snippetCount: Int,
            sourcePath: String,
            skippedEmptyKeyword: Int,
            dynamicPlaceholderCount: Int,
            skippedOversized: Int,
            skippedMalformedEntries: Int,
            diagnostics: [SnippetImporter.ImportDiagnostic] = []
        ) {
            self.groups = groups
            self.snippetCount = snippetCount
            self.sourcePath = sourcePath
            self.skippedEmptyKeyword = skippedEmptyKeyword
            self.dynamicPlaceholderCount = dynamicPlaceholderCount
            self.skippedOversized = skippedOversized
            self.skippedMalformedEntries = skippedMalformedEntries
            self.diagnostics = diagnostics
        }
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
        var diagnostics: [SnippetImporter.ImportDiagnostic] = []
        var skippedEmptyKeyword = 0
        var dynamicPlaceholderCount = 0
        var skippedOversized = 0
        var skippedMalformedEntries = 0

        for entry in entries {
            guard isSnippetJSON(entry.name) else { continue }

            let payload: AlfredSnippetPayload
            do {
                payload = try decoder.decode(AlfredSnippetEnvelope.self, from: entry.data).alfredsnippet
            } catch {
                skippedMalformedEntries += 1
                let entryTitle = entry.name.split(separator: "/").last.map(String.init) ?? groupName
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: entryTitle,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .malformedImportFile
                ))
                continue
            }

            let rawTitle = (payload.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawKeyword = (payload.keyword ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let adapted = DynamicPlaceholderAdapter.adapt(payload.snippet, dialect: .alfred)
            let hasBody = !adapted.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard !rawKeyword.isEmpty || hasBody else {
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

            let effectiveTrigger = rawKeyword.isEmpty ? "" : (keywordPrefix + rawKeyword + keywordSuffix)
            let resolvedTitle: String
            if !rawTitle.isEmpty {
                resolvedTitle = rawTitle
            } else if !effectiveTrigger.isEmpty {
                resolvedTitle = effectiveTrigger
            } else {
                resolvedTitle = SnippetImporter.fallbackTitle(from: adapted.text)
            }

            if SnippetImporter.SnippetImportLimits.isOversized(
                trigger: effectiveTrigger,
                replacement: adapted.text
            ) {
                skippedOversized += 1
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: effectiveTrigger,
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

            let enabled = !(payload.dontautoexpand ?? false)
            let snippet = SnippetModel(
                title: resolvedTitle,
                triggerKeyword: rawKeyword,
                replacementText: adapted.text,
                isCaseSensitive: false,
                requireWordBoundary: true,
                isPlainText: true,
                enabled: enabled
            )
            snippets.append(snippet)

            var seenUnsupportedTokens: Set<String> = []
            for node in adapted.unsupportedNodes where seenUnsupportedTokens.insert(node.rawToken).inserted {
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: effectiveTrigger,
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
                    trigger: effectiveTrigger,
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
                    trigger: effectiveTrigger,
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

        let groups = snippets.isEmpty
            ? []
            : [SnippetGroup(
                name: groupName,
                snippets: snippets,
                triggerPrefix: keywordPrefix,
                triggerSuffix: keywordSuffix
            )]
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
