import Foundation

/// Imports DevType JSON libraries (`SnippetDocument` v1–v3 and legacy bare `[SnippetModel]`
/// arrays) while enforcing schema bounds, secret stripping, external image clearing, and
/// `SnippetImporter.ResourceBudget`.
public enum DevTypeJSONImporter {

    public struct ImportResult: Equatable {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var sourcePath: String
        public var skippedSecrets: Int
        public var clearedImagePaths: Int
        public var skippedEmptyTrigger: Int
        public var skippedOversized: Int
        public var diagnostics: [SnippetImporter.ImportDiagnostic]
    }

    public static func importFile(
        _ url: URL,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        try importFile(url, budget: SnippetImporter.ResourceBudget(limits: limits))
    }

    static func importFile(
        _ url: URL,
        budget: SnippetImporter.ResourceBudget
    ) throws -> ImportResult {
        try budget.registerFile(url)
        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
        }
        try budget.consumeBytes(data.count, from: url)

        // Reject newer schema versions before full decode so forward-incompatible files
        // always fail closed with a typed schema error.
        if let version = sniffSchemaVersion(in: data),
           version > SnippetDocument.currentSchemaVersion {
            throw SnippetImporter.ImportError.unsupportedSchemaVersion(version)
        }

        let document: SnippetDocument
        do {
            document = try SnippetStore.decodeDocument(from: data)
        } catch {
            throw SnippetImporter.ImportError.malformedSource(url.path)
        }

        if document.schemaVersion > SnippetDocument.currentSchemaVersion {
            throw SnippetImporter.ImportError.unsupportedSchemaVersion(document.schemaVersion)
        }

        var skippedSecrets = document.secrets.count
        var clearedImagePaths = 0
        var skippedEmptyTrigger = 0
        var skippedOversized = 0
        var importedGroups: [SnippetGroup] = []
        var diagnostics: [SnippetImporter.ImportDiagnostic] = document.secrets.map { secret in
            SnippetImporter.ImportDiagnostic(
                trigger: "",
                title: secret.displayTitle,
                groupName: "Secrets",
                severity: .skipped,
                reason: .secretSnippetSkipped
            )
        }
        var totalSnippets = 0

