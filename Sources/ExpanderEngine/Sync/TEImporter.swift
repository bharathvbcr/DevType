// Adapted from SnipKey Kit (MIT) — Copyright 2026 SnipKey contributors

import AppKit
import Foundation

/// Imports snippets from TextExpander data folders
/// (.textexpandersettings and .textexpanderbackup bundles)
/// and standalone .textexpander group files.
public enum TEImporter {

    // MARK: - TextExpander plist constants (§3.8)

    /// `snippetPlists[].snippetType`.
    ///
    /// TextExpander stores the payload kind alongside the snippet. `.plainText` and `.picture`
    /// round-trip into DevType text and image snippets; `.richText` is converted best-effort
    /// to Markdown and counted so the importer can tell the user what was downgraded.
    public enum TESnippetType: Int, Equatable {
        case plainText = 0
        case richText = 1
        case script = 2
        case appleScript = 3
        case picture = 4

        public init(rawPlistValue: Int) {
            self = TESnippetType(rawValue: rawPlistValue) ?? .richText
        }

        public var isPlainText: Bool { self == .plainText }
    }

    /// `snippetPlists[].abbreviationMode`.
    ///
    /// Replaces the bare `mode == 0` magic number that used to sit in this file with no comment.
    /// Mode 0 is TextExpander's "case sensitive" abbreviation matching; mode 1 (`adaptToCase`)
    /// matches case-insensitively and maps onto `SnippetModel.propagateCase`; mode 2 (`ignoreCase`)
    /// matches case-insensitively without adapting output case.
    public enum TEAbbreviationMode: Int, Equatable {
        case caseSensitive = 0
        case adaptToCase = 1
        case ignoreCase = 2

        public init(rawPlistValue: Int) {
            self = TEAbbreviationMode(rawValue: rawPlistValue) ?? .caseSensitive
        }

        public var isCaseSensitive: Bool { self == .caseSensitive }
    }

    /// Group-level "Expand Abbreviations" setting.
    ///
    /// §3.8: `requireWordBoundary` was never derived from TextExpander data, so every imported
    /// snippet silently took `SnippetModel`'s default of `true` — which changes the behavior of
    /// TextExpander's expand-immediately snippets, the common case. TextExpander's default is to
    /// expand as soon as the abbreviation is typed, so that is the default here too.
    public enum TEExpandAfterMode: Int, Equatable {
        /// Fire as soon as the abbreviation is complete (TextExpander default).
        case anyCharacter = 0
        /// Require a delimiter after the abbreviation and keep it.
        case delimiter = 1
        /// Require a delimiter after the abbreviation and discard it.
        case delimiterAbandon = 2

        public init(rawPlistValue: Int) {
            self = TEExpandAfterMode(rawValue: rawPlistValue) ?? .anyCharacter
        }

        public var delimiterMode: ExpansionDelimiterMode {
            switch self {
            case .anyCharacter: return .immediate
            case .delimiter: return .keepDelimiter
            case .delimiterAbandon: return .abandonDelimiter
            }
        }

        public var requiresWordBoundary: Bool { delimiterMode.requiresDelimiter }
    }

    /// Group-level "Expand in" application scope mode.
    ///
    /// TextExpander stores the scope mode separately from the bundle-identifier list, so
    /// switching a group back to "All Applications" can leave stale bundle IDs in the plist.
    public enum TEAppScopeMode: Int, Equatable {
        /// Expand in all applications (ignore any stale bundle ID list).
        case allApplications = 0
        /// Expand only in the listed applications (`includeApps`).
        case onlyListedApplications = 1
        /// Expand in all applications except the listed ones (`excludeApps`).
        case allExceptListedApplications = 2

        public init(rawPlistValue: Int) {
            self = TEAppScopeMode(rawValue: rawPlistValue) ?? .allApplications
        }
    }

