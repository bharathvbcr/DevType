import Foundation

/// Imports Alfred `.alfredsnippets` ZIP archives and unpacked live Alfred
/// snippet directories (`Alfred.alfredpreferences`, `snippets/`, or single
/// collection folders) safely in memory.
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

    private struct Accumulator {
        var groups: [SnippetGroup] = []
        var snippetCount = 0
        var skippedEmptyKeyword = 0
        var dynamicPlaceholderCount = 0
        var skippedOversized = 0
        var skippedMalformedEntries = 0
        var diagnostics: [SnippetImporter.ImportDiagnostic] = []
    }

    // MARK: - Auto-Detection

    /// Lightweight directory existence check for
    /// `~/Library/Application Support/Alfred/Alfred.alfredpreferences/snippets/`.
    /// Safe on the main thread: does not enumerate or parse collection contents.
    public static func detectSnippetsFolder(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        let candidate = homeDirectory.appendingPathComponent(
            "Library/Application Support/Alfred/Alfred.alfredpreferences/snippets",
            isDirectory: true
        )
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir),
              isDir.boolValue else {
            return nil
        }
        return candidate
    }

    // MARK: - Entry Points

    public static func importSource(
        _ url: URL,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        try importSource(url, budget: SnippetImporter.ResourceBudget(limits: limits))
    }

    static func importSource(
        _ url: URL,
        budget: SnippetImporter.ResourceBudget
    ) throws -> ImportResult {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw SnippetImporter.ImportError.pathNotFound(url.path)
        }

        if !isDir.boolValue {
            return try importArchive(url, budget: budget)
        }

        var accumulator = Accumulator()
        let ext = url.pathExtension.lowercased()
        if ext == "alfredpreferences" {
            let snippetsURL = url.appendingPathComponent("snippets", isDirectory: true)
            if let values = try? snippetsURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
               values.isDirectory == true,
               values.isSymbolicLink != true {
                try importSnippetsDirectory(at: snippetsURL, budget: budget, accumulator: &accumulator)
            }
        } else {
            try importDirectory(at: url, budget: budget, accumulator: &accumulator)
        }

        return ImportResult(
            groups: accumulator.groups,
            snippetCount: accumulator.snippetCount,
            sourcePath: url.path,
            skippedEmptyKeyword: accumulator.skippedEmptyKeyword,
            dynamicPlaceholderCount: accumulator.dynamicPlaceholderCount,
            skippedOversized: accumulator.skippedOversized,
            skippedMalformedEntries: accumulator.skippedMalformedEntries,
            diagnostics: accumulator.diagnostics
        )
    }

    public static func importArchive(
        _ url: URL,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        try importArchive(url, budget: SnippetImporter.ResourceBudget(limits: limits))
    }

    static func importArchive(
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

        let groupName = resolvedGroupName(from: url.deletingPathExtension().lastPathComponent)
        let decoder = JSONDecoder()
        var snippets: [SnippetModel] = []
        var accumulator = Accumulator()

        for entry in entries {
            guard isSnippetJSON(entry.name) else { continue }
            let entryTitle = entry.name.split(separator: "/").last.map(String.init) ?? groupName
            try parseSnippetJSONEntry(
                entryTitle: entryTitle,
                data: entry.data,
                groupName: groupName,
                keywordPrefix: keywordPrefix,
                keywordSuffix: keywordSuffix,
                decoder: decoder,
                budget: budget,
                snippets: &snippets,
                accumulator: &accumulator
            )
        }

        appendCollectionGroup(
            name: groupName,
            snippets: snippets,
            keywordPrefix: keywordPrefix,
            keywordSuffix: keywordSuffix,
            into: &accumulator
        )

        return ImportResult(
            groups: accumulator.groups,
            snippetCount: accumulator.snippetCount,
            sourcePath: url.path,
            skippedEmptyKeyword: accumulator.skippedEmptyKeyword,
            dynamicPlaceholderCount: accumulator.dynamicPlaceholderCount,
            skippedOversized: accumulator.skippedOversized,
            skippedMalformedEntries: accumulator.skippedMalformedEntries,
            diagnostics: accumulator.diagnostics
        )
    }

    // MARK: - Directory Import

    private static func importSnippetsDirectory(
        at snippetsURL: URL,
        budget: SnippetImporter.ResourceBudget,
        accumulator: inout Accumulator
    ) throws {
        let children = try sortedDirectChildren(of: snippetsURL, budget: budget)
        for child in children {
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            if isIgnoredResourceFork(child.lastPathComponent) { continue }
            if values?.isDirectory == true {
                try importCollectionDirectory(at: child, budget: budget, accumulator: &accumulator)
            }
        }
    }

    private static func importDirectory(
        at directoryURL: URL,
        budget: SnippetImporter.ResourceBudget,
        accumulator: inout Accumulator
    ) throws {
        let children = try sortedDirectChildren(of: directoryURL, budget: budget)
        var directInfoPlist: URL?
        var directJSONFiles: [URL] = []
        var subdirectories: [URL] = []

        for child in children {
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            let fileName = child.lastPathComponent
            if isIgnoredResourceFork(fileName) { continue }

            if values?.isDirectory == true {
                subdirectories.append(child)
            } else if values?.isRegularFile == true {
                if directInfoPlist == nil && isInfoPlist(fileName) {
                    directInfoPlist = child
                } else if isSnippetJSON(fileName) {
                    directJSONFiles.append(child)
                }
            }
        }

        if !directJSONFiles.isEmpty {
            let groupName = resolvedGroupName(from: directoryURL.lastPathComponent)
            try importCollectionFiles(
                groupName: groupName,
                infoPlistURL: directInfoPlist,
                jsonFiles: directJSONFiles,
                budget: budget,
                accumulator: &accumulator
            )
        }

        for subdir in subdirectories {
            try importCollectionDirectory(at: subdir, budget: budget, accumulator: &accumulator)
        }
    }

    private static func importCollectionDirectory(
        at collectionURL: URL,
        budget: SnippetImporter.ResourceBudget,
        accumulator: inout Accumulator
    ) throws {
        let children = try sortedDirectChildren(of: collectionURL, budget: budget)
        var infoPlistURL: URL?
        var jsonFiles: [URL] = []

        for child in children {
            let values = try? child.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            let fileName = child.lastPathComponent
            if isIgnoredResourceFork(fileName) { continue }
            guard values?.isRegularFile == true else { continue }

            if infoPlistURL == nil && isInfoPlist(fileName) {
                infoPlistURL = child
            } else if isSnippetJSON(fileName) {
                jsonFiles.append(child)
            }
        }

        let groupName = resolvedGroupName(from: collectionURL.lastPathComponent)
        try importCollectionFiles(
            groupName: groupName,
            infoPlistURL: infoPlistURL,
            jsonFiles: jsonFiles,
            budget: budget,
            accumulator: &accumulator
        )
    }

    private static func importCollectionFiles(
        groupName: String,
        infoPlistURL: URL?,
        jsonFiles: [URL],
        budget: SnippetImporter.ResourceBudget,
        accumulator: inout Accumulator
    ) throws {
        guard !jsonFiles.isEmpty else { return }

        var keywordPrefix = ""
        var keywordSuffix = ""
        if let plistURL = infoPlistURL {
            guard let plistData = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: plistURL) else {
                throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
            }
            try budget.consumeBytes(plistData.count, from: plistURL)
            let parsed = parseInfoPlist(plistData)
            keywordPrefix = parsed.prefix
            keywordSuffix = parsed.suffix
        }

        let decoder = JSONDecoder()
        var snippets: [SnippetModel] = []

        for fileURL in jsonFiles {
            guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: fileURL) else {
                accumulator.skippedOversized += 1
                accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: fileURL.lastPathComponent,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .oversizedItem
                ))
                continue
            }
            try budget.consumeBytes(data.count, from: fileURL)

            try parseSnippetJSONEntry(
                entryTitle: fileURL.lastPathComponent,
                data: data,
                groupName: groupName,
                keywordPrefix: keywordPrefix,
                keywordSuffix: keywordSuffix,
                decoder: decoder,
                budget: budget,
                snippets: &snippets,
                accumulator: &accumulator
            )
        }

        appendCollectionGroup(
            name: groupName,
            snippets: snippets,
            keywordPrefix: keywordPrefix,
            keywordSuffix: keywordSuffix,
            into: &accumulator
        )
    }

    private static func sortedDirectChildren(
        of directoryURL: URL,
        budget: SnippetImporter.ResourceBudget
    ) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else {
            return []
        }

        var children: [URL] = []
        for case let child as URL in enumerator {
            try budget.registerFile(child)
            children.append(child)
        }
        children.sort {
            $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
        }
        return children
    }

    // MARK: - Shared Collection Parsing

    private static func resolvedGroupName(from rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Alfred" : trimmed
    }

    private static func parseSnippetJSONEntry(
        entryTitle: String,
        data: Data,
        groupName: String,
        keywordPrefix: String,
        keywordSuffix: String,
        decoder: JSONDecoder,
        budget: SnippetImporter.ResourceBudget,
        snippets: inout [SnippetModel],
        accumulator: inout Accumulator
    ) throws {
        let payload: AlfredSnippetPayload
        do {
            payload = try decoder.decode(AlfredSnippetEnvelope.self, from: data).alfredsnippet
        } catch {
            accumulator.skippedMalformedEntries += 1
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: "",
                title: entryTitle,
                groupName: groupName,
                severity: .skipped,
                reason: .malformedImportFile
            ))
            return
        }

        let rawTitle = (payload.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawKeyword = (payload.keyword ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let adapted = DynamicPlaceholderAdapter.adapt(payload.snippet, dialect: .alfred)
        let isSearchOnly = rawKeyword.isEmpty
        if isSearchOnly && adapted.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            accumulator.skippedEmptyKeyword += 1
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: "",
                title: rawTitle,
                groupName: groupName,
                severity: .skipped,
                reason: .missingTrigger
            ))
            return
        }

        let effectiveTrigger = isSearchOnly ? "" : (keywordPrefix + rawKeyword + keywordSuffix)
        let resolvedTitle = rawTitle.isEmpty
            ? (effectiveTrigger.isEmpty ? RaycastJSONImporter.derivedTitle(from: adapted.text) : effectiveTrigger)
            : rawTitle

        if SnippetImporter.SnippetImportLimits.isOversized(
            trigger: effectiveTrigger,
            replacement: adapted.text
        ) {
            accumulator.skippedOversized += 1
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: effectiveTrigger,
                title: resolvedTitle,
                groupName: groupName,
                severity: .skipped,
                reason: .oversizedItem
            ))
            return
        }

        try budget.consumeSnippets(1)
        if adapted.hasUnadaptedDynamicPlaceholder {
            accumulator.dynamicPlaceholderCount += 1
        }

        let enabled = !(payload.dontautoexpand ?? false)
        let snippet = SnippetModel(
            title: resolvedTitle,
            triggerKeyword: rawKeyword,
            replacementText: adapted.text,
            isCaseSensitive: false,
            requireWordBoundary: true,
            isPlainText: true,
            enabled: enabled,
            invocationMode: isSearchOnly ? .searchOnly : .typedAndSearch
        )
        snippets.append(snippet)

        var seenUnsupportedTokens: Set<String> = []
        for node in adapted.unsupportedNodes where seenUnsupportedTokens.insert(node.rawToken).inserted {
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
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
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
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
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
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

    private static func appendCollectionGroup(
        name: String,
        snippets: [SnippetModel],
        keywordPrefix: String,
        keywordSuffix: String,
        into accumulator: inout Accumulator
    ) {
        guard !snippets.isEmpty else { return }
        accumulator.groups.append(SnippetGroup(
            name: name,
            snippets: snippets,
            triggerPrefix: keywordPrefix,
            triggerSuffix: keywordSuffix
        ))
        accumulator.snippetCount += snippets.count
    }

    static func isIgnoredResourceFork(_ path: String) -> Bool {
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
