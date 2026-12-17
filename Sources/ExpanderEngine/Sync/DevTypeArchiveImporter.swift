import Foundation

/// Imports lossless DevType Archive (`.devtypelib`) ZIP bundles safely in memory.
///
/// The archive contains `library.json` (a `SnippetDocument` encoded by
/// `SnippetStore.exportLibraryData(groups:)`) and optional `images/` and `RichText/` folders
/// holding attachment bytes referenced by relative `images/<safe name>` keys and
/// `RichText/<name>.rtfd/<member>` packages. Every entry is read through `InMemoryZipReader`
/// under `SnippetImporter.ResourceBudget` (rejecting symlinks, path traversal, and oversized
/// archives) and images and rich-text documents are validated and staged in memory so preview
/// cancellation or commit failure leaves zero orphaned files in `ImageAttachmentStore` or
/// `RichTextDocumentStore`.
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
        internal var stagedRichTextDocuments: [SnippetImporter.StagedRichTextDocument]
    }

    public static func importArchive(
        _ url: URL,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        try importArchive(
            url,
            imageStore: imageStore,
            richTextStore: richTextStore,
            budget: SnippetImporter.ResourceBudget(limits: limits),
            stageAttachments: false
        )
    }

    internal static func importArchive(
        _ url: URL,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore = .shared,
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
        var richTextEntriesByPath: [String: Data] = [:]
        let richTextRootPrefix = "\(LibraryPackage.richTextDirectoryName)/"
        for entry in entries where !isIgnoredResourceFork(entry.name) {
            if SnippetExporter.isSafeImageRelativePath(entry.name) {
                imageEntries[entry.name] = entry.data
            } else if entry.name.hasPrefix(richTextRootPrefix) {
                richTextEntriesByPath[entry.name] = entry.data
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
        var stagedRichTextDocuments: [SnippetImporter.StagedRichTextDocument] = []
        var richTextPathByName: [String: String] = [:]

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

                if sanitized.contentFormat == .rtfd || !sanitized.rtfdPath.isEmpty {
                    let name = sanitized.rtfdPath
                    if let existing = richTextPathByName[name] {
                        sanitized.rtfdPath = existing
                    } else {
                        var resolved: String?
                        if sanitized.contentFormat == .rtfd, RichTextDocumentStore.isSafePackageName(name) {
                            do {
                                if let packageEntries = try richTextPackageEntries(
                                    named: name,
                                    in: richTextEntriesByPath
                                ) {
                                    let prepared = try RichTextDocumentStore.prepareDocument(
                                        fromPackageEntries: packageEntries
                                    )
                                    if stageAttachments {
                                        let token = "__staged_rtfd__\(UUID().uuidString)"
                                        stagedRichTextDocuments.append(
                                            SnippetImporter.StagedRichTextDocument(
                                                token: token,
                                                document: prepared
                                            )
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
            stagedAttachments: stagedAttachments,
            stagedRichTextDocuments: stagedRichTextDocuments
        )
    }

    private static func richTextPackageEntries(
        named name: String,
        in entriesByPath: [String: Data]
    ) throws -> [String: Data]? {
        let prefix = "\(LibraryPackage.richTextDirectoryName)/\(name)/"
        var members: [String: Data] = [:]
        for (path, data) in entriesByPath where path.hasPrefix(prefix) {
            let member = String(path.dropFirst(prefix.count))
            guard !member.isEmpty else { continue }
            guard !member.contains("/") else {
                throw RichTextDocumentStore.StoreError.unsafeWrapper(member)
            }
            members[member] = data
        }
        return members.isEmpty ? nil : members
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
