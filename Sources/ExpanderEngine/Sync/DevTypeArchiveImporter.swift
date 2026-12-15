import Foundation

/// Imports lossless DevType Archive (`.devtypelib`) ZIP bundles safely in memory.
///
/// The archive contains `library.json` (a `SnippetDocument` encoded by
/// `SnippetStore.exportLibraryData(groups:)`) and an optional `images/` folder holding
/// attachment bytes referenced by relative `images/<safe name>` keys. Every entry is read
/// through `InMemoryZipReader` under `SnippetImporter.ResourceBudget` (rejecting symlinks,
/// path traversal, and oversized archives) and images are validated and staged in memory so
/// preview cancellation or commit failure leaves zero orphaned files in `ImageAttachmentStore`.
public enum DevTypeArchiveImporter {

    public struct ImportResult: Equatable {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        public var imageCount: Int
        public var sourcePath: String
        public var skippedSecrets: Int
        public var clearedImagePaths: Int
        public var skippedImage: Int
        public var skippedEmptyTrigger: Int
        public var skippedOversized: Int
        public var diagnostics: [SnippetImporter.ImportDiagnostic]
        internal var stagedAttachments: [SnippetImporter.StagedAttachment]
    }

    public static func importArchive(
        _ url: URL,
        imageStore: ImageAttachmentStore = .shared,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        try importArchive(
            url,
            imageStore: imageStore,
            budget: SnippetImporter.ResourceBudget(limits: limits),
            stageAttachments: false
        )
    }

    internal static func importArchive(
        _ url: URL,
        imageStore: ImageAttachmentStore,
        budget: SnippetImporter.ResourceBudget,
        stageAttachments: Bool
    ) throws -> ImportResult {
        try budget.registerFile(url)
        guard let archiveData = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: url) else {
            throw SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes)
        }
        try budget.consumeBytes(archiveData.count, from: url)

        let entries = try InMemoryZipReader.readEntries(
            from: archiveData,
            sourcePath: url.path,
            budget: budget
        )

        guard let libraryEntry = entries.first(where: { isLibraryManifest($0.name) }) else {
            throw SnippetImporter.ImportError.malformedSource(url.path)
        }

        if let version = sniffSchemaVersion(in: libraryEntry.data),
           version > SnippetDocument.currentSchemaVersion {
            throw SnippetImporter.ImportError.unsupportedSchemaVersion(version)
        }

        let document: SnippetDocument
        do {
            document = try SnippetStore.decodeDocument(from: libraryEntry.data)
        } catch {
            throw SnippetImporter.ImportError.malformedSource(url.path)
        }

        if document.schemaVersion > SnippetDocument.currentSchemaVersion {
            throw SnippetImporter.ImportError.unsupportedSchemaVersion(document.schemaVersion)
        }

        var imageEntries: [String: Data] = [:]
        for entry in entries where !isIgnoredResourceFork(entry.name) {
            if SnippetExporter.isSafeImageRelativePath(entry.name) {
                imageEntries[entry.name] = entry.data
            }
        }

        var skippedSecrets = document.secrets.count
        var clearedImagePaths = 0
        var skippedImage = 0
        var skippedEmptyTrigger = 0
        var skippedOversized = 0
        var imageCount = 0
        var totalSnippets = 0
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
        var stagedAttachments: [SnippetImporter.StagedAttachment] = []
        var stagedByArchiveKey: [String: SnippetImporter.StagedAttachment] = [:]
        var savedNameByArchiveKey: [String: String] = [:]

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
                    let archiveKey = sanitized.imagePath
                    if SnippetExporter.isSafeImageRelativePath(archiveKey),
                       let imageData = imageEntries[archiveKey] {
                        if stageAttachments {
                            if let existing = stagedByArchiveKey[archiveKey] {
                                sanitized.imagePath = existing.token
                                imageCount += 1
                            } else {
                                let ext = (archiveKey as NSString).pathExtension.lowercased()
                                do {
                                    let prepared = try imageStore.prepareImage(
                                        data: imageData,
                                        preferredExtension: ext,
                                        sourceDescription: archiveKey
                                    )
                                    let staged = SnippetImporter.StagedAttachment(
                                        token: "devtype-archive-stage:\(UUID().uuidString)",
                                        image: prepared
                                    )
                                    stagedByArchiveKey[archiveKey] = staged
                                    stagedAttachments.append(staged)
                                    sanitized.imagePath = staged.token
                                    imageCount += 1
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
                            }
                        } else {
                            if let existingName = savedNameByArchiveKey[archiveKey] {
                                sanitized.imagePath = existingName
                                imageCount += 1
                            } else {
                                let ext = (archiveKey as NSString).pathExtension.lowercased()
                                do {
                                    let prepared = try imageStore.prepareImage(
                                        data: imageData,
                                        preferredExtension: ext,
                                        sourceDescription: archiveKey
                                    )
                                    let storedName = try imageStore.save(prepared: prepared)
                                    savedNameByArchiveKey[archiveKey] = storedName
                                    sanitized.imagePath = storedName
                                    imageCount += 1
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
                            }
                        }
                    } else {
                        sanitized.imagePath = ""
                        if sanitized.replacementText.isEmpty {
                            skippedImage += 1
                            diagnostics.append(SnippetImporter.ImportDiagnostic(
                                trigger: sanitized.triggerKeyword,
                                title: sanitized.displayTitle,
                                groupName: group.name,
                                severity: .skipped,
                                reason: .imageMissingOrUnsupported
                            ))
                            continue
                        } else {
                            clearedImagePaths += 1
                            diagnostics.append(SnippetImporter.ImportDiagnostic(
                                trigger: sanitized.triggerKeyword,
                                title: sanitized.displayTitle,
                                groupName: group.name,
                                severity: .downgraded,
                                reason: .externalImageCleared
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

        return ImportResult(
            groups: importedGroups,
            snippetCount: totalSnippets,
            imageCount: imageCount,
            sourcePath: url.path,
            skippedSecrets: skippedSecrets,
            clearedImagePaths: clearedImagePaths,
            skippedImage: skippedImage,
            skippedEmptyTrigger: skippedEmptyTrigger,
            skippedOversized: skippedOversized,
            diagnostics: diagnostics,
            stagedAttachments: stagedAttachments
        )
    }

    private static func isIgnoredResourceFork(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        if components.first == "__MACOSX" { return true }
        if let last = components.last, last.hasPrefix("._") { return true }
        return false
    }

    private static func isLibraryManifest(_ path: String) -> Bool {
        guard !isIgnoredResourceFork(path) else { return false }
        return path == SnippetExporter.devTypeArchiveLibraryFileName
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
}
