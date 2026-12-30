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
        /// RFC 4180 CSV, one row per snippet.
        case csv
        /// Apple macOS Text Replacements XML `.plist` (`shortcut` + `phrase` array).
        /// Round-trips through `MacOSTextReplacementImporter` and can be dragged into System Settings.
        case macOSTextReplacement

        public var fileExtension: String {
            switch self {
            case .espansoYAML: return "yml"
            case .csv: return "csv"
            case .macOSTextReplacement: return "plist"
            }
        }

        public var displayName: String {
            switch self {
            case .espansoYAML: return "Espanso YAML"
            case .csv: return "CSV"
            case .macOSTextReplacement: return "macOS Text Replacements"
            }
        }

        /// Suggested `NSSavePanel` file name.
        public var suggestedFileName: String {
            switch self {
            case .espansoYAML: return "devtype-espanso.\(fileExtension)"
            case .csv: return "devtype-snippets.\(fileExtension)"
            case .macOSTextReplacement: return "Text Substitutions.\(fileExtension)"
            }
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
        switch format {
        case .espansoYAML:
            let text = try espansoYAML(from: groups, options: options)
            guard let data = text.data(using: .utf8) else { throw ExportError.encodingFailed }
            return data
        case .csv:
            let text = csv(from: groups, options: options)
            guard let data = text.data(using: .utf8) else { throw ExportError.encodingFailed }
            return data
        case .macOSTextReplacement:
            return try macOSTextReplacementData(from: groups, options: options)
        }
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
        let tree = SnippetGroupTree(groups: groups)

        for group in groups {
            if !options.includeDisabled && !tree.isEffectivelyEnabled(group) { continue }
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
        let tree = SnippetGroupTree(groups: groups)

        for group in groups {
            if !options.includeDisabled && !tree.isEffectivelyEnabled(group) { continue }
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
        let tree = SnippetGroupTree(groups: groups)
        return try renderEspansoYAML(from: groups, tree: tree, options: options, images: &images)
    }

    /// Match files plus the image bytes those files reference. Paths are relative to the
    /// directory the match files are written into.
    public struct EspansoDirectoryDocument: Equatable {
        public struct MatchFile: Equatable {
            public let fileName: String
            public let contents: String
        }

        public struct ImageFile: Equatable {
            public let relativePath: String
            public let data: Data
        }

        public let files: [MatchFile]
        public let images: [ImageFile]
    }

    public static func espansoDirectoryDocument(
        from groups: [SnippetGroup],
        options: Options = .default
    ) throws -> EspansoDirectoryDocument {
        var images = ImageExportPlan()
        let tree = SnippetGroupTree(groups: groups)
        var files: [EspansoDirectoryDocument.MatchFile] = []
        var usedNames: Set<String> = []
        for group in groups {
            if !options.includeDisabled && !tree.isEffectivelyEnabled(group) { continue }
            let contents = try renderEspansoYAML(from: [group], tree: tree, options: options, images: &images)
            var name = safeFileName(group.name)
            var suffix = 2
            while usedNames.contains(name) {
                name = "\(safeFileName(group.name))-\(suffix)"
                suffix += 1
            }
            usedNames.insert(name)
            files.append(EspansoDirectoryDocument.MatchFile(fileName: "\(name).yml", contents: contents))
        }
        return EspansoDirectoryDocument(files: files, images: images.files)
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
        images: inout ImageExportPlan
    ) throws -> String {
        var matches: [Node] = []
        for group in groups {
            if !options.includeDisabled && !tree.isEffectivelyEnabled(group) { continue }
            for snippet in group.snippets {
                if !options.includeDisabled && !snippet.enabled { continue }
                let effectiveTriggers = tree.effectiveTriggers(for: snippet, in: group.id)
                guard !effectiveTriggers.isEmpty else { continue }
                matches.append(try matchNode(
                    for: snippet,
                    effectiveTriggers: effectiveTriggers,
                    groupName: group.name,
                    options: options,
                    images: &images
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
        images: inout ImageExportPlan
    ) throws -> Node {
        let primaryTrigger = effectiveTriggers[0]
        var pairs: [(Node, Node)] = effectiveTriggers.count > 1
            ? [(Node("triggers"), Node(effectiveTriggers.map { Node($0) }, Tag(.seq)))]
            : [(Node("trigger"), Node(primaryTrigger))]

        // `{{cursor}}` is DevType's marker; Espanso spells it `$|$`.
        let replacement = snippet.replacementText.replacingOccurrences(of: "{{cursor}}", with: "$|$")
        if snippet.isMarkdownFormatted {
            pairs.append((Node("markdown"), Node(replacement)))
        } else {
            pairs.append((Node("replace"), Node(replacement)))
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

    // MARK: - CSV

    public static let csvColumns = [
        "group", "trigger", "title", "label", "replacement",
        "caseSensitive", "wordBoundary", "plainText", "enabled",
        "imagePath", "tags", "includeApps", "excludeApps",
        "createdAt", "updatedAt",
    ]

    /// RFC 4180 CSV: CRLF line endings, `"` doubled inside quoted fields.
    public static func csv(from groups: [SnippetGroup], options: Options = .default) -> String {
        let formatter = ISO8601DateFormatter()
        let tree = SnippetGroupTree(groups: groups)
        var rows: [String] = [csvRow(csvColumns)]
        for group in groups {
            if !options.includeDisabled && !tree.isEffectivelyEnabled(group) { continue }
            for snippet in group.snippets {
                if !options.includeDisabled && !snippet.enabled { continue }
                let effectiveTrigger = tree.effectiveTrigger(for: snippet, in: group.id)
                rows.append(csvRow([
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
                    formatter.string(from: snippet.updatedAt),
                ]))
            }
        }
        return rows.joined(separator: "\r\n") + "\r\n"
    }

    private static func csvRow(_ fields: [String]) -> String {
        fields.map(csvField).joined(separator: ",")
    }

    /// Leading characters that spreadsheet applications interpret as the start of
    /// a formula. A CSV field beginning with any of these executes as a formula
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

    private static func csvField(_ raw: String) -> String {
        var field = raw
        if let first = field.first, csvFormulaLeadingCharacters.contains(first) {
            field = "'" + field
        }
        let needsQuoting = field.contains(",") || field.contains("\"")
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
        let tree = SnippetGroupTree(groups: groups)
        var entries: [[String: String]] = []
        var seenShortcuts: Set<String> = []

        for group in groups {
            if !options.includeDisabled && !tree.isEffectivelyEnabled(group) { continue }
            for snippet in group.snippets {
                if !options.includeDisabled && !snippet.enabled { continue }
                if snippet.isSecret { continue }
                if snippet.isImageSnippet && snippet.replacementText.isEmpty { continue }

                for trigger in tree.effectiveTriggers(for: snippet, in: group.id) {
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
