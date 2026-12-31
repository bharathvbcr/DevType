import AppKit
import Foundation

/// Imports snippet sets from Typinator (`.tyset`, `.typinator`, and `Sets/` folders)
/// safely in memory, preserving set hierarchy, enabled state, trigger affixes,
/// case rules, delimiter policies, native `.rtfd` rich text, picture attachments,
/// macro adaptation, and per-set app inclusion/exclusion rules.
public enum TypinatorImporter {

    public struct ImportResult: Equatable {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var imageCount: Int
        public var richTextCount: Int
        public var scriptCount: Int
        public var skippedEmptyAbbrev: Int
        public var disabledGroupCount: Int
        public var wordBoundaryCount: Int
        public var appScopedCount: Int
        public var skippedOversized: Int
        public var sourcePath: String
        public var diagnostics: [SnippetImporter.ImportDiagnostic]
        public var appRuleProposals: [SnippetImporter.AppRuleProposal]
        var stagedAttachments: [SnippetImporter.StagedAttachment]
        var stagedRichTextDocuments: [SnippetImporter.StagedRichTextDocument]

        public init(
            groups: [SnippetGroup],
            snippetCount: Int,
            imageCount: Int = 0,
            richTextCount: Int = 0,
            scriptCount: Int = 0,
            skippedEmptyAbbrev: Int = 0,
            disabledGroupCount: Int = 0,
            wordBoundaryCount: Int = 0,
            appScopedCount: Int = 0,
            skippedOversized: Int = 0,
            sourcePath: String,
            diagnostics: [SnippetImporter.ImportDiagnostic] = [],
            appRuleProposals: [SnippetImporter.AppRuleProposal] = []
        ) {
            self.groups = groups
            self.snippetCount = snippetCount
            self.imageCount = imageCount
            self.richTextCount = richTextCount
            self.scriptCount = scriptCount
            self.skippedEmptyAbbrev = skippedEmptyAbbrev
            self.disabledGroupCount = disabledGroupCount
            self.wordBoundaryCount = wordBoundaryCount
            self.appScopedCount = appScopedCount
            self.skippedOversized = skippedOversized
            self.sourcePath = sourcePath
            self.diagnostics = diagnostics
            self.appRuleProposals = appRuleProposals
            self.stagedAttachments = []
            self.stagedRichTextDocuments = []
        }

        init(
            groups: [SnippetGroup],
            snippetCount: Int,
            imageCount: Int = 0,
            richTextCount: Int = 0,
            scriptCount: Int = 0,
            skippedEmptyAbbrev: Int = 0,
            disabledGroupCount: Int = 0,
            wordBoundaryCount: Int = 0,
            appScopedCount: Int = 0,
            skippedOversized: Int = 0,
            sourcePath: String,
            diagnostics: [SnippetImporter.ImportDiagnostic] = [],
            appRuleProposals: [SnippetImporter.AppRuleProposal] = [],
            stagedAttachments: [SnippetImporter.StagedAttachment],
            stagedRichTextDocuments: [SnippetImporter.StagedRichTextDocument]
        ) {
            self.groups = groups
            self.snippetCount = snippetCount
            self.imageCount = imageCount
            self.richTextCount = richTextCount
            self.scriptCount = scriptCount
            self.skippedEmptyAbbrev = skippedEmptyAbbrev
            self.disabledGroupCount = disabledGroupCount
            self.wordBoundaryCount = wordBoundaryCount
            self.appScopedCount = appScopedCount
            self.skippedOversized = skippedOversized
            self.sourcePath = sourcePath
            self.diagnostics = diagnostics
            self.appRuleProposals = appRuleProposals
            self.stagedAttachments = stagedAttachments
            self.stagedRichTextDocuments = stagedRichTextDocuments
        }
    }

    private enum ItemKind: Equatable {
        case plainText
        case richText
        case script
        case appleScript
        case picture
    }

    private struct ImportContext {
        let imageStore: ImageAttachmentStore
        let richTextStore: RichTextDocumentStore?
        let stageRichTextDocuments: Bool
        let budget: SnippetImporter.ResourceBudget
    }

    private struct BundleAttachments {
        var rtf: [String: Data] = [:]
        var rtfdPackages: [String: [String: Data]] = [:]
        var images: [String: (data: Data, ext: String)] = [:]
    }

    private enum ResolvedRichTextSource {
        case rtfdPackageEntries([String: Data])
        case rawData(Data)
    }

    private struct Accumulator {
        var groups: [SnippetGroup] = []
        var snippetCount = 0
        var imageCount = 0
        var richTextCount = 0
        var scriptCount = 0
        var skippedEmptyAbbrev = 0
        var disabledGroupCount = 0
        var wordBoundaryCount = 0
        var appScopedCount = 0
        var skippedOversized = 0
        var diagnostics: [SnippetImporter.ImportDiagnostic] = []
        var appRuleProposals: [SnippetImporter.AppRuleProposal] = []
        var stagedAttachments: [SnippetImporter.StagedAttachment] = []
        var stagedRichTextDocuments: [SnippetImporter.StagedRichTextDocument] = []
        var parsedSetCount = 0
        /// Zip-in-zip depth of the archive being read (0 outside any archive).
        var archiveDepth = 0
        /// Nesting depth of the set being parsed (0 for a top-level set).
        var setDepth = 0
    }

    private static let maxDirectoryDepth = 16
    /// A real export holds at most a zip of set files; anything deeper is a decompression trap.
    static let maxNestedArchiveDepth = 4
    /// Same ceiling as folder nesting; deeper sets are reported, not imported.
    static let maxSetNestingDepth = 16