    /// Keys TextExpander has used across versions for the group-level delimiter setting.
    private static let expandAfterKeys = ["expandAfterMode", "expansionMode", "delimiterMode"]
    /// Keys TextExpander has used for group enablement. Absent ⇒ enabled.
    private static let groupEnabledKeys = ["enabled", "groupEnabled", "isEnabled"]
    private static let groupDisabledKeys = ["disabled", "groupDisabled", "isDisabled"]
    /// Keys TextExpander has used for group-level trigger affixes.
    private static let groupPrefixKeys = ["abbreviationPrefix", "prefix"]
    private static let groupSuffixKeys = ["abbreviationSuffix", "suffix"]
    /// Keys TextExpander has used across versions for group-level app-scope mode and bundle IDs.
    private static let appScopeModeKeys = [
        "expandInMode",
        "applicationScopeMode",
        "appScopeMode",
        "expandInApplicationsMode",
        "expandInAppsMode"
    ]
    private static let appScopeBundleIDKeys = [
        "bundleIDs",
        "expandInApplications",
        "expandInApps",
        "applicationBundleIDs",
        "appBundleIDs",
        "applicationList",
        "applications"
    ]
    private static let groupIncludeAppKeys = [
        "includeApps",
        "includeBundleIDs",
        "includedApplications"
    ]
    private static let groupExcludeAppKeys = [
        "excludeApps",
        "excludeBundleIDs",
        "excludedApplications"
    ]
    /// Keys TextExpander has used across versions for embedded picture snippet payloads.
    private static let pictureDataKeys = [
        "pictureData",
        "imageData",
        "picture",
        "image",
        "tiffData",
        "pngData",
        "richText"
    ]
    private static let heicBrands: Set<String> = [
        "heic",
        "heix",
        "hevc",
        "hevx",
        "heim",
        "heis",
        "hevm",
        "hevs",
        "mif1",
        "msf1"
    ]

    // MARK: - Result

    public struct ImportResult {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var richTextCount: Int
        public var skippedEmptyAbbrev: Int
        public var sourcePath: String
        /// Embedded picture snippets imported as image attachments.
        public var imageCount: Int = 0
        /// Groups whose TextExpander "Expand in" allowlist/blocklist mapped onto `includeApps`/`excludeApps`.
        public var appScopedCount: Int = 0
        /// §3.8: groups that arrived disabled and were imported disabled rather than silently on.
        public var disabledGroupCount: Int = 0
        /// §3.8: snippets whose group asked for delimiter expansion (`requireWordBoundary`).
        public var wordBoundaryCount: Int = 0
        /// §3.8: script / AppleScript snippets — imported as their literal source text.
        public var scriptCount: Int = 0
        /// Items refused at the size boundary (`SnippetImportLimits`): whole group
        /// files over the byte cap and individual snippets with oversized bodies.
        public var skippedOversized: Int = 0
        /// Structured per-item diagnostics for the preview workbench and migration report.
        public var diagnostics: [SnippetImporter.ImportDiagnostic] = []
        /// Validated in-memory payloads. Kept internal so callers can only
        /// receive persistent references after the canonical promotion step.
        internal var stagedAttachments: [SnippetImporter.StagedAttachment] = []
        /// Prepared `.rtfd` documents waiting for `SnippetImporter.ImportPlan` materialization.
        internal var stagedRichTextDocuments: [SnippetImporter.StagedRichTextDocument] = []
    }

    public enum ImportError: LocalizedError {
        case folderNotFound(String)
        case noGroupFiles(String)

        public var errorDescription: String? {
            switch self {
            case .folderNotFound(let p): return "Folder not found: \(p)"
            case .noGroupFiles(let p): return "No TextExpander group files found in: \(p)"
            }
        }
    }

    public static func detectDataFolders() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var candidates: [URL] = [
            home.appendingPathComponent(
                "Library/Mobile Documents/com~apple~CloudDocs/TextExpander/Settings.textexpandersettings"),
            home.appendingPathComponent(
                "Library/Application Support/TextExpander/Settings.textexpandersettings"),
            home.appendingPathComponent("Dropbox/TextExpander/Settings.textexpandersettings"),
        ]
        let backupsDir = home.appendingPathComponent("Library/Application Support/TextExpander/Backups")
        if let enumerator = FileManager.default.enumerator(
            at: backupsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) {
            var inspected = 0
            var newest: (url: URL, date: Date)?
            var overflowed = false
            for case let backup as URL in enumerator {
                inspected += 1
                guard inspected <= SnippetImporter.ResourceLimits.production.maxFileCount else {
                    overflowed = true
                    break
                }
                guard backup.lastPathComponent.hasSuffix(".textexpanderbackup") else { continue }
                let date = (try? backup.resourceValues(
                    forKeys: [.contentModificationDateKey]
                ).contentModificationDate) ?? .distantPast
                if newest == nil || date > newest!.date {
                    newest = (backup, date)
                }
            }
            // A truncated discovery scan cannot truthfully claim which backup is
            // newest. Keep the fixed locations but omit the ambiguous candidate.
            if !overflowed, let newest { candidates.append(newest.url) }
        }
        return candidates.filter { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    internal struct GroupPlistInput {
        let plist: [String: Any]
        let uuidString: String?
        let fallbackName: String?
    }

    public static func importFrom(
        _ url: URL,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore? = nil,
        limits: SnippetImporter.ResourceLimits = .production,
        stageAttachments: Bool = false
    ) throws -> ImportResult {
        try importFrom(
            url,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: SnippetImporter.ResourceBudget(limits: limits),
            stageAttachments: stageAttachments,
            stageRichTextDocuments: false
        )
    }

    internal static func importFrom(
        _ url: URL,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore? = nil,
        budget: SnippetImporter.ResourceBudget,
        stageAttachments: Bool = false,
        stageRichTextDocuments: Bool = false
    ) throws -> ImportResult {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw ImportError.folderNotFound(url.path)
        }
        if isDir.boolValue {
            return try importFolder(
                url,
                imageStore: imageStore,
                richTextStore: richTextStore,
                budget: budget,
                stageAttachments: stageAttachments,
                stageRichTextDocuments: stageRichTextDocuments
            )
        }

        try budget.registerFile(url)
        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
        }
        try budget.consumeBytes(data.count, from: url)

