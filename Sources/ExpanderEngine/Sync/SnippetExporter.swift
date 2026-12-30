import Foundation
import Yams

/// §0.4: The other half of `SnippetImporter`.
///
/// Import was fully built (TextExpander + Espanso auto-detect) while the only way out was an
/// internal backup file — the opposite of the lock-in story the importers sell against. JSON
/// export of DevType's own library format lives on the store (`SnippetStore.exportLibraryData()`);
/// this type covers the *interchange* formats, so a user can leave for Espanso or take their
/// snippets into a spreadsheet.
public enum SnippetExporter {

    public enum Format: String, Equatable, CaseIterable {
        /// Espanso match file (`matches:` list). Round-trips through `EspansoImporter`.
        case espansoYAML
        /// Standalone TextExpander `.textexpander` XML property list. Round-trips through `TEImporter`.
        case textExpander
        /// Raycast snippet JSON array (`[{"name", "text", "keyword"}]`). Round-trips through `RaycastJSONImporter`.
        case raycastJSON
        /// Alfred `.alfredsnippets` ZIP archive. Round-trips through `AlfredImporter`.
        case alfred
        /// RFC 4180 CSV, one row per snippet.
        case csv
        /// RFC-style tab-separated values, one row per snippet.
        case tsv
        /// Apple macOS Text Replacements XML `.plist` (`shortcut` + `phrase` array).
        /// Round-trips through `MacOSTextReplacementImporter` and can be dragged into System Settings.
        case macOSTextReplacement

        public var fileExtension: String {
            switch self {
            case .espansoYAML: return "yml"
            case .textExpander: return "textexpander"
            case .raycastJSON: return "json"
            case .alfred: return "alfredsnippets"
            case .csv: return "csv"
            case .tsv: return "tsv"
            case .macOSTextReplacement: return "plist"
            }
        }

        public var displayName: String {
            switch self {
            case .espansoYAML: return "Espanso YAML"
            case .textExpander: return "TextExpander"
            case .raycastJSON: return "Raycast JSON"
            case .alfred: return "Alfred"
            case .csv: return "CSV"
            case .tsv: return "TSV"
            case .macOSTextReplacement: return "macOS Text Replacements"
            }
        }

        /// Suggested `NSSavePanel` file name.
        public var suggestedFileName: String {
            switch self {
            case .espansoYAML: return "devtype-espanso.\(fileExtension)"
            case .textExpander: return "devtype-textexpander.\(fileExtension)"
            case .raycastJSON: return "devtype-raycast.\(fileExtension)"
            case .alfred: return "devtype-alfred.\(fileExtension)"
            case .csv: return "devtype-snippets.\(fileExtension)"
            case .tsv: return "devtype-snippets.\(fileExtension)"
            case .macOSTextReplacement: return "Text Substitutions.\(fileExtension)"
            }
        }

        var macroTarget: ExportMacroTarget {
            switch self {
            case .espansoYAML: return .espanso
            case .textExpander: return .textExpander
            case .raycastJSON: return .raycast
            case .alfred: return .alfred
            case .csv: return .csv
            case .tsv: return .tsv
            case .macOSTextReplacement: return .macOSTextReplacement
            }
        }
    }

    /// Structured loss summary produced alongside an interchange export.
    public struct ExportDiagnostics: Equatable, Sendable {
        public var macroLosses: [ExportMacroLoss]
        public var droppedImages: Int
        public var droppedRichText: Int

        public init(
            macroLosses: [ExportMacroLoss] = [],
            droppedImages: Int = 0,
            droppedRichText: Int = 0
        ) {
            self.macroLosses = macroLosses
            self.droppedImages = droppedImages
            self.droppedRichText = droppedRichText
        }

        public var hasMacroLosses: Bool { !macroLosses.isEmpty }

        /// Distinct untranslatable macro names in deterministic first-seen order.
        public var uniqueUntranslatableMacros: [String] {
            var seen: Set<String> = []
            var ordered: [String] = []
            for loss in macroLosses where seen.insert(loss.macroName).inserted {
                ordered.append(loss.macroName)
            }
            return ordered
        }
    }

    /// Serialized export bytes paired with structured loss diagnostics.
    public struct ExportPayload: Equatable {
        public let data: Data
        public let diagnostics: ExportDiagnostics

        public init(data: Data, diagnostics: ExportDiagnostics = ExportDiagnostics()) {
            self.data = data
            self.diagnostics = diagnostics
        }
    }

    public enum ExportError: LocalizedError {
        case yamlSerializationFailed(String)
        case encodingFailed
        /// The attachment could not be read from inside the image store. The associated
        /// value is the snippet trigger, never a filesystem path.
        case imageUnavailable(String)
        /// A rich-text (`.rtfd`) package could not be read from the rich-text store. The
        /// associated value is the snippet trigger, never a filesystem path.
        case richTextUnavailable(String)

        public var errorDescription: String? {
            switch self {
            case .yamlSerializationFailed(let detail): return "Could not write Espanso YAML: \(detail)"
            case .encodingFailed: return "Could not encode the exported snippets as UTF-8."
            case .imageUnavailable(let trigger):
                let name = trigger.isEmpty ? "snippet" : trigger
                return "Could not export the image for \"\(name)\" because the attachment is missing or is not inside the image store."
            case .richTextUnavailable(let trigger):
                let name = trigger.isEmpty ? "snippet" : trigger
                return "Could not export the rich text for \"\(name)\" because its document is missing or unreadable."
            }
        }
    }

    /// Directory name, relative to the match file, that holds exported images.
    public static let espansoImageDirectoryName = "images"
    /// Manifest file inside a `.devtypelib` archive bundle.
    public static let devTypeArchiveLibraryFileName = "library.json"

    /// Options shared by every format.
    public struct Options {
        /// Skip snippets (and groups) that are disabled.
        public var includeDisabled: Bool
        /// Reads image snippets so Espanso `image_path` can be a relative `images/<safe name>`.
        /// Directory export writes those files beside the match YAML. A nil store, a missing
        /// file, or a path outside the store fails the export — `snippet.imagePath` is not
        /// written into the YAML.
        public var imageStore: ImageAttachmentStore?
        /// Reads `.rtfd` packages so `.devtype` exports carry them under `RichText/`. A nil
        /// store or an unreadable package fails a package export, as a missing image does.
        public var richTextStore: RichTextDocumentStore?

        public init(
            includeDisabled: Bool = true,
            imageStore: ImageAttachmentStore? = ImageAttachmentStore.shared,
            richTextStore: RichTextDocumentStore? = RichTextDocumentStore.shared
        ) {
            self.includeDisabled = includeDisabled
            self.imageStore = imageStore
            self.richTextStore = richTextStore
        }

        public static var `default`: Options { Options() }
    }

    // MARK: - Entry points

    public static func data(
        from groups: [SnippetGroup],
        format: Format,
        options: Options = .default
    ) throws -> Data {
        try export(from: groups, format: format, options: options).data
    }