    /// Records content left out because it sat deeper than the nesting limits.
    private static func noteTooDeep(_ name: String, into accumulator: inout Accumulator) {
        accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
            trigger: "",
            title: name,
            groupName: name,
            severity: .skipped,
            reason: .unsupportedMatch
        ))
    }

    private static let setNameKeys = ["name", "setName", "title"]
    private static let setUUIDKeys = ["uuid", "uuidString", "id"]
    private static let enabledKeys = ["enabled", "isEnabled", "active"]
    private static let disabledKeys = ["disabled", "isDisabled"]
    private static let prefixKeys = ["prefix", "abbreviationPrefix", "triggerPrefix"]
    private static let suffixKeys = ["suffix", "abbreviationSuffix", "triggerSuffix"]
    private static let itemsKeys = ["items", "snippets", "expansions", "entries"]
    private static let nestedSetsKeys = ["sets", "groups", "subSets", "children"]
    private static let delimiterModeKeys = ["delimiterMode", "expansionMode", "expandMode"]
    private static let caseModeKeys = ["caseMode", "caseMatching", "abbreviationMode"]
    private static let propagateCaseKeys = ["propagateCase", "adaptCase", "autoCapitalize", "matchCase"]

    // MARK: - Auto-Detection

    /// Lightweight directory existence check for `~/Library/Application Support/Typinator/Sets/`.
    /// Safe on the main thread: does not enumerate or parse set contents.
    public static func detectSetsFolder(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        let candidate = homeDirectory.appendingPathComponent(
            "Library/Application Support/Typinator/Sets",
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
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore? = nil,
        limits: SnippetImporter.ResourceLimits = .production,
        stageAttachments: Bool = false,
        stageRichTextDocuments: Bool = false
    ) throws -> ImportResult {
        try importSource(
            url,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: SnippetImporter.ResourceBudget(limits: limits),
            stageAttachments: stageAttachments,
            stageRichTextDocuments: stageRichTextDocuments
        )
    }

    static func importSource(
        _ url: URL,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore? = nil,
        budget: SnippetImporter.ResourceBudget,
        stageAttachments: Bool = false,
        stageRichTextDocuments: Bool = false
    ) throws -> ImportResult {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw SnippetImporter.ImportError.pathNotFound(url.path)
        }

        let context = ImportContext(
            imageStore: imageStore,
            richTextStore: richTextStore,
            stageRichTextDocuments: stageRichTextDocuments,
            budget: budget
        )
        var acc = Accumulator()
        if !isDir.boolValue {
            try budget.registerFile(url)
            guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
                throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
            }
            try budget.consumeBytes(data.count, from: url)
            let fallbackName = defaultSetName(from: url)
            try parseFileData(
                data,
                fallbackName: fallbackName,
                sourcePath: url.path,
                parentID: nil,
                attachments: BundleAttachments(),
                context: context,
                accumulator: &acc
            )
        } else {
            let ext = url.pathExtension.lowercased()
            if ext == "tyset" || ext == "typinator" {
                try parseDirectoryBundle(
                    at: url,
                    parentID: nil,
                    depth: 0,
                    context: context,
                    accumulator: &acc
                )
            } else {
                try parseSetsFolder(
                    at: url,
                    parentID: nil,
                    depth: 0,
                    context: context,
                    accumulator: &acc
                )
            }
        }

        acc.groups.sort { lhs, rhs in
            if lhs.parentID == nil && rhs.parentID != nil { return true }
            if lhs.parentID != nil && rhs.parentID == nil { return false }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        if !stageAttachments, !acc.stagedAttachments.isEmpty {
            let promoted = try SnippetImporter.materializeAttachments(
                in: acc.groups,
                attachments: acc.stagedAttachments,
                imageStore: imageStore
            )
            acc.groups = promoted.groups
            acc.stagedAttachments = []
        }

        return ImportResult(
            groups: acc.groups,
            snippetCount: acc.snippetCount,
            imageCount: acc.imageCount,
            richTextCount: acc.richTextCount,
            scriptCount: acc.scriptCount,
            skippedEmptyAbbrev: acc.skippedEmptyAbbrev,
            disabledGroupCount: acc.disabledGroupCount,
            wordBoundaryCount: acc.wordBoundaryCount,
            appScopedCount: acc.appScopedCount,
            skippedOversized: acc.skippedOversized,
            sourcePath: url.path,
            diagnostics: acc.diagnostics,
            appRuleProposals: acc.appRuleProposals,
            stagedAttachments: acc.stagedAttachments,
            stagedRichTextDocuments: acc.stagedRichTextDocuments
        )
    }

    // MARK: - Folder & Bundle Parsing

    private static func parseSetsFolder(
        at folderURL: URL,
        parentID: UUID?,
        depth: Int,
        context: ImportContext,
        accumulator: inout Accumulator
    ) throws {
        guard depth <= maxDirectoryDepth else {
            noteTooDeep(folderURL.lastPathComponent, into: &accumulator)
            return
        }
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else {
            return
        }

        var children: [URL] = []
        for case let child as URL in enumerator {
            try context.budget.registerFile(child)
            children.append(child)
        }
        children.sort { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }

        for child in children {
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }

            let ext = child.pathExtension.lowercased()
            let isDirectory = values?.isDirectory == true

            if isDirectory {
                if ext == "tyset" || ext == "typinator" {
                    try parseDirectoryBundle(
                        at: child,
                        parentID: parentID,
                        depth: depth + 1,
                        context: context,
                        accumulator: &accumulator
                    )
                } else {
                    let folderGroupID = UUID()
                    let beforeCount = accumulator.groups.count
                    try parseSetsFolder(
                        at: child,
                        parentID: folderGroupID,
                        depth: depth + 1,
                        context: context,
                        accumulator: &accumulator
                    )
                    if accumulator.groups.count > beforeCount {
                        accumulator.groups.append(SnippetGroup(
                            id: folderGroupID,
                            name: child.lastPathComponent,
                            enabled: true,
                            snippets: [],
                            parentID: parentID
                        ))
                    }
                }
            } else if ext == "tyset" || ext == "typinator" {
                guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: child) else {
                    accumulator.skippedOversized += 1
                    let title = defaultSetName(from: child)
                    accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: title,
                        groupName: title,
                        severity: .skipped,
                        reason: .oversizedItem
                    ))
                    continue
                }
                try context.budget.consumeBytes(data.count, from: child)
                try parseFileData(
                    data,
                    fallbackName: defaultSetName(from: child),
                    sourcePath: child.path,
                    parentID: parentID,
                    attachments: BundleAttachments(),
                    context: context,
                    accumulator: &accumulator
                )
            }
        }
    }

    private static func parseDirectoryBundle(
        at bundleURL: URL,
        parentID: UUID?,
        depth: Int,
        context: ImportContext,
        accumulator: inout Accumulator
    ) throws {
        guard depth <= maxDirectoryDepth else {
            noteTooDeep(bundleURL.lastPathComponent, into: &accumulator)
            return
        }
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: bundleURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else {
            throw SnippetImporter.ImportError.malformedSource(bundleURL.path)
        }

        var attachments = BundleAttachments()
        var dataFiles: [URL] = []
        var subSetFiles: [URL] = []

        for case let child as URL in enumerator {
            guard !isIgnoredResourceFork(child.lastPathComponent) else { continue }
            try context.budget.registerFile(child)
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }

            let ext = child.pathExtension.lowercased()
            let baseName = child.lastPathComponent.lowercased()
            let stem = child.deletingPathExtension().lastPathComponent.lowercased()

            if values?.isDirectory == true {
                if ext == "rtfd",
                   let entries = try collectValidatedRTFDPackage(at: child, budget: context.budget) {
                    attachments.rtfdPackages[baseName] = entries
                    attachments.rtfdPackages[stem] = entries
                }
                continue
            }

            guard values?.isRegularFile == true else { continue }

            if ext == "rtf" || ext == "rtfd" {
                if let rtfData = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: child) {
                    try context.budget.consumeBytes(rtfData.count, from: child)
                    attachments.rtf[baseName] = rtfData
                    attachments.rtf[stem] = rtfData
                }
            } else if ImageAttachmentStore.supportedExtensions.contains(ext) {
                if let imageData = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: child) {
                    try context.budget.consumeBytes(imageData.count, from: child)
                    let payload = (data: imageData, ext: ext)
                    attachments.images[baseName] = payload
                    attachments.images[stem] = payload
                }
            } else if ext == "tyset" || ext == "typinator" {
                subSetFiles.append(child)
            } else if ext == "plist" || ext == "xml" || ext == "json" {
                dataFiles.append(child)
            }
        }

        let fallbackName = defaultSetName(from: bundleURL)
        let targets = subSetFiles.isEmpty ? dataFiles : subSetFiles
        guard !targets.isEmpty else {
            throw SnippetImporter.ImportError.malformedSource(bundleURL.path)
        }

        for fileURL in targets.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: fileURL) else {
                throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
            }
            try context.budget.consumeBytes(data.count, from: fileURL)
            let fileFallback = targets.count == 1 ? fallbackName : defaultSetName(from: fileURL)
            try parseFileData(
                data,
                fallbackName: fileFallback,
                sourcePath: fileURL.path,
                parentID: parentID,
                attachments: attachments,
                context: context,
                accumulator: &accumulator
            )
        }
    }

    /// Reads and validates an `.rtfd` directory package via `RichTextDocumentStore` while charging
    /// every member to `budget`. Validation failures return `nil` so referencing snippets fall back
    /// cleanly without aborting valid siblings; budget errors propagate.
    private static func collectValidatedRTFDPackage(
        at packageURL: URL,
        budget: SnippetImporter.ResourceBudget
    ) throws -> [String: Data]? {
        let entries: [String: Data]
        do {
            entries = try RichTextDocumentStore.readValidatedEntries(fromPackageAt: packageURL)
        } catch {
            return nil
        }

        for (name, data) in entries.sorted(by: { $0.key < $1.key }) {
            let memberURL = packageURL.appendingPathComponent(name, isDirectory: false)
            try budget.registerFile(memberURL)
            try budget.consumeBytes(data.count, from: memberURL)
        }
        return entries
    }

    // MARK: - File & Archive Parsing

    private static func parseFileData(
        _ data: Data,
        fallbackName: String,
        sourcePath: String,
        parentID: UUID?,
        attachments: BundleAttachments,
        context: ImportContext,
        accumulator: inout Accumulator
    ) throws {
        guard !data.isEmpty else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        if isZipSignature(data) {
            try parseZipArchive(
                data,
                fallbackName: fallbackName,
                sourcePath: sourcePath,
                parentID: parentID,
                context: context,
                accumulator: &accumulator
            )
            return
        }

        guard let parsedObject = parseStructuredObject(from: data) else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        let beforeSets = accumulator.parsedSetCount
        try parseStructuredRoot(
            parsedObject,
            fallbackName: fallbackName,
            sourcePath: sourcePath,
            parentID: parentID,
            attachments: attachments,
            context: context,
            accumulator: &accumulator
        )
        if accumulator.parsedSetCount == beforeSets {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }
    }

    private static func parseZipArchive(
        _ archiveData: Data,
        fallbackName: String,
        sourcePath: String,
        parentID: UUID?,
        context: ImportContext,
        accumulator: inout Accumulator
    ) throws {
        guard accumulator.archiveDepth < maxNestedArchiveDepth else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }
        accumulator.archiveDepth += 1
        defer { accumulator.archiveDepth -= 1 }
        let entries = try InMemoryZipReader.readEntries(
            from: archiveData,
            sourcePath: sourcePath,
            budget: context.budget
        )

        var attachments = BundleAttachments()
        var rawRTFDPackages: [String: [String: Data]] = [:]
        var setEntries: [InMemoryZipReader.Entry] = []

        for entry in entries {
            guard !isIgnoredResourceFork(entry.name), !entry.name.hasSuffix("/") else { continue }

            let components = entry.name.split(separator: "/").map(String.init)
            if let rtfdIndex = components.firstIndex(where: { $0.lowercased().hasSuffix(".rtfd") }),
               rtfdIndex + 1 < components.count {
                let packagePath = components[0...rtfdIndex].joined(separator: "/").lowercased()
                let memberName = components[(rtfdIndex + 1)...].joined(separator: "/")
                if !memberName.isEmpty {
                    rawRTFDPackages[packagePath, default: [:]][memberName] = entry.data
                }
                continue
            }

            let lowerName = entry.name.lowercased()
            let baseName = (entry.name as NSString).lastPathComponent.lowercased()
            let stem = (baseName as NSString).deletingPathExtension
            let ext = (baseName as NSString).pathExtension

            if ext == "rtf" || ext == "rtfd" {
                attachments.rtf[lowerName] = entry.data
                attachments.rtf[baseName] = entry.data
                attachments.rtf[stem] = entry.data
            } else if ImageAttachmentStore.supportedExtensions.contains(ext) {
                let payload = (data: entry.data, ext: ext)
                attachments.images[lowerName] = payload
                attachments.images[baseName] = payload
                attachments.images[stem] = payload
            } else if ext == "tyset"
                || ext == "typinator"
                || ext == "plist"
                || ext == "xml"
                || ext == "json" {
                setEntries.append(entry)
            }
        }

        for (packagePath, memberEntries) in rawRTFDPackages {
            attachments.rtfdPackages[packagePath] = memberEntries
            let baseName = (packagePath as NSString).lastPathComponent
            attachments.rtfdPackages[baseName] = memberEntries
            let stem = (baseName as NSString).deletingPathExtension
            attachments.rtfdPackages[stem] = memberEntries
        }

        guard !setEntries.isEmpty else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        var folderIDsByPath: [String: UUID] = [:]
        var createdFolders: [(id: UUID, name: String, parentID: UUID?)] = []

        func resolveParentID(for entryName: String) -> UUID? {
            let components = entryName.split(separator: "/").map(String.init)
            guard components.count > 1 else { return parentID }
            let dirComponents = Array(components.dropLast())
            var currentParent = parentID
            var runningPath = ""
            for component in dirComponents {
                runningPath = runningPath.isEmpty ? component : "\(runningPath)/\(component)"
                if let existing = folderIDsByPath[runningPath] {
                    currentParent = existing
                } else {
                    let newID = UUID()
                    folderIDsByPath[runningPath] = newID
                    createdFolders.append((id: newID, name: component, parentID: currentParent))
                    currentParent = newID
                }
            }
            return currentParent
        }

        let beforeSets = accumulator.parsedSetCount
        for entry in setEntries.sorted(by: { $0.name < $1.name }) {
            let entryParent = resolveParentID(for: entry.name)
            let entryFileName = (entry.name as NSString).lastPathComponent
            let entryStem = (entryFileName as NSString).deletingPathExtension
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let entryFallback = entryStem.isEmpty ? fallbackName : entryStem

            if isZipSignature(entry.data) {
                try parseZipArchive(
                    entry.data,
                    fallbackName: entryFallback,
                    sourcePath: sourcePath,
                    parentID: entryParent,
                    context: context,
                    accumulator: &accumulator
                )
            } else if let object = parseStructuredObject(from: entry.data) {
                try parseStructuredRoot(
                    object,
                    fallbackName: entryFallback,
                    sourcePath: sourcePath,
                    parentID: entryParent,
                    attachments: attachments,
                    context: context,
                    accumulator: &accumulator
                )
            } else {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }
        }

        guard accumulator.parsedSetCount > beforeSets else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        for folder in createdFolders {
            accumulator.groups.append(SnippetGroup(
                id: folder.id,
                name: folder.name,
                enabled: true,
                snippets: [],
                parentID: folder.parentID
            ))
        }
    }

    private static func parseStructuredRoot(
        _ object: Any,
        fallbackName: String,
        sourcePath: String,
        parentID: UUID?,
        attachments: BundleAttachments,
        context: ImportContext,
        accumulator: inout Accumulator
    ) throws {
        if let dict = object as? [String: Any] {
            if let nestedSets = arrayValue(in: dict, keys: nestedSetsKeys) as? [[String: Any]],
               arrayValue(in: dict, keys: itemsKeys) == nil {
                let containerName = firstNonEmptyString(in: dict, keys: setNameKeys)
                let containerParent: UUID?
                if let containerName, !containerName.isEmpty, nestedSets.count > 1 {
                    try context.budget.registerVirtualEntry("typinator-group:\(UUID().uuidString)")
                    let folderID = UUID()
                    accumulator.groups.append(SnippetGroup(
                        id: folderID,
                        name: containerName,
                        enabled: resolveEnabled(in: dict),
                        snippets: [],
                        parentID: parentID
                    ))
                    containerParent = folderID
                } else {
                    containerParent = parentID
                }
                for setDict in nestedSets {
                    try parseSetDictionary(
                        setDict,
                        fallbackName: fallbackName,
                        parentID: containerParent,
                        attachments: attachments,
                        context: context,
                        accumulator: &accumulator
                    )
                }
                return
            }

            if hasSetShape(dict) {
                try parseSetDictionary(
                    dict,
                    fallbackName: fallbackName,
                    parentID: parentID,
                    attachments: attachments,
                    context: context,
                    accumulator: &accumulator
                )
                return
            }
        } else if let array = object as? [[String: Any]] {
            if array.contains(where: { hasSetShape($0) && arrayValue(in: $0, keys: itemsKeys) != nil }) {
                for setDict in array {
                    try parseSetDictionary(
                        setDict,
                        fallbackName: fallbackName,
                        parentID: parentID,
                        attachments: attachments,
                        context: context,
                        accumulator: &accumulator
                    )
                }
                return
            }

            if !array.isEmpty, array.contains(where: { hasSnippetShape($0) }) {
                let syntheticSet: [String: Any] = [
                    "name": fallbackName,
                    "items": array
                ]
                try parseSetDictionary(
                    syntheticSet,
                    fallbackName: fallbackName,
                    parentID: parentID,
                    attachments: attachments,
                    context: context,
                    accumulator: &accumulator
                )
                return
            }
        }

        throw SnippetImporter.ImportError.malformedSource(sourcePath)
    }

    // MARK: - Set & Snippet Parsing

    private static func parseSetDictionary(
        _ dict: [String: Any],
        fallbackName: String,
        parentID: UUID?,
        attachments: BundleAttachments,
        context: ImportContext,
        accumulator: inout Accumulator
    ) throws {
        accumulator.parsedSetCount += 1
        // Every set becomes a group: charge it like a file so a document of empty sets
        // cannot create unbounded groups.
        try context.budget.registerVirtualEntry("typinator-set:\(UUID().uuidString)")

        let resolvedName = firstNonEmptyString(in: dict, keys: setNameKeys)
            ?? (fallbackName.isEmpty ? "Typinator" : fallbackName)
        let groupID = firstNonEmptyString(in: dict, keys: setUUIDKeys).flatMap(UUID.init(uuidString:)) ?? UUID()
        let isGroupEnabled = resolveEnabled(in: dict)
        if !isGroupEnabled {
            accumulator.disabledGroupCount += 1
        }

        let triggerPrefix = firstString(in: dict, keys: prefixKeys) ?? ""
        let triggerSuffix = firstString(in: dict, keys: suffixKeys) ?? ""

        let setCase = resolveCaseSettings(in: dict, fallbackCaseSensitive: false, fallbackPropagateCase: false)
        let groupCaseMode = CaseMatchingMode(
            isCaseSensitive: setCase.isCaseSensitive,
            propagateCase: setCase.propagateCase
        )
        let setDelimiterMode = resolveDelimiterMode(in: dict) ?? .immediate
        let setDelimiterSet = resolveDelimiterSet(in: dict)
        let groupPolicy = ExpansionPolicy(
            delimiterMode: setDelimiterMode,
            delimiterSet: setDelimiterSet
        )

        let appRules = extractAppRules(from: dict, groupName: resolvedName)
        accumulator.appScopedCount += appRules.includeApps.count + appRules.excludeApps.count
        accumulator.appRuleProposals.append(contentsOf: appRules.proposals)

        let rawItems = arrayValue(in: dict, keys: itemsKeys) ?? []
        try context.budget.consumeSnippets(rawItems.count)

        var snippets: [SnippetModel] = []
        snippets.reserveCapacity(rawItems.count)

        for case let raw as [String: Any] in rawItems {
            let abbreviation = (firstString(in: raw, keys: ["abbreviation", "trigger", "triggerKeyword", "shortcut"]) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (firstString(in: raw, keys: ["description", "label", "title", "name"]) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isSearchOnly = abbreviation.isEmpty

            let effectiveTrigger = isSearchOnly ? "" : (triggerPrefix + abbreviation + triggerSuffix)
            let plainText = firstString(in: raw, keys: ["expansion", "replacement", "plainText", "text", "value"]) ?? ""
            let itemKind = resolveItemKind(in: raw, plainText: plainText)
            let itemEnabled = resolveEnabled(in: raw)
            let itemCase = resolveCaseSettings(
                in: raw,
                fallbackCaseSensitive: setCase.isCaseSensitive,
                fallbackPropagateCase: setCase.propagateCase
            )
            let itemCaseMode = CaseMatchingMode(
                isCaseSensitive: itemCase.isCaseSensitive,
                propagateCase: itemCase.propagateCase
            )
            let snippetCaseModeOverride: CaseMatchingMode? = itemCaseMode == groupCaseMode ? nil : itemCaseMode
            let snippetDelimiterOverride = resolveDelimiterMode(in: raw)
            let requireWordBoundary = snippetDelimiterOverride?.requiresDelimiter ?? setDelimiterMode.requiresDelimiter
            let created = (raw["creationDate"] as? Date) ?? (raw["createdAt"] as? Date) ?? Date()
            let modified = (raw["modificationDate"] as? Date) ?? (raw["updatedAt"] as? Date) ?? created

            let initialTitle = label.isEmpty ? abbreviation : label

            let replacementText: String
            var isPlainText: Bool
            var contentFormat: SnippetModel.ContentFormat?
            var imagePath = ""
            var rtfdPath = ""
            var pendingPreparedRTFD: RichTextDocumentStore.PreparedDocument?
            var didDowngradeRichText = false
            var adaptedResult: DynamicPlaceholderAdapter.Result?

            // Picture snippets with valid raw image bytes import as managed image attachments;
            // picture items carrying RTFD/RTF data fall through to native RTFD handling below.
            var preparedPicture: ImageAttachmentStore.PreparedImage?
            if itemKind == .picture,
               let payload = resolvePicturePayload(in: raw, attachments: attachments) {
                preparedPicture = try? context.imageStore.prepareImage(
                    data: payload.data,
                    preferredExtension: payload.ext,
                    sourceDescription: initialTitle.isEmpty ? "Typinator picture" : initialTitle
                )
            }

            switch itemKind {
            case .plainText:
                let adapted = DynamicPlaceholderAdapter.adapt(plainText, dialect: .typinator)
                replacementText = adapted.text
                adaptedResult = adapted
                isPlainText = true
                contentFormat = nil

            case .picture where preparedPicture != nil:
                let adapted = DynamicPlaceholderAdapter.adapt(plainText, dialect: .typinator)
                replacementText = adapted.text
                adaptedResult = adapted
                isPlainText = true
                contentFormat = nil

            case .richText, .picture:
                let richSource = resolveRichTextSource(
                    in: raw,
                    plainText: plainText,
                    attachments: attachments
                )
                if let richSource,
                   let preparedResult = decodeAndPrepareRTFD(from: richSource) {
                    pendingPreparedRTFD = preparedResult.prepared
                    if preparedResult.prepared.plainTextFallback.isEmpty,
                       !plainText.isEmpty,
                       !plainText.hasPrefix("{\\rtf") {
                        let fallbackAdapted = DynamicPlaceholderAdapter.adapt(plainText, dialect: .typinator)
                        replacementText = fallbackAdapted.text
                        adaptedResult = preparedResult.adapted.nodes.isEmpty
                            ? fallbackAdapted
                            : preparedResult.adapted
                    } else {
                        replacementText = preparedResult.prepared.plainTextFallback
                        adaptedResult = preparedResult.adapted
                    }
                    isPlainText = false
                    contentFormat = .rtfd
                } else if itemKind == .richText,
                          let fallbackRTFData = rawRTFDataForMarkdownFallback(from: richSource),
                          let markdown = MarkdownImportConverter.rtfToMarkdown(fallbackRTFData) {
                    let adapted = DynamicPlaceholderAdapter.adapt(markdown, dialect: .typinator)
                    replacementText = adapted.text
                    adaptedResult = adapted
                    isPlainText = false
                    contentFormat = .markdown
                    didDowngradeRichText = true
                } else {
                    let fallbackPlain = plainText.hasPrefix("{\\rtf") ? "" : plainText
                    let adapted = DynamicPlaceholderAdapter.adapt(fallbackPlain, dialect: .typinator)
                    replacementText = adapted.text
                    adaptedResult = adapted
                    isPlainText = true
                    contentFormat = nil
                    didDowngradeRichText = true
                }

            case .script:
                let scriptBody = firstString(in: raw, keys: ["script", "command", "expansion", "plainText", "text"]) ?? plainText
                replacementText = TEImporter.makeExecutableMacroToken(command: scriptBody)
                isPlainText = true
                contentFormat = nil

            case .appleScript:
                let scriptBody = firstString(in: raw, keys: ["script", "command", "expansion", "plainText", "text"]) ?? plainText
                replacementText = TEImporter.makeExecutableMacroToken(command: "applescript:\(scriptBody)")
                isPlainText = true
                contentFormat = nil
            }

            let hasEmptyBody = replacementText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && preparedPicture == nil
                && pendingPreparedRTFD == nil
            if isSearchOnly && hasEmptyBody {
                accumulator.skippedEmptyAbbrev += 1
                accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: label,
                    groupName: resolvedName,
                    severity: .skipped,
                    reason: .missingTrigger
                ))
                continue
            }

            let title = label.isEmpty
                ? (abbreviation.isEmpty ? RaycastJSONImporter.derivedTitle(from: replacementText) : abbreviation)
                : label

            if SnippetImporter.SnippetImportLimits.isOversized(
                trigger: effectiveTrigger,
                replacement: replacementText
            ) {
                accumulator.skippedOversized += 1
                accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: effectiveTrigger,
                    title: title,
                    groupName: resolvedName,
                    severity: .skipped,
                    reason: .oversizedItem
                ))
                continue
            }

            if let preparedPicture {
                let staged = SnippetImporter.StagedAttachment(
                    token: "devtype-import-stage:\(UUID().uuidString)",
                    image: preparedPicture
                )
                accumulator.stagedAttachments.append(staged)
                imagePath = staged.token
            } else if let prepared = pendingPreparedRTFD {
                if context.stageRichTextDocuments {
                    let token = "__staged_rtfd__\(UUID().uuidString)"
                    accumulator.stagedRichTextDocuments.append(
                        SnippetImporter.StagedRichTextDocument(token: token, document: prepared)
                    )
                    rtfdPath = token
                } else {
                    let targetStore = context.richTextStore ?? .shared
                    do {
                        rtfdPath = try targetStore.save(prepared: prepared)
                    } catch {
                        rtfdPath = ""
                        isPlainText = true
                        contentFormat = nil
                        didDowngradeRichText = true
                    }
                }
            }

            // A search-only snippet has no typed trigger, so there is no word boundary to report.
            if requireWordBoundary, !effectiveTrigger.isEmpty {
                accumulator.wordBoundaryCount += 1
            }

            let snippet = SnippetModel(
                title: title,
                label: label,
                triggerKeyword: abbreviation,
                replacementText: replacementText,
                isCaseSensitive: itemCaseMode.isCaseSensitive,
                propagateCase: itemCaseMode.propagateCase,
                caseModeOverride: snippetCaseModeOverride,
                requireWordBoundary: requireWordBoundary,
                delimiterModeOverride: snippetDelimiterOverride,
                isPlainText: isPlainText,
                contentFormat: contentFormat,
                enabled: itemEnabled,
                imagePath: imagePath,
                rtfdPath: rtfdPath,
                createdAt: created,
                updatedAt: modified,
                invocationMode: isSearchOnly ? .searchOnly : .typedAndSearch
            )
            snippets.append(snippet)
            accumulator.snippetCount += 1

            if !imagePath.isEmpty {
                accumulator.imageCount += 1
            } else if contentFormat == .rtfd || didDowngradeRichText {
                accumulator.richTextCount += 1
            }

            let isScriptItem = itemKind == .script || itemKind == .appleScript
            let hasInlineScript = adaptedResult?.hasExecutableScript == true
                || !ScriptMacroExtractor.extract(from: replacementText).isEmpty
            if isScriptItem || hasInlineScript {
                accumulator.scriptCount += 1
                accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: effectiveTrigger,
                    title: title,
                    groupName: resolvedName,
                    severity: .needsReview,
                    reason: .executableRequiresApproval,
                    snippetID: snippet.id
                ))
            }

            if didDowngradeRichText {
                accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: effectiveTrigger,
                    title: title,
                    groupName: resolvedName,
                    severity: .downgraded,
                    reason: .richTextDowngraded,
                    snippetID: snippet.id
                ))
            }

            if snippet.propagateCase {
                accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: effectiveTrigger,
                    title: title,
                    groupName: resolvedName,
                    severity: .translated,
                    reason: .caseAdaptationPreserved,
                    snippetID: snippet.id
                ))
            }

            if let adapted = adaptedResult {
                var seenUnsupportedTokens: Set<String> = []
                for node in adapted.unsupportedNodes where seenUnsupportedTokens.insert(node.rawToken).inserted {
                    accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: effectiveTrigger,
                        title: title,
                        groupName: resolvedName,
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
                        title: title,
                        groupName: resolvedName,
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
                        title: title,
                        groupName: resolvedName,
                        severity: .translated,
                        reason: .placeholderTranslated,
                        snippetID: snippet.id,
                        beforePreview: adapted.originalText,
                        afterPreview: adapted.text
                    ))
                }
            }

            accumulator.diagnostics.append(contentsOf: SnippetImporter.keyMacroDiagnostics(
                for: snippet,
                groupName: resolvedName
            ))
        }

        accumulator.groups.append(SnippetGroup(
            id: groupID,
            name: resolvedName,
            enabled: isGroupEnabled,
            includeApps: appRules.includeApps,
            excludeApps: appRules.excludeApps,
            expansionPolicy: groupPolicy,
            caseMode: groupCaseMode,
            snippets: snippets,
            parentID: parentID,
            triggerPrefix: triggerPrefix,
            triggerSuffix: triggerSuffix
        ))

        if let subSets = arrayValue(in: dict, keys: nestedSetsKeys) as? [[String: Any]], !subSets.isEmpty {
            guard accumulator.setDepth < maxSetNestingDepth else {
                noteTooDeep(resolvedName, into: &accumulator)
                return
            }
            accumulator.setDepth += 1
            defer { accumulator.setDepth -= 1 }
            for subSet in subSets {
                try parseSetDictionary(
                    subSet,
                    fallbackName: fallbackName,
                    parentID: groupID,
                    attachments: attachments,
                    context: context,
                    accumulator: &accumulator
                )
            }
        }
    }

    // MARK: - App Rules

    private struct ExtractedAppRules {
        var includeApps: [String] = []
        var excludeApps: [String] = []
        var proposals: [SnippetImporter.AppRuleProposal] = []
    }

    private static func extractAppRules(from dict: [String: Any], groupName: String) -> ExtractedAppRules {
        var result = ExtractedAppRules()

        let explicitIncludes = arrayValue(in: dict, keys: ["includeApps", "onlyInApps", "allowedApps"]) ?? []
        let explicitExcludes = arrayValue(in: dict, keys: ["excludeApps", "exceptInApps", "excludedApps"]) ?? []

        for entry in explicitIncludes {
            applyAppRuleEntry(entry, isExclusion: false, groupName: groupName, into: &result)
        }
        for entry in explicitExcludes {
            applyAppRuleEntry(entry, isExclusion: true, groupName: groupName, into: &result)
        }

        if let mode = resolveAppFilterMode(in: dict),
           let apps = arrayValue(in: dict, keys: ["apps", "applications", "targetApps", "appIdentifiers", "bundleIdentifiers"]) {
            let isExclusion = (mode == .exclude)
            for entry in apps {
                applyAppRuleEntry(entry, isExclusion: isExclusion, groupName: groupName, into: &result)
            }
        }

        return result
    }

    private enum AppFilterMode {
        case include
        case exclude
    }

    private static func resolveAppFilterMode(in dict: [String: Any]) -> AppFilterMode? {
        let keys = ["appFilterMode", "applicationFilterMode", "appsMode", "applicationMode"]
        for key in keys {
            if let str = dict[key] as? String {
                switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "include", "only", "onlyin", "activein", "allow", "whitelist":
                    return .include
                case "exclude", "except", "exceptin", "inactivein", "block", "blacklist":
                    return .exclude
                default:
                    continue
                }
            }
            if let intVal = intValue(in: dict, keys: [key]) {
                if intVal == 1 { return .include }
                if intVal == 2 { return .exclude }
            }
        }
        return nil
    }

    private static func applyAppRuleEntry(
        _ entry: Any,
        isExclusion: Bool,
        groupName: String,
        into result: inout ExtractedAppRules
    ) {
        var bundleCandidate: String?
        var execCandidate: String?
        var displayToken: String?

        if let rawString = entry as? String {
            let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            bundleCandidate = trimmed
            execCandidate = trimmed
            displayToken = trimmed
        } else if let appDict = entry as? [String: Any] {
            bundleCandidate = firstNonEmptyString(in: appDict, keys: ["bundleIdentifier", "bundleID", "bundleId", "identifier"])
            execCandidate = firstNonEmptyString(in: appDict, keys: ["path", "executable", "name", "appName"])
            displayToken = firstNonEmptyString(in: appDict, keys: ["name", "appName", "bundleIdentifier", "bundleID", "path"])
        } else {
            return
        }

        if let resolvedBundleID = EspansoAppResolver.resolveBundleID(
            filterExec: execCandidate,
            filterClass: bundleCandidate
        ) {
            if isExclusion {
                if !result.excludeApps.contains(where: { $0.caseInsensitiveCompare(resolvedBundleID) == .orderedSame }) {
                    result.excludeApps.append(resolvedBundleID)
                }
            } else if !result.includeApps.contains(where: { $0.caseInsensitiveCompare(resolvedBundleID) == .orderedSame }) {
                result.includeApps.append(resolvedBundleID)
            }
            return
        }

        guard let unresolvedName = displayToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !unresolvedName.isEmpty else {
            return
        }

        result.proposals.append(SnippetImporter.AppRuleProposal(
            configName: groupName,
            filterExec: unresolvedName,
            disablesExpansion: isExclusion,
            resolvedBundleIDs: [],
            affectedGroupNames: [groupName],
            status: .unresolved,
            applyGlobalMute: false
        ))
    }

    // MARK: - Metadata & Field Helpers

    private static func resolveItemKind(in dict: [String: Any], plainText: String) -> ItemKind {
        let typeKeys = ["type", "kind", "itemType", "snippetType"]
        for key in typeKeys {
            if let str = dict[key] as? String {
                switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "plaintext", "plain", "text":
                    return .plainText
                case "richtext", "rtf", "formatted":
                    return .richText
                case "applescript":
                    return .appleScript
                case "script", "shell", "shellscript", "bash", "python", "perl":
                    return .script
                case "picture", "image":
                    return .picture
                default:
                    break
                }
            }
            if let num = intValue(in: dict, keys: [key]) {
                switch num {
                case 0: return .plainText
                case 1: return .richText
                case 2: return .script
                case 3: return .appleScript
                case 4: return .picture
                default: break
                }
            }
        }

        if dict["rtfData"] != nil
            || dict["rtf"] != nil
            || dict["richText"] != nil
            || dict["rtfFile"] != nil
            || dict["rtfPath"] != nil
            || dict["rtfdData"] != nil
            || dict["rtfd"] != nil
            || dict["rtfdFile"] != nil
            || dict["rtfdPath"] != nil {
            return .richText
        }
        if dict["pictureData"] != nil
            || dict["imageData"] != nil
            || dict["imageFile"] != nil
            || dict["imagePath"] != nil
            || dict["pictureFile"] != nil
            || dict["picturePath"] != nil
            || dict["pngData"] != nil
            || dict["tiffData"] != nil {
            return .picture
        }
        if plainText.hasPrefix("{\\rtf") {
            return .richText
        }
        return .plainText
    }

    private static let pictureKeys = [
        "pictureData",
        "imageData",
        "picture",
        "image",
        "tiffData",
        "pngData",
        "imageFile",
        "imagePath",
        "pictureFile",
        "picturePath",
        "file",
        "attachment",
        "richText"
    ]

    private static func resolvePicturePayload(
        in dict: [String: Any],
        attachments: BundleAttachments
    ) -> (data: Data, ext: String)? {
        for key in pictureKeys {
            if let data = dict[key] as? Data, !data.isEmpty,
               let ext = TEImporter.detectImageExtension(for: data) {
                return (data, ext)
            }
            if let rawString = dict[key] as? String {
                let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if let attachment = lookupAttachment(trimmed, in: attachments.images) {
                    let ext = TEImporter.detectImageExtension(for: attachment.data) ?? attachment.ext
                    return (attachment.data, ext)
                }
                if let decoded = decodeBase64Image(trimmed),
                   let ext = TEImporter.detectImageExtension(for: decoded) {
                    return (decoded, ext)
                }
            }
        }
        return nil
    }

    private static func decodeBase64Image(_ encoded: String) -> Data? {
        var payload = encoded
        if payload.lowercased().hasPrefix("data:image/"),
           let range = payload.range(of: ";base64,", options: .caseInsensitive) {
            payload = String(payload[range.upperBound...])
        }
        guard let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
              !data.isEmpty else {
            return nil
        }
        return data
    }

    private static func resolveRichTextSource(
        in dict: [String: Any],
        plainText: String,
        attachments: BundleAttachments
    ) -> ResolvedRichTextSource? {
        for key in ["rtfdData", "rtfd", "rtfdFile", "rtfdPath"] {
            if let data = dict[key] as? Data, !data.isEmpty {
                return .rawData(data)
            }
            if let str = dict[key] as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if let entries = lookupAttachment(trimmed, in: attachments.rtfdPackages) {
                    return .rtfdPackageEntries(entries)
                }
                if let data = lookupAttachment(trimmed, in: attachments.rtf) {
                    return .rawData(data)
                }
            }
        }

        for key in ["rtfData", "rtf", "richText"] {
            if let data = dict[key] as? Data, !data.isEmpty {
                return .rawData(data)
            }
            if let str = dict[key] as? String, !str.isEmpty {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if let entries = lookupAttachment(trimmed, in: attachments.rtfdPackages) {
                    return .rtfdPackageEntries(entries)
                }
                if let attachment = lookupAttachment(trimmed, in: attachments.rtf) {
                    return .rawData(attachment)
                }
                return .rawData(Data(str.utf8))
            }
        }

        if let fileRef = firstNonEmptyString(in: dict, keys: ["rtfFile", "rtfPath"]) {
            if let entries = lookupAttachment(fileRef, in: attachments.rtfdPackages) {
                return .rtfdPackageEntries(entries)
            }
            if let attachment = lookupAttachment(fileRef, in: attachments.rtf) {
                return .rawData(attachment)
            }
        }

        if plainText.hasPrefix("{\\rtf") {
            return .rawData(Data(plainText.utf8))
        }
        return nil
    }

    private static func lookupAttachment<T>(_ reference: String, in map: [String: T]) -> T? {
        let lower = reference.lowercased()
        if let match = map[lower] {
            return match
        }
        let base = (reference as NSString).lastPathComponent.lowercased()
        if let match = map[base] {
            return match
        }
        let stem = (base as NSString).deletingPathExtension
        return map[stem]
    }

    private static func decodeAndPrepareRTFD(
        from source: ResolvedRichTextSource
    ) -> (prepared: RichTextDocumentStore.PreparedDocument, adapted: DynamicPlaceholderAdapter.Result)? {
        let decodedAttributed: NSAttributedString?
        switch source {
        case .rtfdPackageEntries(let entries):
            guard let validated = try? RichTextDocumentStore.prepareDocument(fromPackageEntries: entries) else {
                return nil
            }
            decodedAttributed = RichTextDocumentStore.buildAttributedString(fromValidatedEntries: validated.entries)

        case .rawData(let data):
            if let rtfd = NSAttributedString(rtfd: data, documentAttributes: nil) {
                decodedAttributed = rtfd
            } else if let rtf = NSAttributedString(rtf: data, documentAttributes: nil) {
                decodedAttributed = rtf
            } else {
                decodedAttributed = nil
            }
        }

        guard let decodedAttributed else { return nil }
        let (translatedAttributed, adapted) = DynamicPlaceholderAdapter.adapt(
            decodedAttributed,
            dialect: .typinator
        )
        guard let prepared = try? RichTextDocumentStore.prepareDocument(from: translatedAttributed) else {
            return nil
        }
        return (prepared, adapted)
    }

    private static func rawRTFDataForMarkdownFallback(from source: ResolvedRichTextSource?) -> Data? {
        switch source {
        case .rawData(let data):
            return data
        case .rtfdPackageEntries(let entries):
            return entries[RichTextDocumentStore.rtfBodyFileName]
        case nil:
            return nil
        }
    }

    private static func resolveCaseSettings(
        in dict: [String: Any],
        fallbackCaseSensitive: Bool,
        fallbackPropagateCase: Bool
    ) -> (isCaseSensitive: Bool, propagateCase: Bool) {
        var isCaseSensitive = fallbackCaseSensitive
        var propagateCase = fallbackPropagateCase

        for key in caseModeKeys {
            if let str = dict[key] as? String {
                switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "casesensitive", "sensitive", "exact":
                    isCaseSensitive = true
                    propagateCase = false
                case "adaptcase", "adapt", "propagatecase", "autocase", "matchcase":
                    isCaseSensitive = false
                    propagateCase = true
                case "caseinsensitive", "insensitive", "ignorecase":
                    isCaseSensitive = false
                    propagateCase = false
                default:
                    break
                }
            } else if let num = intValue(in: dict, keys: [key]) {
                switch num {
                case 0:
                    isCaseSensitive = true
                    propagateCase = false
                case 1:
                    isCaseSensitive = false
                    propagateCase = true
                case 2:
                    isCaseSensitive = false
                    propagateCase = false
                default:
                    break
                }
            }
        }

        if let explicitSensitive = boolValue(in: dict, keys: ["caseSensitive", "isCaseSensitive"]) {
            isCaseSensitive = explicitSensitive
            if explicitSensitive {
                propagateCase = false
            }
        }
        if let explicitPropagate = boolValue(in: dict, keys: propagateCaseKeys) {
            propagateCase = explicitPropagate
            if explicitPropagate {
                isCaseSensitive = false
            }
        }
        return (isCaseSensitive, propagateCase)
    }

    private static func resolveDelimiterMode(in dict: [String: Any]) -> ExpansionDelimiterMode? {
        for key in delimiterModeKeys {
            if let str = dict[key] as? String {
                switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "immediate", "anycharacter", "anywhere", "none":
                    return .immediate
                case "keepdelimiter", "keep", "wordboundary", "delimiter", "afterword":
                    return .keepDelimiter
                case "abandondelimiter", "abandon", "consume", "swallow":
                    return .abandonDelimiter
                default:
                    break
                }
            } else if let num = intValue(in: dict, keys: [key]) {
                switch num {
                case 0: return .immediate
                case 1: return .keepDelimiter
                case 2: return .abandonDelimiter
                default: break
                }
            }
        }

        if let immediate = boolValue(in: dict, keys: ["expandImmediately", "immediate"]) {
            return immediate ? .immediate : .keepDelimiter
        }
        if let wholeWord = boolValue(in: dict, keys: ["wholeWord", "requireWordBoundary", "wordBoundary"]) {
            return wholeWord ? .keepDelimiter : .immediate
        }
        return nil
    }

    private static func resolveDelimiterSet(in dict: [String: Any]) -> DelimiterSet {
        if let custom = firstNonEmptyString(in: dict, keys: ["customDelimiters", "delimiterCharacters"]) {
            return .custom(custom)
        }
        if let str = firstNonEmptyString(in: dict, keys: ["delimiterSet", "delimiters"]) {
            switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "whitespace", "whitespaceonly":
                return .whitespaceOnly
            case "allnonword", "nonword", "default":
                return .allNonWord
            default:
                return .custom(str)
            }
        }
        return .allNonWord
    }

    private static func resolveEnabled(in dict: [String: Any]) -> Bool {
        if let enabled = boolValue(in: dict, keys: enabledKeys) { return enabled }
        if let disabled = boolValue(in: dict, keys: disabledKeys) { return !disabled }
        return true
    }

    private static func hasSetShape(_ dict: [String: Any]) -> Bool {
        if arrayValue(in: dict, keys: itemsKeys) != nil { return true }
        if arrayValue(in: dict, keys: nestedSetsKeys) != nil { return true }
        return firstNonEmptyString(in: dict, keys: setNameKeys) != nil
    }

    private static func hasSnippetShape(_ dict: [String: Any]) -> Bool {
        dict["abbreviation"] != nil
            || dict["trigger"] != nil
            || dict["triggerKeyword"] != nil
            || dict["shortcut"] != nil
            || dict["expansion"] != nil
            || dict["replacement"] != nil
            || dict["plainText"] != nil
    }

    private static func parseStructuredObject(from data: Data) -> Any? {
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            return plist
        }
        if let json = try? JSONSerialization.jsonObject(with: data, options: []) {
            return json
        }
        return nil
    }

    private static func isZipSignature(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let b0 = data[data.startIndex]
        let b1 = data[data.index(data.startIndex, offsetBy: 1)]
        let b2 = data[data.index(data.startIndex, offsetBy: 2)]
        let b3 = data[data.index(data.startIndex, offsetBy: 3)]
        guard b0 == 0x50, b1 == 0x4B else { return false }
        return (b2 == 0x03 && b3 == 0x04)
            || (b2 == 0x05 && b3 == 0x06)
            || (b2 == 0x07 && b3 == 0x08)
    }

    private static func isIgnoredResourceFork(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        if components.contains("__MACOSX") { return true }
        if components.contains(where: { $0.hasPrefix("._") }) { return true }
        return false
    }

    private static func defaultSetName(from url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? "Typinator" : stem
    }

    private static func firstString(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                return value
            }
        }
        return nil
    }

    private static func firstNonEmptyString(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func arrayValue(in dict: [String: Any], keys: [String]) -> [Any]? {
        for key in keys {
            if let value = dict[key] as? [Any] {
                return value
            }
        }
        return nil
    }

    private static func intValue(in dict: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let value = dict[key] as? Int { return value }
            if let number = dict[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                return number.intValue
            }
        }
        return nil
    }

    private static func boolValue(in dict: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            if let value = dict[key] as? Bool { return value }
            if let number = dict[key] as? NSNumber { return number.boolValue }
        }
        return nil
    }
}