        let parsed: Any
        do {
            parsed = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw SnippetImporter.ImportError.malformedSource(url.path)
        }
        guard let plist = parsed as? [String: Any] else {
            throw SnippetImporter.ImportError.malformedSource(url.path)
        }

        let input = GroupPlistInput(
            plist: plist,
            uuidString: groupUUIDString(in: plist),
            fallbackName: url.deletingPathExtension().lastPathComponent
        )
        return try importGroupPlists(
            [input],
            sourcePath: url.path,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: budget,
            stageAttachments: stageAttachments,
            stageRichTextDocuments: stageRichTextDocuments
        )
    }

    public static func importFolder(
        _ folder: URL,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore? = nil,
        limits: SnippetImporter.ResourceLimits = .production,
        stageAttachments: Bool = false
    ) throws -> ImportResult {
        try importFolder(
            folder,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: SnippetImporter.ResourceBudget(limits: limits),
            stageAttachments: stageAttachments,
            stageRichTextDocuments: false
        )
    }

    internal static func importFolder(
        _ folder: URL,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore? = nil,
        budget: SnippetImporter.ResourceBudget,
        stageAttachments: Bool = false,
        stageRichTextDocuments: Bool = false
    ) throws -> ImportResult {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            throw ImportError.folderNotFound(folder.path)
        }

        guard let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else {
            throw ImportError.noGroupFiles(folder.path)
        }
        var groupFiles: [URL] = []
        for case let url as URL in enumerator {
            try budget.registerFile(url)
            let ext = url.pathExtension.lowercased()
            if (url.lastPathComponent.contains("group_") && ext == "xml") || ext == "textexpander" {
                groupFiles.append(url)
            }
        }
        guard !groupFiles.isEmpty else {
            throw ImportError.noGroupFiles(folder.path)
        }

        struct Candidate {
            let url: URL
            let isConflictCopy: Bool
            let sequence: Int
            let plist: [String: Any]
            let uuid: String
            let fallbackName: String?
        }

        var bestByUUID: [String: Candidate] = [:]
        var skippedOversized = 0
        var diagnostics: [SnippetImporter.ImportDiagnostic] = []
        for url in groupFiles.sorted(by: { $0.path < $1.path }) {
            // Import files are untrusted input: refuse to read absurdly large
            // sources rather than ballooning memory in the plist parser.
            guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
                skippedOversized += 1
                diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: url.deletingPathExtension().lastPathComponent,
                    groupName: url.deletingPathExtension().lastPathComponent,
                    severity: .skipped,
                    reason: .oversizedItem
                ))
                continue
            }
            try budget.consumeBytes(data.count, from: url)
            guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                continue
            }
            let isStandaloneGroupFile = url.pathExtension.lowercased() == "textexpander"
            let resolvedUUID: String
            if let uuid = groupUUIDString(in: plist) {
                resolvedUUID = uuid
            } else if isStandaloneGroupFile {
                resolvedUUID = UUID().uuidString
            } else {
                continue
            }
            let name = url.lastPathComponent
            let isConflict = !isStandaloneGroupFile && !name.hasPrefix("group_")
            let sequence = isStandaloneGroupFile
                ? 0
                : (Int(name.split(separator: "_").last?.split(separator: ".").first ?? "0") ?? 0)
            let candidate = Candidate(
                url: url,
                isConflictCopy: isConflict,
                sequence: sequence,
                plist: plist,
                uuid: resolvedUUID,
                fallbackName: isStandaloneGroupFile ? url.deletingPathExtension().lastPathComponent : nil
            )
            if let existing = bestByUUID[resolvedUUID] {
                let existingScore = (existing.isConflictCopy ? 0 : 1, existing.sequence)
                let newScore = (isConflict ? 0 : 1, sequence)
                if newScore > existingScore { bestByUUID[resolvedUUID] = candidate }
            } else {
                bestByUUID[resolvedUUID] = candidate
            }
        }

        let groupInputs = bestByUUID.values.map {
            GroupPlistInput(
                plist: $0.plist,
                uuidString: $0.uuid,
                fallbackName: $0.fallbackName
            )
        }
        return try importGroupPlists(
            groupInputs,
            sourcePath: folder.path,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: budget,
            stageAttachments: stageAttachments,
            stageRichTextDocuments: stageRichTextDocuments,
            initialSkippedOversized: skippedOversized,
            initialDiagnostics: diagnostics
        )
    }

    internal static func importGroupPlists(
        _ groupInputs: [GroupPlistInput],
        sourcePath: String,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore? = nil,
        budget: SnippetImporter.ResourceBudget,
        stageAttachments: Bool = false,
        stageRichTextDocuments: Bool = false,
        initialSkippedOversized: Int = 0,
        initialDiagnostics: [SnippetImporter.ImportDiagnostic] = []
    ) throws -> ImportResult {
        var skippedOversized = initialSkippedOversized
        var diagnostics = initialDiagnostics
        var groups: [SnippetGroup] = []
        var snippetCount = 0
        var imageCount = 0
        var appScopedCount = 0
        var richTextCount = 0
        var scriptCount = 0
        var skippedEmpty = 0
        var disabledGroupCount = 0
        var wordBoundaryCount = 0
        var stagedAttachments: [SnippetImporter.StagedAttachment] = []
        var stagedRichTextDocuments: [SnippetImporter.StagedRichTextDocument] = []

        for input in groupInputs {
            let plist = input.plist
            let name = groupName(in: plist, fallbackName: input.fallbackName)
            let groupID = input.uuidString.flatMap(UUID.init(uuidString:)) ?? UUID()

            // §3.8: group enablement is real user intent — importing a disabled TextExpander
            // group as enabled turns snippets back on behind the user's back.
            let isGroupEnabled = groupEnabled(in: plist)
            if !isGroupEnabled { disabledGroupCount += 1 }

            // Group-level "Expand in" allowlist/blocklist mapped onto SnippetGroup app scopes.
            let (includeApps, excludeApps) = groupAppScope(in: plist)
            if !includeApps.isEmpty || !excludeApps.isEmpty { appScopedCount += 1 }

            // §3.8: group-level "Expand Abbreviations" populates `SnippetGroup.expansionPolicy`
            // so snippets inherit the group's mode unless an individual snippet overrides it.
            let expandAfter = TEExpandAfterMode(
                rawPlistValue: intValue(in: plist, keys: expandAfterKeys) ?? TEExpandAfterMode.anyCharacter.rawValue
            )
            let groupPolicy = ExpansionPolicy(
                delimiterMode: expandAfter.delimiterMode,
                delimiterSet: .allNonWord
            )
            let requireWordBoundary = expandAfter.requiresWordBoundary
            let groupPrefix = groupPrefixKeys.compactMap { plist[$0] as? String }.first ?? ""
            let groupSuffix = groupSuffixKeys.compactMap { plist[$0] as? String }.first ?? ""

            var snippets: [SnippetModel] = []
            let rawSnippetEntries = rawSnippetEntries(in: plist)
            try budget.consumeSnippets(rawSnippetEntries.count)

            for case let raw as [String: Any] in rawSnippetEntries {
                let abbreviation = raw["abbreviation"] as? String ?? ""
                let label = raw["label"] as? String ?? ""
                guard !abbreviation.isEmpty else {
                    skippedEmpty += 1
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: label,
                        groupName: name,
                        severity: .skipped,
                        reason: .missingTrigger
                    ))
                    continue
                }
                // TextExpander richText snippets carry RTF payloads alongside plainText; convert
                // RTF to Markdown best-effort and fall back to plainText when RTF is absent or
                // unreadable.
                let plainText = (raw["plainText"] as? String)
                    ?? (raw["stringValue"] as? String)
                    ?? ""
                let snippetType = TESnippetType(rawPlistValue: raw["snippetType"] as? Int ?? 0)
                let mode = TEAbbreviationMode(rawPlistValue: raw["abbreviationMode"] as? Int ?? 0)
                let created = raw["creationDate"] as? Date ?? Date()
                let modified = raw["modificationDate"] as? Date ?? created
                _ = (raw["uuidString"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()

                let title = label.isEmpty ? abbreviation : label

                // Payload and format only; the per-type counts and diagnostics are recorded below,
                // once the snippet is known to survive the size limit.
                var replacementText: String
                let isPlainText: Bool
                var contentFormat: SnippetModel.ContentFormat?
                var rtfdPath = ""
                var pendingPreparedRTFD: RichTextDocumentStore.PreparedDocument?
                var downgradedRichText = false
                // TextExpander pictures that carry raw image bytes import as image
                // attachments; RTFD/RTF payloads take the rich-text path instead.
                var preparedPicture: ImageAttachmentStore.PreparedImage?
                if snippetType == .picture,
                   let imageData = pictureData(in: raw),
                   let ext = detectImageExtension(for: imageData) {
                    preparedPicture = try? imageStore.prepareImage(
                        data: imageData,
                        preferredExtension: ext,
                        sourceDescription: title
                    )
                }

                switch snippetType {
                case .plainText:
                    replacementText = plainText
                    isPlainText = true
                    contentFormat = nil
                case .script:
                    replacementText = makeExecutableMacroToken(command: plainText)
                    isPlainText = true
                    contentFormat = nil
                case .appleScript:
                    replacementText = makeExecutableMacroToken(command: "applescript:\(plainText)")
                    isPlainText = true
                    contentFormat = nil
                case .picture where preparedPicture != nil:
                    // Raw image bytes become an image attachment; anything else falls
                    // through to the rich-text (RTFD) decode below.
                    replacementText = plainText
                    isPlainText = true
                    contentFormat = nil
                case .richText, .picture:
                    let richData = (raw["richText"] as? Data)
                        ?? (raw["rtfdData"] as? Data)
                        ?? (raw["rtfData"] as? Data)
                    if let richData,
                       let decoded = decodeRichTextPayload(richData),
                       decoded.isRTFD || decoded.hasAttachments || richTextStore != nil || stageRichTextDocuments {
                        do {
                            let prepared = try RichTextDocumentStore.prepareDocument(from: decoded.attributed)
                            pendingPreparedRTFD = prepared
                            replacementText = prepared.plainTextFallback.isEmpty
                                ? plainText
                                : prepared.plainTextFallback
                            isPlainText = false
                            contentFormat = .rtfd
                        } catch {
                            if snippetType == .richText,
                               let markdown = MarkdownImportConverter.rtfToMarkdown(richData) {
                                replacementText = markdown
                                contentFormat = .markdown
                            } else {
                                replacementText = plainText
                                contentFormat = snippetType == .richText ? .markdown : nil
                            }
                            isPlainText = false
                            downgradedRichText = true
                        }
                    } else if snippetType == .richText {
                        if let richData, let markdown = MarkdownImportConverter.rtfToMarkdown(richData) {
                            replacementText = markdown
                        } else {
                            replacementText = plainText
                        }
                        isPlainText = false
                        contentFormat = .markdown
                        downgradedRichText = true
                    } else {
                        replacementText = plainText
                        isPlainText = false
                        contentFormat = nil
                        downgradedRichText = true
                    }
                }

                // Per-snippet override only when TextExpander wrote one; otherwise inherit group policy.
                let snippetModeOverride = intValue(in: raw, keys: expandAfterKeys)
                    .map { TEExpandAfterMode(rawPlistValue: $0).delimiterMode }
                let snippetExpandAfter = snippetModeOverride?.requiresDelimiter ?? requireWordBoundary

                if SnippetImporter.SnippetImportLimits.isOversized(
                    trigger: groupPrefix + abbreviation + groupSuffix,
                    replacement: replacementText
                ) {
                    skippedOversized += 1
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: abbreviation,
                        title: title,
                        groupName: name,
                        severity: .skipped,
                        reason: .oversizedItem
                    ))
                    continue
                }

                var imagePath = ""
                if let preparedPicture {
                    let staged = SnippetImporter.StagedAttachment(
                        token: "devtype-import-stage:\(UUID().uuidString)",
                        image: preparedPicture
                    )
                    stagedAttachments.append(staged)
                    imagePath = staged.token
                } else if let prepared = pendingPreparedRTFD {
                    if stageRichTextDocuments {
                        let token = "__staged_rtfd__\(UUID().uuidString)"
                        stagedRichTextDocuments.append(
                            SnippetImporter.StagedRichTextDocument(token: token, document: prepared)
                        )
                        rtfdPath = token
                    } else {
                        let targetStore = richTextStore ?? .shared
                        do {
                            rtfdPath = try targetStore.save(prepared: prepared)
                        } catch {
                            contentFormat = snippetType == .richText ? .markdown : nil
                            downgradedRichText = true
                        }
                    }
                }

                if snippetExpandAfter { wordBoundaryCount += 1 }

                switch snippetType {
                case .plainText:
                    break
                case .script, .appleScript:
                    scriptCount += 1
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: abbreviation,
                        title: title,
                        groupName: name,
                        severity: .needsReview,
                        reason: .executableRequiresApproval
                    ))
                case .richText:
                    richTextCount += 1
                    if downgradedRichText {
                        diagnostics.append(SnippetImporter.ImportDiagnostic(
                            trigger: abbreviation,
                            title: title,
                            groupName: name,
                            severity: .downgraded,
                            reason: .richTextDowngraded
                        ))
                    }
                case .picture:
                    if !imagePath.isEmpty {
                        imageCount += 1
                    } else {
                        richTextCount += 1
                        if downgradedRichText {
                            diagnostics.append(SnippetImporter.ImportDiagnostic(
                                trigger: abbreviation,
                                title: title,
                                groupName: name,
                                severity: .downgraded,
                                reason: .richTextDowngraded
                            ))
                        }
                    }
                }

                if mode == .adaptToCase {
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: abbreviation,
                        title: title,
                        groupName: name,
                        severity: .translated,
                        reason: .caseAdaptationPreserved
                    ))
                }

                diagnostics.append(contentsOf: SnippetImporter.keyMacroDiagnostics(
                    for: SnippetModel(title: title, triggerKeyword: abbreviation, replacementText: replacementText),
                    groupName: name
                ))

                if snippetType != .script, snippetType != .appleScript {
                    diagnostics.append(contentsOf: unsupportedDateDirectiveDiagnostics(
                        in: replacementText,
                        trigger: abbreviation,
                        title: title,
                        groupName: name
                    ))
                }

                snippets.append(SnippetModel(
                    title: title,
                    label: label,
                    triggerKeyword: abbreviation,
                    replacementText: replacementText,
                    // §3.8: was `mode == 0` with no explanation — see `TEAbbreviationMode`.
                    isCaseSensitive: mode.isCaseSensitive,
                    propagateCase: mode == .adaptToCase,
                    requireWordBoundary: snippetExpandAfter,
                    delimiterModeOverride: snippetModeOverride,
                    isPlainText: isPlainText,
                    contentFormat: contentFormat,
                    enabled: true,
                    imagePath: imagePath,
                    rtfdPath: rtfdPath,
                    createdAt: created,
                    updatedAt: modified
                ))
                snippetCount += 1
            }
            groups.append(SnippetGroup(
                id: groupID,
                name: name,
                enabled: isGroupEnabled,
                includeApps: includeApps,
                excludeApps: excludeApps,
                expansionPolicy: groupPolicy,
                snippets: snippets,
                triggerPrefix: groupPrefix,
                triggerSuffix: groupSuffix
            ))
        }

        groups.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if !stageAttachments, !stagedAttachments.isEmpty {
            let promoted = try SnippetImporter.materializeAttachments(
                in: groups,
                attachments: stagedAttachments,
                imageStore: imageStore
            )
            groups = promoted.groups
            stagedAttachments = []
        }
        return ImportResult(
            groups: groups,
            snippetCount: snippetCount,
            richTextCount: richTextCount,
            skippedEmptyAbbrev: skippedEmpty,
            sourcePath: sourcePath,
            imageCount: imageCount,
            appScopedCount: appScopedCount,
            disabledGroupCount: disabledGroupCount,
            wordBoundaryCount: wordBoundaryCount,
            scriptCount: scriptCount,
            skippedOversized: skippedOversized,
            diagnostics: diagnostics,
            stagedAttachments: stagedAttachments,
            stagedRichTextDocuments: stagedRichTextDocuments
        )
    }

    // MARK: - Plist helpers

    private static func rawSnippetEntries(in plist: [String: Any]) -> [Any] {
        if let entries = plist["snippetPlists"] as? [Any], !entries.isEmpty {
            return entries
        }
        if let entries = plist["snippetsTE2"] as? [Any], !entries.isEmpty {
            return entries
        }
        return (plist["snippetPlists"] as? [Any]) ?? (plist["snippetsTE2"] as? [Any]) ?? []
    }

    private static func groupName(in plist: [String: Any], fallbackName: String?) -> String {
        let groupInfo = plist["groupInfo"] as? [String: Any]
        let candidates: [String?] = [
            plist["name"] as? String,
            plist["groupName"] as? String,
            groupInfo?["groupName"] as? String,
            groupInfo?["name"] as? String,
            fallbackName
        ]
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return "Imported"
    }

    private static func groupUUIDString(in plist: [String: Any]) -> String? {
        let groupInfo = plist["groupInfo"] as? [String: Any]
        let candidates: [String?] = [
            plist["uuidString"] as? String,
            groupInfo?["uuidString"] as? String
        ]
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    /// First integer found under any of `keys` (TextExpander renamed several across versions).
    private static func intValue(in plist: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let value = plist[key] as? Int { return value }
            if let number = plist[key] as? NSNumber { return number.intValue }
        }
        return nil
    }

    private static func boolValue(in plist: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            if let value = plist[key] as? Bool { return value }
            if let number = plist[key] as? NSNumber { return number.boolValue }
        }
        return nil
    }

    /// §3.8: enabled unless TextExpander explicitly said otherwise, under either polarity of key.
    private static func groupEnabled(in plist: [String: Any]) -> Bool {
        if let enabled = boolValue(in: plist, keys: groupEnabledKeys) { return enabled }
        if let disabled = boolValue(in: plist, keys: groupDisabledKeys) { return !disabled }
        return true
    }

    private static func groupAppScope(in plist: [String: Any]) -> (includeApps: [String], excludeApps: [String]) {
        let mode = TEAppScopeMode(
            rawPlistValue: intValue(in: plist, keys: appScopeModeKeys) ?? TEAppScopeMode.allApplications.rawValue
        )
        switch mode {
        case .allApplications:
            return ([], [])
        case .onlyListedApplications:
            let ids = bundleIDList(in: plist, keys: appScopeBundleIDKeys + groupIncludeAppKeys)
            return (ids, [])
        case .allExceptListedApplications:
            let ids = bundleIDList(in: plist, keys: appScopeBundleIDKeys + groupExcludeAppKeys)
            return ([], ids)
        }
    }

    private static func bundleIDList(in plist: [String: Any], keys: [String]) -> [String] {
        for key in keys {
            guard let rawEntries = plist[key] as? [Any] else { continue }
            var seen: Set<String> = []
            var result: [String] = []
            for entry in rawEntries {
                let rawID: String?
                if let string = entry as? String {
                    rawID = string
                } else if let dict = entry as? [String: Any] {
                    rawID = (dict["bundleIdentifier"] as? String)
                        ?? (dict["bundleID"] as? String)
                        ?? (dict["CFBundleIdentifier"] as? String)
                } else {
                    rawID = nil
                }
                guard let trimmed = rawID?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty,
                      seen.insert(trimmed).inserted else {
                    continue
                }
                result.append(trimmed)
            }
            if !result.isEmpty {
                return result
            }
        }
        return []
    }

    private static func pictureData(in plist: [String: Any]) -> Data? {
        for key in pictureDataKeys {
            if let data = plist[key] as? Data, !data.isEmpty {
                return data
            }
            if let encoded = plist[key] as? String,
               let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters),
               !data.isEmpty {
                return data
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

    /// The one place an imported script becomes a DevType script macro (TextExpander and
    /// Typinator both call it): `{{script:…}}` unless the body holds `{{`/`}}`, then `%script:…%`.
    static func makeExecutableMacroToken(command: String) -> String {
        if !command.contains("}}"), !command.contains("{{") {
            return "{{script:\(command)}}"
        }
        let escaped = command.replacingOccurrences(of: "%", with: "%%")
        return "%script:\(escaped)%"
    }

    private struct DecodedRichTextPayload {
        let attributed: NSAttributedString
        let isRTFD: Bool
        let hasAttachments: Bool
    }

    private static func decodeRichTextPayload(_ data: Data) -> DecodedRichTextPayload? {
        if let attributed = NSAttributedString(rtfd: data, documentAttributes: nil) {
            return DecodedRichTextPayload(
                attributed: attributed,
                isRTFD: true,
                hasAttachments: containsAttachment(in: attributed)
            )
        }
        if let attributed = NSAttributedString(rtf: data, documentAttributes: nil) {
            return DecodedRichTextPayload(
                attributed: attributed,
                isRTFD: false,
                hasAttachments: containsAttachment(in: attributed)
            )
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

    // MARK: - Unsupported TextExpander date directive diagnostics

    /// Known TextExpander / strftime date & time directives that `MacroParser` does not support.
    private static let unsupportedThreeCharDateDirectives: Set<String> = [
        "%1M", "%1S", "%1h"
    ]

    private static let unsupportedTwoCharDateDirectives: Set<String> = [
        "%x", "%X", "%c", "%C", "%D", "%F", "%T", "%R", "%r",
        "%W", "%U", "%V", "%w", "%u", "%G", "%g", "%h", "%k", "%l", "%P", "%s"
    ]

    /// Inspects literal `.text` runs left behind by `MacroParser.parse(_:)` for unrecognized
    /// TextExpander date directives (such as `%W`, `%x`, `%F`, or invalid `%@<offset>%` math)
    /// and returns `.downgraded` / `.unsupportedPlaceholder` diagnostics without failing import.
    static func unsupportedDateDirectiveDiagnostics(
        in replacementText: String,
        trigger: String,
        title: String,
        groupName: String
    ) -> [SnippetImporter.ImportDiagnostic] {
        guard replacementText.contains("%") else { return [] }
        let tokens = MacroParser.parse(replacementText)
        var seenTokens: Set<String> = []
        var results: [SnippetImporter.ImportDiagnostic] = []

        func record(_ directive: String) {
            guard seenTokens.insert(directive).inserted else { return }
            results.append(SnippetImporter.ImportDiagnostic(
                trigger: trigger,
                title: title,
                groupName: groupName,
                severity: .downgraded,
                reason: .unsupportedPlaceholder,
                sourceToken: directive
            ))
        }

        for token in tokens {
            guard case .text(let literal) = token, literal.contains("%") else { continue }
            var index = literal.startIndex
            while index < literal.endIndex {
                guard literal[index] == "%" else {
                    index = literal.index(after: index)
                    continue
                }
                let next1 = literal.index(after: index)
                guard next1 < literal.endIndex else { break }

                // Unrecognized `%@<...>%` date-math directive (valid ones were parsed by MacroParser).
                if literal[next1] == "@" {
                    if let (directive, endIndex) = matchUnrecognizedDateMathDirective(in: literal, from: index) {
                        record(directive)
                        index = endIndex
                        continue
                    }
                }

                // 3-char unsupported TextExpander date directives (`%1M`, `%1S`, `%1h`).
                if literal[next1] == "1" {
                    let next2 = literal.index(after: next1)
                    if next2 < literal.endIndex {
                        let next3 = literal.index(after: next2)
                        let candidate = String(literal[index..<next3])
                        if unsupportedThreeCharDateDirectives.contains(candidate),
                           !isFollowedByASCIIAlphanumeric(in: literal, at: next3) {
                            record(candidate)
                            index = next3
                            continue
                        }
                    }
                }

                // 2-char unsupported strftime/TextExpander date directives.
                // Requiring a non-alphanumeric boundary avoids false positives on URL-encoded
                // bytes (`%C3`, `%D0`, `%F0`) and prose (`100%cash`).
                let next2 = literal.index(after: next1)
                let candidate = String(literal[index..<next2])
                if unsupportedTwoCharDateDirectives.contains(candidate),
                   !isFollowedByASCIIAlphanumeric(in: literal, at: next2) {
                    record(candidate)
                    index = next2
                    continue
                }

                index = next1
            }
        }
        return results
    }

    private static func matchUnrecognizedDateMathDirective(
        in text: String,
        from start: String.Index
    ) -> (directive: String, endIndex: String.Index)? {
        let bodyStart = text.index(start, offsetBy: 2)
        var cursor = bodyStart
        var length = 0
        while cursor < text.endIndex, length < 32 {
            let ch = text[cursor]
            if ch == "%" {
                guard length > 0 else { return nil }
                let endIndex = text.index(after: cursor)
                return (String(text[start..<endIndex]), endIndex)
            }
            if ch.isNewline || ch.isWhitespace {
                return nil
            }
            cursor = text.index(after: cursor)
            length += 1
        }
        return nil
    }

    private static func isFollowedByASCIIAlphanumeric(in text: String, at index: String.Index) -> Bool {
        guard index < text.endIndex else { return false }
        let ch = text[index]
        guard ch.isASCII else { return false }
        return ch.isLetter || ch.isNumber
    }
}