    /// Serializes `groups` into `format` and returns both the encoded bytes and structured
    /// diagnostics describing any untranslatable macros or dropped rich media.
    public static func export(
        from groups: [SnippetGroup],
        format: Format,
        options: Options = .default
    ) throws -> ExportPayload {
        switch format {
        case .espansoYAML:
            var images = ImageExportPlan()
            var diagnostics = ExportDiagnostics()
            let tree = SnippetGroupTree(groups: groups)
            let text = try renderEspansoYAML(
                from: groups,
                tree: tree,
                options: options,
                images: &images,
                diagnostics: &diagnostics
            )
            diagnostics.droppedImages = images.files.count
            guard let data = text.data(using: .utf8) else { throw ExportError.encodingFailed }
            return ExportPayload(data: data, diagnostics: diagnostics)
        case .textExpander:
            var diagnostics = ExportDiagnostics()
            let data = try textExpanderData(from: groups, options: options, diagnostics: &diagnostics)
            return ExportPayload(data: data, diagnostics: diagnostics)
        case .raycastJSON:
            var diagnostics = ExportDiagnostics()
            let data = try raycastJSONData(from: groups, options: options, diagnostics: &diagnostics)
            return ExportPayload(data: data, diagnostics: diagnostics)
        case .alfred:
            var diagnostics = ExportDiagnostics()
            let data = try alfredArchiveData(from: groups, options: options, diagnostics: &diagnostics)
            return ExportPayload(data: data, diagnostics: diagnostics)
        case .csv:
            var diagnostics = ExportDiagnostics()
            let text = delimited(from: groups, delimiter: ",", target: .csv, options: options, diagnostics: &diagnostics)
            guard let data = text.data(using: .utf8) else { throw ExportError.encodingFailed }
            return ExportPayload(data: data, diagnostics: diagnostics)
        case .tsv:
            var diagnostics = ExportDiagnostics()
            let text = delimited(from: groups, delimiter: "\t", target: .tsv, options: options, diagnostics: &diagnostics)
            guard let data = text.data(using: .utf8) else { throw ExportError.encodingFailed }
            return ExportPayload(data: data, diagnostics: diagnostics)
        case .macOSTextReplacement:
            var diagnostics = ExportDiagnostics()
            let data = try macOSTextReplacementData(from: groups, options: options, diagnostics: &diagnostics)
            return ExportPayload(data: data, diagnostics: diagnostics)
        }
    }

    /// Computes loss diagnostics for `groups` without reading attachment stores or writing bytes.
    /// Used by save-panel previews to surface accurate macro-loss notices with zero false positives.
    public static func inspectDiagnostics(
        from groups: [SnippetGroup],
        format: Format,
        options: Options = .default
    ) -> ExportDiagnostics {
        let tree = SnippetGroupTree(groups: groups)
        let target = format.macroTarget
        var diagnostics = ExportDiagnostics()

        for group in groups {
            if !options.includeDisabled && !group.enabled { continue }
            for snippet in group.snippets {
                if !options.includeDisabled && !snippet.enabled { continue }
                if snippet.isSecret { continue }
                if snippet.isImageSnippet {
                    diagnostics.droppedImages += 1
                }
                if snippet.isRTFDFormatted {
                    diagnostics.droppedRichText += 1
                }
                let primaryTrigger = tree.effectiveTriggers(for: snippet, in: group.id).first ?? ""
                let translation = MacroExportTranslator.translate(
                    snippet.replacementText,
                    for: target,
                    snippetTrigger: primaryTrigger
                )
                diagnostics.macroLosses.append(contentsOf: translation.losses)
            }
        }
        return diagnostics
    }

    // MARK: - DevType Archive (.devtypelib)

    /// Builds a lossless `.devtypelib` ZIP archive containing `library.json`, validated image
    /// attachment bytes under `images/`, and validated rich-text packages under
    /// `RichText/<name>.rtfd/`. Each image snippet's `imagePath` inside `library.json` is
    /// rewritten to its relative archive key (`images/<safe name>`).
    ///
    /// Secret snippets are never written into the archive. Missing, symlinked, or out-of-store
    /// images fail with `ExportError.imageUnavailable`, and missing, unsafe, or unreadable
    /// rich-text packages fail with `ExportError.richTextUnavailable`, before any archive bytes
    /// are returned.
    public static func devTypeArchiveData(
        from groups: [SnippetGroup],
        options: Options = .default
    ) throws -> Data {
        var images = ImageExportPlan()
        var richTextPackages: [(name: String, entries: [String: Data])] = []
        var exportedRichTextNames: Set<String> = []
        var rewrittenGroups: [SnippetGroup] = []
        rewrittenGroups.reserveCapacity(groups.count)

        for group in groups {
            if !options.includeDisabled && !group.enabled { continue }
            var rewrittenGroup = group
            var rewrittenSnippets: [SnippetModel] = []
            rewrittenSnippets.reserveCapacity(group.snippets.count)

            for snippet in group.snippets {
                if !options.includeDisabled && !snippet.enabled { continue }
                // Belt-and-braces: callers should pass `loadSnippetGroups()`, but never emit
                // secret records even if a caller hands in a mixed group list.
                if snippet.isSecret { continue }

                var copy = snippet
                if copy.isImageSnippet {
                    let relativePath = try images.relativePath(for: copy, store: options.imageStore)
                    guard isSafeImageRelativePath(relativePath) else {
                        throw ExportError.imageUnavailable(copy.triggerKeyword)
                    }
                    copy.imagePath = relativePath
                }
                try collectRichTextPackage(
                    for: copy,
                    store: options.richTextStore,
                    exportedNames: &exportedRichTextNames,
                    packages: &richTextPackages
                )
                rewrittenSnippets.append(copy)
            }

            rewrittenGroup.snippets = rewrittenSnippets
            rewrittenGroups.append(rewrittenGroup)
        }

        let libraryJSON = try SnippetStore.exportLibraryData(groups: rewrittenGroups)
        let richTextEntryCount = richTextPackages.reduce(0) { $0 + $1.entries.count }
        var entries: [InMemoryZipWriter.Entry] = [
            InMemoryZipWriter.Entry(
                name: devTypeArchiveLibraryFileName,
                data: libraryJSON,
                compress: true
            )
        ]
        entries.reserveCapacity(1 + images.files.count + richTextEntryCount)
        for image in images.files {
            entries.append(InMemoryZipWriter.Entry(
                name: image.relativePath,
                data: image.data,
                compress: false
            ))
        }
        appendRichTextZipEntries(from: richTextPackages, to: &entries)
        return try InMemoryZipWriter.writeArchive(entries: entries)
    }

    // MARK: - DevType Package (.devtype & .devtype.zip)

