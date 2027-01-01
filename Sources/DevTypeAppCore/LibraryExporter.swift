import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

// MARK: - §0.4 (UI half) — the door finally swings both ways
//
// Import was fully built (TextExpander + Espanso auto-detect) but there was no
// `NSSavePanel` anywhere in `Sources/`. This adds one, offering the formats
// the engine can produce:
//
//   • DevType Archive  — `SnippetExporter.devTypeArchiveData(from:)` (lossless bundle with images)
//   • DevType JSON     — `SnippetStore.exportLibraryData(groups:)` (metadata without image files)
//   • Espanso YAML     — `SnippetExporter.data(from:format:.espansoYAML)`
//   • Espanso folder   — `SnippetExporter.espansoYAMLFiles(from:)`, one file per group
//   • CSV              — `SnippetExporter.data(from:format:.csv)`
//
// It is also the escape hatch when the store latches its write-blocked state
// (§1.4 / §0.3): export reads the in-memory library, so it works even when
// saving is refused.

enum LibraryExporter {

    /// Owns destination choice through the final filesystem result, so menu, Preferences, and
    /// manager entry points cannot stack save panels or race two exports. Cancelling the panel
    /// releases admission without ever starting serialization.
    private static let operationGate = SnippetOperationGate()

    /// Formats offered in the save panel's accessory popup.
    enum Choice: Int, CaseIterable {
        /// Lossless `.devtype` macOS package bundle holding `snippets.json`, `Images/`,
        /// `muted-apps.json`, and portable `preferences.json`.
        case devTypePackage
        /// Lossless `.devtype.zip` portable archive of a `.devtype` package bundle.
        case devTypePackageZip
        /// Lossless `.devtypelib` ZIP archive holding `library.json` and validated `images/`.
        case devTypeArchive
        case json
        case espansoYAML
        /// One Espanso match file per group, written into a directory. This is the layout
        /// Espanso actually reads from `match/`, and the one users keep in version control —
        /// a single concatenated document is convenient to hand around but not to install.
        case espansoDirectory
        /// Standalone TextExpander `.textexpander` XML property list.
        case textExpander
        /// Raycast snippet JSON array (`[{"name", "text", "keyword"}]`).
        case raycastJSON
        /// Alfred `.alfredsnippets` ZIP archive.
        case alfred
        case csv
        /// RFC-compliant tab-separated values (`.tsv`).
        case tsv
        /// Apple macOS Text Replacements XML `.plist` for dragging into System Settings.
        case macOSTextReplacement

        var displayName: String {
            switch self {
            case .devTypePackage: return LocalizationManager.shared.s("export.package")
            case .devTypePackageZip: return LocalizationManager.shared.s("export.packageZip")
            case .devTypeArchive: return LocalizationManager.shared.s("export.archive")
            case .json: return LocalizationManager.shared.s("export.json")
            case .espansoYAML: return SnippetExporter.Format.espansoYAML.displayName
            case .espansoDirectory: return LocalizationManager.shared.s("export.espansoDirectory")
            case .textExpander: return LocalizationManager.shared.s("export.textExpander")
            case .raycastJSON: return LocalizationManager.shared.s("export.raycastJSON")
            case .alfred: return LocalizationManager.shared.s("export.alfred")
            case .csv: return SnippetExporter.Format.csv.displayName
            case .tsv: return LocalizationManager.shared.s("export.tsv")
            case .macOSTextReplacement: return SnippetExporter.Format.macOSTextReplacement.displayName
            }
        }

        var fileExtension: String {
            switch self {
            case .devTypePackage: return LibraryPackage.fileExtension
            case .devTypePackageZip: return "zip"
            case .devTypeArchive: return "devtypelib"
            case .json: return "json"
            case .espansoYAML: return SnippetExporter.Format.espansoYAML.fileExtension
            case .espansoDirectory: return ""
            case .textExpander: return SnippetExporter.Format.textExpander.fileExtension
            case .raycastJSON: return SnippetExporter.Format.raycastJSON.fileExtension
            case .alfred: return SnippetExporter.Format.alfred.fileExtension
            case .csv: return SnippetExporter.Format.csv.fileExtension
            case .tsv: return SnippetExporter.Format.tsv.fileExtension
            case .macOSTextReplacement: return SnippetExporter.Format.macOSTextReplacement.fileExtension
            }
        }

