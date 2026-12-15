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

    internal static func importFile(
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
        public var preferences: SyncedPreferencesSnapshot?
        public var injectionPolicies: AppInjectionPolicySnapshot?
        /// True when the package carried `injection-policies.json` but it could not be decoded
        /// (malformed, newer schema, or oversized); reported as an import note, never as absent.
        public var injectionPoliciesUnreadable: Bool
        public var encryptedSyncVault: Data?
        public var skippedSecrets: Int
        public var clearedImagePaths: Int
        public var skippedImage: Int
        public var skippedEmptyTrigger: Int
        public var skippedOversized: Int
        public var diagnostics: [SnippetImporter.ImportDiagnostic]
        internal var stagedAttachments: [SnippetImporter.StagedAttachment]
    }

    /// Imports a `.devtype` package directory while enforcing `O_NOFOLLOW`, `ResourceBudget`,
    /// and `ImageAttachmentStore.maxImportedImageBytes` on every member file, preserving
    /// image-only snippets.
    public static func importPackage(
        _ packageURL: URL,
        imageStore: ImageAttachmentStore = .shared,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> PackageImportResult {
        try importPackage(
            packageURL,
            imageStore: imageStore,
            budget: SnippetImporter.ResourceBudget(limits: limits),
            stageAttachments: false
        )
    }

    internal static func importPackage(
        _ packageURL: URL,
        imageStore: ImageAttachmentStore,
        budget: SnippetImporter.ResourceBudget,
        stageAttachments: Bool
    ) throws -> PackageImportResult {
        let snippetsURL = LibraryPackage.snippetsFileURL(in: packageURL)
        try budget.registerFile(snippetsURL)
        let snippetsData = try readBoundedPackageMember(
            at: snippetsURL,
            maxBytes: SnippetImporter.SnippetImportLimits.maxSourceFileBytes,
            sourcePath: packageURL.path
        )
        try budget.consumeBytes(snippetsData.count, from: snippetsURL)

        let mutedApps: [String]?
        let mutedURL = LibraryPackage.mutedAppsFileURL(in: packageURL)
        if FileManager.default.fileExists(atPath: mutedURL.path) {
            try budget.registerFile(mutedURL)
            let data = try readBoundedPackageMember(
                at: mutedURL,
                maxBytes: LibraryPackage.maxSidecarBytes,
                sourcePath: packageURL.path
            )
            try budget.consumeBytes(data.count, from: mutedURL)
            mutedApps = try? JSONDecoder().decode([String].self, from: data)
        } else {
            mutedApps = nil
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
        return try importPackageDocument(
            snippetsData: snippetsData,
            sourcePath: packageURL.path,
            mutedApps: mutedApps,
            preferences: preferences,
            injectionPolicies: injectionPolicies,
            injectionPoliciesUnreadable: injectionPoliciesUnreadable,
            encryptedSyncVault: encryptedSyncVault,
            imageStore: imageStore,
            budget: budget,
            stageAttachments: stageAttachments
        ) { fileName in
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
    }

    /// Imports a `.devtype.zip` archive via `InMemoryZipReader` while enforcing `ResourceBudget`
    /// and `ImageAttachmentStore.maxImportedImageBytes` on every member, preserving image-only
    /// snippets.
    public static func importPackageZip(
        _ zipURL: URL,
        imageStore: ImageAttachmentStore = .shared,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> PackageImportResult {
        try importPackageZip(
            zipURL,
            imageStore: imageStore,
            budget: SnippetImporter.ResourceBudget(limits: limits),
            stageAttachments: false
        )
    }

    internal static func importPackageZip(
        _ zipURL: URL,
        imageStore: ImageAttachmentStore,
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

        guard let snippetsData = entriesByMemberPath[LibraryPackage.snippetsFileName] else {
            throw SnippetImporter.ImportError.malformedSource(zipURL.path)
        }

        let mutedApps: [String]?
        if let mutedData = entriesByMemberPath[LibraryPackage.mutedAppsFileName],
           mutedData.count <= LibraryPackage.maxSidecarBytes {
            mutedApps = try? JSONDecoder().decode([String].self, from: mutedData)
        } else {
            mutedApps = nil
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

        let encryptedSyncVault: Data?
        if let vaultData = entriesByMemberPath[LibraryPackage.secretSyncVaultFileName],
           vaultData.count <= SecretSyncVault.maximumVaultBytes {
            encryptedSyncVault = vaultData
        } else {
            encryptedSyncVault = nil
        }

        return try importPackageDocument(
            snippetsData: snippetsData,
            sourcePath: zipURL.path,
            mutedApps: mutedApps,
            preferences: preferences,
            injectionPolicies: injectionPolicies,
            injectionPoliciesUnreadable: injectionPoliciesUnreadable,
            encryptedSyncVault: encryptedSyncVault,
            imageStore: imageStore,
            budget: budget,
            stageAttachments: stageAttachments
        ) { fileName in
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
    }

    private static func importPackageDocument(
        snippetsData: Data,
        sourcePath: String,
        mutedApps: [String]?,
        preferences: SyncedPreferencesSnapshot?,
        injectionPolicies: AppInjectionPolicySnapshot?,
        injectionPoliciesUnreadable: Bool,
        encryptedSyncVault: Data?,
        imageStore: ImageAttachmentStore,
        budget: SnippetImporter.ResourceBudget,
        stageAttachments: Bool,
        loadImageData: (String) throws -> Data?
    ) throws -> PackageImportResult {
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
            preferences: preferences,
            injectionPolicies: injectionPolicies,
            injectionPoliciesUnreadable: injectionPoliciesUnreadable,
            encryptedSyncVault: encryptedSyncVault,
            skippedSecrets: skippedSecrets,
            clearedImagePaths: clearedImagePaths,
            skippedImage: skippedImage,
            skippedEmptyTrigger: skippedEmptyTrigger,
            skippedOversized: skippedOversized,
            diagnostics: diagnostics,
            stagedAttachments: stagedAttachments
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