    /// Builds a lossless `.devtype.zip` archive representing a `.devtype` package bundle:
    /// either monolithic `snippets.json` or per-group `manifest.json`, `secrets.json`, and
    /// `groups/*.json`, along with `Images/<safe name>` and optional `muted-apps.json`,
    /// `preferences.json`, `injection-policies.json`, and `secrets.syncvault`. Preserves
    /// image-only snippets and strips any secret records from the exported snippet payload.
    public static func devTypePackageZipData(
        from groups: [SnippetGroup],
        mutedApps: [String]? = nil,
        mutedAppsFilterMode: AppMuteFilterMode = .denylist,
        preferences: SyncedPreferencesSnapshot? = nil,
        injectionPolicies: AppInjectionPolicySnapshot? = nil,
        appRules: AppRuleSnapshot? = nil,
        encryptedSyncVault: Data? = nil,
        layout: LibraryLocation.PackageLayout = .monolithicFile,
        options: Options = .default
    ) throws -> Data {
        let prepared = try preparePackagePayload(
            from: groups,
            mutedApps: mutedApps,
            mutedAppsFilterMode: mutedAppsFilterMode,
            preferences: preferences,
            injectionPolicies: injectionPolicies,
            appRules: appRules,
            encryptedSyncVault: encryptedSyncVault,
            options: options
        )
        var entries: [InMemoryZipWriter.Entry] = []
        switch layout {
        case .monolithicFile:
            entries.append(InMemoryZipWriter.Entry(
                name: LibraryPackage.snippetsFileName,
                data: prepared.snippetsJSON,
                compress: true
            ))
        case .perGroup:
            let encoded = try LibraryDirectoryFormat.encodedFiles(
                for: SnippetDocument(groups: prepared.rewrittenGroups)
            )
            for relativePath in encoded.payloads.keys.sorted() {
                if let data = encoded.payloads[relativePath] {
                    entries.append(InMemoryZipWriter.Entry(
                        name: relativePath,
                        data: data,
                        compress: true
                    ))
                }
            }
        }
        for image in prepared.images {
            entries.append(InMemoryZipWriter.Entry(
                name: "\(LibraryPackage.imagesDirectoryName)/\(image.fileName)",
                data: image.data,
                compress: false
            ))
        }
        appendRichTextZipEntries(from: prepared.richTextPackages, to: &entries)
        if let mutedAppsData = prepared.mutedAppsData {
            entries.append(InMemoryZipWriter.Entry(
                name: LibraryPackage.mutedAppsFileName,
                data: mutedAppsData,
                compress: true
            ))
        }
        if let preferencesData = prepared.preferencesData {
            entries.append(InMemoryZipWriter.Entry(
                name: LibraryPackage.preferencesFileName,
                data: preferencesData,
                compress: true
            ))
        }
        if let injectionPoliciesData = prepared.injectionPoliciesData {
            entries.append(InMemoryZipWriter.Entry(
                name: LibraryPackage.injectionPoliciesFileName,
                data: injectionPoliciesData,
                compress: true
            ))
        }
        if let appRulesData = prepared.appRulesData {
            entries.append(InMemoryZipWriter.Entry(
                name: LibraryPackage.appRulesFileName,
                data: appRulesData,
                compress: true
            ))
        }
        if let encryptedSyncVault = prepared.encryptedSyncVault {
            entries.append(InMemoryZipWriter.Entry(
                name: LibraryPackage.secretSyncVaultFileName,
                data: encryptedSyncVault,
                compress: false
            ))
        }
        return try InMemoryZipWriter.writeArchive(entries: entries)
    }

