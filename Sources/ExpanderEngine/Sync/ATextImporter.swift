import AppKit
import Foundation

/// Imports snippet libraries from native aText `.atext` backups and local aText data folders
/// safely in memory, preserving group hierarchies, enabled states, trigger affixes, case rules,
/// delimiter policies, rich-text `.rtfd` attachments, embedded images, script review diagnostics,
/// dynamic placeholder translations, and per-group app rules.
public enum ATextImporter {

    // MARK: - Result

    public struct ImportResult: Equatable {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var richTextCount: Int
        public var imageCount: Int
        public var scriptCount: Int
        public var skippedEmptyAbbrev: Int
        public var disabledGroupCount: Int
        public var wordBoundaryCount: Int
        public var appScopedCount: Int
        public var skippedOversized: Int
        public var sourcePath: String
        public var diagnostics: [SnippetImporter.ImportDiagnostic]
        public var appRuleProposals: [SnippetImporter.AppRuleProposal]
        /// Validated in-memory image payloads waiting for `SnippetImporter.ImportPlan` promotion.
        var stagedAttachments: [SnippetImporter.StagedAttachment]
        /// Prepared `.rtfd` documents waiting for `SnippetImporter.ImportPlan` promotion.
        var stagedRichTextDocuments: [SnippetImporter.StagedRichTextDocument]

        init(
            groups: [SnippetGroup],
            snippetCount: Int,
            richTextCount: Int = 0,
            imageCount: Int = 0,
            scriptCount: Int = 0,
            skippedEmptyAbbrev: Int = 0,
            disabledGroupCount: Int = 0,
            wordBoundaryCount: Int = 0,
            appScopedCount: Int = 0,
            skippedOversized: Int = 0,
            sourcePath: String,
            diagnostics: [SnippetImporter.ImportDiagnostic] = [],
            appRuleProposals: [SnippetImporter.AppRuleProposal] = [],
            stagedAttachments: [SnippetImporter.StagedAttachment] = [],
            stagedRichTextDocuments: [SnippetImporter.StagedRichTextDocument] = []
        ) {
            self.groups = groups
            self.snippetCount = snippetCount
            self.richTextCount = richTextCount
            self.imageCount = imageCount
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

    // MARK: - Internal Models & Limits

    private enum ItemKind: Equatable {
        case plainText
        case richText
        case script
        case appleScript
        case picture
    }

    private struct SidecarAttachments {
        var rtfFiles: [String: Data] = [:]
        var rtfdPackages: [String: [String: Data]] = [:]
        var imageFiles: [String: (data: Data, fileExtension: String)] = [:]
    }

    private struct Accumulator {
        var groups: [SnippetGroup] = []
        var snippetCount = 0
        var richTextCount = 0
        var imageCount = 0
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
        var parsedGroupCount = 0
        var archiveDepth = 0
        var groupDepth = 0
    }

    private static let maxDirectoryDepth = 16
    static let maxNestedArchiveDepth = 4
    static let maxGroupNestingDepth = 16

    private static let groupNameKeys = ["name", "groupName", "title", "label"]
    private static let groupUUIDKeys = ["uuid", "uuidString", "id"]
    private static let parentUUIDKeys = ["parentID", "parentUUID", "parentId", "parent"]
    private static let enabledKeys = ["enabled", "isEnabled", "active"]
    private static let disabledKeys = ["disabled", "isDisabled"]
    private static let prefixKeys = ["prefix", "abbreviationPrefix", "triggerPrefix"]
    private static let suffixKeys = ["suffix", "abbreviationSuffix", "triggerSuffix"]
    private static let itemsKeys = ["items", "snippets", "abbreviations", "expansions", "entries"]
    private static let nestedGroupsKeys = ["groups", "subgroups", "subGroups", "folders", "children", "sets"]
    private static let delimiterModeKeys = ["delimiterMode", "expansionMode", "expandAfterMode", "expandMode", "triggerMode"]
    private static let caseModeKeys = ["caseMode", "caseMatching", "abbreviationMode", "caseSensitivity"]
    private static let propagateCaseKeys = ["propagateCase", "adaptCase", "autoCapitalize", "matchCase"]
    private static let pictureDataKeys = [
        "imageData", "pictureData", "image", "picture", "pngData", "tiffData"
    ]
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "tiff", "tif", "bmp", "webp", "heic"
    ]
    private static let heicBrands: Set<String> = [
        "heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs", "mif1", "msf1"
    ]

    // MARK: - Auto-Detection

    /// Lightweight directory existence checks for local aText data folders.
    /// Safe to call on the main thread: performs only cheap `fileExists` directory checks
    /// without enumerating or opening database contents.
    public static func detectDataFolders(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        let candidates: [URL] = [
            homeDirectory.appendingPathComponent(
                "Library/Application Support/com.trankynam.aText",
                isDirectory: true
            ),
            homeDirectory.appendingPathComponent(
                "Library/Containers/com.trankynam.aText/Data/Library/Application Support/com.trankynam.aText",
                isDirectory: true
            ),
            homeDirectory.appendingPathComponent(
                "Library/Group Containers/group.com.trankynam.aText",
                isDirectory: true
            ),
            homeDirectory.appendingPathComponent(
                "Library/Application Support/aText",
                isDirectory: true
            )
        ]

        let fm = FileManager.default
        var seen: Set<String> = []
        var found: [URL] = []
        for candidate in candidates {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir),
                  isDir.boolValue else {
                continue
            }
            let key = candidate.standardizedFileURL.path
            if seen.insert(key).inserted {
                found.append(candidate)
            }
        }
        return found
    }

    // MARK: - Entry Points

    public static func importFrom(
        _ url: URL,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore? = nil,
        limits: SnippetImporter.ResourceLimits = .production,
        stageAttachments: Bool = false,
        stageRichTextDocuments: Bool = false
    ) throws -> ImportResult {
        try importFrom(
            url,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: SnippetImporter.ResourceBudget(limits: limits),
            stageAttachments: stageAttachments,
            stageRichTextDocuments: stageRichTextDocuments
        )
    }