        var suggestedFileName: String {
            switch self {
            case .devTypePackage: return LocalizationManager.shared.s("export.package.file")
            case .devTypePackageZip: return LocalizationManager.shared.s("export.packageZip.file")
            case .devTypeArchive: return LocalizationManager.shared.s("export.archive.file")
            case .json: return LocalizationManager.shared.s("export.json.file")
            case .espansoYAML: return SnippetExporter.Format.espansoYAML.suggestedFileName
            case .espansoDirectory: return LocalizationManager.shared.s("export.espansoDirectory.file")
            case .textExpander: return LocalizationManager.shared.s("export.textExpander.file")
            case .raycastJSON: return LocalizationManager.shared.s("export.raycastJSON.file")
            case .alfred: return LocalizationManager.shared.s("export.alfred.file")
            case .csv: return SnippetExporter.Format.csv.suggestedFileName
            case .tsv: return LocalizationManager.shared.s("export.tsv.file")
            case .macOSTextReplacement: return SnippetExporter.Format.macOSTextReplacement.suggestedFileName
            }
        }

        var contentType: UTType {
            switch self {
            case .devTypePackage:
                return UTType(exportedAs: LibraryPackage.utiIdentifier, conformingTo: .package)
            case .devTypePackageZip:
                return .zip
            case .devTypeArchive: return UTType(filenameExtension: "devtypelib") ?? .zip
            case .json: return .json
            case .espansoYAML: return UTType(filenameExtension: "yml") ?? .plainText
            case .espansoDirectory: return .folder
            case .textExpander: return UTType(filenameExtension: "textexpander") ?? .xml
            case .raycastJSON: return .json
            case .alfred: return UTType(filenameExtension: "alfredsnippets") ?? .zip
            case .csv: return .commaSeparatedText
            case .tsv: return .tabSeparatedText
            case .macOSTextReplacement: return .propertyList
            }
        }

        var exporterFormat: SnippetExporter.Format? {
            switch self {
            case .devTypePackage, .devTypePackageZip, .devTypeArchive, .json:
                return nil
            case .espansoYAML, .espansoDirectory:
                return .espansoYAML
            case .textExpander:
                return .textExpander
            case .raycastJSON:
                return .raycastJSON
            case .alfred:
                return .alfred
            case .csv:
                return .csv
            case .tsv:
                return .tsv
            case .macOSTextReplacement:
                return .macOSTextReplacement
            }
        }
    }