    /// Writes a lossless `.devtype` package bundle atomically via a sibling staging directory.
    public static func writeDevTypePackage(
        from groups: [SnippetGroup],
        to packageURL: URL,
        mutedApps: [String]? = nil,
        mutedAppsFilterMode: AppMuteFilterMode = .denylist,
        preferences: SyncedPreferencesSnapshot? = nil,
        injectionPolicies: AppInjectionPolicySnapshot? = nil,
        appRules: AppRuleSnapshot? = nil,
        encryptedSyncVault: Data? = nil,
        layout: LibraryLocation.PackageLayout = .monolithicFile,
        options: Options = .default
    ) throws {
        let prepared = try preparePackagePayload(
            from: groups,
            mutedApps: mutedApps,
            mutedAppsFilterMode: mutedAppsFilterMode,
            preferences: preferences,
            injectionPolicies: injectionPolicies,
            appRules: appRules,
            encryptedSyncVault: encryptedSyncVault,
            options: options
        )
        let fm = FileManager.default
        let parent = packageURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".devtype-package-\(UUID().uuidString)", isDirectory: true)
        try LibraryPackage.ensurePackageStructure(at: staging)
        do {
            switch layout {
            case .monolithicFile:
                try prepared.snippetsJSON.write(
                    to: LibraryPackage.snippetsFileURL(in: staging),
                    options: .atomic
                )
            case .perGroup:
                let groupsDir = LibraryDirectoryFormat.groupsDirectoryURL(in: staging)
                try fm.createDirectory(at: groupsDir, withIntermediateDirectories: true)
                let encoded = try LibraryDirectoryFormat.encodedFiles(
                    for: SnippetDocument(groups: prepared.rewrittenGroups)
                )
                for relativePath in encoded.payloads.keys.sorted() {
                    if let data = encoded.payloads[relativePath] {
                        try data.write(
                            to: staging.appendingPathComponent(relativePath),
                            options: .atomic
                        )
                    }
                }
            }
            let imagesDir = LibraryPackage.imagesDirectoryURL(in: staging)
            for image in prepared.images {
                try image.data.write(
                    to: imagesDir.appendingPathComponent(image.fileName),
                    options: .atomic
                )
            }
            if !prepared.richTextPackages.isEmpty {
                let richTextDir = LibraryPackage.richTextDirectoryURL(in: staging)
                for package in prepared.richTextPackages {
                    let packageDir = richTextDir.appendingPathComponent(package.name, isDirectory: true)
                    try fm.createDirectory(at: packageDir, withIntermediateDirectories: true)
                    for (member, data) in package.entries {
                        try data.write(to: packageDir.appendingPathComponent(member), options: .atomic)
                    }
                }
            }
            if let mutedAppsData = prepared.mutedAppsData {
                try mutedAppsData.write(
                    to: LibraryPackage.mutedAppsFileURL(in: staging),
                    options: .atomic
                )
            }
            if let preferencesData = prepared.preferencesData {
                try preferencesData.write(
                    to: LibraryPackage.preferencesFileURL(in: staging),
                    options: .atomic
                )
            }
            if let injectionPoliciesData = prepared.injectionPoliciesData {
                try injectionPoliciesData.write(
                    to: LibraryPackage.injectionPoliciesFileURL(in: staging),
                    options: .atomic
                )
            }
            if let appRulesData = prepared.appRulesData {
                try appRulesData.write(
                    to: LibraryPackage.appRulesFileURL(in: staging),
                    options: .atomic
                )
            }
            if let encryptedSyncVault = prepared.encryptedSyncVault {
                try FilePermissions.atomicWrite(
                    encryptedSyncVault,
                    to: LibraryPackage.secretSyncVaultURL(in: staging)
                )
            }
            if fm.fileExists(atPath: packageURL.path) {
                _ = try fm.replaceItemAt(packageURL, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: packageURL)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    private struct PreparedPackagePayload {
        let rewrittenGroups: [SnippetGroup]
        let snippetsJSON: Data
        let images: [(fileName: String, data: Data)]
        /// `RichText/<name>.rtfd/<member>` payloads, validated on read.
        let richTextPackages: [(name: String, entries: [String: Data])]
        let mutedAppsData: Data?
        let preferencesData: Data?
        let injectionPoliciesData: Data?
        let appRulesData: Data?
        let encryptedSyncVault: Data?
    }

    private static func preparePackagePayload(
        from groups: [SnippetGroup],
        mutedApps: [String]?,
        mutedAppsFilterMode: AppMuteFilterMode = .denylist,
        preferences: SyncedPreferencesSnapshot?,
        injectionPolicies: AppInjectionPolicySnapshot?,
        appRules: AppRuleSnapshot?,
        encryptedSyncVault: Data?,
        options: Options
    ) throws -> PreparedPackagePayload {
        var images = ImageExportPlan()
        var richTextPackages: [(name: String, entries: [String: Data])] = []
        var exportedRichTextNames: Set<String> = []
        var rewrittenGroups: [SnippetGroup] = []
        rewrittenGroups.reserveCapacity(groups.count)

        for group in groups {
            if !options.includeDisabled && !group.enabled { continue }
            var rewrittenGroup = group
            var rewrittenSnippets: [SnippetModel] = []
            rewrittenSnippets.reserveCapacity(group.snippets.count)

            for snippet in group.snippets {
                if !options.includeDisabled && !snippet.enabled { continue }
                if snippet.isSecret { continue }

                var copy = snippet
                if copy.isImageSnippet {
                    let relativePath = try images.relativePath(for: copy, store: options.imageStore)
                    guard isSafeImageRelativePath(relativePath) else {
                        throw ExportError.imageUnavailable(copy.triggerKeyword)
                    }
                    copy.imagePath = (relativePath as NSString).lastPathComponent
                }
                try collectRichTextPackage(
                    for: copy,
                    store: options.richTextStore,
                    exportedNames: &exportedRichTextNames,
                    packages: &richTextPackages
                )
                rewrittenSnippets.append(copy)
            }

            rewrittenGroup.snippets = rewrittenSnippets
            rewrittenGroups.append(rewrittenGroup)
        }

        let snippetsJSON = try SnippetStore.exportLibraryData(groups: rewrittenGroups)
        let imageFiles: [(fileName: String, data: Data)] = images.files.map { file in
            ((file.relativePath as NSString).lastPathComponent, file.data)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let mutedAppsData: Data?
        if let mutedApps {
            let snapshot = AppMuteSnapshot(mode: mutedAppsFilterMode, bundleIDs: mutedApps)
            mutedAppsData = try AppMuteStore.encodeSnapshot(snapshot)
        } else {
            mutedAppsData = nil
        }

        let preferencesData: Data?
        if let preferences {
            preferencesData = try encoder.encode(preferences)
        } else {
            preferencesData = nil
        }

        let injectionPoliciesData: Data?
        if let injectionPolicies {
            injectionPoliciesData = try AppInjectionPolicyStore.encodeSnapshot(injectionPolicies)
        } else {
            injectionPoliciesData = nil
        }

        let appRulesData: Data?
        if let appRules {
            appRulesData = try AppRuleStore.encodeSnapshot(appRules)
        } else {
            appRulesData = nil
        }

        let validatedVault: Data?
        if let encryptedSyncVault, !encryptedSyncVault.isEmpty,
           encryptedSyncVault.count <= SecretSyncVault.maximumVaultBytes {
            validatedVault = encryptedSyncVault
        } else {
            validatedVault = nil
        }

        return PreparedPackagePayload(
            rewrittenGroups: rewrittenGroups,
            snippetsJSON: snippetsJSON,
            images: imageFiles,
            richTextPackages: richTextPackages,
            mutedAppsData: mutedAppsData,
            preferencesData: preferencesData,
            injectionPoliciesData: injectionPoliciesData,
            appRulesData: appRulesData,
            encryptedSyncVault: validatedVault
        )
    }

    private static func collectRichTextPackage(
        for snippet: SnippetModel,
        store: RichTextDocumentStore?,
        exportedNames: inout Set<String>,
        packages: inout [(name: String, entries: [String: Data])]
    ) throws {
        guard snippet.contentFormat == .rtfd, !snippet.rtfdPath.isEmpty else { return }
        let name = snippet.rtfdPath
        guard !exportedNames.contains(name) else { return }
        guard RichTextDocumentStore.isSafePackageName(name),
              let store,
              let entries = try? store.exportEntries(forRTFDPath: name) else {
            throw ExportError.richTextUnavailable(snippet.triggerKeyword)
        }
        exportedNames.insert(name)
        packages.append((name: name, entries: entries))
    }

    private static func appendRichTextZipEntries(
        from packages: [(name: String, entries: [String: Data])],
        to entries: inout [InMemoryZipWriter.Entry]
    ) {
        for package in packages {
            for member in package.entries.keys.sorted() {
                guard let data = package.entries[member] else { continue }
                entries.append(InMemoryZipWriter.Entry(
                    name: "\(LibraryPackage.richTextDirectoryName)/\(package.name)/\(member)",
                    data: data,
                    compress: member == RichTextDocumentStore.rtfBodyFileName
                ))
            }
        }
    }

    // MARK: - Espanso YAML

    /// One Espanso match file containing every exported snippet.
    ///
    /// Image matches use a relative `image_path`. This string cannot carry the image bytes;
    /// `espansoDirectoryDocument` is the round trip.
    public static func espansoYAML(
        from groups: [SnippetGroup],
        options: Options = .default
    ) throws -> String {
        var images = ImageExportPlan()
        var diagnostics = ExportDiagnostics()
        let tree = SnippetGroupTree(groups: groups)
        return try renderEspansoYAML(
            from: groups,
            tree: tree,
            options: options,
            images: &images,
            diagnostics: &diagnostics
        )
    }

    /// Match files plus the image bytes those files reference. Paths are relative to the
    /// directory the match files are written into.
    public struct EspansoDirectoryDocument: Equatable {
        public struct MatchFile: Equatable {
            public let fileName: String
            public let contents: String

            public init(fileName: String, contents: String) {
                self.fileName = fileName
                self.contents = contents
            }
        }

        public struct ImageFile: Equatable {
            public let relativePath: String
            public let data: Data

            public init(relativePath: String, data: Data) {
                self.relativePath = relativePath
                self.data = data
            }
        }

        public let files: [MatchFile]
        public let images: [ImageFile]
        public let diagnostics: ExportDiagnostics

        public init(
            files: [MatchFile],
            images: [ImageFile],
            diagnostics: ExportDiagnostics = ExportDiagnostics()
        ) {
            self.files = files
            self.images = images
            self.diagnostics = diagnostics
        }
    }

    public static func espansoDirectoryDocument(
        from groups: [SnippetGroup],
        options: Options = .default
    ) throws -> EspansoDirectoryDocument {
        var images = ImageExportPlan()
        var diagnostics = ExportDiagnostics()
        let tree = SnippetGroupTree(groups: groups)
        var files: [EspansoDirectoryDocument.MatchFile] = []
        var usedNames: Set<String> = []
        for group in groups {
            if !options.includeDisabled && !group.enabled { continue }
            let contents = try renderEspansoYAML(
                from: [group],
                tree: tree,
                options: options,
                images: &images,
                diagnostics: &diagnostics
            )
            var name = safeFileName(group.name)
            var suffix = 2
            while usedNames.contains(name) {
                name = "\(safeFileName(group.name))-\(suffix)"
                suffix += 1
            }
            usedNames.insert(name)
            files.append(EspansoDirectoryDocument.MatchFile(fileName: "\(name).yml", contents: contents))
        }
        return EspansoDirectoryDocument(files: files, images: images.files, diagnostics: diagnostics)
    }

    /// One Espanso match file per group, keyed by a safe file name. Useful for writing a whole
    /// `match/` directory instead of a single document. Image bytes are not included; use
    /// `espansoDirectoryDocument` when the export must round-trip images.
    public static func espansoYAMLFiles(
        from groups: [SnippetGroup],
        options: Options = .default
    ) throws -> [(fileName: String, contents: String)] {
        let document = try espansoDirectoryDocument(from: groups, options: options)
        return document.files.map { ($0.fileName, $0.contents) }
    }

    /// True when `path` is a relative `images/<safe file name>` Espanso will accept:
    /// no absolute prefix, no `..`, no backslash, and nothing outside that directory.
    public static func isSafeImageRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.hasPrefix("\\"),
              !path.contains(".."),
              !path.contains("\\"),
              !path.contains("\0") else {
            return false
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, parts[0] == espansoImageDirectoryName else { return false }
        let name = parts[1]
        guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix(".") else { return false }
        guard !(name as NSString).pathExtension.isEmpty else { return false }
        return name.unicodeScalars.allSatisfy(isSafeImageFileScalar)
    }

    private static let header = """
    # Exported by DevType. Drop this into your Espanso `match/` directory.
    # DevType macros that Espanso cannot evaluate are left as literal text.

    """

    private static func renderEspansoYAML(
        from groups: [SnippetGroup],
        tree: SnippetGroupTree,
        options: Options,
        images: inout ImageExportPlan,
        diagnostics: inout ExportDiagnostics
    ) throws -> String {
        var matches: [Node] = []
        for group in groups {
            if !options.includeDisabled && !group.enabled { continue }
            for snippet in group.snippets {
                if !options.includeDisabled && !snippet.enabled { continue }
                if snippet.isSecret { continue }
                let effectiveTriggers = tree.effectiveTriggers(for: snippet, in: group.id)
                guard !effectiveTriggers.isEmpty else { continue }
                matches.append(try matchNode(
                    for: snippet,
                    effectiveTriggers: effectiveTriggers,
                    groupName: group.name,
                    options: options,
                    images: &images,
                    diagnostics: &diagnostics
                ))
            }
        }

        let root = Node([(Node("matches"), Node(matches, Tag(.seq)))], Tag(.map))
        do {
            let body = try Yams.serialize(node: root, allowUnicode: true)
            return Self.header + body
        } catch {
            throw ExportError.yamlSerializationFailed(error.localizedDescription)
        }
    }

    private static func matchNode(
        for snippet: SnippetModel,
        effectiveTriggers: [String],
        groupName: String,
        options: Options,
        images: inout ImageExportPlan,
        diagnostics: inout ExportDiagnostics
    ) throws -> Node {
        let primaryTrigger = effectiveTriggers[0]
        var pairs: [(Node, Node)] = effectiveTriggers.count > 1
            ? [(Node("triggers"), Node(effectiveTriggers.map { Node($0) }, Tag(.seq)))]
            : [(Node("trigger"), Node(primaryTrigger))]

        if snippet.isRTFDFormatted {
            diagnostics.droppedRichText += 1
        }
        let translation = MacroExportTranslator.translate(
            snippet.replacementText,
            for: .espanso,
            snippetTrigger: primaryTrigger
        )
        diagnostics.macroLosses.append(contentsOf: translation.losses)

        let replacement = translation.text
        if snippet.isMarkdownFormatted {
            pairs.append((Node("markdown"), Node(replacement)))
        } else {
            pairs.append((Node("replace"), Node(replacement)))
        }

        if !translation.espansoVars.isEmpty {
            pairs.append((Node("vars"), Node(translation.espansoVars.map(espansoVarNode), Tag(.seq))))
        }

        let label = snippet.label.isEmpty ? snippet.title : snippet.label
        if !label.isEmpty, label != primaryTrigger {
            pairs.append((Node("label"), Node(label)))
        }
        if snippet.requireWordBoundary {
            pairs.append((Node("word"), Node("true", Tag(.bool))))
        }
        if snippet.propagateCase {
            pairs.append((Node("propagate_case"), Node("true", Tag(.bool))))
        }
        if !snippet.tags.isEmpty {
            pairs.append((Node("search_terms"), Node(snippet.tags.map { Node($0) }, Tag(.seq))))
        }
        if !snippet.includeApps.isEmpty {
            pairs.append((Node("apps"), Node(snippet.includeApps.map { Node($0) }, Tag(.seq))))
        }
        if !snippet.excludeApps.isEmpty {
            pairs.append((Node("exclude_apps"), Node(snippet.excludeApps.map { Node($0) }, Tag(.seq))))
        }
        if snippet.isImageSnippet {
            let path = try images.relativePath(for: snippet, store: options.imageStore)
            guard isSafeImageRelativePath(path) else {
                throw ExportError.imageUnavailable(primaryTrigger)
            }
            pairs.append((Node("image_path"), Node(path)))
        }
        if !groupName.isEmpty {
            // Espanso ignores unknown keys; keeping the origin group makes a round trip readable.
            pairs.append((Node("devtype_group"), Node(groupName)))
        }
        return Node(pairs, Tag(.map))
    }

    private static func espansoVarNode(_ variable: EspansoExportVar) -> Node {
        var pairs: [(Node, Node)] = [(Node("name"), Node(variable.name))]

        switch variable.kind {
        case .date(let format, let offsetSeconds, let locale):
            pairs.append((Node("type"), Node("date")))
            var params: [(Node, Node)] = [(Node("format"), Node(format))]
            if let offsetSeconds, offsetSeconds != 0 {
                params.append((Node("offset"), Node("\(offsetSeconds)", Tag(.int))))
            }
            if let locale, !locale.isEmpty {
                params.append((Node("locale"), Node(locale)))
            }
            pairs.append((Node("params"), Node(params, Tag(.map))))

        case .clipboard:
            pairs.append((Node("type"), Node("clipboard")))

        case .random(let choices):
            pairs.append((Node("type"), Node("random")))
            let params: [(Node, Node)] = [
                (Node("choices"), Node(choices.map { Node($0) }, Tag(.seq)))
            ]
            pairs.append((Node("params"), Node(params, Tag(.map))))

        case .choice(let values):
            pairs.append((Node("type"), Node("choice")))
            let params: [(Node, Node)] = [
                (Node("values"), Node(values.map { Node($0) }, Tag(.seq)))
            ]
            pairs.append((Node("params"), Node(params, Tag(.map))))

        case .form(let layout, let fields):
            pairs.append((Node("type"), Node("form")))
            var params: [(Node, Node)] = [(Node("layout"), Node(layout))]
            var fieldEntries: [(Node, Node)] = []
            for field in fields {
                var fieldMeta: [(Node, Node)] = []
                if field.multiline {
                    fieldMeta.append((Node("multiline"), Node("true", Tag(.bool))))
                }
                if let choiceValues = field.choiceValues, !choiceValues.isEmpty {
                    fieldMeta.append((Node("type"), Node("choice")))
                    fieldMeta.append((Node("values"), Node(choiceValues.map { Node($0) }, Tag(.seq))))
                }
                if let defaultValue = field.defaultValue, !defaultValue.isEmpty {
                    fieldMeta.append((Node("default"), Node(defaultValue)))
                }
                if !fieldMeta.isEmpty {
                    fieldEntries.append((Node(field.name), Node(fieldMeta, Tag(.map))))
                }
            }
            if !fieldEntries.isEmpty {
                params.append((Node("fields"), Node(fieldEntries, Tag(.map))))
            }
            pairs.append((Node("params"), Node(params, Tag(.map))))

        case .match(let trigger):
            pairs.append((Node("type"), Node("match")))
            pairs.append((Node("params"), Node([(Node("trigger"), Node(trigger))], Tag(.map))))

        case .shell(let cmd):
            pairs.append((Node("type"), Node("shell")))
            pairs.append((Node("params"), Node([(Node("cmd"), Node(cmd))], Tag(.map))))

        case .script(let args):
            pairs.append((Node("type"), Node("script")))
            let params: [(Node, Node)] = [
                (Node("args"), Node(args.map { Node($0) }, Tag(.seq)))
            ]
            pairs.append((Node("params"), Node(params, Tag(.map))))
        }

        return Node(pairs, Tag(.map))
    }

    private static func safeFileName(_ name: String) -> String {
        let allowed = name.map { character -> Character in
            if character.isLetter || character.isNumber || character == "-" || character == "_" {
                return character
            }
            return "-"
        }
        let collapsed = String(allowed)
            .components(separatedBy: "-")
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return collapsed.isEmpty ? "snippets" : collapsed.lowercased()
    }

    /// Bytes for one exported image, keyed so two snippets that sanitize to the same
    /// name cannot overwrite each other when their bytes differ.
    private struct ImageExportPlan {
        private(set) var files: [EspansoDirectoryDocument.ImageFile] = []
        private var claimed: [String: (relativePath: String, data: Data)] = [:]

        mutating func relativePath(for snippet: SnippetModel, store: ImageAttachmentStore?) throws -> String {
            let trigger = snippet.triggerKeyword
            guard let store,
                  let source = SnippetExporter.containedStoreImageURL(store: store, imagePath: snippet.imagePath) else {
                throw ExportError.imageUnavailable(trigger)
            }
            let prepared: ImageAttachmentStore.PreparedImage
            do {
                prepared = try store.prepareImage(from: source)
            } catch {
                throw ExportError.imageUnavailable(trigger)
            }
            let fileName = SnippetExporter.safeImageFileName(
                storedPath: snippet.imagePath,
                preferredExtension: prepared.preferredExtension
            )
            return try claim(fileName: fileName, data: prepared.data, trigger: trigger)
        }

        mutating func claim(fileName: String, data: Data, trigger: String) throws -> String {
            let stem = (fileName as NSString).deletingPathExtension
            let ext = (fileName as NSString).pathExtension
            var name = fileName
            var suffix = 2
            while true {
                if let existing = claimed[name.lowercased()] {
                    if existing.data == data { return existing.relativePath }
                    guard suffix <= 10_000 else { throw ExportError.imageUnavailable(trigger) }
                    name = "\(stem)-\(suffix).\(ext)"
                    suffix += 1
                    continue
                }
                let relative = "\(SnippetExporter.espansoImageDirectoryName)/\(name)"
                guard SnippetExporter.isSafeImageRelativePath(relative) else {
                    throw ExportError.imageUnavailable(trigger)
                }
                claimed[name.lowercased()] = (relative, data)
                files.append(EspansoDirectoryDocument.ImageFile(relativePath: relative, data: data))
                return relative
            }
        }
    }

    /// Last path piece of an attachment name, splitting on both separators so a stored
    /// name cannot carry a directory into the export.
    private static func attachmentLeaf(_ path: String) -> String {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        return normalized.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
    }

    /// ASCII letters, digits, `.`, `-`, and `_` only. Dots are removed from the stem so
    /// sanitizing cannot produce a `..` component.
    private static func safeImageFileName(storedPath: String, preferredExtension: String) -> String {
        let leaf = attachmentLeaf(storedPath)
        let rawExtension = (leaf as NSString).pathExtension.lowercased()
        let preferred = preferredExtension.lowercased()
        let ext: String
        if ImageAttachmentStore.supportedExtensions.contains(rawExtension) {
            ext = rawExtension
        } else if ImageAttachmentStore.supportedExtensions.contains(preferred) {
            ext = preferred
        } else {
            ext = "png"
        }
        var stem = ""
        for scalar in ((leaf as NSString).deletingPathExtension).unicodeScalars where isSafeImageStemScalar(scalar) {
            stem.unicodeScalars.append(scalar)
        }
        if stem.isEmpty { stem = "image" }
        if stem.count > 80 { stem = String(stem.prefix(80)) }
        return "\(stem).\(ext)"
    }

    private static func isSafeImageStemScalar(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.isASCII else { return false }
        let value = scalar.value
        let digit = value >= 48 && value <= 57
        let upper = value >= 65 && value <= 90
        let lower = value >= 97 && value <= 122
        return digit || upper || lower || scalar == "-" || scalar == "_"
    }

    private static func isSafeImageFileScalar(_ scalar: Unicode.Scalar) -> Bool {
        isSafeImageStemScalar(scalar) || scalar == "."
    }

    /// File URL strictly inside the image store after symlink resolution.
    /// Absolute paths, `..`, and links that resolve outside the store are `nil`.
    private static func containedStoreImageURL(store: ImageAttachmentStore, imagePath: String) -> URL? {
        guard let resolved = store.containedURL(forImagePath: imagePath) else { return nil }
        let values = try? resolved.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values?.isSymbolicLink != true, values?.isRegularFile == true else { return nil }
        return resolved
    }

    // MARK: - TextExpander (.textexpander XML plist)

    /// Builds a standalone `.textexpander` XML property list compatible with `TEImporter`
    /// and TextExpander's group import. Translates `{{cursor}}` to `%|` and UTS #35 date
    /// patterns to TextExpander `%` tokens. Secret snippets and image-only payloads are omitted.
    public static func textExpanderData(
        from groups: [SnippetGroup],
        options: Options = .default
    ) throws -> Data {
        var diagnostics = ExportDiagnostics()
        return try textExpanderData(from: groups, options: options, diagnostics: &diagnostics)
    }

    private static func textExpanderData(
        from groups: [SnippetGroup],
        options: Options,
        diagnostics: inout ExportDiagnostics
    ) throws -> Data {
        let tree = SnippetGroupTree(groups: groups)
        let eligibleGroups = groups.filter { options.includeDisabled || $0.enabled }
        var snippetPlists: [[String: Any]] = []

        for group in eligibleGroups {
            for snippet in group.snippets {
                if !options.includeDisabled && !snippet.enabled { continue }
                if snippet.isSecret { continue }
                if snippet.isImageSnippet {
                    diagnostics.droppedImages += 1
                    if snippet.replacementText.isEmpty { continue }
                }
                if snippet.isRTFDFormatted {
                    diagnostics.droppedRichText += 1
                }

                let triggers = tree.effectiveTriggers(for: snippet, in: group.id)
                let effectiveTriggers = triggers.isEmpty ? [""] : triggers
                let translation = MacroExportTranslator.translate(
                    snippet.replacementText,
                    for: .textExpander,
                    snippetTrigger: effectiveTriggers[0]
                )
                diagnostics.macroLosses.append(contentsOf: translation.losses)

                let label = snippet.label.isEmpty ? snippet.title : snippet.label
                let abbreviationMode = textExpanderAbbreviationMode(for: snippet, group: group)

                for (index, trigger) in effectiveTriggers.enumerated() {
                    let uid = index == 0 ? snippet.id.uuidString : UUID().uuidString
                    snippetPlists.append([
                        "abbreviation": trigger,
                        "label": label,
                        "plainText": translation.text,
                        "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                        "abbreviationMode": abbreviationMode,
                        "creationDate": snippet.createdAt,
                        "modificationDate": snippet.updatedAt,
                        "uuidString": uid
                    ])
                }
            }
        }

        let groupName: String
        let groupUUID: String
        let groupEnabled: Bool
        let expandAfterMode: Int
        let groupAbbreviationMode: Int
        if eligibleGroups.count == 1, let onlyGroup = eligibleGroups.first {
            groupName = onlyGroup.name
            groupUUID = onlyGroup.id.uuidString
            groupEnabled = onlyGroup.enabled
            expandAfterMode = textExpanderExpandAfterMode(for: onlyGroup)
            groupAbbreviationMode = textExpanderGroupAbbreviationMode(for: onlyGroup)
        } else {
            groupName = "DevType Snippets"
            groupUUID = UUID().uuidString
            groupEnabled = true
            expandAfterMode = TEImporter.TEExpandAfterMode.delimiter.rawValue
            groupAbbreviationMode = TEImporter.TEAbbreviationMode.ignoreCase.rawValue
        }

        let root: [String: Any] = [
            "groupName": groupName,
            "uuidString": groupUUID,
            "enabled": groupEnabled,
            "expandAfterMode": expandAfterMode,
            "abbreviationMode": groupAbbreviationMode,
            "snippetPlists": snippetPlists
        ]

        do {
            return try PropertyListSerialization.data(
                fromPropertyList: root,
                format: .xml,
                options: 0
            )
        } catch {
            throw ExportError.encodingFailed
        }
    }

    private static func textExpanderAbbreviationMode(
        for snippet: SnippetModel,
        group: SnippetGroup
    ) -> Int {
        if snippet.caseModeOverride == .adaptToCase || snippet.propagateCase {
            return TEImporter.TEAbbreviationMode.adaptToCase.rawValue
        }
        if snippet.caseModeOverride == .caseSensitive || snippet.isCaseSensitive {
            return TEImporter.TEAbbreviationMode.caseSensitive.rawValue
        }
        if snippet.caseModeOverride == .ignoreCase {
            return TEImporter.TEAbbreviationMode.ignoreCase.rawValue
        }
        return textExpanderGroupAbbreviationMode(for: group)
    }

    private static func textExpanderGroupAbbreviationMode(for group: SnippetGroup) -> Int {
        switch group.caseMode {
        case .caseSensitive:
            return TEImporter.TEAbbreviationMode.caseSensitive.rawValue
        case .adaptToCase:
            return TEImporter.TEAbbreviationMode.adaptToCase.rawValue
        case .ignoreCase, nil:
            return TEImporter.TEAbbreviationMode.ignoreCase.rawValue
        }
    }

    private static func textExpanderExpandAfterMode(for group: SnippetGroup) -> Int {
        switch group.expansionPolicy?.delimiterMode {
        case .immediate:
            return TEImporter.TEExpandAfterMode.anyCharacter.rawValue
        case .keepDelimiter:
            return TEImporter.TEExpandAfterMode.delimiter.rawValue
        case .abandonDelimiter:
            return TEImporter.TEExpandAfterMode.delimiterAbandon.rawValue
        case nil:
            return TEImporter.TEExpandAfterMode.delimiter.rawValue
        }
    }

    // MARK: - Raycast JSON

    private struct RaycastExportSnippet: Encodable {
        let name: String
        let text: String
        let keyword: String
    }

    /// Builds a Raycast snippet JSON array (`[{"name", "text", "keyword"}]`) compatible with
    /// Raycast's snippet importer and `RaycastJSONImporter`.
    public static func raycastJSONData(
        from groups: [SnippetGroup],
        options: Options = .default
    ) throws -> Data {
        var diagnostics = ExportDiagnostics()
        return try raycastJSONData(from: groups, options: options, diagnostics: &diagnostics)
    }

    private static func raycastJSONData(
        from groups: [SnippetGroup],
        options: Options,
        diagnostics: inout ExportDiagnostics
    ) throws -> Data {
        let tree = SnippetGroupTree(groups: groups)
        var entries: [RaycastExportSnippet] = []

        for group in groups {
            if !options.includeDisabled && !group.enabled { continue }
            for snippet in group.snippets {
                if !options.includeDisabled && !snippet.enabled { continue }
                if snippet.isSecret { continue }
                if snippet.isImageSnippet {
                    diagnostics.droppedImages += 1
                    if snippet.replacementText.isEmpty { continue }
                }
                if snippet.isRTFDFormatted {
                    diagnostics.droppedRichText += 1
                }

                let triggers = tree.effectiveTriggers(for: snippet, in: group.id)
                let effectiveTriggers = triggers.isEmpty ? [""] : triggers
                let translation = MacroExportTranslator.translate(
                    snippet.replacementText,
                    for: .raycast,
                    snippetTrigger: effectiveTriggers[0]
                )
                diagnostics.macroLosses.append(contentsOf: translation.losses)

                let baseName: String
                if !snippet.title.isEmpty {
                    baseName = snippet.title
                } else if !snippet.label.isEmpty {
                    baseName = snippet.label
                } else {
                    baseName = effectiveTriggers[0]
                }

                for trigger in effectiveTriggers {
                    entries.append(RaycastExportSnippet(
                        name: baseName,
                        text: translation.text,
                        keyword: trigger
                    ))
                }
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            return try encoder.encode(entries)
        } catch {
            throw ExportError.encodingFailed
        }
    }

    // MARK: - Alfred (.alfredsnippets ZIP archive)

    private struct AlfredExportEnvelope: Encodable {
        let alfredsnippet: AlfredExportPayload
    }

    private struct AlfredExportPayload: Encodable {
        let snippet: String
        let dontautoexpand: Bool
        let uid: String
        let name: String
        let keyword: String
    }

    /// Builds an `.alfredsnippets` ZIP archive compatible with Alfred and `AlfredImporter`.
    public static func alfredArchiveData(
        from groups: [SnippetGroup],
        options: Options = .default
    ) throws -> Data {
        var diagnostics = ExportDiagnostics()
        return try alfredArchiveData(from: groups, options: options, diagnostics: &diagnostics)
    }

    private static func alfredArchiveData(
        from groups: [SnippetGroup],
        options: Options,
        diagnostics: inout ExportDiagnostics
    ) throws -> Data {
        let tree = SnippetGroupTree(groups: groups)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]

        let infoPlist: [String: String] = [
            "snippetkeywordprefix": "",
            "snippetkeywordsuffix": ""
        ]
        let infoPlistData: Data
        do {
            infoPlistData = try PropertyListSerialization.data(
                fromPropertyList: infoPlist,
                format: .xml,
                options: 0
            )
        } catch {
            throw ExportError.encodingFailed
        }

        var entries: [InMemoryZipWriter.Entry] = [
            InMemoryZipWriter.Entry(name: "info.plist", data: infoPlistData, compress: true)
        ]

        for group in groups {
            if !options.includeDisabled && !group.enabled { continue }
            for snippet in group.snippets {
                if !options.includeDisabled && !snippet.enabled { continue }
                if snippet.isSecret { continue }
                if snippet.isImageSnippet {
                    diagnostics.droppedImages += 1
                    if snippet.replacementText.isEmpty { continue }
                }
                if snippet.isRTFDFormatted {
                    diagnostics.droppedRichText += 1
                }

                let triggers = tree.effectiveTriggers(for: snippet, in: group.id)
                let effectiveTriggers = triggers.isEmpty ? [""] : triggers
                let translation = MacroExportTranslator.translate(
                    snippet.replacementText,
                    for: .alfred,
                    snippetTrigger: effectiveTriggers[0]
                )
                diagnostics.macroLosses.append(contentsOf: translation.losses)

                let baseName: String
                if !snippet.title.isEmpty {
                    baseName = snippet.title
                } else if !snippet.label.isEmpty {
                    baseName = snippet.label
                } else if !effectiveTriggers[0].isEmpty {
                    baseName = effectiveTriggers[0]
                } else {
                    baseName = "Snippet"
                }

                let safeStem = safeFileName(baseName)
                for (index, trigger) in effectiveTriggers.enumerated() {
                    let uid = index == 0 ? snippet.id.uuidString : UUID().uuidString
                    let envelope = AlfredExportEnvelope(
                        alfredsnippet: AlfredExportPayload(
                            snippet: translation.text,
                            dontautoexpand: !snippet.enabled || trigger.isEmpty,
                            uid: uid,
                            name: baseName,
                            keyword: trigger
                        )
                    )
                    let payloadData: Data
                    do {
                        payloadData = try encoder.encode(envelope)
                    } catch {
                        throw ExportError.encodingFailed
                    }
                    entries.append(InMemoryZipWriter.Entry(
                        name: "\(safeStem) [\(uid)].json",
                        data: payloadData,
                        compress: true
                    ))
                }
            }
        }

        return try InMemoryZipWriter.writeArchive(entries: entries)
    }

    // MARK: - CSV & TSV

    public static let csvColumns = [
        "group", "trigger", "title", "label", "replacement",
        "caseSensitive", "wordBoundary", "plainText", "enabled",
        "imagePath", "tags", "includeApps", "excludeApps",
        "createdAt", "updatedAt"
    ]

    /// RFC 4180 CSV: CRLF line endings, `"` doubled inside quoted fields.
    public static func csv(from groups: [SnippetGroup], options: Options = .default) -> String {
        var diagnostics = ExportDiagnostics()
        return delimited(from: groups, delimiter: ",", target: .csv, options: options, diagnostics: &diagnostics)
    }

    /// RFC-compliant TSV: tab-separated, CRLF line endings, `"` doubled inside quoted fields.
    public static func tsv(from groups: [SnippetGroup], options: Options = .default) -> String {
        var diagnostics = ExportDiagnostics()
        return delimited(from: groups, delimiter: "\t", target: .tsv, options: options, diagnostics: &diagnostics)
    }

    private static func delimited(
        from groups: [SnippetGroup],
        delimiter: Character,
        target: ExportMacroTarget,
        options: Options,
        diagnostics: inout ExportDiagnostics
    ) -> String {
        let formatter = ISO8601DateFormatter()
        let tree = SnippetGroupTree(groups: groups)
        var rows: [String] = [delimitedRow(csvColumns, delimiter: delimiter)]
        for group in groups {
            if !options.includeDisabled && !group.enabled { continue }
            for snippet in group.snippets {
                if !options.includeDisabled && !snippet.enabled { continue }
                if snippet.isSecret { continue }
                if snippet.isImageSnippet {
                    diagnostics.droppedImages += 1
                }
                if snippet.isRTFDFormatted {
                    diagnostics.droppedRichText += 1
                }
                let effectiveTrigger = tree.effectiveTrigger(for: snippet, in: group.id)
                let translation = MacroExportTranslator.translate(
                    snippet.replacementText,
                    for: target,
                    snippetTrigger: effectiveTrigger
                )
                diagnostics.macroLosses.append(contentsOf: translation.losses)
                rows.append(delimitedRow([
                    group.name,
                    effectiveTrigger,
                    snippet.title,
                    snippet.label,
                    snippet.replacementText,
                    snippet.isCaseSensitive ? "true" : "false",
                    snippet.requireWordBoundary ? "true" : "false",
                    snippet.isPlainText ? "true" : "false",
                    snippet.enabled ? "true" : "false",
                    snippet.imagePath,
                    snippet.tags.joined(separator: ";"),
                    snippet.includeApps.joined(separator: ";"),
                    snippet.excludeApps.joined(separator: ";"),
                    formatter.string(from: snippet.createdAt),
                    formatter.string(from: snippet.updatedAt)
                ], delimiter: delimiter))
            }
        }
        return rows.joined(separator: "\r\n") + "\r\n"
    }

    private static func delimitedRow(_ fields: [String], delimiter: Character) -> String {
        fields.map { delimitedField($0, delimiter: delimiter) }.joined(separator: String(delimiter))
    }

    /// Leading characters that spreadsheet applications interpret as the start of
    /// a formula. A CSV/TSV field beginning with any of these executes as a formula
    /// when the export is opened in Excel / Numbers / Sheets — classic CSV
    /// injection, turning an innocent data export into code execution on the
    /// reader's machine (e.g. a snippet titled `=cmd|' /C calc'!A0`).
    ///
    /// The standard mitigation is applied: such fields are prefixed with a single
    /// apostrophe, which spreadsheets treat as a "literal text" marker and strip
    /// on display. This happens *before* RFC 4180 quoting so the apostrophe ends
    /// up inside the quoted field. A leading `-` does occur in ordinary prose;
    /// that over-triggering is an accepted tradeoff — safety beats cosmetic
    /// fidelity for an interchange export.
    private static let csvFormulaLeadingCharacters: Set<Character> = ["=", "+", "-", "@", "\t", "\r"]

    private static func delimitedField(_ raw: String, delimiter: Character) -> String {
        var field = raw
        if let first = field.first, csvFormulaLeadingCharacters.contains(first) {
            field = "'" + field
        }
        let needsQuoting = field.contains(delimiter) || field.contains("\"")
            || field.contains("\n") || field.contains("\r")
        guard needsQuoting else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // MARK: - macOS Text Replacements (.plist)

    /// Builds an XML property list containing an array of `{ shortcut, phrase }` dictionaries
    /// compatible with macOS System Settings Text Replacements and `MacOSTextReplacementImporter`.
    ///
    /// Secret snippets, empty triggers, and image-only snippets with empty `replacementText` are
    /// skipped. Repeated effective shortcuts are deduplicated in deterministic first-seen order.
    public static func macOSTextReplacementData(
        from groups: [SnippetGroup],
        options: Options = .default
    ) throws -> Data {
        var diagnostics = ExportDiagnostics()
        return try macOSTextReplacementData(from: groups, options: options, diagnostics: &diagnostics)
    }

    private static func macOSTextReplacementData(
        from groups: [SnippetGroup],
        options: Options,
        diagnostics: inout ExportDiagnostics
    ) throws -> Data {
        let tree = SnippetGroupTree(groups: groups)
        var entries: [[String: String]] = []
        var seenShortcuts: Set<String> = []

        for group in groups {
            if !options.includeDisabled && !group.enabled { continue }
            for snippet in group.snippets {
                if !options.includeDisabled && !snippet.enabled { continue }
                if snippet.isSecret { continue }
                if snippet.isImageSnippet {
                    diagnostics.droppedImages += 1
                    if snippet.replacementText.isEmpty { continue }
                }
                if snippet.isRTFDFormatted {
                    diagnostics.droppedRichText += 1
                }

                let triggers = tree.effectiveTriggers(for: snippet, in: group.id)
                let translation = MacroExportTranslator.translate(
                    snippet.replacementText,
                    for: .macOSTextReplacement,
                    snippetTrigger: triggers.first ?? ""
                )
                diagnostics.macroLosses.append(contentsOf: translation.losses)

                for trigger in triggers {
                    let shortcut = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !shortcut.isEmpty, seenShortcuts.insert(shortcut).inserted else { continue }
                    entries.append([
                        "shortcut": shortcut,
                        "phrase": snippet.replacementText
                    ])
                }
            }
        }

        do {
            return try PropertyListSerialization.data(
                fromPropertyList: entries,
                format: .xml,
                options: 0
            )
        } catch {
            throw ExportError.encodingFailed
        }
    }
}