    static func importFrom(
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

        var acc = Accumulator()
        if !isDir.boolValue {
            try budget.registerFile(url)
            guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
                throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
            }
            try budget.consumeBytes(data.count, from: url)
            let fallbackName = defaultGroupName(from: url)
            try parseFileData(
                data,
                fallbackName: fallbackName,
                sourcePath: url.path,
                parentID: nil,
                attachments: SidecarAttachments(),
                imageStore: imageStore,
                richTextStore: richTextStore,
                stageAttachments: stageAttachments,
                stageRichTextDocuments: stageRichTextDocuments,
                budget: budget,
                accumulator: &acc
            )
        } else {
            try parseDirectory(
                at: url,
                parentID: nil,
                depth: 0,
                imageStore: imageStore,
                richTextStore: richTextStore,
                stageAttachments: stageAttachments,
                stageRichTextDocuments: stageRichTextDocuments,
                budget: budget,
                accumulator: &acc
            )
            guard acc.parsedGroupCount > 0 else {
                throw SnippetImporter.ImportError.malformedSource(url.path)
            }
        }

        acc.groups.sort { lhs, rhs in
            if lhs.parentID == nil && rhs.parentID != nil { return true }
            if lhs.parentID != nil && rhs.parentID == nil { return false }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        return ImportResult(
            groups: acc.groups,
            snippetCount: acc.snippetCount,
            richTextCount: acc.richTextCount,
            imageCount: acc.imageCount,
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

    // MARK: - Container Parsing

    private static func parseDirectory(
        at folderURL: URL,
        parentID: UUID?,
        depth: Int,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore?,
        stageAttachments: Bool,
        stageRichTextDocuments: Bool,
        budget: SnippetImporter.ResourceBudget,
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
            try budget.registerFile(child)
            children.append(child)
        }
        children.sort {
            $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
        }

        var aTextFiles: [URL] = []
        var manifestFiles: [URL] = []
        var subdirectories: [URL] = []
        var attachments = SidecarAttachments()

        for child in children {
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            if isIgnoredResourceFork(child.lastPathComponent) { continue }

            let ext = child.pathExtension.lowercased()
            let isDirectory = values?.isDirectory == true

            if isDirectory {
                if ext == "rtfd" {
                    try collectRTFDDirectory(at: child, into: &attachments, budget: budget)
                } else {
                    subdirectories.append(child)
                }
            } else if values?.isRegularFile == true {
                if ext == "atext" {
                    aTextFiles.append(child)
                } else if ext == "plist" || ext == "json" {
                    manifestFiles.append(child)
                } else if ext == "rtf" {
                    try collectSidecarRTFFile(at: child, into: &attachments, budget: budget)
                } else if imageExtensions.contains(ext) {
                    try collectSidecarImageFile(at: child, fileExtension: ext, into: &attachments, budget: budget)
                }
            }
        }

        for file in aTextFiles {
            guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: file) else {
                throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
            }
            try budget.consumeBytes(data.count, from: file)
            try parseFileData(
                data,
                fallbackName: defaultGroupName(from: file),
                sourcePath: file.path,
                parentID: parentID,
                attachments: attachments,
                imageStore: imageStore,
                richTextStore: richTextStore,
                stageAttachments: stageAttachments,
                stageRichTextDocuments: stageRichTextDocuments,
                budget: budget,
                accumulator: &accumulator
            )
        }

        if aTextFiles.isEmpty {
            for manifest in manifestFiles {
                guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: manifest) else {
                    throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
                }
                try budget.consumeBytes(data.count, from: manifest)
                if let object = parseStructuredObject(from: data) {
                    try parseStructuredRoot(
                        object,
                        fallbackName: defaultGroupName(from: folderURL),
                        sourcePath: manifest.path,
                        parentID: parentID,
                        attachments: attachments,
                        imageStore: imageStore,
                        richTextStore: richTextStore,
                        stageAttachments: stageAttachments,
                        stageRichTextDocuments: stageRichTextDocuments,
                        budget: budget,
                        accumulator: &accumulator
                    )
                }
            }
        }