    /// Presents the save panel and writes the chosen format.
    /// `window` makes it a sheet; pass `nil` from the menu bar.
    ///
    /// `restrictedTo` limits the export to those snippet IDs — the manager's bulk bar
    /// passes its selection so "Export…" under an "N selected" label writes N snippets
    /// rather than the whole library. `nil` (the default) exports everything.
    static func present(
        from window: NSWindow?,
        store: SnippetStore = .shared,
        restrictedTo selectedIDs: Set<UUID>? = nil
    ) {
        let loc = LocalizationManager.shared
        guard operationGate.begin() else {
            DevTypeAlert.info(
                title: loc.s("export.inprogress.title"),
                message: loc.s("export.inprogress.message"),
                window: window
            )
            return
        }

        let panel = NSSavePanel()
        panel.title = loc.s("export.title")
        panel.prompt = loc.s("export.prompt")
        panel.message = loc.s("export.message")
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        let popup = DevTypeTheme.makePopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 25))
        for choice in Choice.allCases {
            popup.addItem(withTitle: choice.displayName)
            popup.lastItem?.tag = choice.rawValue
        }
        popup.selectItem(at: 0)
        popup.setAccessibilityLabel(loc.s("export.format"))

        // Accessory view: a labelled format picker, a vault checkbox (on by default, untick to
        // omit) for full-library package exports when secret sync is active, and a concise
        // lossy-format notice.
        let previewGroups = restrict(store.loadSnippetGroups(), to: selectedIDs)
        let hasActiveSyncVault = selectedIDs == nil
            && (store.activePackageURL.map { SecretSyncVault.hasSyncVault(in: $0) } ?? false)
        let label = DevTypeTheme.makeLabel(
            loc.s("export.format"),
            style: .footnote, weight: .medium,
            color: .labelColor
        )
        let vaultCheckbox = DevTypeTheme.makeButton(
            checkboxWithTitle: loc.s("export.includeSyncVault"),
            target: nil,
            action: nil,
            style: .footnote,
            weight: .medium
        )
        // A full-library package export carries the encrypted vault by default (the standing
        // contract, and what the export summary reports); the checkbox lets the user omit it.
        vaultCheckbox.state = .on
        vaultCheckbox.setAccessibilityLabel(loc.s("export.includeSyncVault"))
        vaultCheckbox.setAccessibilityHelp(loc.s("export.includeSyncVault.help"))
        vaultCheckbox.isHidden = true

        let vaultHelperLabel = DevTypeTheme.makeLabel(
            loc.s("export.includeSyncVault.help"),
            style: .caption,
            weight: .regular,
            color: .secondaryLabelColor,
            wrapping: true
        )
        vaultHelperLabel.maximumNumberOfLines = 2
        vaultHelperLabel.isHidden = true

        let noticeLabel = DevTypeTheme.makeLabel(
            "",
            style: .footnote,
            weight: .regular,
            color: .secondaryLabelColor,
            wrapping: true
        )
        noticeLabel.maximumNumberOfLines = 4
        noticeLabel.isHidden = true

        let accessoryWidth: CGFloat = 440
        let contentWidth = accessoryWidth - 32
        vaultHelperLabel.preferredMaxLayoutWidth = contentWidth
        noticeLabel.preferredMaxLayoutWidth = contentWidth

        label.setContentHuggingPriority(.required, for: .horizontal)
        popup.translatesAutoresizingMaskIntoConstraints = false

        let formatRow = NSStackView(views: [label, popup])
        formatRow.orientation = .horizontal
        formatRow.alignment = .centerY
        formatRow.spacing = 10
        formatRow.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [formatRow, vaultCheckbox, vaultHelperLabel, noticeLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.detachesHiddenViews = true
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 10, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: accessoryWidth, height: 74))
        accessory.addSubview(stack)
        NSLayoutConstraint.activate([
            popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
            vaultHelperLabel.widthAnchor.constraint(lessThanOrEqualToConstant: contentWidth),
            noticeLabel.widthAnchor.constraint(lessThanOrEqualToConstant: contentWidth),
            stack.leadingAnchor.constraint(equalTo: accessory.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: accessory.trailingAnchor),
            stack.topAnchor.constraint(equalTo: accessory.topAnchor)
        ])
        panel.accessoryView = accessory

        // Keep the suggested name, allowed type, vault checkbox, and lossy-format notice in step.
        let syncPanel: () -> Void = {
            let choice = Choice(rawValue: popup.selectedTag()) ?? .devTypeArchive
            panel.nameFieldStringValue = choice.suggestedFileName
            panel.allowedContentTypes = [choice.contentType]

            let showVaultOption = canOfferEncryptedSyncVault(
                choice: choice,
                restrictedTo: selectedIDs,
                hasActiveSyncVault: hasActiveSyncVault
            )
            // Hiding the checkbox does not reset it: the write gates on the same predicate, and a
            // user who unticked it keeps that choice when switching formats back and forth.
            vaultCheckbox.isHidden = !showVaultOption
            vaultHelperLabel.isHidden = !showVaultOption

            if let notice = lossyFormatNotice(for: choice, groups: previewGroups, loc: loc) {
                noticeLabel.stringValue = notice
                noticeLabel.isHidden = false
            } else {
                noticeLabel.stringValue = ""
                noticeLabel.isHidden = true
            }

            accessory.layoutSubtreeIfNeeded()
            let targetHeight = max(48, ceil(stack.fittingSize.height))
            if abs(accessory.frame.height - targetHeight) > 0.5 {
                accessory.setFrameSize(NSSize(width: accessoryWidth, height: targetHeight))
            }
        }
        let formatSession = LibraryExportFormatSession(onChange: syncPanel)
        popup.target = formatSession
        popup.action = #selector(LibraryExportFormatSession.changed(_:))
        syncPanel()

        // NSSavePanel retains its completion handler, while NSControl does not promise to retain
        // its target. Capture the per-panel session so the target remains alive until this panel
        // finishes without relying on mutable global callback state.
        let finish: (NSApplication.ModalResponse) -> Void = { [formatSession] response in
            _ = formatSession
            guard response == .OK, let url = panel.url else {
                operationGate.finish()
                return
            }
            let choice = Choice(rawValue: popup.selectedTag()) ?? .devTypeArchive
            let includeEncryptedSyncVault = canOfferEncryptedSyncVault(
                choice: choice,
                restrictedTo: selectedIDs,
                hasActiveSyncVault: hasActiveSyncVault
            ) && vaultCheckbox.state == .on
            beginWrite(
                choice: choice,
                to: url,
                store: store,
                window: window,
                restrictedTo: selectedIDs,
                includeEncryptedSyncVault: includeEncryptedSyncVault
            )
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            panel.begin(completionHandler: finish)
        }
    }

    /// Narrows the library to `selectedIDs`, preserving each surviving group's metadata
    /// (name, symbol, colour, app scoping) so a re-import lands snippets back where they were.
    /// Groups left with nothing selected are dropped rather than exported empty.
    /// `nil` means "no restriction" and returns the library untouched.
    static func restrict(_ groups: [SnippetGroup], to selectedIDs: Set<UUID>?) -> [SnippetGroup] {
        guard let selectedIDs else { return groups }
        return groups.compactMap { group in
            var trimmed = group
            trimmed.snippets = group.snippets.filter { selectedIDs.contains($0.id) }
            return trimmed.snippets.isEmpty ? nil : trimmed
        }
    }

    /// Writes one Espanso match file per group into `directory`, plus each image at the
    /// relative `image_path` those files name.
    ///
    /// The whole export is staged in a sibling temporary directory and moved into place at
    /// the end, so a failure part-way through cannot leave the user with a directory holding
    /// half their library — the same all-or-nothing contract the single-file formats get from
    /// an atomic write. An existing directory at `url` is replaced only once the new one is
    /// complete. `writingImage` is the test seam for a copy that fails after staging has started.
    static func writeEspansoDirectory(
        groups: [SnippetGroup],
        to directory: URL,
        options: SnippetExporter.Options = .default,
        writingImage: ((URL, Data) throws -> Void)? = nil
    ) throws {
        let document = try SnippetExporter.espansoDirectoryDocument(from: groups, options: options)
        let fm = FileManager.default
        let staging = directory
            .deletingLastPathComponent()
            .appendingPathComponent(".devtype-export-\(UUID().uuidString)")

        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            for file in document.files {
                try Data(file.contents.utf8).write(
                    to: staging.appendingPathComponent(file.fileName),
                    options: .atomic
                )
            }
            if !document.images.isEmpty {
                let write = writingImage ?? { url, data in
                    try data.write(to: url, options: .atomic)
                }
                let imagesDir = staging.appendingPathComponent(
                    SnippetExporter.espansoImageDirectoryName,
                    isDirectory: true
                )
                try fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)
                for image in document.images {
                    try write(try stagedImageURL(image.relativePath, staging: staging), image.data)
                }
            }
            if fm.fileExists(atPath: directory.path) {
                _ = try fm.replaceItemAt(directory, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: directory)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    /// Destination for one exported image. Refuses a relative path that would leave `staging`.
    private static func stagedImageURL(_ relativePath: String, staging: URL) throws -> URL {
        guard SnippetExporter.isSafeImageRelativePath(relativePath) else {
            throw SnippetExporter.ExportError.imageUnavailable("image")
        }
        let name = (relativePath as NSString).lastPathComponent
        let imagesDir = staging.appendingPathComponent(SnippetExporter.espansoImageDirectoryName, isDirectory: true)
        let destination = imagesDir.appendingPathComponent(name)
        let root = imagesDir.standardizedFileURL.resolvingSymlinksInPath()
        let resolved = destination.standardizedFileURL.resolvingSymlinksInPath()
        let rootParts = (root.path as NSString).pathComponents
        let resolvedParts = (resolved.path as NSString).pathComponents
        guard resolvedParts.count > rootParts.count,
              Array(resolvedParts.prefix(rootParts.count)) == rootParts else {
            throw SnippetExporter.ExportError.imageUnavailable("image")
        }
        return destination
    }

    private static func beginWrite(
        choice: Choice,
        to url: URL,
        store: SnippetStore,
        window: NSWindow?,
        restrictedTo selectedIDs: Set<UUID>?,
        includeEncryptedSyncVault: Bool
    ) {
        let loc = LocalizationManager.shared
        let progress = DevTypeProgressPresentation.present(
            title: loc.s("export.progress.title"),
            message: loc.s("export.progress.message", choice.displayName),
            window: window
        )

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result {
                let groups = restrict(store.loadSnippetGroups(), to: selectedIDs)
                let encryptedSyncVault = try encryptedSyncVaultForExport(
                    choice: choice,
                    store: store,
                    restrictedTo: selectedIDs,
                    includeEncryptedSyncVault: includeEncryptedSyncVault
                )
                let packageLayout = exportPackageLayout(for: store.activeLibraryLocation)
                let count = try write(
                    choice: choice,
                    groups: groups,
                    to: url,
                    protecting: store.activeLocationURL,
                    encryptedSyncVault: encryptedSyncVault,
                    packageLayout: packageLayout
                )
                let notice = exportNotice(
                    for: choice,
                    groups: groups,
                    includesEncryptedSyncVault: encryptedSyncVault != nil,
                    loc: loc
                )
                return (count: count, notice: notice)
            }
            DispatchQueue.main.async {
                progress.dismiss()
                operationGate.finish()
                report(outcome, choice: choice, window: window, loc: loc)
            }
        }
    }

    /// A full `.devtype` / `.devtype.zip` export is written single-file (`snippets.json`) whatever
    /// the active library's layout: it is the layout every build, older ones included, can import.
    static func exportPackageLayout(for location: LibraryLocation) -> LibraryLocation.PackageLayout {
        .monolithicFile
    }

    /// Returns `true` only when the save panel should expose the encrypted vault checkbox:
    /// full-library exports (`selectedIDs == nil`) in `.devtype` or `.devtype.zip` format while
    /// the active library package has a `secrets.syncvault` file.
    static func canOfferEncryptedSyncVault(
        choice: Choice,
        restrictedTo selectedIDs: Set<UUID>?,
        hasActiveSyncVault: Bool
    ) -> Bool {
        selectedIDs == nil
            && hasActiveSyncVault
            && (choice == .devTypePackage || choice == .devTypePackageZip)
    }

    /// Reads `secrets.syncvault` from the active `.devtype` package for a full-library package
    /// export (`selectedIDs == nil`). Included by default; `includeEncryptedSyncVault: false` (the
    /// user unticked the save-panel checkbox) omits it. Partial and non-package exports never
    /// carry the encrypted vault.
    static func encryptedSyncVaultForExport(
        choice: Choice,
        store: SnippetStore,
        restrictedTo selectedIDs: Set<UUID>?,
        includeEncryptedSyncVault: Bool = true
    ) throws -> Data? {
        guard includeEncryptedSyncVault,
              selectedIDs == nil,
              choice == .devTypePackage || choice == .devTypePackageZip,
              let packageURL = store.activePackageURL,
              SecretSyncVault.hasSyncVault(in: packageURL) else {
            return nil
        }
        return try SecretSyncVault.readEncryptedVault(in: packageURL)
    }

    /// Synchronous filesystem seam used by the background operation and focused tests. A count is
    /// returned only after serialization and the atomic file/directory operation completes.
    @discardableResult
    static func write(
        choice: Choice,
        groups: [SnippetGroup],
        to url: URL,
        protecting libraryURL: URL? = nil,
        encryptedSyncVault: Data? = nil,
        packageLayout: LibraryLocation.PackageLayout = .monolithicFile,
        options: SnippetExporter.Options = .default
    ) throws -> Int {
        if let libraryURL, destination(url, overwrites: libraryURL) {
            throw ExportError.destinationIsActiveLibrary
        }
        switch choice {
        case .devTypePackage:
            try SnippetExporter.writeDevTypePackage(
                from: groups,
                to: url,
                mutedApps: AppMuteStore.shared.allMuted(),
                mutedAppsFilterMode: AppMuteStore.shared.mode,
                preferences: SyncedPreferencesStore.shared.currentSnapshot(),
                injectionPolicies: AppInjectionPolicyStore.shared.currentSnapshot(),
                appRules: AppRuleStore.shared.currentSnapshot(),
                encryptedSyncVault: encryptedSyncVault,
                layout: packageLayout,
                options: options
            )
        case .devTypePackageZip:
            try SnippetExporter.devTypePackageZipData(
                from: groups,
                mutedApps: AppMuteStore.shared.allMuted(),
                mutedAppsFilterMode: AppMuteStore.shared.mode,
                preferences: SyncedPreferencesStore.shared.currentSnapshot(),
                injectionPolicies: AppInjectionPolicyStore.shared.currentSnapshot(),
                appRules: AppRuleStore.shared.currentSnapshot(),
                encryptedSyncVault: encryptedSyncVault,
                layout: packageLayout,
                options: options
            ).write(to: url, options: .atomic)
        case .devTypeArchive:
            try SnippetExporter.devTypeArchiveData(from: groups, options: options).write(to: url, options: .atomic)
        case .json:
            try SnippetStore.exportLibraryData(groups: groups).write(to: url, options: .atomic)
        case .espansoYAML:
            try SnippetExporter.data(from: groups, format: .espansoYAML, options: options).write(to: url, options: .atomic)
        case .textExpander:
            try SnippetExporter.data(from: groups, format: .textExpander, options: options).write(to: url, options: .atomic)
        case .raycastJSON:
            try SnippetExporter.data(from: groups, format: .raycastJSON, options: options).write(to: url, options: .atomic)
        case .alfred:
            try SnippetExporter.data(from: groups, format: .alfred, options: options).write(to: url, options: .atomic)
        case .csv:
            try SnippetExporter.data(from: groups, format: .csv, options: options).write(to: url, options: .atomic)
        case .tsv:
            try SnippetExporter.data(from: groups, format: .tsv, options: options).write(to: url, options: .atomic)
        case .macOSTextReplacement:
            try SnippetExporter.data(from: groups, format: .macOSTextReplacement, options: options)
                .write(to: url, options: .atomic)
        case .espansoDirectory:
            try writeEspansoDirectory(groups: groups, to: url, options: options)
        }
        return groups.reduce(0) { $0 + $1.snippets.count }
    }

    /// Returns a concise, localized notice when exporting `groups` in `choice` omits DevType-only
    /// fields or image attachments, or `nil` when the export is lossless for the given library.
    /// Everything the completion alert must tell the user about what the file does and does not
    /// carry: the format's losses, and that a full-library package export also embeds the
    /// encrypted `secrets.syncvault`, which a user sharing the export would not expect.
    static func exportNotice(
        for choice: Choice,
        groups: [SnippetGroup],
        includesEncryptedSyncVault: Bool,
        loc: LocalizationManager = .shared
    ) -> String? {
        let notices = [
            lossyFormatNotice(for: choice, groups: groups, loc: loc),
            includesEncryptedSyncVault ? loc.s("export.notice.encryptedSyncVault") : nil
        ].compactMap { $0 }
        return notices.isEmpty ? nil : notices.joined(separator: "\n\n")
    }

    static func lossyFormatNotice(
        for choice: Choice,
        groups: [SnippetGroup],
        loc: LocalizationManager = .shared
    ) -> String? {
        let snippets = groups.flatMap(\.snippets)
        let hasImages = snippets.contains(where: \.isImageSnippet)
        let hasRichText = snippets.contains(where: \.isRTFDFormatted)
        let hasDevTypeOnlyFields = groups.contains(where: {
            $0.expansionPolicy != nil || $0.caseMode != nil || !$0.includeInQuickSearch
                || !$0.triggerPrefix.isEmpty || !$0.triggerSuffix.isEmpty
                || $0.scopeInheritanceMode != .inheritAndRestrict
        }) || snippets.contains(where: {
            !$0.aiTransform.isEmpty || $0.delimiterModeOverride != nil
                || $0.caseModeOverride != nil || $0.ignoreGroupAffixes
        })
        // CSV/TSV have one trigger column: aliases (which Espanso's `triggers:` list carries) are lost.
        let hasCSVOnlyOmissions = snippets.contains(where: {
            $0.propagateCase || $0.isMarkdownFormatted || !$0.triggerAliases.isEmpty
        })
        let hasCompetitorFlatOmissions = snippets.contains(where: {
            $0.propagateCase || $0.isMarkdownFormatted
        })
        let hasMacOSTextReplacementOmissions = snippets.contains(where: {
            $0.propagateCase || $0.isMarkdownFormatted || $0.isRTFDFormatted
        })

        let baseNotice: String?
        switch choice {
        case .devTypePackage, .devTypePackageZip, .devTypeArchive:
            return nil
        case .json:
            if hasImages && hasRichText {
                return loc.s("export.notice.jsonAttachments")
            }
            if hasRichText {
                return loc.s("export.notice.jsonRichText")
            }
            return hasImages ? loc.s("export.notice.jsonImages") : nil
        case .espansoYAML:
            baseNotice = (hasImages || hasRichText || hasDevTypeOnlyFields) ? loc.s("export.notice.espansoYAML") : nil
        case .espansoDirectory:
            baseNotice = (hasRichText || hasDevTypeOnlyFields) ? loc.s("export.notice.espansoDirectory") : nil
        case .textExpander:
            baseNotice = (hasImages || hasRichText || hasDevTypeOnlyFields || snippets.contains(where: \.isMarkdownFormatted))
                ? loc.s("export.notice.textExpander")
                : nil
        case .raycastJSON:
            baseNotice = (hasImages || hasRichText || hasDevTypeOnlyFields || hasCompetitorFlatOmissions)
                ? loc.s("export.notice.raycastJSON")
                : nil
        case .alfred:
            baseNotice = (hasImages || hasRichText || hasDevTypeOnlyFields || hasCompetitorFlatOmissions)
                ? loc.s("export.notice.alfred")
                : nil
        case .csv:
            baseNotice = (hasImages || hasRichText || hasDevTypeOnlyFields || hasCSVOnlyOmissions)
                ? loc.s("export.notice.csv")
                : nil
        case .tsv:
            baseNotice = (hasImages || hasRichText || hasDevTypeOnlyFields || hasCSVOnlyOmissions)
                ? loc.s("export.notice.tsv")
                : nil
        case .macOSTextReplacement:
            baseNotice = (hasImages || hasDevTypeOnlyFields || hasMacOSTextReplacementOmissions)
                ? loc.s("export.notice.macOSTextReplacement")
                : nil
        }

        let macroNotice: String?
        if let exportFormat = choice.exporterFormat {
            let diagnostics = SnippetExporter.inspectDiagnostics(from: groups, format: exportFormat)
            if diagnostics.hasMacroLosses {
                let macroList = diagnostics.uniqueUntranslatableMacros.joined(separator: ", ")
                macroNotice = loc.s("export.notice.untranslatableMacros", macroList)
            } else {
                macroNotice = nil
            }
        } else {
            macroNotice = nil
        }

        let parts = [baseNotice, macroNotice].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    enum ExportError: Error, Equatable {
        /// The chosen destination is the live library file (or a path that resolves to it, or a
        /// folder that holds it). An export is a copy for sharing; writing it there would replace
        /// the library with a different format.
        case destinationIsActiveLibrary
    }

    /// True when writing to `destination` would replace `library` or a folder containing it.
    /// Both sides are standardized and symlink-resolved, so a link pointing at the library
    /// counts. A destination that does not exist yet resolves through its parent directory.
    static func destination(_ destination: URL, overwrites library: URL) -> Bool {
        func resolved(_ url: URL) -> URL {
            let full = url.standardizedFileURL.resolvingSymlinksInPath()
            if FileManager.default.fileExists(atPath: full.path) { return full }
            return full.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(full.lastPathComponent)
        }
        let target = resolved(destination).pathComponents
        let live = resolved(library).pathComponents
        return live.starts(with: target)
    }

    private static func report(
        _ outcome: Result<(count: Int, notice: String?), Error>,
        choice: Choice,
        window: NSWindow?,
        loc: LocalizationManager
    ) {
        switch outcome {
        case .success(let receipt):
            DevTypeLog.app.info(
                "[Export] wrote \(receipt.count, privacy: .public) snippets format=\(choice.fileExtension, privacy: .public)"
            )
            var message = loc.s("export.done.body", receipt.count, choice.displayName)
            if let notice = receipt.notice, !notice.isEmpty {
                message += "\n\n" + notice
            }
            DevTypeAlert.info(
                title: loc.s("export.done.title"),
                message: message,
                window: window
            )
        case .failure(let error):
            DevTypeLog.app.error(
                "[Export] failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            DevTypeAlert.warn(
                title: loc.s("export.failed.title"),
                message: failureMessage(for: error, choice: choice, loc: loc),
                window: window
            )
        }
    }

    /// Finite, localized error projection. Neither arbitrary serializer details nor filesystem
    /// paths from `NSError.userInfo` are allowed into the alert.
    static func failureMessage(
        for error: Error,
        choice: Choice,
        loc: LocalizationManager
    ) -> String {
        if let exportError = error as? SnippetExporter.ExportError {
            switch exportError {
            case .imageUnavailable:
                return loc.s("export.failed.imageUnavailable", choice.displayName)
            case .richTextUnavailable:
                return loc.s("export.failed.richTextUnavailable", choice.displayName)
            case .yamlSerializationFailed, .encodingFailed:
                return loc.s("export.failed.encoding", choice.displayName)
            }
        }

        let cocoaError = error as NSError
        if cocoaError.domain == NSCocoaErrorDomain {
            switch CocoaError.Code(rawValue: cocoaError.code) {
            case .fileWriteOutOfSpace:
                return loc.s("export.failed.space", choice.displayName)
            case .fileWriteNoPermission, .fileWriteVolumeReadOnly, .fileNoSuchFile:
                return loc.s("export.failed.access", choice.displayName)
            default:
                break
            }
        }
        return loc.s("export.failed.generic", choice.displayName)
    }
}

/// Per-panel target/action bridge. Keeping the callback local avoids mutable global presentation
/// state even though the exporter admits only one user flow at a time.
final class LibraryExportFormatSession: NSObject {
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    @objc func changed(_ sender: NSPopUpButton) {
        onChange()
    }
}
