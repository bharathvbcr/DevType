import Foundation

/// Unified snippet import: one entry point that auto-detects the source format
/// (TextExpander settings bundle vs Espanso YAML/config) and delegates to the
/// matching engine importer. The UI offers a single "Import Snippets…" action
/// backed by this type.
public enum SnippetImporter {

    /// Whole-operation limits. Per-file/per-field limits below can skip one bad
    /// item and continue; exceeding one of these budgets refuses the entire
    /// import so a capped prefix is never presented as complete coverage.
    public struct ResourceLimits: Equatable, Sendable {
        public let maxFileCount: Int
        public let maxAggregateBytes: Int
        public let maxSnippetCount: Int

        public init(maxFileCount: Int, maxAggregateBytes: Int, maxSnippetCount: Int) {
            self.maxFileCount = max(0, maxFileCount)
            self.maxAggregateBytes = max(0, maxAggregateBytes)
            self.maxSnippetCount = max(0, maxSnippetCount)
        }

        public static let production = ResourceLimits(
            maxFileCount: 4_096,
            maxAggregateBytes: 256 * 1024 * 1024,
            maxSnippetCount: 50_000
        )
    }

    public enum ResourceLimit: Equatable, Sendable {
        case fileCount
        case aggregateBytes
        case snippetCount
    }

    /// Hard size bounds at the import boundary. Imported libraries are untrusted
    /// input (shared team exports, downloaded packs); without these a multi-GB
    /// match file or a half-gigabyte snippet body balloons the parser and then
    /// lives in the library store forever. Limits are generous far beyond any
    /// real-world library — they only reject pathological content.
    public enum SnippetImportLimits {
        /// Per-source-file read cap before any parsing happens.
        public static let maxSourceFileBytes = 64 * 1024 * 1024
        /// Longest accepted trigger abbreviation.
        public static let maxTriggerCharacters = 512
        /// Longest accepted replacement body.
        public static let maxReplacementCharacters = 100_000

        public static func isOversized(trigger: String, replacement: String) -> Bool {
            trigger.count > maxTriggerCharacters || replacement.count > maxReplacementCharacters
        }