        for subdir in subdirectories {
            try parseDirectory(
                at: subdir,
                parentID: parentID,
                depth: depth + 1,
                imageStore: imageStore,
                richTextStore: richTextStore,
                stageAttachments: stageAttachments,
                stageRichTextDocuments: stageRichTextDocuments,
                budget: budget,
                accumulator: &accumulator
            )
        }
    }

    private static func collectSidecarRTFFile(
        at url: URL,
        into attachments: inout SidecarAttachments,
        budget: SnippetImporter.ResourceBudget
    ) throws {
        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
        }
        try budget.consumeBytes(data.count, from: url)
        attachments.rtfFiles[url.lastPathComponent.lowercased()] = data
    }

    private static func collectSidecarImageFile(
        at url: URL,
        fileExtension: String,
        into attachments: inout SidecarAttachments,
        budget: SnippetImporter.ResourceBudget
    ) throws {
        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
        }
        try budget.consumeBytes(data.count, from: url)
        let normalizedExt = fileExtension == "tif" ? "tiff" : fileExtension
        attachments.imageFiles[url.lastPathComponent.lowercased()] = (data, normalizedExt)
    }

    private static func collectRTFDDirectory(
        at rtfdURL: URL,
        into attachments: inout SidecarAttachments,
        budget: SnippetImporter.ResourceBudget
    ) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rtfdURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else {
            return
        }
        var entries: [String: Data] = [:]
        for case let child as URL in enumerator {
            try budget.registerFile(child)
            let values = try? child.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true || values?.isRegularFile != true { continue }
            guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: child) else {
                throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
            }
            try budget.consumeBytes(data.count, from: child)
            entries[child.lastPathComponent] = data
        }
        if !entries.isEmpty {
            attachments.rtfdPackages[rtfdURL.lastPathComponent.lowercased()] = entries
        }
    }

    private static func parseFileData(
        _ data: Data,
        fallbackName: String,
        sourcePath: String,
        parentID: UUID?,
        attachments: SidecarAttachments,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore?,
        stageAttachments: Bool,
        stageRichTextDocuments: Bool,
        budget: SnippetImporter.ResourceBudget,
        accumulator: inout Accumulator
    ) throws {
        if isZipSignature(data) {
            try parseZipArchive(
                data,
                fallbackName: fallbackName,
                sourcePath: sourcePath,
                parentID: parentID,
                imageStore: imageStore,
                richTextStore: richTextStore,
                stageAttachments: stageAttachments,
                stageRichTextDocuments: stageRichTextDocuments,
                budget: budget,
                accumulator: &accumulator
            )
            return
        }

        if let object = parseStructuredObject(from: data) {
            try parseStructuredRoot(
                object,
                fallbackName: fallbackName,
                sourcePath: sourcePath,
                parentID: parentID,
                attachments: attachments,
                imageStore: imageStore,
                richTextStore: richTextStore,
                stageAttachments: stageAttachments,
                stageRichTextDocuments: stageRichTextDocuments,
                budget: budget,
                accumulator: &accumulator
            )
            return
        }

        throw SnippetImporter.ImportError.malformedSource(sourcePath)
    }

    private static func parseZipArchive(
        _ data: Data,
        fallbackName: String,
        sourcePath: String,
        parentID: UUID?,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore?,
        stageAttachments: Bool,
        stageRichTextDocuments: Bool,
        budget: SnippetImporter.ResourceBudget,
        accumulator: inout Accumulator
    ) throws {
        guard accumulator.archiveDepth < maxNestedArchiveDepth else {
            noteTooDeep(fallbackName, into: &accumulator)
            return
        }
        accumulator.archiveDepth += 1
        defer { accumulator.archiveDepth -= 1 }

        let entries = try InMemoryZipReader.readEntries(
            from: data,
            sourcePath: sourcePath,
            budget: budget
        )

        var attachments = SidecarAttachments()
        var dataEntries: [InMemoryZipReader.Entry] = []

        for entry in entries {
            if isIgnoredResourceFork(entry.name) { continue }
            let lowerName = entry.name.lowercased()
            let baseName = (entry.name as NSString).lastPathComponent.lowercased()
            let ext = (entry.name as NSString).pathExtension.lowercased()

            // Collect `.rtfd/` package members (e.g. `Attachments/rich.rtfd/TXT.rtf` + images).
            if let rtfdRange = lowerName.range(of: ".rtfd/") {
                let packageFullPath = String(lowerName[..<rtfdRange.upperBound].dropLast())
                let packageBaseName = (packageFullPath as NSString).lastPathComponent
                let memberName = String(entry.name[rtfdRange.upperBound...])
                if !memberName.isEmpty && !memberName.contains("/") {
                    attachments.rtfdPackages[packageFullPath, default: [:]][memberName] = entry.data
                    attachments.rtfdPackages[packageBaseName, default: [:]][memberName] = entry.data
                }
                continue
            }

            if ext == "rtf" {
                attachments.rtfFiles[lowerName] = entry.data
                attachments.rtfFiles[baseName] = entry.data
                continue
            }

            if imageExtensions.contains(ext) {
                let normalizedExt = ext == "tif" ? "tiff" : ext
                attachments.imageFiles[lowerName] = (entry.data, normalizedExt)
                attachments.imageFiles[baseName] = (entry.data, normalizedExt)
                continue
            }

            if ext == "plist" || ext == "json" || ext == "atext" {
                dataEntries.append(entry)
            }
        }

        guard !dataEntries.isEmpty else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        let beforeGroups = accumulator.parsedGroupCount
        for entry in dataEntries.sorted(by: { $0.name < $1.name }) {
            let entryFileName = (entry.name as NSString).lastPathComponent
            let entryStem = (entryFileName as NSString).deletingPathExtension
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let entryFallback = entryStem.isEmpty ? fallbackName : entryStem

            if isZipSignature(entry.data) {
                try parseZipArchive(
                    entry.data,
                    fallbackName: entryFallback,
                    sourcePath: sourcePath,
                    parentID: parentID,
                    imageStore: imageStore,
                    richTextStore: richTextStore,
                    stageAttachments: stageAttachments,
                    stageRichTextDocuments: stageRichTextDocuments,
                    budget: budget,
                    accumulator: &accumulator
                )
            } else if let object = parseStructuredObject(from: entry.data) {
                try parseStructuredRoot(
                    object,
                    fallbackName: entryFallback,
                    sourcePath: sourcePath,
                    parentID: parentID,
                    attachments: attachments,
                    imageStore: imageStore,
                    richTextStore: richTextStore,
                    stageAttachments: stageAttachments,
                    stageRichTextDocuments: stageRichTextDocuments,
                    budget: budget,
                    accumulator: &accumulator
                )
            } else {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }
        }

        guard accumulator.parsedGroupCount > beforeGroups else {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }
    }

    // MARK: - Structured Root & Group Parsing

    private static func parseStructuredRoot(
        _ object: Any,
        fallbackName: String,
        sourcePath: String,
        parentID: UUID?,
        attachments: SidecarAttachments,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore?,
        stageAttachments: Bool,
        stageRichTextDocuments: Bool,
        budget: SnippetImporter.ResourceBudget,
        accumulator: inout Accumulator
    ) throws {
        if let dict = object as? [String: Any] {
            if isEncryptedContainer(dict) {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }

            if let nestedGroups = arrayValue(in: dict, keys: nestedGroupsKeys) as? [[String: Any]],
               arrayValue(in: dict, keys: itemsKeys) == nil {
                for groupDict in nestedGroups {
                    try parseGroupDictionary(
                        groupDict,
                        fallbackName: fallbackName,
                        parentID: parentID,
                        attachments: attachments,
                        imageStore: imageStore,
                        richTextStore: richTextStore,
                        stageAttachments: stageAttachments,
                        stageRichTextDocuments: stageRichTextDocuments,
                        budget: budget,
                        accumulator: &accumulator
                    )
                }
                return
            }

            if hasGroupShape(dict) {
                try parseGroupDictionary(
                    dict,
                    fallbackName: fallbackName,
                    parentID: parentID,
                    attachments: attachments,
                    imageStore: imageStore,
                    richTextStore: richTextStore,
                    stageAttachments: stageAttachments,
                    stageRichTextDocuments: stageRichTextDocuments,
                    budget: budget,
                    accumulator: &accumulator
                )
                return
            }
        } else if let array = object as? [[String: Any]] {
            if array.contains(where: { isEncryptedContainer($0) }) {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }

            if array.contains(where: { hasGroupShape($0) && (arrayValue(in: $0, keys: itemsKeys) != nil || arrayValue(in: $0, keys: nestedGroupsKeys) != nil) }) {
                for groupDict in array {
                    try parseGroupDictionary(
                        groupDict,
                        fallbackName: fallbackName,
                        parentID: parentID,
                        attachments: attachments,
                        imageStore: imageStore,
                        richTextStore: richTextStore,
                        stageAttachments: stageAttachments,
                        stageRichTextDocuments: stageRichTextDocuments,
                        budget: budget,
                        accumulator: &accumulator
                    )
                }
                return
            }

            if !array.isEmpty, array.contains(where: { hasSnippetShape($0) }) {
                let syntheticGroup: [String: Any] = [
                    "name": fallbackName,
                    "items": array
                ]
                try parseGroupDictionary(
                    syntheticGroup,
                    fallbackName: fallbackName,
                    parentID: parentID,
                    attachments: attachments,
                    imageStore: imageStore,
                    richTextStore: richTextStore,
                    stageAttachments: stageAttachments,
                    stageRichTextDocuments: stageRichTextDocuments,
                    budget: budget,
                    accumulator: &accumulator
                )
                return
            }
        }

        throw SnippetImporter.ImportError.malformedSource(sourcePath)
    }

    private static func parseGroupDictionary(
        _ dict: [String: Any],
        fallbackName: String,
        parentID: UUID?,
        attachments: SidecarAttachments,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore?,
        stageAttachments: Bool,
        stageRichTextDocuments: Bool,
        budget: SnippetImporter.ResourceBudget,
        accumulator: inout Accumulator
    ) throws {
        accumulator.parsedGroupCount += 1
        try budget.registerVirtualEntry("atext-group:\(UUID().uuidString)")

        let resolvedName = firstNonEmptyString(in: dict, keys: groupNameKeys)
            ?? (fallbackName.isEmpty ? "aText" : fallbackName)
        let groupID = firstNonEmptyString(in: dict, keys: groupUUIDKeys).flatMap(UUID.init(uuidString:)) ?? UUID()
        let explicitParentID = firstNonEmptyString(in: dict, keys: parentUUIDKeys).flatMap(UUID.init(uuidString:))
        let resolvedParentID = parentID ?? explicitParentID

        let isGroupEnabled = resolveEnabled(in: dict)
        if !isGroupEnabled {
            accumulator.disabledGroupCount += 1
        }

        let triggerPrefix = firstString(in: dict, keys: prefixKeys) ?? ""
        let triggerSuffix = firstString(in: dict, keys: suffixKeys) ?? ""

        let groupCase = resolveCaseSettings(in: dict, fallbackCaseSensitive: false, fallbackPropagateCase: false)
        let groupDelimiterMode = resolveDelimiterMode(in: dict) ?? .immediate
        let groupDelimiterSet = resolveDelimiterSet(in: dict)
        let groupPolicy = ExpansionPolicy(
            delimiterMode: groupDelimiterMode,
            delimiterSet: groupDelimiterSet
        )

        let appRules = extractAppRules(from: dict, groupName: resolvedName)
        accumulator.appScopedCount += appRules.includeApps.count + appRules.excludeApps.count
        accumulator.appRuleProposals.append(contentsOf: appRules.proposals)

        let rawItems = arrayValue(in: dict, keys: itemsKeys) ?? []
        var snippets: [SnippetModel] = []
        snippets.reserveCapacity(rawItems.count)

        for case let raw as [String: Any] in rawItems {
            if let snippet = try parseSnippetDictionary(
                raw,
                groupName: resolvedName,
                triggerPrefix: triggerPrefix,
                triggerSuffix: triggerSuffix,
                groupCase: groupCase,
                groupDelimiterMode: groupDelimiterMode,
                attachments: attachments,
                imageStore: imageStore,
                richTextStore: richTextStore,
                stageAttachments: stageAttachments,
                stageRichTextDocuments: stageRichTextDocuments,
                budget: budget,
                accumulator: &accumulator
            ) {
                snippets.append(snippet)
            }
        }

        accumulator.groups.append(SnippetGroup(
            id: groupID,
            name: resolvedName,
            enabled: isGroupEnabled,
            includeApps: appRules.includeApps,
            excludeApps: appRules.excludeApps,
            expansionPolicy: groupPolicy,
            snippets: snippets,
            parentID: resolvedParentID,
            triggerPrefix: triggerPrefix,
            triggerSuffix: triggerSuffix
        ))

        if let subGroups = arrayValue(in: dict, keys: nestedGroupsKeys) as? [[String: Any]], !subGroups.isEmpty {
            guard accumulator.groupDepth < maxGroupNestingDepth else {
                noteTooDeep(resolvedName, into: &accumulator)
                return
            }
            accumulator.groupDepth += 1
            defer { accumulator.groupDepth -= 1 }
            for subGroup in subGroups {
                try parseGroupDictionary(
                    subGroup,
                    fallbackName: fallbackName,
                    parentID: groupID,
                    attachments: attachments,
                    imageStore: imageStore,
                    richTextStore: richTextStore,
                    stageAttachments: stageAttachments,
                    stageRichTextDocuments: stageRichTextDocuments,
                    budget: budget,
                    accumulator: &accumulator
                )
            }
        }
    }

    // MARK: - Snippet Parsing

    private static func parseSnippetDictionary(
        _ raw: [String: Any],
        groupName: String,
        triggerPrefix: String,
        triggerSuffix: String,
        groupCase: (isCaseSensitive: Bool, propagateCase: Bool),
        groupDelimiterMode: ExpansionDelimiterMode,
        attachments: SidecarAttachments,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore?,
        stageAttachments: Bool,
        stageRichTextDocuments: Bool,
        budget: SnippetImporter.ResourceBudget,
        accumulator: inout Accumulator
    ) throws -> SnippetModel? {
        try budget.consumeSnippets(1)

        let abbreviation = (firstString(
            in: raw,
            keys: ["abbreviation", "trigger", "triggerKeyword", "shortcut", "phraseTrigger"]
        ) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (firstString(
            in: raw,
            keys: ["label", "description", "title", "name"]
        ) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearchOnly = abbreviation.isEmpty
        let effectiveTrigger = isSearchOnly ? "" : (triggerPrefix + abbreviation + triggerSuffix)

        let plainText = firstString(
            in: raw,
            keys: ["plainText", "phrase", "expansion", "replacement", "text", "value", "content"]
        ) ?? ""
        let itemKind = resolveItemKind(in: raw, plainText: plainText, attachments: attachments)
        let itemEnabled = resolveEnabled(in: raw)
        let itemCase = resolveCaseSettings(
            in: raw,
            fallbackCaseSensitive: groupCase.isCaseSensitive,
            fallbackPropagateCase: groupCase.propagateCase
        )
        let snippetDelimiterOverride = resolveDelimiterMode(in: raw)
        let requireWordBoundary = snippetDelimiterOverride?.requiresDelimiter ?? groupDelimiterMode.requiresDelimiter
        let created = (raw["creationDate"] as? Date) ?? (raw["createdAt"] as? Date) ?? Date()
        let modified = (raw["modificationDate"] as? Date) ?? (raw["updatedAt"] as? Date) ?? created

        let initialTitle = label.isEmpty ? abbreviation : label

        var replacementText: String
        var isPlainText = true
        var contentFormat: SnippetModel.ContentFormat?
        var imagePath = ""
        var rtfdPath = ""
        var pendingPreparedImage: ImageAttachmentStore.PreparedImage?
        var pendingPreparedRTFD: RichTextDocumentStore.PreparedDocument?
        var didDowngradeRichText = false
        var adaptedResult: DynamicPlaceholderAdapter.Result?

        switch itemKind {
        case .plainText:
            let adapted = DynamicPlaceholderAdapter.adapt(plainText, dialect: .aText)
            replacementText = adapted.text
            adaptedResult = adapted
            isPlainText = true
            contentFormat = nil

        case .script:
            let scriptBody = firstString(in: raw, keys: ["script", "command", "plainText", "phrase", "expansion", "text"]) ?? plainText
            replacementText = TEImporter.makeExecutableMacroToken(command: scriptBody)
            isPlainText = true
            contentFormat = nil

        case .appleScript:
            let scriptBody = firstString(in: raw, keys: ["script", "command", "plainText", "phrase", "expansion", "text"]) ?? plainText
            replacementText = TEImporter.makeExecutableMacroToken(command: "applescript:\(scriptBody)")
            isPlainText = true
            contentFormat = nil

        case .picture:
            if let resolved = resolveImagePayload(in: raw, attachments: attachments),
               let prepared = try? imageStore.prepareImage(
                   data: resolved.data,
                   preferredExtension: resolved.fileExtension,
                   sourceDescription: initialTitle.isEmpty ? "aText image" : initialTitle
               ) {
                pendingPreparedImage = prepared
                let adapted = DynamicPlaceholderAdapter.adapt(plainText, dialect: .aText)
                replacementText = adapted.text
                adaptedResult = adapted
                isPlainText = true
                contentFormat = nil
            } else {
                accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: effectiveTrigger,
                    title: initialTitle,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .imageMissingOrUnsupported
                ))
                return nil
            }

        case .richText:
            let decoded = resolveRichTextPayload(in: raw, plainText: plainText, attachments: attachments)
            if let decoded,
               decoded.isRTFD || decoded.hasAttachments || richTextStore != nil || stageRichTextDocuments {
                let (translatedAttributed, rtfdAdapted) = adaptAttributedString(decoded.attributed)
                do {
                    let prepared = try RichTextDocumentStore.prepareDocument(from: translatedAttributed)
                    pendingPreparedRTFD = prepared
                    if prepared.plainTextFallback.isEmpty {
                        let fallbackAdapted = DynamicPlaceholderAdapter.adapt(
                            plainText.hasPrefix("{\\rtf") ? "" : plainText,
                            dialect: .aText
                        )
                        replacementText = fallbackAdapted.text
                        adaptedResult = rtfdAdapted.nodes.isEmpty ? fallbackAdapted : rtfdAdapted
                    } else {
                        replacementText = prepared.plainTextFallback
                        adaptedResult = rtfdAdapted
                    }
                    isPlainText = false
                    contentFormat = .rtfd
                } catch {
                    if let rtfData = decoded.rtfFallbackData,
                       let markdown = MarkdownImportConverter.rtfToMarkdown(rtfData) {
                        let adapted = DynamicPlaceholderAdapter.adapt(markdown, dialect: .aText)
                        replacementText = adapted.text
                        adaptedResult = adapted
                        contentFormat = .markdown
                    } else {
                        let fallbackPlain = plainText.hasPrefix("{\\rtf") ? "" : plainText
                        let adapted = DynamicPlaceholderAdapter.adapt(fallbackPlain, dialect: .aText)
                        replacementText = adapted.text
                        adaptedResult = adapted
                        contentFormat = .markdown
                    }
                    isPlainText = false
                    didDowngradeRichText = true
                }
            } else if let rtfData = decoded?.rtfFallbackData,
                      let markdown = MarkdownImportConverter.rtfToMarkdown(rtfData) {
                let adapted = DynamicPlaceholderAdapter.adapt(markdown, dialect: .aText)
                replacementText = adapted.text
                adaptedResult = adapted
                isPlainText = false
                contentFormat = .markdown
                didDowngradeRichText = true
            } else {
                let fallbackPlain = plainText.hasPrefix("{\\rtf") ? "" : plainText
                let adapted = DynamicPlaceholderAdapter.adapt(fallbackPlain, dialect: .aText)
                replacementText = adapted.text
                adaptedResult = adapted
                isPlainText = false
                contentFormat = .markdown
                didDowngradeRichText = true
            }
        }

        let hasEmptyBody = replacementText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && pendingPreparedImage == nil
            && pendingPreparedRTFD == nil
        if isSearchOnly && hasEmptyBody {
            accumulator.skippedEmptyAbbrev += 1
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: "",
                title: label,
                groupName: groupName,
                severity: .skipped,
                reason: .missingTrigger
            ))
            return nil
        }

        let title = initialTitle.isEmpty
            ? RaycastJSONImporter.derivedTitle(from: replacementText)
            : initialTitle

        if SnippetImporter.SnippetImportLimits.isOversized(
            trigger: effectiveTrigger,
            replacement: replacementText
        ) {
            accumulator.skippedOversized += 1
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: effectiveTrigger,
                title: title,
                groupName: groupName,
                severity: .skipped,
                reason: .oversizedItem
            ))
            return nil
        }

        // Stage or save attachments only after the snippet passes size limits.
        if let preparedImage = pendingPreparedImage {
            if stageAttachments {
                let staged = SnippetImporter.StagedAttachment(
                    token: "devtype-import-stage:\(UUID().uuidString)",
                    image: preparedImage
                )
                accumulator.stagedAttachments.append(staged)
                imagePath = staged.token
            } else {
                do {
                    imagePath = try imageStore.save(prepared: preparedImage)
                } catch {
                    accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: effectiveTrigger,
                        title: title,
                        groupName: groupName,
                        severity: .skipped,
                        reason: .imageMissingOrUnsupported
                    ))
                    return nil
                }
            }
        } else if let preparedRTFD = pendingPreparedRTFD {
            if stageRichTextDocuments {
                let token = "__staged_rtfd__\(UUID().uuidString)"
                accumulator.stagedRichTextDocuments.append(
                    SnippetImporter.StagedRichTextDocument(token: token, document: preparedRTFD)
                )
                rtfdPath = token
            } else {
                let targetStore = richTextStore ?? .shared
                do {
                    rtfdPath = try targetStore.save(prepared: preparedRTFD)
                } catch {
                    contentFormat = .markdown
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
            isCaseSensitive: itemCase.isCaseSensitive,
            propagateCase: itemCase.isCaseSensitive ? false : itemCase.propagateCase,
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
        accumulator.snippetCount += 1

        var recordedExecutableApproval = false
        switch itemKind {
        case .plainText:
            break
        case .script, .appleScript:
            recordedExecutableApproval = true
            accumulator.scriptCount += 1
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: effectiveTrigger,
                title: title,
                groupName: groupName,
                severity: .needsReview,
                reason: .executableRequiresApproval,
                snippetID: snippet.id
            ))
        case .richText:
            accumulator.richTextCount += 1
            if didDowngradeRichText {
                accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: effectiveTrigger,
                    title: title,
                    groupName: groupName,
                    severity: .downgraded,
                    reason: .richTextDowngraded,
                    snippetID: snippet.id
                ))
            }
        case .picture:
            if !imagePath.isEmpty {
                accumulator.imageCount += 1
            }
        }

        if !recordedExecutableApproval,
           adaptedResult?.hasExecutableScript == true
           || !ScriptMacroExtractor.extract(from: replacementText).isEmpty {
            accumulator.scriptCount += 1
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: effectiveTrigger,
                title: title,
                groupName: groupName,
                severity: .needsReview,
                reason: .executableRequiresApproval,
                snippetID: snippet.id
            ))
        }

        if snippet.propagateCase {
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: effectiveTrigger,
                title: title,
                groupName: groupName,
                severity: .translated,
                reason: .caseAdaptationPreserved,
                snippetID: snippet.id
            ))
        }

        if let adapted = adaptedResult {
            appendPlaceholderDiagnostics(
                adapted: adapted,
                trigger: effectiveTrigger,
                title: title,
                groupName: groupName,
                snippetID: snippet.id,
                into: &accumulator
            )
        }

        return snippet
    }

    /// Bare `{name}` tags the adapter did not recognize. It leaves them as written (braces are
    /// ordinary text in code and templates), but in an aText library one may be a macro that
    /// will now paste literally, so the import preview names it.
    private static func unrecognizedTags(in adapted: DynamicPlaceholderAdapter.Result) -> [String] {
        let source = adapted.originalText
        guard source.contains("{"),
              let regex = try? NSRegularExpression(pattern: "(?<![{$\\\\])\\{[A-Za-z][A-Za-z0-9_]*\\}(?!\\})")
        else { return [] }
        let text = source as NSString
        // A translated `{if ...}` block covers its whole body, so only the placeholders found in
        // that body and its `{else}` tags count as recognized, not the text between them.
        let conditionalSpans = adapted.nodes.compactMap { node -> NSRange? in
            guard case .conditional = node.kind else { return nil }
            return node.span.nsRange
        }
        let recognized = adapted.allNodes.map(\.span.nsRange).filter { !conditionalSpans.contains($0) }
        return regex.matches(in: source, range: NSRange(location: 0, length: text.length))
            .map(\.range)
            .filter { tag in !recognized.contains { NSIntersectionRange($0, tag).length > 0 } }
            .filter { tag in
                text.substring(with: tag).lowercased() != "{else}"
                    || !conditionalSpans.contains { NSIntersectionRange($0, tag).length > 0 }
            }
            .map { text.substring(with: $0) }
    }

    private static func appendPlaceholderDiagnostics(
        adapted: DynamicPlaceholderAdapter.Result,
        trigger: String,
        title: String,
        groupName: String,
        snippetID: UUID,
        into accumulator: inout Accumulator
    ) {
        var seenUnsupportedTokens: Set<String> = []
        let unsupportedTokens = adapted.unsupportedNodes.map(\.rawToken) + unrecognizedTags(in: adapted)
        for token in unsupportedTokens where seenUnsupportedTokens.insert(token).inserted {
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: trigger,
                title: title,
                groupName: groupName,
                severity: .downgraded,
                reason: .unsupportedPlaceholder,
                snippetID: snippetID,
                sourceToken: token,
                beforePreview: adapted.originalText,
                afterPreview: adapted.text
            ))
        }

        var seenApproximateTokens: Set<String> = []
        for node in adapted.approximateNodes where seenApproximateTokens.insert(node.rawToken).inserted {
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: trigger,
                title: title,
                groupName: groupName,
                severity: .downgraded,
                reason: .placeholderApproximate,
                snippetID: snippetID,
                sourceToken: node.rawToken,
                beforePreview: adapted.originalText,
                afterPreview: adapted.text
            ))
        }

        if adapted.hasTranslatedPlaceholders {
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: trigger,
                title: title,
                groupName: groupName,
                severity: .translated,
                reason: .placeholderTranslated,
                snippetID: snippetID,
                beforePreview: adapted.originalText,
                afterPreview: adapted.text
            ))
        }
    }

    // MARK: - Rich Text & Image Payloads

    private struct DecodedRichTextPayload {
        let attributed: NSAttributedString
        let isRTFD: Bool
        let hasAttachments: Bool
        let rtfFallbackData: Data?
    }

    private static func resolveRichTextPayload(
        in dict: [String: Any],
        plainText: String,
        attachments: SidecarAttachments
    ) -> DecodedRichTextPayload? {
        // 1. Inline Data or base64 or raw RTF string.
        for key in ["rtfdData", "richText", "rtfData", "rtf"] {
            if let data = dict[key] as? Data, !data.isEmpty,
               let decoded = decodeRichTextData(data) {
                return decoded
            }
            if let str = dict[key] as? String, !str.isEmpty {
                let lower = str.lowercased()
                if let rtfdEntries = attachments.rtfdPackages[lower],
                   let decoded = decodeRTFDEntries(rtfdEntries) {
                    return decoded
                }
                if let rtfData = attachments.rtfFiles[lower],
                   let decoded = decodeRichTextData(rtfData) {
                    return decoded
                }
                if str.hasPrefix("{\\rtf"), let decoded = decodeRichTextData(Data(str.utf8)) {
                    return decoded
                }
                if let base64Data = Data(base64Encoded: str, options: .ignoreUnknownCharacters),
                   !base64Data.isEmpty,
                   let decoded = decodeRichTextData(base64Data) {
                    return decoded
                }
            }
        }

        // 2. Sidecar `.rtfd` or `.rtf` file reference.
        if let fileRef = firstNonEmptyString(in: dict, keys: ["rtfdFile", "rtfdPath", "rtfFile", "rtfPath"]) {
            let lower = fileRef.lowercased()
            let base = (fileRef as NSString).lastPathComponent.lowercased()
            if let rtfdEntries = attachments.rtfdPackages[lower] ?? attachments.rtfdPackages[base],
               let decoded = decodeRTFDEntries(rtfdEntries) {
                return decoded
            }
            if let rtfData = attachments.rtfFiles[lower] ?? attachments.rtfFiles[base],
               let decoded = decodeRichTextData(rtfData) {
                return decoded
            }
        }

        // 3. Inline `{\rtf...}` inside plainText.
        if plainText.hasPrefix("{\\rtf") {
            return decodeRichTextData(Data(plainText.utf8))
        }

        return nil
    }

    private static func decodeRichTextData(_ data: Data) -> DecodedRichTextPayload? {
        if let attributed = NSAttributedString(rtfd: data, documentAttributes: nil) {
            return DecodedRichTextPayload(
                attributed: attributed,
                isRTFD: true,
                hasAttachments: containsAttachment(in: attributed),
                rtfFallbackData: nil
            )
        }
        if let attributed = NSAttributedString(rtf: data, documentAttributes: nil) {
            return DecodedRichTextPayload(
                attributed: attributed,
                isRTFD: false,
                hasAttachments: containsAttachment(in: attributed),
                rtfFallbackData: data
            )
        }
        return nil
    }

    private static func decodeRTFDEntries(_ entries: [String: Data]) -> DecodedRichTextPayload? {
        guard !entries.isEmpty else { return nil }
        var wrappers: [String: FileWrapper] = [:]
        for (name, data) in entries {
            wrappers[name] = FileWrapper(regularFileWithContents: data)
        }
        let directoryWrapper = FileWrapper(directoryWithFileWrappers: wrappers)
        if let attributed = NSAttributedString(rtfdFileWrapper: directoryWrapper, documentAttributes: nil) {
            return DecodedRichTextPayload(
                attributed: attributed,
                isRTFD: true,
                hasAttachments: containsAttachment(in: attributed),
                rtfFallbackData: entries[RichTextDocumentStore.rtfBodyFileName]
            )
        }
        if let txtRTF = entries[RichTextDocumentStore.rtfBodyFileName] {
            return decodeRichTextData(txtRTF)
        }
        return nil
    }

    private static func containsAttachment(in attributed: NSAttributedString) -> Bool {
        var found = false
        let fullRange = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttribute(.attachment, in: fullRange, options: []) { value, _, stop in
            if value is NSTextAttachment {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    private static func adaptAttributedString(
        _ attributed: NSAttributedString
    ) -> (NSAttributedString, DynamicPlaceholderAdapter.Result) {
        let original = attributed.string
        let adapted = DynamicPlaceholderAdapter.adapt(original, dialect: .aText)
        guard !adapted.nodes.isEmpty else {
            return (attributed, adapted)
        }

        let mutable = NSMutableAttributedString(attributedString: attributed)
        for node in adapted.nodes.reversed() where node.confidence != .unsupported {
            let range = node.span.nsRange
            guard range.location >= 0,
                  range.location + range.length <= mutable.length else {
                continue
            }
            mutable.replaceCharacters(in: range, with: node.replacement)
        }
        return (mutable, adapted)
    }

    private static func resolveImagePayload(
        in dict: [String: Any],
        attachments: SidecarAttachments
    ) -> (data: Data, fileExtension: String)? {
        for key in pictureDataKeys {
            if let data = dict[key] as? Data, !data.isEmpty,
               let ext = detectImageExtension(for: data) {
                return (data, ext)
            }
            if let str = dict[key] as? String, !str.isEmpty {
                let lower = str.lowercased()
                let base = (str as NSString).lastPathComponent.lowercased()
                if let sidecar = attachments.imageFiles[lower] ?? attachments.imageFiles[base] {
                    return sidecar
                }
                if let data = Data(base64Encoded: str, options: .ignoreUnknownCharacters),
                   !data.isEmpty,
                   let ext = detectImageExtension(for: data) {
                    return (data, ext)
                }
            }
        }

        if let fileRef = firstNonEmptyString(in: dict, keys: ["imageFile", "imagePath", "pictureFile", "attachment"]) {
            let lower = fileRef.lowercased()
            let base = (fileRef as NSString).lastPathComponent.lowercased()
            if let sidecar = attachments.imageFiles[lower] ?? attachments.imageFiles[base] {
                return sidecar
            }
        }

        return nil
    }

    private static func detectImageExtension(for data: Data) -> String? {
        let bytes = Array(data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            return "png"
        }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) {
            return "jpg"
        }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38, 0x37, 0x61])
            || bytes.starts(with: [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]) {
            return "gif"
        }
        if bytes.starts(with: [0x49, 0x49, 0x2A, 0x00])
            || bytes.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) {
            return "tiff"
        }
        if bytes.starts(with: [0x42, 0x4D]) {
            return "bmp"
        }
        if bytes.count >= 12,
           bytes.starts(with: [0x52, 0x49, 0x46, 0x46]),
           Array(bytes[8..<12]) == [0x57, 0x45, 0x42, 0x50] {
            return "webp"
        }
        if bytes.count >= 12,
           Array(bytes[4..<8]) == [0x66, 0x74, 0x79, 0x70],
           let brand = String(bytes: bytes[8..<12], encoding: .ascii),
           heicBrands.contains(brand) {
            return "heic"
        }
        return nil
    }

    // MARK: - App Rules

    private struct ExtractedAppRules {
        var includeApps: [String] = []
        var excludeApps: [String] = []
        var proposals: [SnippetImporter.AppRuleProposal] = []
    }

    private enum AppFilterMode {
        case include
        case exclude
    }

    private static func extractAppRules(from dict: [String: Any], groupName: String) -> ExtractedAppRules {
        var result = ExtractedAppRules()

        let explicitIncludes = arrayValue(
            in: dict,
            keys: ["includeApps", "includeBundleIDs", "includedApplications", "onlyInApps", "allowedApps", "allowApps"]
        ) ?? []
        let explicitExcludes = arrayValue(
            in: dict,
            keys: ["excludeApps", "excludeBundleIDs", "excludedApplications", "exceptInApps", "excludedApps", "blockApps", "disabledApps"]
        ) ?? []

        for entry in explicitIncludes {
            applyAppRuleEntry(entry, isExclusion: false, groupName: groupName, into: &result)
        }
        for entry in explicitExcludes {
            applyAppRuleEntry(entry, isExclusion: true, groupName: groupName, into: &result)
        }

        if let mode = resolveAppFilterMode(in: dict),
           let apps = arrayValue(
               in: dict,
               keys: ["apps", "applications", "targetApps", "appIdentifiers", "bundleIdentifiers", "bundleIDs", "appList"]
           ) {
            let isExclusion = (mode == .exclude)
            for entry in apps {
                applyAppRuleEntry(entry, isExclusion: isExclusion, groupName: groupName, into: &result)
            }
        }

        if !result.includeApps.isEmpty {
            result.proposals.append(SnippetImporter.AppRuleProposal(
                configName: groupName,
                disablesExpansion: false,
                resolvedBundleIDs: result.includeApps,
                affectedGroupNames: [groupName],
                status: .resolved,
                applyGlobalMute: false
            ))
        }
        if !result.excludeApps.isEmpty {
            result.proposals.append(SnippetImporter.AppRuleProposal(
                configName: groupName,
                disablesExpansion: true,
                resolvedBundleIDs: result.excludeApps,
                affectedGroupNames: [groupName],
                status: .resolved,
                applyGlobalMute: false
            ))
        }

        return result
    }

    private static func resolveAppFilterMode(in dict: [String: Any]) -> AppFilterMode? {
        let keys = ["appScopeMode", "expandInMode", "applicationScopeMode", "appFilterMode", "applicationFilterMode", "appsMode", "applicationMode"]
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
            bundleCandidate = firstNonEmptyString(in: appDict, keys: ["bundleIdentifier", "bundleID", "bundleId", "CFBundleIdentifier", "identifier"])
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

    private static func resolveItemKind(
        in dict: [String: Any],
        plainText: String,
        attachments: SidecarAttachments
    ) -> ItemKind {
        let typeKeys = ["type", "kind", "contentType", "itemType", "snippetType"]
        for key in typeKeys {
            if let str = dict[key] as? String {
                switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "plaintext", "plain", "text":
                    return .plainText
                case "richtext", "rtf", "rtfd", "formatted":
                    return .richText
                case "applescript":
                    return .appleScript
                case "script", "shell", "shellscript", "bash", "sh", "zsh", "python", "perl", "javascript", "js":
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

        if dict["imageData"] != nil || dict["pictureData"] != nil || dict["imageFile"] != nil || dict["pictureFile"] != nil {
            return .picture
        }
        if dict["rtfdData"] != nil || dict["rtfData"] != nil || dict["richText"] != nil
            || dict["rtf"] != nil || dict["rtfdFile"] != nil || dict["rtfFile"] != nil {
            return .richText
        }
        if let attachmentRef = firstNonEmptyString(in: dict, keys: ["attachment"]) {
            let lower = attachmentRef.lowercased()
            let base = (attachmentRef as NSString).lastPathComponent.lowercased()
            if attachments.imageFiles[lower] != nil || attachments.imageFiles[base] != nil {
                return .picture
            }
            if attachments.rtfdPackages[lower] != nil || attachments.rtfdPackages[base] != nil
                || attachments.rtfFiles[lower] != nil || attachments.rtfFiles[base] != nil {
                return .richText
            }
        }
        if plainText.hasPrefix("{\\rtf") {
            return .richText
        }
        return .plainText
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
                case "adaptcase", "adapt", "propagatecase", "autocase", "autocapitalize", "matchcase":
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

        if let abandon = boolValue(in: dict, keys: ["abandonDelimiter", "consumeDelimiter"]), abandon {
            return .abandonDelimiter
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

    private static func isEncryptedContainer(_ dict: [String: Any]) -> Bool {
        if let encrypted = boolValue(in: dict, keys: ["encrypted", "isEncrypted", "passwordProtected"]), encrypted {
            return true
        }
        if let encryption = firstNonEmptyString(in: dict, keys: ["encryption", "cipher"]) {
            let lower = encryption.lowercased()
            if lower != "none" && lower != "false" && lower != "0" {
                return true
            }
        }
        return false
    }

    private static func hasGroupShape(_ dict: [String: Any]) -> Bool {
        if arrayValue(in: dict, keys: itemsKeys) != nil { return true }
        if arrayValue(in: dict, keys: nestedGroupsKeys) != nil { return true }
        return firstNonEmptyString(in: dict, keys: groupNameKeys) != nil
    }

    private static func hasSnippetShape(_ dict: [String: Any]) -> Bool {
        dict["abbreviation"] != nil
            || dict["trigger"] != nil
            || dict["triggerKeyword"] != nil
            || dict["shortcut"] != nil
            || dict["plainText"] != nil
            || dict["phrase"] != nil
            || dict["expansion"] != nil
            || dict["replacement"] != nil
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
        if components.first == "__MACOSX" { return true }
        if let last = components.last, last.hasPrefix("._") { return true }
        return false
    }

    private static func defaultGroupName(from url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? "aText" : stem
    }

    private static func noteTooDeep(_ name: String, into accumulator: inout Accumulator) {
        accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
            trigger: "",
            title: name,
            groupName: name,
            severity: .skipped,
            reason: .unsupportedMatch
        ))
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