        for group in document.groups {
            var sanitizedSnippets: [SnippetModel] = []
            for snippet in group.snippets {
                if snippet.isSecret {
                    skippedSecrets += 1
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: snippet.displayTitle,
                        groupName: group.name,
                        severity: .skipped,
                        reason: .secretSnippetSkipped
                    ))
                    continue
                }
                if snippet.triggerKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    skippedEmptyTrigger += 1
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: snippet.displayTitle,
                        groupName: group.name,
                        severity: .skipped,
                        reason: .missingTrigger
                    ))
                    continue
                }
                if SnippetImporter.SnippetImportLimits.isOversized(
                    trigger: snippet.triggerKeyword,
                    replacement: snippet.replacementText
                ) {
                    skippedOversized += 1
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: snippet.triggerKeyword,
                        title: snippet.displayTitle,
                        groupName: group.name,
                        severity: .skipped,
                        reason: .oversizedItem
                    ))
                    continue
                }

                var sanitized = snippet
                if !sanitized.imagePath.isEmpty {
                    clearedImagePaths += 1
                    sanitized.imagePath = ""
                    let isImageOnly = sanitized.replacementText.isEmpty
                    diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: sanitized.triggerKeyword,
                        title: sanitized.displayTitle,
                        groupName: group.name,
                        severity: isImageOnly ? .skipped : .downgraded,
                        reason: .externalImageCleared
                    ))
                    // An image-only snippet has no text payload once its external image path is cleared.
                    if isImageOnly {
                        continue
                    }
                }
                // A loose JSON file carries no `RichText/` folder: keep the plain-text fallback
                // instead of a path into a store this library does not have.
                if sanitized.contentFormat == .rtfd || !sanitized.rtfdPath.isEmpty {
                    let wasRichText = sanitized.contentFormat == .rtfd
                    sanitized.rtfdPath = ""
                    if wasRichText {
                        sanitized.contentFormat = nil
                        diagnostics.append(SnippetImporter.ImportDiagnostic(
                            trigger: sanitized.triggerKeyword,
                            title: sanitized.displayTitle,
                            groupName: group.name,
                            severity: .downgraded,
                            reason: .richTextDowngraded
                        ))
                    }
                }

                try budget.consumeSnippets(1)
                sanitizedSnippets.append(sanitized)
                totalSnippets += 1
            }

            if !sanitizedSnippets.isEmpty {
                var groupCopy = group
                groupCopy.snippets = sanitizedSnippets
                importedGroups.append(groupCopy)
            }
        }

        return ImportResult(
            groups: importedGroups,
            snippetCount: totalSnippets,
            sourcePath: url.path,
            skippedSecrets: skippedSecrets,
            clearedImagePaths: clearedImagePaths,
            skippedEmptyTrigger: skippedEmptyTrigger,
            skippedOversized: skippedOversized,
            diagnostics: diagnostics
        )
    }

    private static func sniffSchemaVersion(in data: Data) -> Int? {
        guard SnippetStore.firstNonWhitespaceByte(in: data) == UInt8(ascii: "{") else {
            return nil
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["schemaVersion"] as? Int else {
            return nil
        }
        return version
    }

    // MARK: - DevType Package (.devtype & .devtype.zip)

    public struct PackageImportResult: Equatable {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var imageCount: Int
        public var sourcePath: String
        public var mutedApps: [String]?
        public var mutedAppsFilterMode: AppMuteFilterMode?
        public var preferences: SyncedPreferencesSnapshot?
        public var injectionPolicies: AppInjectionPolicySnapshot?
        /// True when the package carried `injection-policies.json` but it could not be decoded
        /// (malformed, newer schema, or oversized); reported as an import note, never as absent.
        public var injectionPoliciesUnreadable: Bool
        public var appRules: AppRuleSnapshot?
        /// True when the package carried `app-rules.json` but it could not be decoded
        /// (malformed, newer schema, or oversized); reported as an import note, never as absent.
        public var appRulesUnreadable: Bool
        public var encryptedSyncVault: Data?
        public var skippedSecrets: Int
        public var clearedImagePaths: Int
        public var skippedImage: Int
        public var skippedEmptyTrigger: Int
        public var skippedOversized: Int
        public var diagnostics: [SnippetImporter.ImportDiagnostic]
        var stagedAttachments: [SnippetImporter.StagedAttachment]
        /// Prepared `RichText/*.rtfd` packages waiting for materialization (staged imports only).
        var stagedRichTextDocuments: [SnippetImporter.StagedRichTextDocument] = []
    }

    /// Imports a `.devtype` package directory while enforcing `O_NOFOLLOW`, `ResourceBudget`,
    /// and `ImageAttachmentStore.maxImportedImageBytes` on every member file, preserving
    /// image-only snippets.
    public static func importPackage(
        _ packageURL: URL,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> PackageImportResult {
        try importPackage(
            packageURL,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: SnippetImporter.ResourceBudget(limits: limits),
            stageAttachments: false
        )
    }

    static func importPackage(
        _ packageURL: URL,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore = .shared,
        budget: SnippetImporter.ResourceBudget,
        stageAttachments: Bool
    ) throws -> PackageImportResult {
        let document: SnippetDocument
        if LibraryDirectoryFormat.hasPerGroupMarkers(at: packageURL) {
            document = try readPerGroupPackageDocument(in: packageURL, budget: budget)
        } else {
            let snippetsURL = LibraryPackage.snippetsFileURL(in: packageURL)
            try budget.registerFile(snippetsURL)
            let snippetsData = try readBoundedPackageMember(
                at: snippetsURL,
                maxBytes: SnippetImporter.SnippetImportLimits.maxSourceFileBytes,
                sourcePath: packageURL.path
            )
            try budget.consumeBytes(snippetsData.count, from: snippetsURL)
            document = try decodeMonolithicPackageDocument(from: snippetsData, sourcePath: packageURL.path)
        }

        let mutedApps: [String]?
        let mutedAppsFilterMode: AppMuteFilterMode?
        let mutedURL = LibraryPackage.mutedAppsFileURL(in: packageURL)
        if FileManager.default.fileExists(atPath: mutedURL.path) {
            try budget.registerFile(mutedURL)
            let data = try readBoundedPackageMember(
                at: mutedURL,
                maxBytes: LibraryPackage.maxSidecarBytes,
                sourcePath: packageURL.path
            )
            try budget.consumeBytes(data.count, from: mutedURL)
            if let snapshot = try? AppMuteStore.decodeSnapshot(from: data) {
                mutedApps = snapshot.bundleIDs
                mutedAppsFilterMode = snapshot.mode
            } else {
                mutedApps = nil
                mutedAppsFilterMode = nil
            }
        } else {
            mutedApps = nil
            mutedAppsFilterMode = nil
        }

        let preferences: SyncedPreferencesSnapshot?
        let prefsURL = LibraryPackage.preferencesFileURL(in: packageURL)
        if FileManager.default.fileExists(atPath: prefsURL.path) {
            try budget.registerFile(prefsURL)
            let data = try readBoundedPackageMember(
                at: prefsURL,
                maxBytes: LibraryPackage.maxSidecarBytes,
                sourcePath: packageURL.path
            )
            try budget.consumeBytes(data.count, from: prefsURL)
            preferences = (try? SyncedPreferencesStore.decodeSnapshot(from: data))
                ?? (try? JSONDecoder().decode(SyncedPreferencesSnapshot.self, from: data))
        } else {
            preferences = nil
        }

        let injectionPolicies: AppInjectionPolicySnapshot?
        let injectionPoliciesUnreadable: Bool
        let policiesURL = LibraryPackage.injectionPoliciesFileURL(in: packageURL)
        if FileManager.default.fileExists(atPath: policiesURL.path) {
            try budget.registerFile(policiesURL)
            let data = try readBoundedPackageMember(
                at: policiesURL,
                maxBytes: LibraryPackage.maxSidecarBytes,
                sourcePath: packageURL.path
            )
            try budget.consumeBytes(data.count, from: policiesURL)
            (injectionPolicies, injectionPoliciesUnreadable) = decodeInjectionPolicies(data)
        } else {
            injectionPolicies = nil
            injectionPoliciesUnreadable = false
        }

        let appRules: AppRuleSnapshot?
        let appRulesUnreadable: Bool
        let appRulesURL = LibraryPackage.appRulesFileURL(in: packageURL)
        if FileManager.default.fileExists(atPath: appRulesURL.path) {
            try budget.registerFile(appRulesURL)
            let data = try readBoundedPackageMember(
                at: appRulesURL,
                maxBytes: LibraryPackage.maxSidecarBytes,
                sourcePath: packageURL.path
            )
            try budget.consumeBytes(data.count, from: appRulesURL)
            (appRules, appRulesUnreadable) = decodeAppRules(data)
        } else {
            appRules = nil
            appRulesUnreadable = false
        }

        let encryptedSyncVault: Data?
        let vaultURL = LibraryPackage.secretSyncVaultURL(in: packageURL)
        if FileManager.default.fileExists(atPath: vaultURL.path) {
            try budget.registerFile(vaultURL)
            let data = try readBoundedPackageMember(
                at: vaultURL,
                maxBytes: SecretSyncVault.maximumVaultBytes,
                sourcePath: packageURL.path
            )
            try budget.consumeBytes(data.count, from: vaultURL)
            encryptedSyncVault = data
        } else {
            encryptedSyncVault = nil
        }

        let imagesDir = LibraryPackage.imagesDirectoryURL(in: packageURL)
        let richTextDir = LibraryPackage.richTextDirectoryURL(in: packageURL)
        return try importPackageDocument(
            document: document,
            sourcePath: packageURL.path,
            mutedApps: mutedApps,
            mutedAppsFilterMode: mutedAppsFilterMode,
            preferences: preferences,
            injectionPolicies: injectionPolicies,
            injectionPoliciesUnreadable: injectionPoliciesUnreadable,
            appRules: appRules,
            appRulesUnreadable: appRulesUnreadable,
            encryptedSyncVault: encryptedSyncVault,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: budget,
            stageAttachments: stageAttachments,
            loadRichTextEntries: { name in
                let rtfdURL = richTextDir.appendingPathComponent(name, isDirectory: true)
                guard FileManager.default.fileExists(atPath: rtfdURL.path) else { return nil }
                try budget.registerFile(rtfdURL)
                let entries = try RichTextDocumentStore.readValidatedEntries(fromPackageAt: rtfdURL)
                try budget.consumeBytes(entries.values.reduce(0) { $0 + $1.count }, from: rtfdURL)
                return entries
            },
            loadImageData: { fileName in
                let imageURL = imagesDir.appendingPathComponent(fileName)
                guard FileManager.default.fileExists(atPath: imageURL.path) else { return nil }
                try budget.registerFile(imageURL)
                let imageData = try LibraryPackage.readBoundedMember(
                    at: imageURL,
                    maxBytes: ImageAttachmentStore.maxImportedImageBytes
                )
                try budget.consumeBytes(imageData.count, from: imageURL)
                return imageData
            }
        )
    }

    /// Imports a `.devtype.zip` archive via `InMemoryZipReader` while enforcing `ResourceBudget`
    /// and `ImageAttachmentStore.maxImportedImageBytes` on every member, preserving image-only
    /// snippets.
    public static func importPackageZip(
        _ zipURL: URL,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> PackageImportResult {
        try importPackageZip(
            zipURL,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: SnippetImporter.ResourceBudget(limits: limits),
            stageAttachments: false
        )
    }

    static func importPackageZip(
        _ zipURL: URL,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore = .shared,
        budget: SnippetImporter.ResourceBudget,
        stageAttachments: Bool
    ) throws -> PackageImportResult {
        try budget.registerFile(zipURL)
        let archiveData = try readBoundedPackageMember(
            at: zipURL,
            maxBytes: SnippetImporter.SnippetImportLimits.maxSourceFileBytes,
            sourcePath: zipURL.path
        )
        try budget.consumeBytes(archiveData.count, from: zipURL)

        let entries = try InMemoryZipReader.readEntries(
            from: archiveData,
            sourcePath: zipURL.path,
            budget: budget
        )

        var entriesByMemberPath: [String: Data] = [:]
        for entry in entries where !isIgnoredArchiveEntry(entry.name) {
            if let normalized = normalizedPackageMemberPath(entry.name) {
                entriesByMemberPath[normalized] = entry.data
            }
        }

        let document: SnippetDocument
        if let snippetsData = entriesByMemberPath[LibraryPackage.snippetsFileName] {
            document = try decodeMonolithicPackageDocument(from: snippetsData, sourcePath: zipURL.path)
        } else if let manifestData = entriesByMemberPath[LibraryDirectoryFormat.manifestFileName] {
            document = try decodePerGroupPackageDocument(
                manifestData: manifestData,
                entriesByMemberPath: entriesByMemberPath,
                sourcePath: zipURL.path
            )
        } else {
            throw SnippetImporter.ImportError.malformedSource(zipURL.path)
        }

        let mutedApps: [String]?
        let mutedAppsFilterMode: AppMuteFilterMode?
        if let mutedData = entriesByMemberPath[LibraryPackage.mutedAppsFileName],
           mutedData.count <= LibraryPackage.maxSidecarBytes {
            if let snapshot = try? AppMuteStore.decodeSnapshot(from: mutedData) {
                mutedApps = snapshot.bundleIDs
                mutedAppsFilterMode = snapshot.mode
            } else {
                mutedApps = nil
                mutedAppsFilterMode = nil
            }
        } else {
            mutedApps = nil
            mutedAppsFilterMode = nil
        }

        let preferences: SyncedPreferencesSnapshot?
        if let prefsData = entriesByMemberPath[LibraryPackage.preferencesFileName],
           prefsData.count <= LibraryPackage.maxSidecarBytes {
            preferences = (try? SyncedPreferencesStore.decodeSnapshot(from: prefsData))
                ?? (try? JSONDecoder().decode(SyncedPreferencesSnapshot.self, from: prefsData))
        } else {
            preferences = nil
        }

        let injectionPolicies: AppInjectionPolicySnapshot?
        let injectionPoliciesUnreadable: Bool
        if let policiesData = entriesByMemberPath[LibraryPackage.injectionPoliciesFileName] {
            if policiesData.count <= LibraryPackage.maxSidecarBytes {
                (injectionPolicies, injectionPoliciesUnreadable) = decodeInjectionPolicies(policiesData)
            } else {
                injectionPolicies = nil
                injectionPoliciesUnreadable = true
            }
        } else {
            injectionPolicies = nil
            injectionPoliciesUnreadable = false
        }

        let appRules: AppRuleSnapshot?
        let appRulesUnreadable: Bool
        if let appRulesData = entriesByMemberPath[LibraryPackage.appRulesFileName] {
            if appRulesData.count <= LibraryPackage.maxSidecarBytes {
                (appRules, appRulesUnreadable) = decodeAppRules(appRulesData)
            } else {
                appRules = nil
                appRulesUnreadable = true
            }
        } else {
            appRules = nil
            appRulesUnreadable = false
        }

        let encryptedSyncVault: Data?
        if let vaultData = entriesByMemberPath[LibraryPackage.secretSyncVaultFileName],
           vaultData.count <= SecretSyncVault.maximumVaultBytes {
            encryptedSyncVault = vaultData
        } else {
            encryptedSyncVault = nil
        }

        return try importPackageDocument(
            document: document,
            sourcePath: zipURL.path,
            mutedApps: mutedApps,
            mutedAppsFilterMode: mutedAppsFilterMode,
            preferences: preferences,
            injectionPolicies: injectionPolicies,
            injectionPoliciesUnreadable: injectionPoliciesUnreadable,
            appRules: appRules,
            appRulesUnreadable: appRulesUnreadable,
            encryptedSyncVault: encryptedSyncVault,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: budget,
            stageAttachments: stageAttachments,
            loadRichTextEntries: { name in
                let prefix = "\(LibraryPackage.richTextDirectoryName)/\(name)/"
                var members: [String: Data] = [:]
                for (path, data) in entriesByMemberPath where path.hasPrefix(prefix) {
                    let member = String(path.dropFirst(prefix.count))
                    guard !member.isEmpty else { continue }
                    guard !member.contains("/") else {
                        throw RichTextDocumentStore.StoreError.unsafeWrapper(member)
                    }
                    members[member] = data
                }
                return members.isEmpty ? nil : members
            },
            loadImageData: { fileName in
                let canonicalKey = "\(LibraryPackage.imagesDirectoryName)/\(fileName)"
                let lowerKey = "images/\(fileName)"
                guard let data = entriesByMemberPath[canonicalKey] ?? entriesByMemberPath[lowerKey] else {
                    return nil
                }
                guard data.count <= ImageAttachmentStore.maxImportedImageBytes else {
                    throw ImageAttachmentStore.StoreError.oversizedImage(fileName)
                }
                return data
            }
        )
    }

    private static func decodeMonolithicPackageDocument(
        from snippetsData: Data,
        sourcePath: String
    ) throws -> SnippetDocument {
        if let version = sniffSchemaVersion(in: snippetsData),
           version > SnippetDocument.currentSchemaVersion {
            throw SnippetImporter.ImportError.unsupportedSchemaVersion(version)
        }

        let document: SnippetDocument
        do {
            document = try SnippetStore.decodeDocument(from: snippetsData)
        } catch {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }

        if document.schemaVersion > SnippetDocument.currentSchemaVersion {
            throw SnippetImporter.ImportError.unsupportedSchemaVersion(document.schemaVersion)
        }
        return document
    }

    /// Reads a per-group package through `LibraryDirectoryFormat.readDirectory` (the one owner of
    /// the layout), with every member read bounded and charged to the import budget. Only group
    /// files the manifest lists are read; a stray file left in `groups/` is not library content.
    private static func readPerGroupPackageDocument(
        in packageURL: URL,
        budget: SnippetImporter.ResourceBudget
    ) throws -> SnippetDocument {
        let manifestURL = LibraryDirectoryFormat.manifestURL(in: packageURL)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw SnippetImporter.ImportError.malformedSource(packageURL.path)
        }
        let groupsDir = LibraryDirectoryFormat.groupsDirectoryURL(in: packageURL)
        if FileManager.default.fileExists(atPath: groupsDir.path) {
            let values = try? groupsDir.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if values?.isSymbolicLink == true || values?.isDirectory != true {
                throw SnippetImporter.ImportError.unsafeArchiveEntry
            }
        }
        // The manifest's schema gate runs before any group file is decoded.
        let manifestData = try readBoundedPackageMember(
            at: manifestURL,
            maxBytes: SnippetImporter.SnippetImportLimits.maxSourceFileBytes,
            sourcePath: packageURL.path
        )
        _ = try decodePerGroupManifest(from: manifestData, sourcePath: packageURL.path)

        let canonicalGroupsDir = groupsDir.standardizedFileURL
        var readerError: Error?
        let read = LibraryDirectoryFormat.readDirectory(
            at: packageURL,
            maximumBytes: SnippetImporter.SnippetImportLimits.maxSourceFileBytes,
            includeUnlistedGroupFiles: false
        ) { url in
            do {
                let isManifestOrSecrets = url == manifestURL
                    || url == LibraryDirectoryFormat.secretsURL(in: packageURL)
                if !isManifestOrSecrets {
                    guard url.deletingLastPathComponent().standardizedFileURL == canonicalGroupsDir,
                          isSafePerGroupFileName(url.lastPathComponent) else {
                        throw SnippetImporter.ImportError.unsafeArchiveEntry
                    }
                }
                try budget.registerFile(url)
                let data = try readBoundedPackageMember(
                    at: url,
                    maxBytes: SnippetImporter.SnippetImportLimits.maxSourceFileBytes,
                    sourcePath: packageURL.path
                )
                try budget.consumeBytes(data.count, from: url)
                return data
            } catch {
                if readerError == nil { readerError = error }
                throw error
            }
        }
        if let readerError { throw readerError }
        guard let document = read.document else {
            throw SnippetImporter.ImportError.malformedSource(packageURL.path)
        }
        return document
    }

    private static func decodePerGroupPackageDocument(
        manifestData: Data,
        entriesByMemberPath: [String: Data],
        sourcePath: String
    ) throws -> SnippetDocument {
        let manifest = try decodePerGroupManifest(from: manifestData, sourcePath: sourcePath)
        let decoder = JSONDecoder()

        var decodedSecrets: [SecretModel] = []
        if let secretsData = entriesByMemberPath[LibraryDirectoryFormat.secretsFileName],
           !SnippetStore.isBlankLibraryPayload(secretsData) {
            do {
                decodedSecrets = try decoder.decode([SecretModel].self, from: secretsData)
            } catch {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }
        }

        // Only group files the manifest lists are library content; a stray archive member is not.
        let groupsPrefix = "\(LibraryDirectoryFormat.groupsDirectoryName)/"

        var seenFileNames = Set<String>()
        var filesToRead: [String] = []
        for entry in manifest.groups {
            guard isSafePerGroupFileName(entry.fileName) else {
                throw SnippetImporter.ImportError.unsafeArchiveEntry
            }
            if seenFileNames.insert(entry.fileName).inserted {
                filesToRead.append(entry.fileName)
            }
        }

        var decodedGroups: [SnippetGroup] = []
        decodedGroups.reserveCapacity(filesToRead.count)
        for fileName in filesToRead {
            guard let groupData = entriesByMemberPath["\(groupsPrefix)\(fileName)"] else {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }
            let group: SnippetGroup
            do {
                group = try decoder.decode(SnippetGroup.self, from: groupData)
            } catch {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }
            guard group.id != SnippetDocument.secretGroupID else {
                throw SnippetImporter.ImportError.malformedSource(sourcePath)
            }
            decodedGroups.append(group)
        }

        return SnippetDocument(
            schemaVersion: manifest.schemaVersion,
            groups: decodedGroups,
            secrets: decodedSecrets
        )
    }

    private static func decodePerGroupManifest(
        from manifestData: Data,
        sourcePath: String
    ) throws -> LibraryDirectoryManifest {
        if let version = sniffSchemaVersion(in: manifestData),
           version > SnippetDocument.currentSchemaVersion {
            throw SnippetImporter.ImportError.unsupportedSchemaVersion(version)
        }
        let manifest: LibraryDirectoryManifest
        do {
            manifest = try JSONDecoder().decode(LibraryDirectoryManifest.self, from: manifestData)
        } catch {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }
        if manifest.schemaVersion > SnippetDocument.currentSchemaVersion {
            throw SnippetImporter.ImportError.unsupportedSchemaVersion(manifest.schemaVersion)
        }
        if manifest.formatVersion > LibraryDirectoryManifest.currentFormatVersion {
            throw SnippetImporter.ImportError.unsupportedSchemaVersion(manifest.formatVersion)
        }
        return manifest
    }

    private static func isSafePerGroupFileName(_ fileName: String) -> Bool {
        guard !fileName.isEmpty,
              fileName.hasSuffix(".json"),
              fileName != ".",
              fileName != "..",
              !fileName.hasPrefix("."),
              !fileName.contains("/"),
              !fileName.contains("\\"),
              !fileName.contains("..") else {
            return false
        }
        return true
    }

    private static func importPackageDocument(
        document: SnippetDocument,
        sourcePath: String,
        mutedApps: [String]?,
        mutedAppsFilterMode: AppMuteFilterMode?,
        preferences: SyncedPreferencesSnapshot?,
        injectionPolicies: AppInjectionPolicySnapshot?,
        injectionPoliciesUnreadable: Bool,
        appRules: AppRuleSnapshot?,
        appRulesUnreadable: Bool,
        encryptedSyncVault: Data?,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore,
        budget: SnippetImporter.ResourceBudget,
        stageAttachments: Bool,
        loadRichTextEntries: (String) throws -> [String: Data]?,
        loadImageData: (String) throws -> Data?
    ) throws -> PackageImportResult {

        var skippedSecrets = document.secrets.count
        var clearedImagePaths = 0
        var skippedImage = 0
        var skippedEmptyTrigger = 0
        var skippedOversized = 0
        var imageCount = 0
        var totalSnippets = 0
        var importedGroups: [SnippetGroup] = []
        var diagnostics: [SnippetImporter.ImportDiagnostic] = []
        var stagedAttachments: [SnippetImporter.StagedAttachment] = []
        var stagedByKey: [String: SnippetImporter.StagedAttachment] = [:]
        var savedNameByKey: [String: String] = [:]
        var stagedRichTextDocuments: [SnippetImporter.StagedRichTextDocument] = []
        var richTextPathByName: [String: String] = [:]

        for group in document.groups {
            var sanitizedSnippets: [SnippetModel] = []
            for snippet in group.snippets {
                if snippet.isSecret {
                    skippedSecrets += 1
                    continue
                }
                if snippet.triggerKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    skippedEmptyTrigger += 1
                    continue
                }
                if SnippetImporter.SnippetImportLimits.isOversized(
                    trigger: snippet.triggerKeyword,
                    replacement: snippet.replacementText
                ) {
                    skippedOversized += 1
                    continue
                }

                var sanitized = snippet
                if !sanitized.imagePath.isEmpty {
                    if let safeFileName = safePackageImageFileName(sanitized.imagePath) {
                        do {
                            if let imageData = try loadImageData(safeFileName) {
                                if stageAttachments {
                                    if let existing = stagedByKey[safeFileName] {
                                        sanitized.imagePath = existing.token
                                        imageCount += 1
                                    } else {
                                        let ext = (safeFileName as NSString).pathExtension.lowercased()
                                        let prepared = try imageStore.prepareImage(
                                            data: imageData,
                                            preferredExtension: ext,
                                            sourceDescription: safeFileName
                                        )
                                        let staged = SnippetImporter.StagedAttachment(
                                            token: "devtype-package-stage:\(UUID().uuidString)",
                                            image: prepared
                                        )
                                        stagedByKey[safeFileName] = staged
                                        stagedAttachments.append(staged)
                                        sanitized.imagePath = staged.token
                                        imageCount += 1
                                    }
                                } else {
                                    if let existingName = savedNameByKey[safeFileName] {
                                        sanitized.imagePath = existingName
                                        imageCount += 1
                                    } else {
                                        let ext = (safeFileName as NSString).pathExtension.lowercased()
                                        let prepared = try imageStore.prepareImage(
                                            data: imageData,
                                            preferredExtension: ext,
                                            sourceDescription: safeFileName
                                        )
                                        let storedName = try imageStore.save(prepared: prepared)
                                        savedNameByKey[safeFileName] = storedName
                                        sanitized.imagePath = storedName
                                        imageCount += 1
                                    }
                                }
                            } else {
                                clearedImagePaths += 1
                                sanitized.imagePath = ""
                                diagnostics.append(SnippetImporter.ImportDiagnostic(
                                    trigger: sanitized.triggerKeyword,
                                    title: sanitized.displayTitle,
                                    groupName: group.name,
                                    severity: .skipped,
                                    reason: .imageMissingOrUnsupported
                                ))
                                if sanitized.replacementText.isEmpty {
                                    skippedImage += 1
                                    continue
                                }
                            }
                        } catch let importError as SnippetImporter.ImportError {
                            throw importError
                        } catch {
                            skippedImage += 1
                            sanitized.imagePath = ""
                            diagnostics.append(SnippetImporter.ImportDiagnostic(
                                trigger: sanitized.triggerKeyword,
                                title: sanitized.displayTitle,
                                groupName: group.name,
                                severity: .skipped,
                                reason: .imageMissingOrUnsupported
                            ))
                            if sanitized.replacementText.isEmpty {
                                continue
                            }
                        }
                    } else {
                        clearedImagePaths += 1
                        sanitized.imagePath = ""
                        diagnostics.append(SnippetImporter.ImportDiagnostic(
                            trigger: sanitized.triggerKeyword,
                            title: sanitized.displayTitle,
                            groupName: group.name,
                            severity: .skipped,
                            reason: .imageMissingOrUnsupported
                        ))
                        if sanitized.replacementText.isEmpty {
                            skippedImage += 1
                            continue
                        }
                    }
                }

                if sanitized.contentFormat == .rtfd || !sanitized.rtfdPath.isEmpty {
                    let name = sanitized.rtfdPath
                    if let existing = richTextPathByName[name] {
                        sanitized.rtfdPath = existing
                    } else {
                        var resolved: String?
                        if sanitized.contentFormat == .rtfd, RichTextDocumentStore.isSafePackageName(name) {
                            do {
                                if let entries = try loadRichTextEntries(name) {
                                    let prepared = try RichTextDocumentStore.prepareDocument(fromPackageEntries: entries)
                                    if stageAttachments {
                                        let token = "__staged_rtfd__\(UUID().uuidString)"
                                        stagedRichTextDocuments.append(
                                            SnippetImporter.StagedRichTextDocument(token: token, document: prepared)
                                        )
                                        resolved = token
                                    } else {
                                        resolved = try richTextStore.save(prepared: prepared)
                                    }
                                }
                            } catch let importError as SnippetImporter.ImportError {
                                throw importError
                            } catch {
                                resolved = nil
                            }
                        }
                        if let resolved {
                            richTextPathByName[name] = resolved
                            sanitized.rtfdPath = resolved
                        } else {
                            // The package is missing or invalid: keep the snippet as its plain-text
                            // fallback rather than pointing at a document this library does not have.
                            sanitized.rtfdPath = ""
                            if sanitized.contentFormat == .rtfd { sanitized.contentFormat = nil }
                            diagnostics.append(SnippetImporter.ImportDiagnostic(
                                trigger: sanitized.triggerKeyword,
                                title: sanitized.displayTitle,
                                groupName: group.name,
                                severity: .downgraded,
                                reason: .richTextDowngraded
                            ))
                        }
                    }
                }

                try budget.consumeSnippets(1)
                sanitizedSnippets.append(sanitized)
                totalSnippets += 1
            }

            if !sanitizedSnippets.isEmpty {
                var groupCopy = group
                groupCopy.snippets = sanitizedSnippets
                importedGroups.append(groupCopy)
            }
        }

        return PackageImportResult(
            groups: importedGroups,
            snippetCount: totalSnippets,
            imageCount: imageCount,
            sourcePath: sourcePath,
            mutedApps: mutedApps,
            mutedAppsFilterMode: mutedAppsFilterMode,
            preferences: preferences,
            injectionPolicies: injectionPolicies,
            injectionPoliciesUnreadable: injectionPoliciesUnreadable,
            appRules: appRules,
            appRulesUnreadable: appRulesUnreadable,
            encryptedSyncVault: encryptedSyncVault,
            skippedSecrets: skippedSecrets,
            clearedImagePaths: clearedImagePaths,
            skippedImage: skippedImage,
            skippedEmptyTrigger: skippedEmptyTrigger,
            skippedOversized: skippedOversized,
            diagnostics: diagnostics,
            stagedAttachments: stagedAttachments,
            stagedRichTextDocuments: stagedRichTextDocuments
        )
    }

    /// Decodes a package's `injection-policies.json`. A file that is present but cannot be
    /// decoded is reported as unreadable rather than treated as if the package had none.
    private static func decodeInjectionPolicies(
        _ data: Data
    ) -> (snapshot: AppInjectionPolicySnapshot?, unreadable: Bool) {
        do {
            return (try AppInjectionPolicyStore.decodeSnapshot(from: data), false)
        } catch {
            DevTypeLog.store.error(
                "[Import] injection-policies.json could not be decoded \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return (nil, true)
        }
    }

    /// Decodes a package's `app-rules.json`. A file that is present but cannot be
    /// decoded is reported as unreadable rather than treated as if the package had none.
    private static func decodeAppRules(
        _ data: Data
    ) -> (snapshot: AppRuleSnapshot?, unreadable: Bool) {
        do {
            return (try AppRuleStore.decodeSnapshot(from: data), false)
        } catch {
            DevTypeLog.store.error(
                "[Import] app-rules.json could not be decoded \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return (nil, true)
        }
    }

    private static func readBoundedPackageMember(
        at url: URL,
        maxBytes: Int,
        sourcePath: String
    ) throws -> Data {
        do {
            return try LibraryPackage.readBoundedMember(at: url, maxBytes: maxBytes)
        } catch LibraryPackage.MemberReadError.oversized {
            throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
        } catch LibraryPackage.MemberReadError.notRegularFile {
            throw SnippetImporter.ImportError.unsafeArchiveEntry
        } catch {
            throw SnippetImporter.ImportError.malformedSource(sourcePath)
        }
    }

    private static func isIgnoredArchiveEntry(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        if components.first == "__MACOSX" { return true }
        if let last = components.last, last.hasPrefix("._") { return true }
        return false
    }

    /// Strips an optional leading `<Name>.devtype/` wrapper from a ZIP entry path so archives
    /// zipped either from inside the package or by Finder's Compress command parse identically.
    private static func normalizedPackageMemberPath(_ rawPath: String) -> String? {
        let components = rawPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else { return nil }
        if components.count >= 2,
           components[0].lowercased().hasSuffix(".\(LibraryPackage.fileExtension)") {
            return components.dropFirst().joined(separator: "/")
        }
        return rawPath
    }

    /// Validates that `rawPath` refers to a single safe image filename (either `<name>` or
    /// `Images/<name>` / `images/<name>`) with no traversal or path separators.
    private static func safePackageImageFileName(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty,
              !rawPath.hasPrefix("/"),
              !rawPath.hasPrefix("\\"),
              !rawPath.contains(".."),
              !rawPath.contains("\\"),
              !rawPath.contains("\0") else {
            return nil
        }
        let parts = rawPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let candidate: String
        switch parts.count {
        case 1:
            candidate = parts[0]
        case 2 where parts[0] == LibraryPackage.imagesDirectoryName || parts[0] == "images":
            candidate = parts[1]
        default:
            return nil
        }
        guard !candidate.isEmpty,
              candidate != ".",
              candidate != "..",
              !candidate.hasPrefix("."),
              !(candidate as NSString).pathExtension.isEmpty else {
            return nil
        }
        return candidate
    }
}