        /// Reads `url` only if it is a regular file within `maxSourceFileBytes`; `nil`
        /// otherwise. Both importers carried a byte-identical private copy of this.
        ///
        /// The stat is checked first so an oversized file is refused without reading it,
        /// and the read still asks for one byte past the cap: a file that grows between
        /// the stat and the read must be refused too, not silently truncated into a
        /// half-parsed library.
        public static func boundedSourceData(at url: URL) throws -> Data? {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes?[.type] as? FileAttributeType == .typeRegular else { return nil }
            let byteCount = (attributes?[.size] as? Int64) ?? 0
            guard byteCount <= maxSourceFileBytes else { return nil }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: maxSourceFileBytes + 1) ?? Data()
            return data.count > maxSourceFileBytes ? nil : data
        }
    }

    public enum SourceKind: String, Equatable {
        case textExpander = "TextExpander"
        case espanso = "Espanso"
        case devTypeArchive = "DevType Archive"
        case devTypeJSON = "DevType JSON"
        case raycastJSON = "Raycast JSON"
        case csv = "CSV"
        case alfred = "Alfred"
    }

    /// Structured, content-free import detail. Formatting belongs to the UI so
    /// a Korean or Japanese app never appends hard-coded English engine prose.
    public enum ImportNote: Equatable, Sendable {
        case richTextDowngraded(Int)
        case scriptImportedLiterally(Int)
        case missingAbbreviationSkipped(Int)
        case disabledGroupPreserved(Int)
        case wordBoundaryPreserved(Int)
        case oversizedItemSkipped(Int)
        case imageMatchImported(Int)
        case imageMatchSkipped(Int)
        case markdownImportedLiterally(Int)
        case appScopePreserved(Int)
        case uppercaseStyleNotAdapted(Int)
        case unsupportedMatchSkipped(Int)
        case secretSnippetSkipped(Int)
        case externalImageCleared(Int)
        case dynamicPlaceholderNotAdapted(Int)
        case executableSnippetsRequireApproval(Int)

        public func localizedDescription(using loc: LocalizationManager = .shared) -> String {
            switch self {
            case .richTextDowngraded(let count):
                return loc.p("alert.import.note.richText", count: count, count)
            case .scriptImportedLiterally(let count):
                return loc.p("alert.import.note.script", count: count, count)
            case .missingAbbreviationSkipped(let count):
                return loc.p("alert.import.note.missingAbbreviation", count: count, count)
            case .disabledGroupPreserved(let count):
                return loc.p("alert.import.note.disabledGroup", count: count, count)
            case .wordBoundaryPreserved(let count):
                return loc.p("alert.import.note.wordBoundary", count: count, count)
            case .oversizedItemSkipped(let count):
                return loc.p("alert.import.note.oversized", count: count, count)
            case .imageMatchImported(let count):
                return loc.p("alert.import.note.imageImported", count: count, count)
            case .imageMatchSkipped(let count):
                return loc.p("alert.import.note.imageSkipped", count: count, count)
            case .markdownImportedLiterally(let count):
                return loc.p("alert.import.note.markdown", count: count, count)
            case .appScopePreserved(let count):
                return loc.p("alert.import.note.appScope", count: count, count)
            case .uppercaseStyleNotAdapted(let count):
                return loc.p("alert.import.note.uppercaseStyle", count: count, count)
            case .unsupportedMatchSkipped(let count):
                return loc.p("alert.import.note.unsupported", count: count, count)
            case .secretSnippetSkipped(let count):
                return loc.p("alert.import.note.secretSkipped", count: count, count)
            case .externalImageCleared(let count):
                return loc.p("alert.import.note.externalImageCleared", count: count, count)
            case .dynamicPlaceholderNotAdapted(let count):
                return loc.p("alert.import.note.dynamicPlaceholder", count: count, count)
            case .executableSnippetsRequireApproval(let count):
                return loc.p("alert.import.note.executableReview", count: count, count)
            }
        }
    }

    /// Severity classification for per-item import diagnostics surfaced in the preview workbench.
    public enum ImportDiagnosticSeverity: String, Equatable, Sendable {
        /// Item was skipped and will not be imported.
        case skipped
        /// Item was imported with a lossy downgrade (e.g. rich text -> plain text, script -> literal text).
        case downgraded
        /// Item was imported with automatic translation into native DevType behavior.
        case translated
        /// Item was imported as an executable snippet that requires explicit user approval before running.
        case needsReview
    }

    /// Structured, content-free reason for a per-item import diagnostic.
    public enum ImportDiagnosticReason: Equatable, Sendable {
        // Skipped
        case shellVariable
        case scriptVariable
        case unsupportedVariable
        case circularVariableReference
        case regexTrigger
        case htmlMatch
        case missingTrigger
        case imageMissingOrUnsupported
        case oversizedItem
        case unsafeImportPath
        case malformedImportFile
        case unsupportedMatch
        case secretSnippetSkipped
        // Downgraded
        case richTextDowngraded
        case scriptImportedLiterally
        case markdownImportedLiterally
        case uppercaseStyleNotAdapted
        case inlineKeyMacro
        case unsupportedKeyMacro
        case externalImageCleared
        case dynamicPlaceholderNotAdapted
        // Translated
        case formTranslated
        case variableTranslated
        case matchReferenceTranslated
        case caseAdaptationPreserved
        case regexTriggerTranslated
        // Needs Review
        case executableRequiresApproval

        public var localizationKey: String {
            switch self {
            case .shellVariable: return "import.diagnostic.reason.shellVariable"
            case .scriptVariable: return "import.diagnostic.reason.scriptVariable"
            case .unsupportedVariable: return "import.diagnostic.reason.unsupportedVariable"
            case .circularVariableReference: return "import.diagnostic.reason.circularVariableReference"
            case .regexTrigger: return "import.diagnostic.reason.regexTrigger"
            case .htmlMatch: return "import.diagnostic.reason.htmlMatch"
            case .missingTrigger: return "import.diagnostic.reason.missingTrigger"
            case .imageMissingOrUnsupported: return "import.diagnostic.reason.imageMissingOrUnsupported"
            case .oversizedItem: return "import.diagnostic.reason.oversizedItem"
            case .unsafeImportPath: return "import.diagnostic.reason.unsafeImportPath"
            case .malformedImportFile: return "import.diagnostic.reason.malformedImportFile"
            case .unsupportedMatch: return "import.diagnostic.reason.unsupportedMatch"
            case .secretSnippetSkipped: return "import.diagnostic.reason.secretSnippetSkipped"
            case .richTextDowngraded: return "import.diagnostic.reason.richTextDowngraded"
            case .scriptImportedLiterally: return "import.diagnostic.reason.scriptImportedLiterally"
            case .markdownImportedLiterally: return "import.diagnostic.reason.markdownImportedLiterally"
            case .uppercaseStyleNotAdapted: return "import.diagnostic.reason.uppercaseStyleNotAdapted"
            case .inlineKeyMacro: return "import.diagnostic.reason.inlineKeyMacro"
            case .unsupportedKeyMacro: return "import.diagnostic.reason.unsupportedKeyMacro"
            case .externalImageCleared: return "import.diagnostic.reason.externalImageCleared"
            case .dynamicPlaceholderNotAdapted: return "import.diagnostic.reason.dynamicPlaceholderNotAdapted"
            case .formTranslated: return "import.diagnostic.reason.formTranslated"
            case .variableTranslated: return "import.diagnostic.reason.variableTranslated"
            case .matchReferenceTranslated: return "import.diagnostic.reason.matchReferenceTranslated"
            case .caseAdaptationPreserved: return "import.diagnostic.reason.caseAdaptationPreserved"
            case .regexTriggerTranslated: return "import.diagnostic.reason.regexTriggerTranslated"
            case .executableRequiresApproval: return "import.diagnostic.reason.executableRequiresApproval"
            }
        }

        public func localizedDescription(using loc: LocalizationManager = .shared) -> String {
            loc.s(localizationKey)
        }
    }

    /// Per-item diagnostic surfaced in the pre-commit preview workbench and migration report.
    /// Deliberately excludes private filesystem paths outside `groupName`.
    public struct ImportDiagnostic: Equatable, Sendable {
        public let trigger: String
        public let title: String
        public let groupName: String
        public let severity: ImportDiagnosticSeverity
        public let reason: ImportDiagnosticReason

        public init(
            trigger: String,
            title: String = "",
            groupName: String,
            severity: ImportDiagnosticSeverity,
            reason: ImportDiagnosticReason
        ) {
            self.trigger = trigger
            self.title = title
            self.groupName = groupName
            self.severity = severity
            self.reason = reason
        }

        public var displayTitle: String {
            if !title.isEmpty { return title }
            if !trigger.isEmpty { return trigger }
            return groupName
        }

        public func localizedReason(using loc: LocalizationManager = .shared) -> String {
            reason.localizedDescription(using: loc)
        }
    }

    /// A detected on-disk location the user can import from.
    public struct DetectedSource: Equatable {
        public let kind: SourceKind
        public let url: URL
    }

    public struct ImportResult: Equatable {
        public let kind: SourceKind
        public let groups: [SnippetGroup]
        public let snippetCount: Int
        /// Espanso `image_path` matches imported as image snippets.
        public let imageCount: Int
        public let sourcePath: String
        /// Structured import details (rich-text downgrade, skipped matches, …).
        public let notes: [ImportNote]
        /// Per-item diagnostics (skipped, downgraded, translated triggers).
        public let diagnostics: [ImportDiagnostic]
        /// Items refused at the size boundary (`SnippetImportLimits`).
        public let skippedOversized: Int

        public var groupCount: Int { groups.count }
    }

    /// Immutable, value-semantic result of reading and parsing one import source.
    ///
    /// The UI keeps this exact value from preview through confirmation. Committing
    /// a plan therefore cannot observe a changed, moved, or deleted source file.
    public struct ImportPlan: Equatable {
        public let result: ImportResult
        private let stagedAttachments: [StagedAttachment]
        private let imageStore: ImageAttachmentStore

        public var kind: SourceKind { result.kind }
        public var groups: [SnippetGroup] { result.groups }
        public var snippetCount: Int { result.snippetCount }
        public var imageCount: Int { result.imageCount }
        public var groupCount: Int { result.groupCount }
        public var sourcePath: String { result.sourcePath }
        public var notes: [ImportNote] { result.notes }
        public var diagnostics: [ImportDiagnostic] { result.diagnostics }
        public var skippedOversized: Int { result.skippedOversized }

        fileprivate init(
            result: ImportResult,
            stagedAttachments: [StagedAttachment] = [],
            imageStore: ImageAttachmentStore = .shared
        ) {
            // Groups are the payload commit actually consumes, so their count is
            // authoritative even if a future format adapter miscounts while
            // accumulating diagnostics.
            self.result = ImportResult(
                kind: result.kind,
                groups: result.groups,
                snippetCount: result.groups.reduce(0) { $0 + $1.snippets.count },
                imageCount: result.imageCount,
                sourcePath: result.sourcePath,
                notes: result.notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized
            )
            self.stagedAttachments = stagedAttachments
            self.imageStore = imageStore
        }

        public static func == (lhs: ImportPlan, rhs: ImportPlan) -> Bool {
            lhs.result == rhs.result && lhs.stagedAttachments == rhs.stagedAttachments
        }

        /// Promotes only after the user confirms. Every file written by this
        /// attempt is returned to the caller so a refused library save can undo
        /// the promotion without touching pre-existing attachments.
        internal func materializeAttachments() throws -> MaterializedImport {
            guard !stagedAttachments.isEmpty else {
                return MaterializedImport(result: result, writtenPaths: [], imageStore: imageStore)
            }
            let promoted = try SnippetImporter.materializeAttachments(
                in: result.groups,
                attachments: stagedAttachments,
                imageStore: imageStore
            )
            let materializedResult = ImportResult(
                kind: result.kind,
                groups: promoted.groups,
                snippetCount: promoted.groups.reduce(0) { $0 + $1.snippets.count },
                imageCount: result.imageCount,
                sourcePath: result.sourcePath,
                notes: result.notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized
            )
            return MaterializedImport(
                result: materializedResult,
                writtenPaths: promoted.writtenPaths,
                imageStore: imageStore
            )
        }
    }

    public enum ImportError: LocalizedError, Equatable {
        case pathNotFound(String)
        case unrecognizedSource(String)
        case noImportableSnippets(String)
        case resourceLimitExceeded(ResourceLimit)
        case unsupportedSchemaVersion(Int)
        case malformedSource(String)
        case unsafeArchiveEntry
        case attachmentCommitFailed
        case libraryCommitFailed

        public var errorDescription: String? {
            switch self {
            case .pathNotFound(let p): return "Path not found: \(p)"
            case .unrecognizedSource(let p):
                return "Could not detect a snippet library at: \(p)\n\nChoose a DevType archive (.devtypelib), a TextExpander settings folder (.textexpandersettings), an Espanso folder or .yml file, a DevType or Raycast .json file, a .csv file, or an Alfred .alfredsnippets archive."
            case .noImportableSnippets(let p):
                return "No importable snippets were found at: \(p)"
            case .resourceLimitExceeded(.fileCount):
                return "Import stopped because the selected library contains too many files."
            case .resourceLimitExceeded(.aggregateBytes):
                return "Import stopped because the selected library exceeds the total data limit."
            case .resourceLimitExceeded(.snippetCount):
                return "Import stopped because the selected library contains too many snippets."
            case .unsupportedSchemaVersion(let version):
                return "Import stopped because schema version \(version) is newer than this version of DevType supports."
            case .malformedSource(let p):
                return "The selected snippet file could not be parsed: \(p)"
            case .unsafeArchiveEntry:
                return "Import stopped because the archive contains an unsafe entry path."
            case .attachmentCommitFailed:
                return "The imported image attachments could not be saved."
            case .libraryCommitFailed:
                return "The imported library could not be committed."
            }
        }
    }

    internal struct StagedAttachment: Equatable {
        let token: String
        let image: ImageAttachmentStore.PreparedImage
    }

    internal struct MaterializedImport {
        let result: ImportResult
        let writtenPaths: [String]
        let imageStore: ImageAttachmentStore

        @discardableResult
        func rollbackAll() -> AttachmentCleanupSummary {
            let summary = SnippetImporter.cleanupAttachments(writtenPaths, imageStore: imageStore)
            SnippetImporter.logIncompleteAttachmentCleanup(summary)
            return summary
        }

        @discardableResult
        func removeUnreferenced(from groups: [SnippetGroup]) -> AttachmentCleanupSummary {
            let referenced = Set(groups.flatMap(\.snippets).map(\.imagePath))
            let unreferenced = writtenPaths.filter { !referenced.contains($0) }
            let summary = SnippetImporter.cleanupAttachments(unreferenced, imageStore: imageStore)
            SnippetImporter.logIncompleteAttachmentCleanup(summary)
            return summary
        }
    }

    internal struct AttachmentCleanupSummary: Equatable {
        let attempted: Int
        let removed: Int
        let failed: Int

        var diagnosticLabel: String {
            "attempted=\(attempted) removed=\(removed) failed=\(failed)"
        }
    }

    private static func cleanupAttachments(
        _ paths: [String],
        imageStore: ImageAttachmentStore
    ) -> AttachmentCleanupSummary {
        var removed = 0
        var failed = 0
        for path in paths {
            switch imageStore.deleteImageReportingResult(path: path) {
            case .removed: removed += 1
            case .failed: failed += 1
            }
        }
        return AttachmentCleanupSummary(
            attempted: paths.count,
            removed: removed,
            failed: failed
        )
    }

    private static func logIncompleteAttachmentCleanup(_ summary: AttachmentCleanupSummary) {
        guard summary.failed > 0 else { return }
        // Aggregate counts only: attachment names, source paths, and raw
        // filesystem failure prose never enter diagnostics.
        DevTypeLog.store.error(
            "[Store] Import attachment cleanup incomplete attempted=\(summary.attempted, privacy: .public) removed=\(summary.removed, privacy: .public) failed=\(summary.failed, privacy: .public)"
        )
    }

    internal static func materializeAttachments(
        in sourceGroups: [SnippetGroup],
        attachments: [StagedAttachment],
        imageStore: ImageAttachmentStore
    ) throws -> (groups: [SnippetGroup], writtenPaths: [String]) {
        var namesByToken: [String: String] = [:]
        var writtenPaths: [String] = []
        do {
            for attachment in attachments {
                let storedName = try imageStore.save(prepared: attachment.image)
                namesByToken[attachment.token] = storedName
                writtenPaths.append(storedName)
            }
        } catch {
            let cleanup = cleanupAttachments(writtenPaths, imageStore: imageStore)
            logIncompleteAttachmentCleanup(cleanup)
            throw ImportError.attachmentCommitFailed
        }

        var groups = sourceGroups
        for groupIndex in groups.indices {
            for snippetIndex in groups[groupIndex].snippets.indices {
                let token = groups[groupIndex].snippets[snippetIndex].imagePath
                if let storedName = namesByToken[token] {
                    groups[groupIndex].snippets[snippetIndex].imagePath = storedName
                }
            }
        }
        return (groups, writtenPaths)
    }

    /// Shared, path-deduplicating budget for detection plus the selected format
    /// adapter. It is synchronous and owned by exactly one import operation.
    internal final class ResourceBudget {
        let limits: ResourceLimits
        private var discoveredPaths: Set<String> = []
        private var materializedPaths: Set<String> = []
        private(set) var aggregateBytes = 0
        private(set) var snippetCount = 0

        init(limits: ResourceLimits) {
            self.limits = limits
        }

        func registerFile(_ url: URL) throws {
            // Count directory entries, not resolved targets. Otherwise an
            // attacker can create an unbounded number of symlink aliases to one
            // file and make the directory walker visit all of them for one unit
            // of budget. The standardized spelling still deduplicates the same
            // entry observed once during detection and again during parsing.
            let path = url.standardizedFileURL.path
            guard discoveredPaths.insert(path).inserted else { return }
            guard discoveredPaths.count <= limits.maxFileCount else {
                throw ImportError.resourceLimitExceeded(.fileCount)
            }
        }

        func consumeBytes(_ count: Int, from url: URL) throws {
            // Charge every distinct path that was actually read. Resolving
            // symlinks here would let many alias reads consume one byte-budget
            // entry even though each read and parse repeats the work.
            let path = url.standardizedFileURL.path
            guard materializedPaths.insert(path).inserted else { return }
            guard count >= 0,
                  aggregateBytes <= limits.maxAggregateBytes,
                  count <= limits.maxAggregateBytes - aggregateBytes else {
                throw ImportError.resourceLimitExceeded(.aggregateBytes)
            }
            aggregateBytes += count
        }

        func consumeSnippets(_ count: Int = 1) throws {
            guard count >= 0,
                  snippetCount <= limits.maxSnippetCount,
                  count <= limits.maxSnippetCount - snippetCount else {
                throw ImportError.resourceLimitExceeded(.snippetCount)
            }
            snippetCount += count
        }

        /// Registers an archive member or synthetic entry against `maxFileCount`.
        func registerVirtualEntry(_ identifier: String) throws {
            guard discoveredPaths.insert(identifier).inserted else { return }
            guard discoveredPaths.count <= limits.maxFileCount else {
                throw ImportError.resourceLimitExceeded(.fileCount)
            }
        }

        /// Charges decompressed or streamed bytes that do not correspond to an on-disk URL.
        func consumeAdditionalBytes(_ count: Int) throws {
            guard count >= 0,
                  aggregateBytes <= limits.maxAggregateBytes,
                  count <= limits.maxAggregateBytes - aggregateBytes else {
                throw ImportError.resourceLimitExceeded(.aggregateBytes)
            }
            aggregateBytes += count
        }
    }

    // MARK: - Detection

    /// Candidate library locations from all supported sources, TextExpander first.
    public static func detectedSources() -> [DetectedSource] {
        var sources: [DetectedSource] = TEImporter.detectDataFolders()
            .map { DetectedSource(kind: .textExpander, url: $0) }
        sources.append(contentsOf: EspansoImporter.detectConfigRoots()
            .map { DetectedSource(kind: .espanso, url: $0) })
        return sources
    }

    /// Sniffs the format of a user-chosen file/folder.
    public static func detectKind(at url: URL) -> SourceKind? {
        let budget = ResourceBudget(limits: .production)
        return try? detectKind(at: url, budget: budget)
    }

    private static func detectKind(at url: URL, budget: ResourceBudget) throws -> SourceKind? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }

        if !isDir.boolValue {
            try budget.registerFile(url)
            let ext = url.pathExtension.lowercased()
            switch ext {
            case "yml", "yaml":
                return .espanso
            case "csv":
                return .csv
            case "devtypelib":
                return .devTypeArchive
            case "alfredsnippets":
                return .alfred
            case "json":
                return try sniffJSONKind(at: url, budget: budget)
            default:
                return nil
            }
        }

        let ext = url.pathExtension.lowercased()
        if ext == "textexpandersettings" || ext == "textexpanderbackup" {
            return .textExpander
        }

        // Espanso root (match/), package dir, or any folder containing YAML files.
        let hasMatchDir = fm.fileExists(atPath: url.appendingPathComponent("match").path)
        if hasMatchDir { return .espanso }

        // Stream the directory rather than materializing an unbounded array.
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return nil }
        var foundTextExpander = false
        var foundEspanso = false
        for case let child as URL in enumerator {
            try budget.registerFile(child)
            if child.lastPathComponent.contains("group_")
                && child.pathExtension.lowercased() == "xml" {
                foundTextExpander = true
            }
            let childExtension = child.pathExtension.lowercased()
            if childExtension == "yml" || childExtension == "yaml" {
                foundEspanso = true
            }
        }
        if foundTextExpander { return .textExpander }
        return foundEspanso ? .espanso : nil
    }

    /// Bounded content sniffing for `.json` files to distinguish DevType libraries
    /// (`SnippetDocument` object or legacy `[SnippetModel]` array) from Raycast snippet arrays.
    private static func sniffJSONKind(at url: URL, budget: ResourceBudget) throws -> SourceKind? {
        guard let data = try SnippetImportLimits.boundedSourceData(at: url) else {
            throw ImportError.resourceLimitExceeded(.aggregateBytes)
        }
        try budget.consumeBytes(data.count, from: url)

        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ImportError.malformedSource(url.path)
        }

        if let dict = parsed as? [String: Any] {
            if dict["groups"] != nil || dict["snippets"] != nil || dict["schemaVersion"] != nil {
                return .devTypeJSON
            }
            return nil
        }

        if let array = parsed as? [Any] {
            for element in array {
                guard let item = element as? [String: Any] else { continue }
                if item["triggerKeyword"] != nil || item["replacementText"] != nil {
                    return .devTypeJSON
                }
                if item["text"] != nil && (item["name"] != nil || item["keyword"] != nil) {
                    return .raycastJSON
                }
            }
        }

        return nil
    }

    // MARK: - Import

    /// Parses the source exactly once and freezes the result that preview and
    /// commit must share. Empty sources are refused before presenting a success-
    /// looking confirmation sheet or replacing a same-named group with emptiness.
    public static func prepareImport(
        from url: URL,
        imageStore: ImageAttachmentStore = .shared,
        limits: ResourceLimits = .production
    ) throws -> ImportPlan {
        let budget = ResourceBudget(limits: limits)
        let parsed = try parseImport(
            from: url,
            imageStore: imageStore,
            budget: budget,
            stageAttachments: true
        )
        let plan = ImportPlan(
            result: parsed.result,
            stagedAttachments: parsed.stagedAttachments,
            imageStore: imageStore
        )
        guard plan.snippetCount > 0 else {
            throw ImportError.noImportableSnippets(parsed.result.sourcePath)
        }
        return plan
    }

    /// Imports snippets from `url`, auto-detecting TextExpander vs Espanso.
    public static func importFrom(
        _ url: URL,
        imageStore: ImageAttachmentStore = .shared,
        limits: ResourceLimits = .production
    ) throws -> ImportResult {
        let budget = ResourceBudget(limits: limits)
        return try parseImport(
            from: url,
            imageStore: imageStore,
            budget: budget,
            stageAttachments: false
        ).result
    }

    /// Every importer's result passes through here, so a key-macro problem is reported the same
    /// way whatever the source format: TextExpander, Espanso, DevType JSON, Raycast, CSV, Alfred.
    private static func parseImport(
        from url: URL,
        imageStore: ImageAttachmentStore,
        budget: ResourceBudget,
        stageAttachments: Bool
    ) throws -> (result: ImportResult, stagedAttachments: [StagedAttachment]) {
        let parsed = try parseImportSource(
            from: url,
            imageStore: imageStore,
            budget: budget,
            stageAttachments: stageAttachments
        )
        return (addingKeyMacroDiagnostics(to: parsed.result), parsed.stagedAttachments)
    }

    /// The import-time warning for snippets that DevType will refuse to expand
    /// (`MacroParser.hasInlineKey(in:)`, the same classifier as the runtime refusal) or whose
    /// key it cannot press. One owner for every importer; a diagnostic an importer already
    /// raised for the same snippet is not repeated.
    public static func keyMacroDiagnostics(for snippet: SnippetModel, groupName: String) -> [ImportDiagnostic] {
        guard !snippet.isSecret, snippet.replacementText.contains("%key:") else { return [] }
        let tokens = MacroParser.parse(snippet.replacementText)
        var diagnostics: [ImportDiagnostic] = []
        if MacroParser.hasInlineKey(in: tokens) {
            diagnostics.append(ImportDiagnostic(
                trigger: snippet.triggerKeyword,
                title: snippet.title,
                groupName: groupName,
                severity: .downgraded,
                reason: .inlineKeyMacro
            ))
        }
        let hasUnsupportedKey = tokens.contains { token in
            guard case .key(let keyName) = token else { return false }
            return HIDKeyPoster.keyCode(forTrailingKeyName: keyName) == nil
        }
        if hasUnsupportedKey {
            diagnostics.append(ImportDiagnostic(
                trigger: snippet.triggerKeyword,
                title: snippet.title,
                groupName: groupName,
                severity: .downgraded,
                reason: .unsupportedKeyMacro
            ))
        }
        return diagnostics
    }

    static func addingKeyMacroDiagnostics(to result: ImportResult) -> ImportResult {
        var diagnostics = result.diagnostics
        for group in result.groups {
            for snippet in group.snippets {
                for diagnostic in keyMacroDiagnostics(for: snippet, groupName: group.name)
                where !diagnostics.contains(diagnostic) {
                    diagnostics.append(diagnostic)
                }
            }
        }
        guard diagnostics.count != result.diagnostics.count else { return result }
        return ImportResult(
            kind: result.kind,
            groups: result.groups,
            snippetCount: result.snippetCount,
            imageCount: result.imageCount,
            sourcePath: result.sourcePath,
            notes: result.notes,
            diagnostics: diagnostics,
            skippedOversized: result.skippedOversized
        )
    }

    /// Derives aggregate warning, skip, downgrade, and review `ImportNote` entries directly from
    /// per-item `ImportDiagnostic` records so aggregate banner counts and per-item diagnostics
    /// cannot drift out of sync.
    internal static func warningNotes(
        from diagnostics: [ImportDiagnostic],
        foldMissingTriggerIntoUnsupported: Bool = false
    ) -> [ImportNote] {
        var richText = 0
        var scriptLiteral = 0
        var executableReview = 0
        var missingTrigger = 0
        var oversized = 0
        var imageSkipped = 0
        var markdownLiteral = 0
        var uppercaseStyle = 0
        var unsupportedSkipped = 0
        var secretSkipped = 0
        var externalImageCleared = 0
        var dynamicPlaceholder = 0

        for diagnostic in diagnostics {
            switch diagnostic.reason {
            case .richTextDowngraded:
                richText += 1
            case .scriptImportedLiterally:
                scriptLiteral += 1
            case .executableRequiresApproval:
                executableReview += 1
            case .missingTrigger:
                if foldMissingTriggerIntoUnsupported {
                    unsupportedSkipped += 1
                } else {
                    missingTrigger += 1
                }
            case .oversizedItem:
                oversized += 1
            case .imageMissingOrUnsupported:
                imageSkipped += 1
            case .markdownImportedLiterally:
                markdownLiteral += 1
            case .uppercaseStyleNotAdapted:
                uppercaseStyle += 1
            case .shellVariable, .scriptVariable, .unsupportedVariable,
                 .circularVariableReference, .regexTrigger, .htmlMatch,
                 .unsafeImportPath, .malformedImportFile, .unsupportedMatch:
                unsupportedSkipped += 1
            case .secretSnippetSkipped:
                secretSkipped += 1
            case .externalImageCleared:
                externalImageCleared += 1
            case .dynamicPlaceholderNotAdapted:
                dynamicPlaceholder += 1
            case .inlineKeyMacro, .unsupportedKeyMacro,
                 .formTranslated, .variableTranslated,
                 .matchReferenceTranslated, .caseAdaptationPreserved,
                 .regexTriggerTranslated:
                break
            }
        }

        var notes: [ImportNote] = []
        if richText > 0 { notes.append(.richTextDowngraded(richText)) }
        if scriptLiteral > 0 { notes.append(.scriptImportedLiterally(scriptLiteral)) }
        if imageSkipped > 0 { notes.append(.imageMatchSkipped(imageSkipped)) }
        if markdownLiteral > 0 { notes.append(.markdownImportedLiterally(markdownLiteral)) }
        if uppercaseStyle > 0 { notes.append(.uppercaseStyleNotAdapted(uppercaseStyle)) }
        if executableReview > 0 { notes.append(.executableSnippetsRequireApproval(executableReview)) }
        if secretSkipped > 0 { notes.append(.secretSnippetSkipped(secretSkipped)) }
        if externalImageCleared > 0 { notes.append(.externalImageCleared(externalImageCleared)) }
        if dynamicPlaceholder > 0 { notes.append(.dynamicPlaceholderNotAdapted(dynamicPlaceholder)) }
        if missingTrigger > 0 { notes.append(.missingAbbreviationSkipped(missingTrigger)) }
        if unsupportedSkipped > 0 { notes.append(.unsupportedMatchSkipped(unsupportedSkipped)) }
        if oversized > 0 { notes.append(.oversizedItemSkipped(oversized)) }
        return notes
    }

    /// Total count of skipped, downgraded, and review-required items reported by aggregate
    /// warning `ImportNote` entries (excluding informational preserved-feature notes).
    public static func warningNoteItemCount(in notes: [ImportNote]) -> Int {
        notes.reduce(0) { total, note in
            switch note {
            case .richTextDowngraded(let count),
                 .scriptImportedLiterally(let count),
                 .missingAbbreviationSkipped(let count),
                 .oversizedItemSkipped(let count),
                 .imageMatchSkipped(let count),
                 .markdownImportedLiterally(let count),
                 .uppercaseStyleNotAdapted(let count),
                 .unsupportedMatchSkipped(let count),
                 .secretSnippetSkipped(let count),
                 .externalImageCleared(let count),
                 .dynamicPlaceholderNotAdapted(let count),
                 .executableSnippetsRequireApproval(let count):
                return total + count
            case .disabledGroupPreserved,
                 .wordBoundaryPreserved,
                 .imageMatchImported,
                 .appScopePreserved:
                return total
            }
        }
    }

    /// Total count of per-item diagnostics that correspond to aggregate warning `ImportNote`
    /// entries (excluding post-parse key-macro diagnostics and informational `.translated` items).
    public static func warningNoteDiagnosticCount(in diagnostics: [ImportDiagnostic]) -> Int {
        diagnostics.reduce(0) { total, diagnostic in
            switch diagnostic.reason {
            case .richTextDowngraded,
                 .scriptImportedLiterally,
                 .missingTrigger,
                 .oversizedItem,
                 .imageMissingOrUnsupported,
                 .markdownImportedLiterally,
                 .uppercaseStyleNotAdapted,
                 .shellVariable,
                 .scriptVariable,
                 .unsupportedVariable,
                 .circularVariableReference,
                 .regexTrigger,
                 .htmlMatch,
                 .unsafeImportPath,
                 .malformedImportFile,
                 .unsupportedMatch,
                 .secretSnippetSkipped,
                 .externalImageCleared,
                 .dynamicPlaceholderNotAdapted,
                 .executableRequiresApproval:
                return total + 1
            case .inlineKeyMacro,
                 .unsupportedKeyMacro,
                 .formTranslated,
                 .variableTranslated,
                 .matchReferenceTranslated,
                 .caseAdaptationPreserved,
                 .regexTriggerTranslated:
                return total
            }
        }
    }

    private static func parseImportSource(
        from url: URL,
        imageStore: ImageAttachmentStore,
        budget: ResourceBudget,
        stageAttachments: Bool
    ) throws -> (result: ImportResult, stagedAttachments: [StagedAttachment]) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            throw ImportError.pathNotFound(url.path)
        }
        guard let kind = try detectKind(at: url, budget: budget) else {
            throw ImportError.unrecognizedSource(url.path)
        }

        switch kind {
        case .textExpander:
            let result = try TEImporter.importFolder(url, budget: budget)
            var notes = warningNotes(from: result.diagnostics)
            if result.disabledGroupCount > 0 {
                notes.append(.disabledGroupPreserved(result.disabledGroupCount))
            }
            if result.wordBoundaryCount > 0 {
                notes.append(.wordBoundaryPreserved(result.wordBoundaryCount))
            }
            return (ImportResult(
                kind: .textExpander,
                groups: result.groups,
                snippetCount: result.snippetCount,
                imageCount: 0,
                sourcePath: result.sourcePath,
                notes: notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized
            ), [])

        case .espanso:
            let result = try EspansoImporter.importFrom(
                url,
                imageStore: imageStore,
                budget: budget,
                stageAttachments: stageAttachments
            )
            var notes: [ImportNote] = []
            if result.imageCount > 0 {
                notes.append(.imageMatchImported(result.imageCount))
            }
            if result.appScopedCount > 0 {
                notes.append(.appScopePreserved(result.appScopedCount))
            }
            notes.append(contentsOf: warningNotes(
                from: result.diagnostics,
                foldMissingTriggerIntoUnsupported: true
            ))
            return (ImportResult(
                kind: .espanso,
                groups: result.groups,
                snippetCount: result.snippetCount,
                imageCount: result.imageCount,
                sourcePath: result.sourcePath,
                notes: notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized
            ), result.stagedAttachments)

        case .devTypeArchive:
            let result = try DevTypeArchiveImporter.importArchive(
                url,
                imageStore: imageStore,
                budget: budget,
                stageAttachments: stageAttachments
            )
            var notes: [ImportNote] = []
            if result.imageCount > 0 {
                notes.append(.imageMatchImported(result.imageCount))
            }
            notes.append(contentsOf: warningNotes(from: result.diagnostics))
            return (ImportResult(
                kind: .devTypeArchive,
                groups: result.groups,
                snippetCount: result.snippetCount,
                imageCount: result.imageCount,
                sourcePath: result.sourcePath,
                notes: notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized
            ), result.stagedAttachments)

        case .devTypeJSON:
            let result = try DevTypeJSONImporter.importFile(url, budget: budget)
            let notes = warningNotes(from: result.diagnostics)
            return (ImportResult(
                kind: .devTypeJSON,
                groups: result.groups,
                snippetCount: result.snippetCount,
                imageCount: 0,
                sourcePath: result.sourcePath,
                notes: notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized
            ), [])

        case .raycastJSON:
            let result = try RaycastJSONImporter.importFile(url, budget: budget)
            let notes = warningNotes(from: result.diagnostics)
            return (ImportResult(
                kind: .raycastJSON,
                groups: result.groups,
                snippetCount: result.snippetCount,
                imageCount: 0,
                sourcePath: result.sourcePath,
                notes: notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized
            ), [])

        case .csv:
            let result = try CSVImporter.importFile(url, budget: budget)
            let notes = warningNotes(from: result.diagnostics)
            return (ImportResult(
                kind: .csv,
                groups: result.groups,
                snippetCount: result.snippetCount,
                imageCount: 0,
                sourcePath: result.sourcePath,
                notes: notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized
            ), [])

        case .alfred:
            let result = try AlfredImporter.importArchive(url, budget: budget)
            let notes = warningNotes(from: result.diagnostics)
            return (ImportResult(
                kind: .alfred,
                groups: result.groups,
                snippetCount: result.snippetCount,
                imageCount: 0,
                sourcePath: result.sourcePath,
                notes: notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized
            ), [])
        }
    }

    // MARK: - Sanitized Migration Report

    /// Builds a plain-text migration summary for export via `NSSavePanel`.
    /// Deliberately omits `sourcePath` and any private filesystem paths outside group names.
    public static func formatMigrationReport(
        for plan: ImportPlan,
        loc: LocalizationManager = .shared
    ) -> String {
        formatMigrationReport(for: plan.result, loc: loc)
    }

    /// Builds a plain-text migration summary from a parsed `ImportResult`.
    /// Deliberately omits `sourcePath` and any private filesystem paths outside group names.
    public static func formatMigrationReport(
        for result: ImportResult,
        loc: LocalizationManager = .shared
    ) -> String {
        let skipped = result.diagnostics.filter { $0.severity == .skipped }
        let downgraded = result.diagnostics.filter { $0.severity == .downgraded }
        let translated = result.diagnostics.filter { $0.severity == .translated }

        var lines: [String] = []
        lines.append(loc.s("import.report.header"))
        lines.append(loc.s("import.report.source", result.kind.rawValue))
        lines.append(loc.s("import.report.importable", result.snippetCount, result.groupCount))
        lines.append(loc.s(
            "import.report.summary",
            result.diagnostics.count,
            skipped.count,
            downgraded.count,
            translated.count
        ))

        if result.diagnostics.isEmpty {
            if result.notes.isEmpty {
                lines.append("")
                lines.append(loc.s("import.report.empty"))
            } else {
                lines.append("")
                for note in result.notes {
                    lines.append(sanitizeReportField(note.localizedDescription(using: loc)))
                }
            }
        } else {
            lines.append("")
            for item in result.diagnostics {
                let severityLabel: String
                switch item.severity {
                case .skipped: severityLabel = loc.s("import.preview.filter.skipped")
                case .downgraded: severityLabel = loc.s("import.preview.filter.downgraded")
                case .translated: severityLabel = loc.s("import.preview.filter.translated")
                case .needsReview: severityLabel = loc.s("import.preview.filter.needsReview")
                }
                let triggerPart = item.trigger.isEmpty
                    ? loc.s("import.diagnostic.noTrigger")
                    : sanitizeReportField(item.trigger)
                let titlePart = sanitizeReportField(item.displayTitle)
                let groupPart = sanitizeReportField(item.groupName)
                let reasonPart = sanitizeReportField(item.localizedReason(using: loc))
                lines.append("[\(severityLabel)] \(triggerPart) | \(titlePart) | \(groupPart) | \(reasonPart)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func sanitizeReportField(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
