import Foundation

/// Declares which optional snippet flags and attachment types an import source
/// can authoritatively represent during `.merge` imports.
public struct MergeFieldCapabilities: OptionSet, Equatable, Hashable, Sendable {
    public let rawValue: UInt

    public init(rawValue: UInt) {
        self.rawValue = rawValue
    }

    public static let pinned = MergeFieldCapabilities(rawValue: 1 << 0)
    public static let regexTrigger = MergeFieldCapabilities(rawValue: 1 << 1)
    public static let parameterizedTrigger = MergeFieldCapabilities(rawValue: 1 << 2)
    public static let ignoreGroupAffixes = MergeFieldCapabilities(rawValue: 1 << 3)
    public static let imageAttachments = MergeFieldCapabilities(rawValue: 1 << 4)
    public static let rtfdAttachments = MergeFieldCapabilities(rawValue: 1 << 5)

    /// Full native DevType fidelity (all optional flags and attachment types).
    public static let allNative: MergeFieldCapabilities = [
        .pinned,
        .regexTrigger,
        .parameterizedTrigger,
        .ignoreGroupAffixes,
        .imageAttachments,
        .rtfdAttachments
    ]
}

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
        case typinator = "Typinator"
        case aText = "aText"
        case devTypePackage = "DevType Package"
        case devTypeArchive = "DevType Archive"
        case devTypeJSON = "DevType JSON"
        case raycastJSON = "Raycast JSON"
        case csv = "CSV"
        case alfred = "Alfred"
        case macOSTextReplacement = "macOS Text Replacements"
        case batch = "Multiple Sources"

        /// Declares which optional flags and attachment types this source format can
        /// authoritatively represent during `.merge` imports.
        public var mergeFieldCapabilities: MergeFieldCapabilities {
            switch self {
            case .devTypePackage:
                return .allNative
            case .devTypeArchive:
                return [.pinned, .regexTrigger, .parameterizedTrigger, .ignoreGroupAffixes, .imageAttachments]
            case .devTypeJSON:
                return [.regexTrigger, .parameterizedTrigger]
            case .espanso:
                return [.regexTrigger, .parameterizedTrigger, .imageAttachments]
            case .textExpander, .aText:
                return [.imageAttachments, .rtfdAttachments]
            case .typinator, .raycastJSON, .csv, .alfred, .macOSTextReplacement, .batch:
                return []
            }
        }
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
        case mutedAppsRestored(Int)
        case preferencesRestored
        case sidecarsSkipped
        case encryptedSyncVaultNotRestored
        case injectionPoliciesRestored
        case injectionPoliciesUnreadable
        case appRulesRestored
        case appRulesUnreadable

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
            case .mutedAppsRestored(let count):
                return loc.p("alert.import.note.mutedAppsRestored", count: count, count)
            case .preferencesRestored:
                return loc.s("alert.import.note.preferencesRestored")
            case .sidecarsSkipped:
                return loc.s("alert.import.note.sidecarsSkipped")
            case .injectionPoliciesRestored:
                return loc.s("alert.import.note.injectionPoliciesRestored")
            case .injectionPoliciesUnreadable:
                return loc.s("alert.import.note.injectionPoliciesUnreadable")
            case .appRulesRestored:
                return loc.s("alert.import.note.appRulesRestored")
            case .appRulesUnreadable:
                return loc.s("alert.import.note.appRulesUnreadable")
            case .encryptedSyncVaultNotRestored:
                return loc.s("alert.import.note.encryptedSyncVaultNotRestored")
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
        case unreferencedUnderscoreMatchFile
        case unsupportedScopeRegex
        // Downgraded
        case richTextDowngraded
        case scriptImportedLiterally
        case markdownImportedLiterally
        case uppercaseStyleNotAdapted
        case inlineKeyMacro
        case unsupportedKeyMacro
        case placeholderApproximate
        case unsupportedPlaceholder
        case brokenSnippetReference
        case externalImageCleared
        case dynamicPlaceholderNotAdapted
        /// A match listed more trigger spellings than DevType keeps (`SnippetModel.maxTriggerAliases`
        /// aliases, or none on a regex/parameterized trigger); the extra spellings were not imported.
        case triggerAliasesDropped
        // Translated
        case formTranslated
        case variableTranslated
        case matchReferenceTranslated
        case caseAdaptationPreserved
        case regexTriggerTranslated
        case placeholderTranslated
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
            case .unreferencedUnderscoreMatchFile: return "import.diagnostic.reason.unreferencedUnderscoreMatchFile"
            case .unsupportedScopeRegex: return "import.diagnostic.reason.unsupportedScopeRegex"
            case .richTextDowngraded: return "import.diagnostic.reason.richTextDowngraded"
            case .scriptImportedLiterally: return "import.diagnostic.reason.scriptImportedLiterally"
            case .markdownImportedLiterally: return "import.diagnostic.reason.markdownImportedLiterally"
            case .uppercaseStyleNotAdapted: return "import.diagnostic.reason.uppercaseStyleNotAdapted"
            case .inlineKeyMacro: return "import.diagnostic.reason.inlineKeyMacro"
            case .unsupportedKeyMacro: return "import.diagnostic.reason.unsupportedKeyMacro"
            case .placeholderApproximate: return "import.diagnostic.reason.placeholderApproximate"
            case .unsupportedPlaceholder: return "import.diagnostic.reason.unsupportedPlaceholder"
            case .brokenSnippetReference: return "import.diagnostic.reason.brokenSnippetReference"
            case .externalImageCleared: return "import.diagnostic.reason.externalImageCleared"
            case .dynamicPlaceholderNotAdapted: return "import.diagnostic.reason.dynamicPlaceholderNotAdapted"
            case .triggerAliasesDropped: return "import.diagnostic.reason.triggerAliasesDropped"
            case .formTranslated: return "import.diagnostic.reason.formTranslated"
            case .variableTranslated: return "import.diagnostic.reason.variableTranslated"
            case .matchReferenceTranslated: return "import.diagnostic.reason.matchReferenceTranslated"
            case .caseAdaptationPreserved: return "import.diagnostic.reason.caseAdaptationPreserved"
            case .regexTriggerTranslated: return "import.diagnostic.reason.regexTriggerTranslated"
            case .placeholderTranslated: return "import.diagnostic.reason.placeholderTranslated"
            case .executableRequiresApproval: return "import.diagnostic.reason.executableRequiresApproval"
            }
        }

        public func localizedDescription(using loc: LocalizationManager = .shared) -> String {
            loc.s(localizationKey)
        }
    }

    /// Quick-fix remediation action applied by the user to a flagged placeholder token in import preview.
    public enum ImportRemediationAction: Equatable, Sendable {
        /// Keep the flagged placeholder token verbatim as literal text.
        case keepLiteral
        /// Convert the flagged placeholder token into a native `%filltext:name=...%` fill-in macro.
        case convertToFillText(fieldName: String)
        /// Remove the flagged placeholder token from the snippet body.
        case stripToken
    }

    /// Per-item diagnostic surfaced in the pre-commit preview workbench and migration report.
    /// Deliberately excludes private filesystem paths outside `groupName`.
    public struct ImportDiagnostic: Equatable, Sendable {
        public let trigger: String
        public let title: String
        public let groupName: String
        public let severity: ImportDiagnosticSeverity
        public let reason: ImportDiagnosticReason
        public let snippetID: UUID?
        public let sourceToken: String?
        public let beforePreview: String?
        public let afterPreview: String?

        public init(
            trigger: String,
            title: String = "",
            groupName: String,
            severity: ImportDiagnosticSeverity,
            reason: ImportDiagnosticReason,
            snippetID: UUID? = nil,
            sourceToken: String? = nil,
            beforePreview: String? = nil,
            afterPreview: String? = nil
        ) {
            self.trigger = trigger
            self.title = title
            self.groupName = groupName
            self.severity = severity
            self.reason = reason
            self.snippetID = snippetID
            self.sourceToken = sourceToken
            self.beforePreview = beforePreview
            self.afterPreview = afterPreview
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
        /// Decoded `muted-apps.json` sidecar from a `.devtype` or `.devtype.zip` package.
        public let mutedApps: [String]?
        /// Decoded filter mode from `muted-apps.json` (`denylist` or `allowlist`).
        public let mutedAppsFilterMode: AppMuteFilterMode?
        /// Decoded `preferences.json` sidecar from a `.devtype` or `.devtype.zip` package.
        public let preferences: SyncedPreferencesSnapshot?
        /// Decoded `injection-policies.json` (per-app delivery rules) sidecar from a `.devtype`
        /// or `.devtype.zip` package. Never applied unless the user opts in at preview.
        public let injectionPolicies: AppInjectionPolicySnapshot?
        /// Decoded `app-rules.json` (unified app rules) sidecar from a `.devtype`
        /// or `.devtype.zip` package. Never applied unless the user opts in at preview.
        public let appRules: AppRuleSnapshot?
        /// True when the imported package also contained `secrets.syncvault` (never auto-restored).
        public let hasEncryptedSyncVault: Bool
        /// Structured app-specific configuration rules parsed from Espanso `config/*.yml`.
        public let appRuleProposals: [AppRuleProposal]

        public var groupCount: Int { groups.count }

        /// Deduplicated macOS bundle IDs approved for global `AppMuteStore` muting on commit
        /// (whole-app rules without a window-title filter).
        public var approvedGlobalMuteBundleIDs: [String] {
            var seen: Set<String> = []
            var ordered: [String] = []
            for proposal in appRuleProposals
            where proposal.disablesExpansion
                && proposal.applyGlobalMute
                && proposal.status == .resolved
                && (proposal.filterTitleRegex?.isEmpty ?? true) {
                for bundleID in proposal.resolvedBundleIDs {
                    let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let key = trimmed.lowercased()
                    if seen.insert(key).inserted {
                        ordered.append(trimmed)
                    }
                }
            }
            return ordered
        }

        /// Deduplicated global `AppContextRule` entries approved for `AppRuleStore` on commit
        /// (e.g. Espanso `enable: false` rules with `filter_title`).
        public var approvedGlobalContextRules: [AppContextRule] {
            var seen: Set<String> = []
            var ordered: [AppContextRule] = []
            for proposal in appRuleProposals
            where proposal.disablesExpansion
                && proposal.applyGlobalMute
                && proposal.status == .resolved {
                guard let rawTitleRegex = proposal.filterTitleRegex?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawTitleRegex.isEmpty else {
                    continue
                }
                let titlePattern = rawTitleRegex.lowercased().hasPrefix(ScopePatternMatcher.regexPrefix)
                    ? rawTitleRegex
                    : "\(ScopePatternMatcher.regexPrefix)\(rawTitleRegex)"
                let bundles = proposal.resolvedBundleIDs
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if bundles.isEmpty {
                    let key = "|\(titlePattern.lowercased())"
                    if seen.insert(key).inserted {
                        ordered.append(AppContextRule(
                            bundleID: nil,
                            urlPattern: nil,
                            windowTitlePattern: titlePattern,
                            rule: AppRule(enabled: false)
                        ))
                    }
                } else {
                    for bundleID in bundles {
                        let key = "\(bundleID.lowercased())|\(titlePattern.lowercased())"
                        if seen.insert(key).inserted {
                            ordered.append(AppContextRule(
                                bundleID: bundleID,
                                urlPattern: nil,
                                windowTitlePattern: titlePattern,
                                rule: AppRule(enabled: false)
                            ))
                        }
                    }
                }
            }
            return ordered
        }

        public init(
            kind: SourceKind,
            groups: [SnippetGroup],
            snippetCount: Int,
            imageCount: Int,
            sourcePath: String,
            notes: [ImportNote],
            diagnostics: [ImportDiagnostic],
            skippedOversized: Int,
            mutedApps: [String]? = nil,
            mutedAppsFilterMode: AppMuteFilterMode? = nil,
            preferences: SyncedPreferencesSnapshot? = nil,
            injectionPolicies: AppInjectionPolicySnapshot? = nil,
            appRules: AppRuleSnapshot? = nil,
            hasEncryptedSyncVault: Bool = false,
            appRuleProposals: [AppRuleProposal] = []
        ) {
            self.kind = kind
            self.groups = groups
            self.snippetCount = snippetCount
            self.imageCount = imageCount
            self.sourcePath = sourcePath
            self.notes = notes
            self.diagnostics = diagnostics
            self.skippedOversized = skippedOversized
            self.mutedApps = mutedApps
            self.mutedAppsFilterMode = mutedAppsFilterMode
            self.preferences = preferences
            self.injectionPolicies = injectionPolicies
            self.appRules = appRules
            self.hasEncryptedSyncVault = hasEncryptedSyncVault
            self.appRuleProposals = appRuleProposals
        }

        /// Returns a copy with additional commit-time notes appended (for example sidecar restore results).
        public func appendingNotes(_ extraNotes: [ImportNote]) -> ImportResult {
            guard !extraNotes.isEmpty else { return self }
            return ImportResult(
                kind: kind,
                groups: groups,
                snippetCount: snippetCount,
                imageCount: imageCount,
                sourcePath: sourcePath,
                notes: notes + extraNotes,
                diagnostics: diagnostics,
                skippedOversized: skippedOversized,
                mutedApps: mutedApps,
                mutedAppsFilterMode: mutedAppsFilterMode,
                preferences: preferences,
                injectionPolicies: injectionPolicies,
                appRules: appRules,
                hasEncryptedSyncVault: hasEncryptedSyncVault,
                appRuleProposals: appRuleProposals
            )
        }
    }

    /// Immutable, value-semantic result of reading and parsing one import source.
    ///
    /// The UI keeps this exact value from preview through confirmation. Committing
    /// a plan therefore cannot observe a changed, moved, or deleted source file.
    public struct ImportPlan: Equatable {
        public let result: ImportResult
        /// Explicit opt-in flag indicating whether bundled `mutedApps` should be merged on commit.
        public let restoreMutedApps: Bool
        /// Explicit opt-in flag indicating whether bundled `preferences` should be applied on commit.
        public let restorePreferences: Bool
        /// Explicit opt-in flag indicating whether bundled per-app delivery rules
        /// (`injection-policies.json`) replace the local ones on commit. Never on by default.
        public let restoreInjectionPolicies: Bool
        /// Explicit opt-in flag indicating whether bundled unified app rules
        /// (`app-rules.json`) replace the local ones on commit. Never on by default.
        public let restoreAppRules: Bool
        /// True when this plan was assembled from multiple selected import sources.
        public let isBatchImport: Bool
        /// Per-group field capability masks aligned with `result.groups` so batch
        /// imports preserve each group's exact source format provenance.
        public let groupCapabilities: [MergeFieldCapabilities]
        private let stagedAttachments: [StagedAttachment]
        private let stagedRichTextDocuments: [StagedRichTextDocument]
        private let imageStore: ImageAttachmentStore
        private let richTextStore: RichTextDocumentStore

        public var kind: SourceKind { result.kind }
        public var groups: [SnippetGroup] { result.groups }
        public var snippetCount: Int { result.snippetCount }
        public var imageCount: Int { result.imageCount }
        public var groupCount: Int { result.groupCount }
        public var sourcePath: String { result.sourcePath }
        public var notes: [ImportNote] { result.notes }
        public var diagnostics: [ImportDiagnostic] { result.diagnostics }
        public var skippedOversized: Int { result.skippedOversized }
        public var mutedApps: [String]? { result.mutedApps }
        public var mutedAppsFilterMode: AppMuteFilterMode? { result.mutedAppsFilterMode }
        public var preferences: SyncedPreferencesSnapshot? { result.preferences }
        public var injectionPolicies: AppInjectionPolicySnapshot? { result.injectionPolicies }
        public var appRules: AppRuleSnapshot? { result.appRules }
        public var hasEncryptedSyncVault: Bool { result.hasEncryptedSyncVault }

        /// Number of non-empty muted app bundle IDs bundled in the package sidecar.
        public var restorableMutedAppCount: Int {
            (result.mutedApps ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .count
        }

        public var hasMutedAppsSidecar: Bool {
            restorableMutedAppCount > 0 || result.mutedAppsFilterMode == .allowlist
        }
        public var hasPreferencesSidecar: Bool { result.preferences != nil }
        public var hasInjectionPoliciesSidecar: Bool { result.injectionPolicies != nil }
        public var hasAppRulesSidecar: Bool { result.appRules != nil }
        public var hasRestorableSidecars: Bool {
            hasAppRulesSidecar || hasMutedAppsSidecar || hasPreferencesSidecar || hasInjectionPoliciesSidecar
        }
        public var appRuleProposals: [AppRuleProposal] { result.appRuleProposals }
        public var approvedGlobalMuteBundleIDs: [String] { result.approvedGlobalMuteBundleIDs }
        public var approvedGlobalContextRules: [AppContextRule] { result.approvedGlobalContextRules }

        /// Returns the merge field capabilities for the imported group at `index`.
        public func mergeCapabilities(forGroupAt index: Int) -> MergeFieldCapabilities {
            guard groupCapabilities.indices.contains(index) else {
                return result.kind.mergeFieldCapabilities
            }
            return groupCapabilities[index]
        }

        fileprivate init(
            result: ImportResult,
            groupCapabilities: [MergeFieldCapabilities]? = nil,
            stagedAttachments: [StagedAttachment] = [],
            stagedRichTextDocuments: [StagedRichTextDocument] = [],
            imageStore: ImageAttachmentStore = .shared,
            richTextStore: RichTextDocumentStore = .shared,
            restoreMutedApps: Bool = false,
            restorePreferences: Bool = false,
            restoreInjectionPolicies: Bool = false,
            restoreAppRules: Bool = false,
            isBatchImport: Bool = false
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
                skippedOversized: result.skippedOversized,
                mutedApps: result.mutedApps,
                mutedAppsFilterMode: result.mutedAppsFilterMode,
                preferences: result.preferences,
                injectionPolicies: result.injectionPolicies,
                appRules: result.appRules,
                hasEncryptedSyncVault: result.hasEncryptedSyncVault,
                appRuleProposals: result.appRuleProposals
            )
            let defaultCapability = result.kind.mergeFieldCapabilities
            if let groupCapabilities, groupCapabilities.count == result.groups.count {
                self.groupCapabilities = groupCapabilities
            } else if let groupCapabilities {
                var aligned = Array(groupCapabilities.prefix(result.groups.count))
                if aligned.count < result.groups.count {
                    aligned.append(contentsOf: Array(repeating: defaultCapability, count: result.groups.count - aligned.count))
                }
                self.groupCapabilities = aligned
            } else {
                self.groupCapabilities = Array(repeating: defaultCapability, count: result.groups.count)
            }
            self.restoreMutedApps = restoreMutedApps
            self.restorePreferences = restorePreferences
            self.restoreInjectionPolicies = restoreInjectionPolicies
            self.restoreAppRules = restoreAppRules
            self.isBatchImport = isBatchImport
            self.stagedAttachments = stagedAttachments
            self.stagedRichTextDocuments = stagedRichTextDocuments
            self.imageStore = imageStore
            self.richTextStore = richTextStore
        }

        public static func == (lhs: ImportPlan, rhs: ImportPlan) -> Bool {
            lhs.result == rhs.result
                && lhs.groupCapabilities == rhs.groupCapabilities
                && lhs.restoreMutedApps == rhs.restoreMutedApps
                && lhs.restorePreferences == rhs.restorePreferences
                && lhs.restoreInjectionPolicies == rhs.restoreInjectionPolicies
                && lhs.restoreAppRules == rhs.restoreAppRules
                && lhs.isBatchImport == rhs.isBatchImport
                && lhs.stagedAttachments == rhs.stagedAttachments
                && lhs.stagedRichTextDocuments == rhs.stagedRichTextDocuments
        }

        /// Returns a copy of this plan with explicit sidecar restoration selections.
        public func withSidecarRestoration(
            mutedApps: Bool,
            preferences: Bool,
            injectionPolicies: Bool = false,
            appRules: Bool = false
        ) -> ImportPlan {
            ImportPlan(
                result: result,
                groupCapabilities: groupCapabilities,
                stagedAttachments: stagedAttachments,
                stagedRichTextDocuments: stagedRichTextDocuments,
                imageStore: imageStore,
                richTextStore: richTextStore,
                restoreMutedApps: mutedApps && hasMutedAppsSidecar,
                restorePreferences: preferences && hasPreferencesSidecar,
                restoreInjectionPolicies: injectionPolicies && hasInjectionPoliciesSidecar,
                restoreAppRules: appRules && hasAppRulesSidecar,
                isBatchImport: isBatchImport
            )
        }

        /// Rewrites each flagged token in one left-to-right pass over the original body.
        ///
        /// At every position the longest flagged token that starts there wins, and its span is
        /// consumed, so a shorter token is never matched inside a longer one (`{date}` inside
        /// `{{date}}`), a kept-literal token protects its own span, and text produced by one
        /// remediation is never re-scanned by another.
        static func applyingTokenRemediations(
            _ actions: [String: ImportRemediationAction],
            to body: String
        ) -> String {
            let tokens = actions.keys
                .filter { !$0.isEmpty }
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
            guard !tokens.isEmpty else { return body }

            var output = ""
            var index = body.startIndex
            while index < body.endIndex {
                let rest = body[index...]
                guard let token = tokens.first(where: { rest.hasPrefix($0) }),
                      let action = actions[token] else {
                    output.append(body[index])
                    index = body.index(after: index)
                    continue
                }
                switch action {
                case .keepLiteral:
                    output += token
                case .convertToFillText(let fieldName):
                    output += FillInBuilder.fillText(name: fieldName, defaultValue: "")
                case .stripToken:
                    break
                }
                index = body.index(index, offsetBy: token.count)
            }
            return output
        }

        /// Derives a new immutable `ImportPlan` snapshot after applying user exclusions,
        /// per-token quick-fix remediations, app-rule remediations, and optional sidecar selection
        /// flags from the import preview workbench.
        public func applyingRemediations(
            excludedSnippetIDs: Set<UUID> = [],
            tokenRemediations: [UUID: [String: ImportRemediationAction]] = [:],
            appRuleRemediations: [UUID: AppRuleRemediation] = [:],
            restoreMutedApps: Bool? = nil,
            restorePreferences: Bool? = nil,
            restoreInjectionPolicies: Bool? = nil,
            restoreAppRules: Bool? = nil
        ) -> ImportPlan {
            let nextRestoreMutedApps = (restoreMutedApps ?? self.restoreMutedApps) && hasMutedAppsSidecar
            let nextRestorePreferences = (restorePreferences ?? self.restorePreferences) && hasPreferencesSidecar
            let nextRestoreInjectionPolicies = (restoreInjectionPolicies ?? self.restoreInjectionPolicies)
                && hasInjectionPoliciesSidecar
            let nextRestoreAppRules = (restoreAppRules ?? self.restoreAppRules)
                && hasAppRulesSidecar

            guard !excludedSnippetIDs.isEmpty || !tokenRemediations.isEmpty || !appRuleRemediations.isEmpty else {
                if nextRestoreMutedApps == self.restoreMutedApps
                    && nextRestorePreferences == self.restorePreferences
                    && nextRestoreInjectionPolicies == self.restoreInjectionPolicies
                    && nextRestoreAppRules == self.restoreAppRules {
                    return self
                }
                return ImportPlan(
                    result: result,
                    groupCapabilities: groupCapabilities,
                    stagedAttachments: stagedAttachments,
                    stagedRichTextDocuments: stagedRichTextDocuments,
                    imageStore: imageStore,
                    richTextStore: richTextStore,
                    restoreMutedApps: nextRestoreMutedApps,
                    restorePreferences: nextRestorePreferences,
                    restoreInjectionPolicies: nextRestoreInjectionPolicies,
                    restoreAppRules: nextRestoreAppRules,
                    isBatchImport: isBatchImport
                )
            }

            var updatedBodyByID: [UUID: String] = [:]
            var updatedGroups: [SnippetGroup] = []
            var updatedGroupCapabilities: [MergeFieldCapabilities] = []
            for (groupIndex, group) in result.groups.enumerated() {
                var keptSnippets: [SnippetModel] = []
                for var snippet in group.snippets {
                    if excludedSnippetIDs.contains(snippet.id) {
                        continue
                    }
                    if let actions = tokenRemediations[snippet.id], !actions.isEmpty {
                        let body = Self.applyingTokenRemediations(actions, to: snippet.replacementText)
                        snippet.replacementText = body
                        updatedBodyByID[snippet.id] = body
                    }
                    keptSnippets.append(snippet)
                }
                if !keptSnippets.isEmpty {
                    var copy = group
                    copy.snippets = keptSnippets
                    updatedGroups.append(copy)
                    updatedGroupCapabilities.append(mergeCapabilities(forGroupAt: groupIndex))
                }
            }

            var updatedProposals: [AppRuleProposal] = []
            updatedProposals.reserveCapacity(result.appRuleProposals.count)
            for proposal in result.appRuleProposals {
                guard let remediation = appRuleRemediations[proposal.id] else {
                    updatedProposals.append(proposal)
                    continue
                }

                let normalizedBound = (remediation.boundBundleIDs ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let effectiveBundles = !normalizedBound.isEmpty ? normalizedBound : proposal.resolvedBundleIDs
                let effectiveStatus: AppRuleProposal.ResolutionStatus
                if remediation.isSkipped {
                    effectiveStatus = .skipped
                } else if proposal.status == .unsupportedRegex {
                    effectiveStatus = .unsupportedRegex
                } else if !effectiveBundles.isEmpty || !proposal.hasAppFilter {
                    effectiveStatus = .resolved
                } else {
                    effectiveStatus = .unresolved
                }

                let canMuteGlobally = proposal.disablesExpansion
                    && effectiveStatus == .resolved
                    && (!effectiveBundles.isEmpty || !(proposal.filterTitleRegex?.isEmpty ?? true))
                let effectiveGlobalMute: Bool
                if remediation.isSkipped || !canMuteGlobally {
                    effectiveGlobalMute = false
                } else if let overrideMute = remediation.applyGlobalMute {
                    effectiveGlobalMute = overrideMute
                } else {
                    effectiveGlobalMute = proposal.applyGlobalMute
                }

                let updatedProposal = AppRuleProposal(
                    id: proposal.id,
                    configName: proposal.configName,
                    filterExec: proposal.filterExec,
                    filterClass: proposal.filterClass,
                    filterTitleRegex: proposal.filterTitleRegex,
                    disablesExpansion: proposal.disablesExpansion,
                    resolvedBundleIDs: effectiveBundles,
                    activatedMatchFiles: proposal.activatedMatchFiles,
                    affectedGroupNames: proposal.affectedGroupNames,
                    status: effectiveStatus,
                    applyGlobalMute: effectiveGlobalMute
                )
                updatedProposals.append(updatedProposal)

                let targetGroupNames = Set(proposal.affectedGroupNames)
                let appliesToAllGroups = targetGroupNames.isEmpty && proposal.disablesExpansion
                for index in updatedGroups.indices {
                    let groupName = updatedGroups[index].name
                    guard appliesToAllGroups || targetGroupNames.contains(groupName) else { continue }

                    if remediation.isSkipped {
                        for bundleID in proposal.resolvedBundleIDs {
                            updatedGroups[index].includeApps.removeAll { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
                            updatedGroups[index].excludeApps.removeAll { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
                        }
                        if let exec = proposal.filterExec {
                            updatedGroups[index].includeExecPatterns.removeAll { $0 == exec }
                            updatedGroups[index].excludeExecPatterns.removeAll { $0 == exec }
                        }
                        if let titleRegex = proposal.filterTitleRegex {
                            updatedGroups[index].includeWindowTitleRegexes.removeAll { $0 == titleRegex }
                            updatedGroups[index].excludeWindowTitleRegexes.removeAll { $0 == titleRegex }
                        }
                        continue
                    }

                    if !normalizedBound.isEmpty, let exec = proposal.filterExec {
                        updatedGroups[index].includeExecPatterns.removeAll { $0 == exec }
                        updatedGroups[index].excludeExecPatterns.removeAll { $0 == exec }
                    }

                    if proposal.disablesExpansion {
                        if effectiveGlobalMute {
                            for bundleID in effectiveBundles {
                                updatedGroups[index].excludeApps.removeAll { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
                            }
                        } else {
                            for bundleID in effectiveBundles
                            where !updatedGroups[index].excludeApps.contains(where: { $0.caseInsensitiveCompare(bundleID) == .orderedSame }) {
                                updatedGroups[index].excludeApps.append(bundleID)
                            }
                        }
                    } else if !normalizedBound.isEmpty {
                        for bundleID in normalizedBound
                        where !updatedGroups[index].includeApps.contains(where: { $0.caseInsensitiveCompare(bundleID) == .orderedSame }) {
                            updatedGroups[index].includeApps.append(bundleID)
                        }
                    }
                }
            }

            let remainingTokens = Set(
                updatedGroups.flatMap(\.snippets).map(\.imagePath).filter { !$0.isEmpty }
            )
            let keptAttachments = stagedAttachments.filter { remainingTokens.contains($0.token) }
            let remainingRTFDTokens = Set(
                updatedGroups.flatMap(\.snippets).map(\.rtfdPath).filter { !$0.isEmpty }
            )
            let keptRichTextDocuments = stagedRichTextDocuments.filter {
                remainingRTFDTokens.contains($0.token)
            }

            var updatedDiagnostics: [ImportDiagnostic] = []
            for diagnostic in result.diagnostics {
                if let snippetID = diagnostic.snippetID, excludedSnippetIDs.contains(snippetID) {
                    continue
                }
                if let snippetID = diagnostic.snippetID,
                   let token = diagnostic.sourceToken,
                   let action = tokenRemediations[snippetID]?[token] {
                    switch action {
                    case .keepLiteral, .stripToken:
                        continue
                    case .convertToFillText:
                        let converted = ImportDiagnostic(
                            trigger: diagnostic.trigger,
                            title: diagnostic.title,
                            groupName: diagnostic.groupName,
                            severity: .translated,
                            reason: .placeholderTranslated,
                            snippetID: snippetID,
                            sourceToken: token,
                            beforePreview: diagnostic.beforePreview,
                            afterPreview: updatedBodyByID[snippetID] ?? diagnostic.afterPreview
                        )
                        if !updatedDiagnostics.contains(converted) {
                            updatedDiagnostics.append(converted)
                        }
                        continue
                    }
                }
                updatedDiagnostics.append(diagnostic)
            }

            let updatedResult = ImportResult(
                kind: result.kind,
                groups: updatedGroups,
                snippetCount: updatedGroups.reduce(0) { $0 + $1.snippets.count },
                imageCount: updatedGroups.flatMap(\.snippets).filter { !$0.imagePath.isEmpty }.count,
                sourcePath: result.sourcePath,
                notes: result.notes,
                diagnostics: updatedDiagnostics,
                skippedOversized: result.skippedOversized,
                mutedApps: result.mutedApps,
                mutedAppsFilterMode: result.mutedAppsFilterMode,
                preferences: result.preferences,
                injectionPolicies: result.injectionPolicies,
                appRules: result.appRules,
                hasEncryptedSyncVault: result.hasEncryptedSyncVault,
                appRuleProposals: updatedProposals
            )
            return ImportPlan(
                result: updatedResult,
                groupCapabilities: updatedGroupCapabilities,
                stagedAttachments: keptAttachments,
                stagedRichTextDocuments: keptRichTextDocuments,
                imageStore: imageStore,
                richTextStore: richTextStore,
                restoreMutedApps: nextRestoreMutedApps,
                restorePreferences: nextRestorePreferences,
                restoreInjectionPolicies: nextRestoreInjectionPolicies,
                restoreAppRules: nextRestoreAppRules,
                isBatchImport: isBatchImport
            )
        }

        /// Promotes only after the user confirms. Every file written by this
        /// attempt is returned to the caller so a refused library save can undo
        /// the promotion without touching pre-existing attachments.
        internal func materializeAttachments() throws -> MaterializedImport {
            guard !stagedAttachments.isEmpty || !stagedRichTextDocuments.isEmpty else {
                return MaterializedImport(
                    result: result,
                    writtenPaths: [],
                    writtenRTFDPaths: [],
                    imageStore: imageStore,
                    richTextStore: richTextStore
                )
            }
            let promotedImages = try SnippetImporter.materializeAttachments(
                in: result.groups,
                attachments: stagedAttachments,
                imageStore: imageStore
            )
            let promotedRTFD: (groups: [SnippetGroup], writtenPaths: [String])
            do {
                promotedRTFD = try SnippetImporter.materializeRichTextDocuments(
                    in: promotedImages.groups,
                    documents: stagedRichTextDocuments,
                    richTextStore: richTextStore
                )
            } catch {
                let cleanup = SnippetImporter.cleanupAttachments(
                    promotedImages.writtenPaths,
                    imageStore: imageStore
                )
                SnippetImporter.logIncompleteAttachmentCleanup(cleanup)
                throw error
            }
            let materializedResult = ImportResult(
                kind: result.kind,
                groups: promotedRTFD.groups,
                snippetCount: promotedRTFD.groups.reduce(0) { $0 + $1.snippets.count },
                imageCount: result.imageCount,
                sourcePath: result.sourcePath,
                notes: result.notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized,
                mutedApps: result.mutedApps,
                mutedAppsFilterMode: result.mutedAppsFilterMode,
                preferences: result.preferences,
                injectionPolicies: result.injectionPolicies,
                appRules: result.appRules,
                hasEncryptedSyncVault: result.hasEncryptedSyncVault,
                appRuleProposals: result.appRuleProposals
            )
            return MaterializedImport(
                result: materializedResult,
                writtenPaths: promotedImages.writtenPaths,
                writtenRTFDPaths: promotedRTFD.writtenPaths,
                imageStore: imageStore,
                richTextStore: richTextStore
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
                return "Could not detect a snippet library at: \(p)\n\nChoose a DevType package (.devtype or .devtype.zip), a DevType archive (.devtypelib), a TextExpander settings folder (.textexpandersettings) or .textexpander group file, an Espanso folder or .yml file, a Typinator Sets folder or .tyset/.typinator file, an aText data folder or .atext file, a DevType or Raycast .json file, a .csv file, an Alfred snippets folder or .alfredsnippets archive, or a macOS Text Replacement .plist file."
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

    internal struct StagedRichTextDocument: Equatable {
        let token: String
        let document: RichTextDocumentStore.PreparedDocument
    }

    internal struct MaterializedImport {
        let result: ImportResult
        let writtenPaths: [String]
        let writtenRTFDPaths: [String]
        let imageStore: ImageAttachmentStore
        let richTextStore: RichTextDocumentStore

        @discardableResult
        func rollbackAll() -> AttachmentCleanupSummary {
            let imageSummary = SnippetImporter.cleanupAttachments(writtenPaths, imageStore: imageStore)
            let rtfdSummary = SnippetImporter.cleanupRichTextDocuments(writtenRTFDPaths, richTextStore: richTextStore)
            let combined = AttachmentCleanupSummary(
                attempted: imageSummary.attempted + rtfdSummary.attempted,
                removed: imageSummary.removed + rtfdSummary.removed,
                failed: imageSummary.failed + rtfdSummary.failed
            )
            SnippetImporter.logIncompleteAttachmentCleanup(combined)
            return combined
        }

        @discardableResult
        func removeUnreferenced(from groups: [SnippetGroup]) -> AttachmentCleanupSummary {
            let referencedImages = Set(groups.flatMap(\.snippets).map(\.imagePath))
            let unreferencedImages = writtenPaths.filter { !referencedImages.contains($0) }
            let referencedRTFD = Set(groups.flatMap(\.snippets).map(\.rtfdPath))
            let unreferencedRTFD = writtenRTFDPaths.filter { !referencedRTFD.contains($0) }
            let imageSummary = SnippetImporter.cleanupAttachments(unreferencedImages, imageStore: imageStore)
            let rtfdSummary = SnippetImporter.cleanupRichTextDocuments(unreferencedRTFD, richTextStore: richTextStore)
            let combined = AttachmentCleanupSummary(
                attempted: imageSummary.attempted + rtfdSummary.attempted,
                removed: imageSummary.removed + rtfdSummary.removed,
                failed: imageSummary.failed + rtfdSummary.failed
            )
            SnippetImporter.logIncompleteAttachmentCleanup(combined)
            return combined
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

    private static func cleanupRichTextDocuments(
        _ paths: [String],
        richTextStore: RichTextDocumentStore
    ) -> AttachmentCleanupSummary {
        var removed = 0
        var failed = 0
        for path in paths {
            switch richTextStore.deletePackageReportingResult(path: path) {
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

    internal static func materializeRichTextDocuments(
        in sourceGroups: [SnippetGroup],
        documents: [StagedRichTextDocument],
        richTextStore: RichTextDocumentStore
    ) throws -> (groups: [SnippetGroup], writtenPaths: [String]) {
        guard !documents.isEmpty else { return (sourceGroups, []) }
        var namesByToken: [String: String] = [:]
        var writtenPaths: [String] = []
        do {
            for staged in documents {
                let storedName = try richTextStore.save(prepared: staged.document)
                namesByToken[staged.token] = storedName
                writtenPaths.append(storedName)
            }
        } catch {
            let cleanup = cleanupRichTextDocuments(writtenPaths, richTextStore: richTextStore)
            logIncompleteAttachmentCleanup(cleanup)
            throw ImportError.attachmentCommitFailed
        }

        var groups = sourceGroups
        for groupIndex in groups.indices {
            for snippetIndex in groups[groupIndex].snippets.indices {
                let token = groups[groupIndex].snippets[snippetIndex].rtfdPath
                if let storedName = namesByToken[token] {
                    groups[groupIndex].snippets[snippetIndex].rtfdPath = storedName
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
    ///
    /// Only sources a user can pick in the import panel are listed, and detection must stay
    /// cheap: the import panel calls this on the main thread. The KeyboardServices
    /// `TextReplacements.db` is therefore not listed — opening it is a SQLite read, and the panel
    /// cannot import a `.db` file anyway; live Text Replacements import reads it directly
    /// (`prepareLiveMacOSTextReplacementImport`).
    public static func detectedSources(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [DetectedSource] {
        var sources: [DetectedSource] = TEImporter.detectDataFolders()
            .map { DetectedSource(kind: .textExpander, url: $0) }
        sources.append(contentsOf: EspansoImporter.detectConfigRoots()
            .map { DetectedSource(kind: .espanso, url: $0) })
        if let typinatorSetsURL = TypinatorImporter.detectSetsFolder(homeDirectory: homeDirectory) {
            sources.append(DetectedSource(kind: .typinator, url: typinatorSetsURL))
        }
        sources.append(contentsOf: ATextImporter.detectDataFolders(homeDirectory: homeDirectory)
            .map { DetectedSource(kind: .aText, url: $0) })
        if let alfredSnippetsURL = AlfredImporter.detectSnippetsFolder(homeDirectory: homeDirectory) {
            sources.append(DetectedSource(kind: .alfred, url: alfredSnippetsURL))
        }
        if let macOSPrefsURL = MacOSTextReplacementImporter.detectGlobalPreferencesURL(homeDirectory: homeDirectory) {
            sources.append(DetectedSource(kind: .macOSTextReplacement, url: macOSPrefsURL))
        }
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
            if LibraryPackage.isPackageZipURL(url) {
                return .devTypePackage
            }
            let ext = url.pathExtension.lowercased()
            switch ext {
            case "textexpander":
                return .textExpander
            case "yml", "yaml":
                return .espanso
            case "tyset", "typinator":
                return .typinator
            case "atext":
                return .aText
            case "csv", "tsv":
                return .csv
            case "devtypelib":
                return .devTypeArchive
            case "alfredsnippets":
                return .alfred
            case "json":
                return try sniffJSONKind(at: url, budget: budget)
            case "plist":
                return try sniffPlistKind(at: url, budget: budget)
            default:
                return nil
            }
        }

        if LibraryPackage.isPackageURL(url) {
            return .devTypePackage
        }

        let ext = url.pathExtension.lowercased()
        if ext == "textexpandersettings" || ext == "textexpanderbackup" {
            return .textExpander
        }
        if ext == "tyset" || ext == "typinator" {
            return .typinator
        }
        if ext == "atext" {
            return .aText
        }
        if ext == "alfredpreferences" {
            let snippetsURL = url.appendingPathComponent("snippets", isDirectory: true)
            if let values = try? snippetsURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
               values.isDirectory == true,
               values.isSymbolicLink != true {
                return .alfred
            }
        }

        // Espanso root (match/), package dir, or any folder containing YAML files.
        let hasMatchDir = fm.fileExists(atPath: url.appendingPathComponent("match").path)
        if hasMatchDir { return .espanso }

        // Stream the directory rather than materializing an unbounded array.
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return nil }
        var foundTextExpander = false
        var foundTypinator = false
        var foundAText = false
        var foundEspanso = false
        var directJSONFiles: [URL] = []
        var subdirectories: [URL] = []
        for case let child as URL in enumerator {
            try budget.registerFile(child)
            let childExtension = child.pathExtension.lowercased()
            if (child.lastPathComponent.contains("group_") && childExtension == "xml")
                || childExtension == "textexpander" {
                foundTextExpander = true
            }
            if childExtension == "tyset" || childExtension == "typinator" {
                foundTypinator = true
            }
            if childExtension == "atext" {
                foundAText = true
            }
            if childExtension == "yml" || childExtension == "yaml" {
                foundEspanso = true
            }

            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            if AlfredImporter.isIgnoredResourceFork(child.lastPathComponent) { continue }
            if values?.isRegularFile == true && childExtension == "json" {
                directJSONFiles.append(child)
            } else if values?.isDirectory == true {
                subdirectories.append(child)
            }
        }
        if foundTextExpander { return .textExpander }
        if foundTypinator { return .typinator }
        if foundAText { return .aText }
        if foundEspanso { return .espanso }

        directJSONFiles.sort {
            $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
        }
        if try directJSONFiles.contains(where: { try isAlfredSnippetJSON(at: $0, budget: budget) }) {
            return .alfred
        }

        subdirectories.sort {
            $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
        }
        for subdir in subdirectories {
            guard let subEnumerator = fm.enumerator(
                at: subdir,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
            ) else { continue }
            var subJSONFiles: [URL] = []
            for case let child as URL in subEnumerator {
                try budget.registerFile(child)
                let values = try? child.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true { continue }
                if AlfredImporter.isIgnoredResourceFork(child.lastPathComponent) { continue }
                if values?.isRegularFile == true && child.pathExtension.lowercased() == "json" {
                    subJSONFiles.append(child)
                }
            }
            subJSONFiles.sort {
                $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
            }
            if try subJSONFiles.contains(where: { try isAlfredSnippetJSON(at: $0, budget: budget) }) {
                return .alfred
            }
        }

        return nil
    }

    /// Bounded content sniffing for unpacked Alfred snippet JSON files to confirm
    /// the top-level `"alfredsnippet"` dictionary envelope while rejecting unrelated JSON folders.
    private static func isAlfredSnippetJSON(at url: URL, budget: ResourceBudget) throws -> Bool {
        guard let data = try SnippetImportLimits.boundedSourceData(at: url) else {
            return false
        }
        try budget.consumeBytes(data.count, from: url)
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = dict["alfredsnippet"] as? [String: Any] else {
            return false
        }
        return payload["snippet"] is String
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

    /// Bounded content sniffing for `.plist` files to recognize macOS Text Replacement
    /// exports and global-preferences dictionaries while rejecting unrelated property lists.
    private static func sniffPlistKind(at url: URL, budget: ResourceBudget) throws -> SourceKind? {
        guard let data = try SnippetImportLimits.boundedSourceData(at: url) else {
            throw ImportError.resourceLimitExceeded(.aggregateBytes)
        }
        try budget.consumeBytes(data.count, from: url)

        let parsed: Any
        do {
            parsed = try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            )
        } catch {
            throw ImportError.malformedSource(url.path)
        }

        return MacOSTextReplacementImporter.canImport(propertyList: parsed)
            ? .macOSTextReplacement
            : nil
    }

    // MARK: - Import

    /// Prepares an immutable import plan directly from live macOS Text Replacements
    /// in `~/Library/KeyboardServices/TextReplacements.db` (falling back to the local
    /// global preferences domain and `.GlobalPreferences.plist`).
    public static func prepareLiveMacOSTextReplacementImport(
        keyboardServicesDatabaseURL: URL? = nil,
        domainProvider: () -> [String: Any]? = {
            UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        },
        globalPreferencesURL: URL? = nil,
        existingGroups: [SnippetGroup] = [],
        imageStore: ImageAttachmentStore = .shared,
        limits: ResourceLimits = .production
    ) throws -> ImportPlan {
        let budget = ResourceBudget(limits: limits)
        let rawResult = try MacOSTextReplacementImporter.importLive(
            keyboardServicesDatabaseURL: keyboardServicesDatabaseURL,
            domainProvider: domainProvider,
            globalPreferencesURL: globalPreferencesURL,
            budget: budget
        )
        // Same post-parse pass as the file path, so a live import flags
        // {{snippet:…}} references that resolve in neither the batch nor the library.
        let importResult = validateNestedSnippetReferences(
            in: addingKeyMacroDiagnostics(
                to: makeMacOSTextReplacementImportResult(from: rawResult)
            ),
            existingGroups: existingGroups
        )
        let plan = ImportPlan(
            result: importResult,
            stagedAttachments: [],
            imageStore: imageStore
        )
        guard plan.snippetCount > 0 else {
            throw ImportError.noImportableSnippets(importResult.sourcePath)
        }
        return plan
    }

    /// Parses the source exactly once and freezes the result that preview and
    /// commit must share. Empty sources are refused before presenting a success-
    /// looking confirmation sheet or replacing a same-named group with emptiness.
    public static func prepareImport(
        from url: URL,
        existingGroups: [SnippetGroup] = [],
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared,
        limits: ResourceLimits = .production
    ) throws -> ImportPlan {
        let budget = ResourceBudget(limits: limits)
        let parsed = try parseImport(
            from: url,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: budget,
            stageAttachments: true
        )
        let validated = validateNestedSnippetReferences(
            in: parsed.result,
            existingGroups: existingGroups
        )
        let plan = ImportPlan(
            result: validated,
            stagedAttachments: parsed.stagedAttachments,
            stagedRichTextDocuments: parsed.stagedRichTextDocuments,
            imageStore: imageStore,
            richTextStore: richTextStore
        )
        guard plan.snippetCount > 0 else {
            throw ImportError.noImportableSnippets(validated.sourcePath)
        }
        return plan
    }

    /// Parses multiple import sources in a single batch sharing one `ResourceBudget`.
    /// Per-file parse failures emit file-level `.skipped` diagnostics (without exposing raw
    /// filesystem paths) so valid files in the same batch still succeed. Exceeding
    /// `ResourceLimits` aborts the entire batch immediately.
    public static func prepareImport(
        from urls: [URL],
        existingGroups: [SnippetGroup] = [],
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared,
        limits: ResourceLimits = .production
    ) throws -> ImportPlan {
        guard !urls.isEmpty else {
            throw ImportError.noImportableSnippets("")
        }
        if urls.count == 1, let single = urls.first {
            return try prepareImport(
                from: single,
                existingGroups: existingGroups,
                imageStore: imageStore,
                richTextStore: richTextStore,
                limits: limits
            )
        }

        let budget = ResourceBudget(limits: limits)
        var combinedGroups: [SnippetGroup] = []
        var combinedGroupCapabilities: [MergeFieldCapabilities] = []
        var combinedNotes: [ImportNote] = []
        var combinedDiagnostics: [ImportDiagnostic] = []
        var combinedAttachments: [StagedAttachment] = []
        var combinedRichTextDocuments: [StagedRichTextDocument] = []
        var combinedAppRuleProposals: [AppRuleProposal] = []
        var combinedImageCount = 0
        var combinedSkippedOversized = 0
        var combinedMutedApps: [String] = []
        var combinedMutedAppsFilterMode: AppMuteFilterMode?
        var sawMutedApps = false
        var combinedPreferences: SyncedPreferencesSnapshot?
        var combinedInjectionPolicies: AppInjectionPolicySnapshot?
        var combinedAppRules: AppRuleSnapshot?
        var combinedHasEncryptedSyncVault = false
        var detectedKinds: [SourceKind] = []
        var firstValidSourcePath = ""

        for url in urls {
            do {
                let parsed = try parseImport(
                    from: url,
                    imageStore: imageStore,
                    richTextStore: richTextStore,
                    budget: budget,
                    stageAttachments: true
                )
                if firstValidSourcePath.isEmpty {
                    firstValidSourcePath = parsed.result.sourcePath
                }
                detectedKinds.append(parsed.result.kind)
                combinedGroups.append(contentsOf: parsed.result.groups)
                combinedGroupCapabilities.append(
                    contentsOf: Array(
                        repeating: parsed.result.kind.mergeFieldCapabilities,
                        count: parsed.result.groups.count
                    )
                )
                combinedNotes.append(contentsOf: parsed.result.notes)
                combinedDiagnostics.append(contentsOf: parsed.result.diagnostics)
                combinedAttachments.append(contentsOf: parsed.stagedAttachments)
                combinedRichTextDocuments.append(contentsOf: parsed.stagedRichTextDocuments)
                combinedAppRuleProposals.append(contentsOf: parsed.result.appRuleProposals)
                combinedImageCount += parsed.result.imageCount
                combinedSkippedOversized += parsed.result.skippedOversized
                if let mutedApps = parsed.result.mutedApps {
                    sawMutedApps = true
                    if let filterMode = parsed.result.mutedAppsFilterMode {
                        combinedMutedAppsFilterMode = filterMode
                    }
                    for bundleID in mutedApps {
                        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty,
                           !combinedMutedApps.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                            combinedMutedApps.append(trimmed)
                        }
                    }
                }
                if let preferences = parsed.result.preferences {
                    combinedPreferences = preferences
                }
                if let injectionPolicies = parsed.result.injectionPolicies {
                    combinedInjectionPolicies = injectionPolicies
                }
                if let appRules = parsed.result.appRules {
                    combinedAppRules = appRules
                }
                if parsed.result.hasEncryptedSyncVault {
                    combinedHasEncryptedSyncVault = true
                }
            } catch let importError as ImportError {
                if case .resourceLimitExceeded = importError {
                    throw importError
                }
                combinedDiagnostics.append(
                    fileLevelSkippedDiagnostic(for: url, error: importError)
                )
            } catch {
                combinedDiagnostics.append(
                    fileLevelSkippedDiagnostic(for: url, error: error)
                )
            }
        }

        let uniqueKinds = Set(detectedKinds.map(\.rawValue))
        let batchKind: SourceKind = (uniqueKinds.count == 1 ? detectedKinds.first : nil) ?? .batch

        let rawCombined = ImportResult(
            kind: batchKind,
            groups: combinedGroups,
            snippetCount: combinedGroups.reduce(0) { $0 + $1.snippets.count },
            imageCount: combinedImageCount,
            sourcePath: firstValidSourcePath,
            notes: aggregateNotes(combinedNotes),
            diagnostics: combinedDiagnostics,
            skippedOversized: combinedSkippedOversized,
            mutedApps: sawMutedApps ? combinedMutedApps : nil,
            mutedAppsFilterMode: sawMutedApps ? combinedMutedAppsFilterMode : nil,
            preferences: combinedPreferences,
            injectionPolicies: combinedInjectionPolicies,
            appRules: combinedAppRules,
            hasEncryptedSyncVault: combinedHasEncryptedSyncVault,
            appRuleProposals: combinedAppRuleProposals
        )
        let validated = validateNestedSnippetReferences(
            in: rawCombined,
            existingGroups: existingGroups
        )
        let plan = ImportPlan(
            result: validated,
            groupCapabilities: combinedGroupCapabilities,
            stagedAttachments: combinedAttachments,
            stagedRichTextDocuments: combinedRichTextDocuments,
            imageStore: imageStore,
            richTextStore: richTextStore,
            isBatchImport: true
        )
        guard plan.snippetCount > 0 else {
            throw ImportError.noImportableSnippets("")
        }
        return plan
    }

    /// Post-parse validation pass over the combined batch and existing library that flags
    /// missing `{{snippet:...}}` and `%snippet:...%` targets as `.downgraded` diagnostics.
    public static func validateNestedSnippetReferences(
        in result: ImportResult,
        existingGroups: [SnippetGroup] = []
    ) -> ImportResult {
        var exactTriggers: Set<String> = []
        var foldedTriggers: Set<String> = []
        for group in existingGroups + result.groups {
            for snippet in group.snippets {
                exactTriggers.insert(snippet.triggerKeyword)
                if !snippet.isCaseSensitive {
                    foldedTriggers.insert(snippet.triggerKeyword.lowercased())
                }
            }
        }

        var diagnostics = result.diagnostics
        for group in result.groups {
            for snippet in group.snippets where !snippet.isSecret {
                let references = extractNestedSnippetReferences(from: snippet.replacementText)
                for ref in references {
                    let exists = exactTriggers.contains(ref.trigger)
                        || foldedTriggers.contains(ref.trigger.lowercased())
                    guard !exists else { continue }
                    let diagnostic = ImportDiagnostic(
                        trigger: snippet.triggerKeyword,
                        title: snippet.title,
                        groupName: group.name,
                        severity: .downgraded,
                        reason: .brokenSnippetReference,
                        snippetID: snippet.id,
                        sourceToken: ref.rawToken,
                        beforePreview: snippet.replacementText,
                        afterPreview: snippet.replacementText
                    )
                    if !diagnostics.contains(diagnostic) {
                        diagnostics.append(diagnostic)
                    }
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
            skippedOversized: result.skippedOversized,
            mutedApps: result.mutedApps,
            mutedAppsFilterMode: result.mutedAppsFilterMode,
            preferences: result.preferences,
            injectionPolicies: result.injectionPolicies,
            appRules: result.appRules,
            hasEncryptedSyncVault: result.hasEncryptedSyncVault,
            appRuleProposals: result.appRuleProposals
        )
    }

    private static func extractNestedSnippetReferences(
        from text: String
    ) -> [(rawToken: String, trigger: String)] {
        var references: [(rawToken: String, trigger: String)] = []

        if text.contains("{{snippet:") {
            let ns = text as NSString
            if let regex = try? NSRegularExpression(pattern: "\\{\\{snippet:([^}]+)\\}\\}", options: []) {
                let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
                for match in matches where match.numberOfRanges >= 2 {
                    let rawToken = ns.substring(with: match.range)
                    let trigger = ns.substring(with: match.range(at: 1))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trigger.isEmpty {
                        references.append((rawToken, trigger))
                    }
                }
            }
        }

        if text.contains("%snippet:") {
            let ns = text as NSString
            if let regex = try? NSRegularExpression(pattern: "%snippet:([^%]+)%", options: []) {
                let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
                for match in matches where match.numberOfRanges >= 2 {
                    let rawToken = ns.substring(with: match.range)
                    let trigger = ns.substring(with: match.range(at: 1))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trigger.isEmpty {
                        references.append((rawToken, trigger))
                    }
                }
            }
        }

        return references
    }

    private static func fileLevelSkippedDiagnostic(
        for url: URL,
        error: Error
    ) -> ImportDiagnostic {
        let fileName = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let safeGroupName = stem.isEmpty ? (fileName.isEmpty ? "Import" : fileName) : stem
        let safeTitle = fileName.isEmpty ? safeGroupName : fileName

        let reason: ImportDiagnosticReason
        if let importError = error as? ImportError {
            switch importError {
            case .unsafeArchiveEntry:
                reason = .unsafeImportPath
            case .unrecognizedSource, .noImportableSnippets:
                reason = .unsupportedMatch
            default:
                reason = .malformedImportFile
            }
        } else {
            reason = .malformedImportFile
        }

        return ImportDiagnostic(
            trigger: "",
            title: safeTitle,
            groupName: safeGroupName,
            severity: .skipped,
            reason: reason
        )
    }

    private static func aggregateNotes(_ notes: [ImportNote]) -> [ImportNote] {
        var richText = 0
        var scriptLiteral = 0
        var missingAbbrev = 0
        var disabledGroup = 0
        var wordBoundary = 0
        var oversized = 0
        var imageImported = 0
        var imageSkipped = 0
        var markdownLiteral = 0
        var appScope = 0
        var uppercaseStyle = 0
        var unsupportedMatch = 0
        var secretSkipped = 0
        var externalImageCleared = 0
        var dynamicPlaceholder = 0
        var executableReview = 0
        var mutedAppsRestored = 0
        var preferencesRestored = false
        var sidecarsSkipped = false
        var encryptedSyncVaultNotRestored = false
        var injectionPoliciesRestored = false
        var injectionPoliciesUnreadable = false
        var appRulesRestored = false
        var appRulesUnreadable = false

        for note in notes {
            switch note {
            case .richTextDowngraded(let n): richText += n
            case .scriptImportedLiterally(let n): scriptLiteral += n
            case .missingAbbreviationSkipped(let n): missingAbbrev += n
            case .disabledGroupPreserved(let n): disabledGroup += n
            case .wordBoundaryPreserved(let n): wordBoundary += n
            case .oversizedItemSkipped(let n): oversized += n
            case .imageMatchImported(let n): imageImported += n
            case .imageMatchSkipped(let n): imageSkipped += n
            case .markdownImportedLiterally(let n): markdownLiteral += n
            case .appScopePreserved(let n): appScope += n
            case .uppercaseStyleNotAdapted(let n): uppercaseStyle += n
            case .unsupportedMatchSkipped(let n): unsupportedMatch += n
            case .secretSnippetSkipped(let n): secretSkipped += n
            case .externalImageCleared(let n): externalImageCleared += n
            case .dynamicPlaceholderNotAdapted(let n): dynamicPlaceholder += n
            case .executableSnippetsRequireApproval(let n): executableReview += n
            case .mutedAppsRestored(let n): mutedAppsRestored += n
            case .preferencesRestored: preferencesRestored = true
            case .sidecarsSkipped: sidecarsSkipped = true
            case .encryptedSyncVaultNotRestored: encryptedSyncVaultNotRestored = true
            case .injectionPoliciesRestored: injectionPoliciesRestored = true
            case .injectionPoliciesUnreadable: injectionPoliciesUnreadable = true
            case .appRulesRestored: appRulesRestored = true
            case .appRulesUnreadable: appRulesUnreadable = true
            }
        }

        var aggregated: [ImportNote] = []
        if richText > 0 { aggregated.append(.richTextDowngraded(richText)) }
        if scriptLiteral > 0 { aggregated.append(.scriptImportedLiterally(scriptLiteral)) }
        if missingAbbrev > 0 { aggregated.append(.missingAbbreviationSkipped(missingAbbrev)) }
        if disabledGroup > 0 { aggregated.append(.disabledGroupPreserved(disabledGroup)) }
        if wordBoundary > 0 { aggregated.append(.wordBoundaryPreserved(wordBoundary)) }
        if oversized > 0 { aggregated.append(.oversizedItemSkipped(oversized)) }
        if imageImported > 0 { aggregated.append(.imageMatchImported(imageImported)) }
        if imageSkipped > 0 { aggregated.append(.imageMatchSkipped(imageSkipped)) }
        if markdownLiteral > 0 { aggregated.append(.markdownImportedLiterally(markdownLiteral)) }
        if appScope > 0 { aggregated.append(.appScopePreserved(appScope)) }
        if uppercaseStyle > 0 { aggregated.append(.uppercaseStyleNotAdapted(uppercaseStyle)) }
        if unsupportedMatch > 0 { aggregated.append(.unsupportedMatchSkipped(unsupportedMatch)) }
        if secretSkipped > 0 { aggregated.append(.secretSnippetSkipped(secretSkipped)) }
        if externalImageCleared > 0 { aggregated.append(.externalImageCleared(externalImageCleared)) }
        if dynamicPlaceholder > 0 { aggregated.append(.dynamicPlaceholderNotAdapted(dynamicPlaceholder)) }
        if executableReview > 0 { aggregated.append(.executableSnippetsRequireApproval(executableReview)) }
        if mutedAppsRestored > 0 { aggregated.append(.mutedAppsRestored(mutedAppsRestored)) }
        if preferencesRestored { aggregated.append(.preferencesRestored) }
        if sidecarsSkipped { aggregated.append(.sidecarsSkipped) }
        if encryptedSyncVaultNotRestored { aggregated.append(.encryptedSyncVaultNotRestored) }
        if injectionPoliciesRestored { aggregated.append(.injectionPoliciesRestored) }
        if injectionPoliciesUnreadable { aggregated.append(.injectionPoliciesUnreadable) }
        if appRulesRestored { aggregated.append(.appRulesRestored) }
        if appRulesUnreadable { aggregated.append(.appRulesUnreadable) }
        return aggregated
    }

    /// Imports snippets from `url`, auto-detecting TextExpander vs Espanso.
    public static func importFrom(
        _ url: URL,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared,
        limits: ResourceLimits = .production
    ) throws -> ImportResult {
        let budget = ResourceBudget(limits: limits)
        return try parseImport(
            from: url,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: budget,
            stageAttachments: false
        ).result
    }

    /// Every importer's result passes through here, so a key-macro problem is reported the same
    /// way whatever the source format: TextExpander, Espanso, DevType JSON, Raycast, CSV, Alfred.
    private static func parseImport(
        from url: URL,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore,
        budget: ResourceBudget,
        stageAttachments: Bool
    ) throws -> (
        result: ImportResult,
        stagedAttachments: [StagedAttachment],
        stagedRichTextDocuments: [StagedRichTextDocument]
    ) {
        let parsed = try parseImportSource(
            from: url,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: budget,
            stageAttachments: stageAttachments
        )
        return (
            addingKeyMacroDiagnostics(to: parsed.result),
            parsed.stagedAttachments,
            parsed.stagedRichTextDocuments
        )
    }

    /// The import-time warning for snippets whose `%key:` macros will not all run. An inline key
    /// (`MacroParser.hasInlineKey(in:)`, the same classifier as the secure paste path's refusal)
    /// runs when the snippet is typed, but Inline Search, the palette and hotkeys deliver through
    /// the secure clipboard paste, which refuses it — `.inlineKeyMacro`. A key name
    /// `HIDKeyPoster.isSupportedKeyName` rejects (a Command/Control/Option/Fn chord, a function
    /// key, an unknown name) is never pressed — `.unsupportedKeyMacro`. One owner for every
    /// importer; a diagnostic an importer already raised for the same snippet is not repeated.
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
            return !HIDKeyPoster.isSupportedKeyName(keyName)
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
            skippedOversized: result.skippedOversized,
            mutedApps: result.mutedApps,
            mutedAppsFilterMode: result.mutedAppsFilterMode,
            preferences: result.preferences,
            injectionPolicies: result.injectionPolicies,
            appRules: result.appRules,
            hasEncryptedSyncVault: result.hasEncryptedSyncVault,
            appRuleProposals: result.appRuleProposals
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
        // The AST adapter (#282) reports one .unsupportedPlaceholder per distinct token, while the
        // note counts snippets, so those diagnostics are folded per snippet.
        var unsupportedPlaceholderSnippets: Set<String> = []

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
                 .unsafeImportPath, .malformedImportFile, .unsupportedMatch,
                 .unreferencedUnderscoreMatchFile, .unsupportedScopeRegex:
                unsupportedSkipped += 1
            case .secretSnippetSkipped:
                secretSkipped += 1
            case .externalImageCleared:
                externalImageCleared += 1
            case .dynamicPlaceholderNotAdapted:
                dynamicPlaceholder += 1
            case .unsupportedPlaceholder:
                if unsupportedPlaceholderSnippets.insert(placeholderSnippetKey(diagnostic)).inserted {
                    dynamicPlaceholder += 1
                }
            case .inlineKeyMacro, .unsupportedKeyMacro,
                 .formTranslated, .variableTranslated,
                 .matchReferenceTranslated, .caseAdaptationPreserved,
                 .regexTriggerTranslated, .placeholderTranslated,
                 .placeholderApproximate, .brokenSnippetReference,
                 .triggerAliasesDropped:
                // Informational, or added after parsing (nested-reference validation), like
                // the key-macro diagnostics: no aggregate note.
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
                 .appScopePreserved,
                 .mutedAppsRestored,
                 .preferencesRestored,
                 .sidecarsSkipped,
                 .encryptedSyncVaultNotRestored,
                 .injectionPoliciesRestored,
                 .injectionPoliciesUnreadable,
                 .appRulesRestored,
                 .appRulesUnreadable:
                return total
            }
        }
    }

    /// Total count of per-item diagnostics that correspond to aggregate warning `ImportNote`
    /// entries (excluding post-parse key-macro diagnostics and informational `.translated` items).
    public static func warningNoteDiagnosticCount(in diagnostics: [ImportDiagnostic]) -> Int {
        var unsupportedPlaceholderSnippets: Set<String> = []
        return diagnostics.reduce(0) { total, diagnostic in
            switch diagnostic.reason {
            case .unsupportedPlaceholder:
                // Folded per snippet, exactly as warningNotes(from:) counts it.
                return unsupportedPlaceholderSnippets.insert(placeholderSnippetKey(diagnostic)).inserted
                    ? total + 1 : total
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
                 .unreferencedUnderscoreMatchFile,
                 .unsupportedScopeRegex,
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
                 .regexTriggerTranslated,
                 .placeholderTranslated,
                 .placeholderApproximate,
                 .brokenSnippetReference,
                 .triggerAliasesDropped:
                return total
            }
        }
    }

    private static func placeholderSnippetKey(_ diagnostic: ImportDiagnostic) -> String {
        if let id = diagnostic.snippetID { return id.uuidString }
        return diagnostic.groupName + "\u{0}" + diagnostic.trigger
    }

    private static func parseImportSource(
        from url: URL,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore,
        budget: ResourceBudget,
        stageAttachments: Bool
    ) throws -> (
        result: ImportResult,
        stagedAttachments: [StagedAttachment],
        stagedRichTextDocuments: [StagedRichTextDocument]
    ) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            throw ImportError.pathNotFound(url.path)
        }
        guard let kind = try detectKind(at: url, budget: budget) else {
            throw ImportError.unrecognizedSource(url.path)
        }

        switch kind {
        case .textExpander:
            let result = try TEImporter.importFrom(
                url,
                imageStore: imageStore,
                richTextStore: richTextStore,
                budget: budget,
                stageAttachments: stageAttachments,
                stageRichTextDocuments: stageAttachments
            )
            var notes: [ImportNote] = []
            if result.imageCount > 0 {
                notes.append(.imageMatchImported(result.imageCount))
            }
            if result.appScopedCount > 0 {
                notes.append(.appScopePreserved(result.appScopedCount))
            }
            notes.append(contentsOf: warningNotes(from: result.diagnostics))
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
                imageCount: result.imageCount,
                sourcePath: result.sourcePath,
                notes: notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized
            ), result.stagedAttachments, result.stagedRichTextDocuments)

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
                skippedOversized: result.skippedOversized,
                appRuleProposals: result.appRuleProposals
            ), result.stagedAttachments, [])

        case .typinator:
            let result = try TypinatorImporter.importSource(
                url,
                imageStore: imageStore,
                richTextStore: richTextStore,
                budget: budget,
                stageAttachments: stageAttachments,
                stageRichTextDocuments: stageAttachments
            )
            var notes: [ImportNote] = []
            if result.imageCount > 0 {
                notes.append(.imageMatchImported(result.imageCount))
            }
            notes.append(contentsOf: warningNotes(from: result.diagnostics))
            if result.disabledGroupCount > 0 {
                notes.append(.disabledGroupPreserved(result.disabledGroupCount))
            }
            if result.wordBoundaryCount > 0 {
                notes.append(.wordBoundaryPreserved(result.wordBoundaryCount))
            }
            if result.appScopedCount > 0 {
                notes.append(.appScopePreserved(result.appScopedCount))
            }
            return (ImportResult(
                kind: .typinator,
                groups: result.groups,
                snippetCount: result.snippetCount,
                imageCount: result.imageCount,
                sourcePath: result.sourcePath,
                notes: notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized,
                appRuleProposals: result.appRuleProposals
            ), result.stagedAttachments, result.stagedRichTextDocuments)

        case .aText:
            let result = try ATextImporter.importFrom(
                url,
                imageStore: imageStore,
                richTextStore: richTextStore,
                budget: budget,
                stageAttachments: stageAttachments,
                stageRichTextDocuments: stageAttachments
            )
            var notes: [ImportNote] = []
            if result.imageCount > 0 {
                notes.append(.imageMatchImported(result.imageCount))
            }
            if result.appScopedCount > 0 {
                notes.append(.appScopePreserved(result.appScopedCount))
            }
            notes.append(contentsOf: warningNotes(from: result.diagnostics))
            if result.disabledGroupCount > 0 {
                notes.append(.disabledGroupPreserved(result.disabledGroupCount))
            }
            if result.wordBoundaryCount > 0 {
                notes.append(.wordBoundaryPreserved(result.wordBoundaryCount))
            }
            return (ImportResult(
                kind: .aText,
                groups: result.groups,
                snippetCount: result.snippetCount,
                imageCount: result.imageCount,
                sourcePath: result.sourcePath,
                notes: notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized,
                appRuleProposals: result.appRuleProposals
            ), result.stagedAttachments, result.stagedRichTextDocuments)

        case .devTypePackage:
            let result: DevTypeJSONImporter.PackageImportResult
            if LibraryPackage.isPackageZipURL(url) {
                result = try DevTypeJSONImporter.importPackageZip(
                    url,
                    imageStore: imageStore,
                    richTextStore: richTextStore,
                    budget: budget,
                    stageAttachments: stageAttachments
                )
            } else {
                result = try DevTypeJSONImporter.importPackage(
                    url,
                    imageStore: imageStore,
                    richTextStore: richTextStore,
                    budget: budget,
                    stageAttachments: stageAttachments
                )
            }
            var notes: [ImportNote] = []
            if result.imageCount > 0 {
                notes.append(.imageMatchImported(result.imageCount))
            }
            if result.skippedImage > 0 {
                notes.append(.imageMatchSkipped(result.skippedImage))
            }
            if result.skippedSecrets > 0 {
                notes.append(.secretSnippetSkipped(result.skippedSecrets))
            }
            if result.clearedImagePaths > 0 {
                notes.append(.externalImageCleared(result.clearedImagePaths))
            }
            if result.skippedEmptyTrigger > 0 {
                notes.append(.missingAbbreviationSkipped(result.skippedEmptyTrigger))
            }
            if result.skippedOversized > 0 {
                notes.append(.oversizedItemSkipped(result.skippedOversized))
            }
            let hasEncryptedSyncVault = result.encryptedSyncVault != nil
            if hasEncryptedSyncVault {
                notes.append(.encryptedSyncVaultNotRestored)
            }
            if result.injectionPoliciesUnreadable {
                notes.append(.injectionPoliciesUnreadable)
            }
            if result.appRulesUnreadable {
                notes.append(.appRulesUnreadable)
            }
            return (ImportResult(
                kind: .devTypePackage,
                groups: result.groups,
                snippetCount: result.snippetCount,
                imageCount: result.imageCount,
                sourcePath: result.sourcePath,
                notes: notes,
                diagnostics: result.diagnostics,
                skippedOversized: result.skippedOversized,
                mutedApps: result.mutedApps,
                mutedAppsFilterMode: result.mutedAppsFilterMode,
                preferences: result.preferences,
                injectionPolicies: result.injectionPolicies,
                appRules: result.appRules,
                hasEncryptedSyncVault: hasEncryptedSyncVault
            ), result.stagedAttachments, result.stagedRichTextDocuments)

        case .devTypeArchive:
            let result = try DevTypeArchiveImporter.importArchive(
                url,
                imageStore: imageStore,
                richTextStore: richTextStore,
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
            ), result.stagedAttachments, result.stagedRichTextDocuments)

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
            ), [], [])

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
            ), [], [])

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
            ), [], [])

        case .alfred:
            let result = try AlfredImporter.importSource(url, budget: budget)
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
            ), [], [])

        case .macOSTextReplacement:
            let result = try MacOSTextReplacementImporter.importFile(url, budget: budget)
            return (makeMacOSTextReplacementImportResult(from: result), [], [])
        case .batch:
            throw ImportError.unrecognizedSource(url.path)
        }
    }

    private static func makeMacOSTextReplacementImportResult(
        from result: MacOSTextReplacementImporter.ImportResult
    ) -> ImportResult {
        ImportResult(
            kind: .macOSTextReplacement,
            groups: result.groups,
            snippetCount: result.snippetCount,
            imageCount: 0,
            sourcePath: result.sourcePath,
            // Single derivation: the aggregate notes come from the per-item diagnostics.
            notes: warningNotes(from: result.diagnostics),
            diagnostics: result.diagnostics,
            skippedOversized: result.skippedOversized
        )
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
