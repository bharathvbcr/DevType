import Foundation

/// Coordinated macOS document package format (`.snippetslibrary`) bundling
/// `DevType-snippets.json`, `Images/`, and a format `manifest.json` so cloud sync
/// providers (iCloud Drive, Dropbox) treat the snippet library and its image
/// attachments as a single unit.
///
/// Legacy loose-file libraries (`DevType-snippets.json` + sibling `Images/`) remain
/// fully supported for reading, linking, and cross-Mac interoperability.
public enum SnippetLibraryPackage {
    public static let fileExtension = "snippetslibrary"
    public static let defaultPackageName = "DevType.snippetslibrary"
    public static let uti = "com.devtype.snippetslibrary"
    public static let snippetsFileName = SnippetStore.syncedFileName
    public static let imagesDirectoryName = "Images"
    public static let manifestFileName = "manifest.json"
    public static let currentFormatVersion = 1

    public struct Manifest: Codable, Equatable {
        public let formatVersion: Int
        public let snippetsFile: String
        public let imagesDirectory: String
        public let schemaVersion: Int

        public init(
            formatVersion: Int = SnippetLibraryPackage.currentFormatVersion,
            snippetsFile: String = SnippetLibraryPackage.snippetsFileName,
            imagesDirectory: String = SnippetLibraryPackage.imagesDirectoryName,
            schemaVersion: Int = SnippetDocument.currentSchemaVersion
        ) {
            self.formatVersion = formatVersion
            self.snippetsFile = snippetsFile
            self.imagesDirectory = imagesDirectory
            self.schemaVersion = schemaVersion
        }
    }

    /// Returns `true` when `url` refers to a `.snippetslibrary` package bundle.
    public static func isPackageURL(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == fileExtension
    }

    /// If `fileURL` lives directly inside a `.snippetslibrary` package, returns that
    /// package URL; otherwise returns `nil`.
    public static func packageURL(containing fileURL: URL) -> URL? {
        if isPackageURL(fileURL) {
            return fileURL
        }
        let parent = fileURL.deletingLastPathComponent()
        return isPackageURL(parent) ? parent : nil
    }

    /// Resolves either a `.snippetslibrary` package URL or a legacy `.json` file URL
    /// to the underlying snippet JSON file URL.
    public static func snippetsFileURL(for url: URL) -> URL {
        if isPackageURL(url) {
            return url.appendingPathComponent(snippetsFileName, isDirectory: false)
        }
        return url
    }

    /// Resolves either a `.snippetslibrary` package URL or a loose-file library URL
    /// to its `Images/` directory URL.
    public static func imagesDirectoryURL(for url: URL) -> URL {
        if isPackageURL(url) {
            return url.appendingPathComponent(imagesDirectoryName, isDirectory: true)
        }
        return url.deletingLastPathComponent().appendingPathComponent(imagesDirectoryName, isDirectory: true)
    }

    /// Returns the `manifest.json` URL inside a `.snippetslibrary` package.
    public static func manifestURL(for packageURL: URL) -> URL {
        packageURL.appendingPathComponent(manifestFileName, isDirectory: false)
    }

    /// Reads and decodes `manifest.json` from a `.snippetslibrary` package, if present.
    public static func readManifest(at packageURL: URL) -> Manifest? {
        let url = manifestURL(for: packageURL)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }

    /// Returns the real filename represented by an iCloud evicted placeholder
    /// (`.filename.icloud`), or `nil` if `name` is not an `.icloud` placeholder.
    static func evictedOriginalName(forPlaceholder name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return nil }
        let stripped = String(name.dropFirst().dropLast(".icloud".count))
        return stripped.isEmpty ? nil : stripped
    }

    enum PackageWriteResult {
        case written(backupURL: URL?)
        case backupFailed(String)
        case imageCopyFailed(String)
        case failed(String)
    }

    /// Coordinates reading a source package as a unit so CloudDocs materializes
    /// nested contents before `body` executes.
    static func coordinatedRead<T>(
        packageAt packageURL: URL,
        body: (URL) throws -> T
    ) throws -> T {
        var output: Result<T, Error>?
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: packageURL, options: [], error: &coordinationError) { actualURL in
            output = Result { try body(actualURL) }
        }
        if let coordinationError { throw coordinationError }
        guard let output else { throw CocoaError(.fileReadUnknown) }
        return try output.get()
    }

    /// Atomically writes a `.snippetslibrary` package containing `DevType-snippets.json`,
    /// `manifest.json`, and `Images/` under `NSFileCoordinator`.
    ///
    /// - Coordinates reading the source package (or source `Images/` directory) so iCloud
    ///   materializes nested attachments before copying.
    /// - Fails closed on evicted `.icloud` image placeholders or any image copy failure,
    ///   cleaning up the staging package so no partial destination package is left behind.
    /// - Preserves any existing library at `targetPackageURL` via `backups.preserve(...)`
    ///   before replacing it, or fails closed if the backup cannot be written.
    static func writePackage(
        at targetPackageURL: URL,
        snippetsData: Data,
        schemaVersion: Int,
        sourcePackageURL: URL?,
        sourceImagesDirectory: URL,
        backups: LibraryBackupStore,
        backupKind: LibraryBackupStore.Kind,
        onOwnWrite: (Data, URL) -> Void,
        startDownloadingUbiquitousItem: (URL) throws -> Void = {
            try FileManager.default.startDownloadingUbiquitousItem(at: $0)
        }
    ) -> PackageWriteResult {
        let fm = FileManager.default
        let parentDirectory = targetPackageURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: parentDirectory, withIntermediateDirectories: true)
        } catch {
            return .failed(error.localizedDescription)
        }

        let stagingURL = parentDirectory.appendingPathComponent(
            ".DevType-staging-\(UUID().uuidString).\(fileExtension)",
            isDirectory: true
        )
        var installed = false
        defer {
            if !installed {
                try? fm.removeItem(at: stagingURL)
            }
        }

        let stagedSnippetsURL = stagingURL.appendingPathComponent(snippetsFileName, isDirectory: false)
        let stagedManifestURL = stagingURL.appendingPathComponent(manifestFileName, isDirectory: false)
        let stagedImagesURL = stagingURL.appendingPathComponent(imagesDirectoryName, isDirectory: true)

        do {
            try fm.createDirectory(at: stagingURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: stagedImagesURL, withIntermediateDirectories: true)
            try snippetsData.write(to: stagedSnippetsURL, options: .atomic)

            let manifestEncoder = JSONEncoder()
            manifestEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let manifestData = try manifestEncoder.encode(Manifest(schemaVersion: schemaVersion))
            try manifestData.write(to: stagedManifestURL, options: .atomic)
        } catch {
            return .failed(error.localizedDescription)
        }

        // Coordinate reading the source package (or loose Images/ folder) so CloudDocs
        // materializes nested image attachments before copying into the staged package.
        if let imageError = stageImagesCoordinated(
            sourcePackageURL: sourcePackageURL,
            sourceImagesDirectory: sourceImagesDirectory,
            destinationImagesURL: stagedImagesURL,
            startDownloadingUbiquitousItem: startDownloadingUbiquitousItem
        ) {
            return .imageCopyFailed(imageError)
        }

        let targetSnippetsURL = targetPackageURL.appendingPathComponent(snippetsFileName, isDirectory: false)
        onOwnWrite(snippetsData, targetSnippetsURL)

        var result: PackageWriteResult = .failed("File coordination did not run")
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(
            writingItemAt: targetPackageURL,
            options: [.forReplacing],
            error: &coordinationError
        ) { actualPackageURL in
            let existingSnippetsURL = actualPackageURL.appendingPathComponent(snippetsFileName, isDirectory: false)
            let existingExists = fm.fileExists(atPath: existingSnippetsURL.path)
            let existingBytes = existingExists ? try? Data(contentsOf: existingSnippetsURL) : nil

            var backupURL: URL?
            var createdBackup = false
            var revealAfterCommit = false
            if existingExists {
                do {
                    let preserved = try backups.preserve(
                        fileAt: existingSnippetsURL,
                        bytes: existingBytes,
                        kind: backupKind
                    )
                    backupURL = preserved?.url
                    createdBackup = preserved?.created ?? false
                    revealAfterCommit = preserved?.revealAfterCommit ?? false
                } catch {
                    result = .backupFailed(
                        "The existing library was not replaced because a backup of it could not be saved: \(error.localizedDescription)"
                    )
                    return
                }
            }

            do {
                if fm.fileExists(atPath: actualPackageURL.path) {
                    _ = try fm.replaceItemAt(actualPackageURL, withItemAt: stagingURL)
                } else {
                    try fm.moveItem(at: stagingURL, to: actualPackageURL)
                }
                installed = true
                if revealAfterCommit, let backupURL {
                    backups.reveal(backupURL)
                }
                result = .written(backupURL: backupURL)
            } catch {
                if createdBackup, let backupURL {
                    backups.discard(backupURL)
                }
                DevTypeLog.store.error(
                    "[Store] Failed to install library package \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                result = .failed(error.localizedDescription)
            }
        }

        if let coordinationError {
            DevTypeLog.store.error(
                "[Store] File coordination failed while writing package \(DevTypeLog.errorMetadata(coordinationError), privacy: .public)"
            )
            return .failed(coordinationError.localizedDescription)
        }
        return result
    }

    private static func stageImagesCoordinated(
        sourcePackageURL: URL?,
        sourceImagesDirectory: URL,
        destinationImagesURL: URL,
        startDownloadingUbiquitousItem: (URL) throws -> Void
    ) -> String? {
        let fm = FileManager.default
        let readTarget = sourcePackageURL ?? sourceImagesDirectory
        guard fm.fileExists(atPath: readTarget.path) else {
            return nil
        }

        var copyError: String?
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: readTarget, options: [], error: &coordinationError) { actualReadURL in
            let imagesRoot = sourcePackageURL != nil
                ? actualReadURL.appendingPathComponent(imagesDirectoryName, isDirectory: true)
                : actualReadURL
            guard fm.fileExists(atPath: imagesRoot.path) else { return }

            let names: [String]
            do {
                names = try fm.contentsOfDirectory(atPath: imagesRoot.path).sorted()
            } catch {
                copyError = "Could not list image attachments: \(error.localizedDescription)"
                return
            }

            var evictedNames: [String] = []
            var failedNames: [String] = []
            var lastErrorDescription: String?

            for name in names {
                if let originalName = evictedOriginalName(forPlaceholder: name) {
                    let originalURL = imagesRoot.appendingPathComponent(originalName)
                    try? startDownloadingUbiquitousItem(originalURL)
                    evictedNames.append(originalName)
                    continue
                }
                guard !name.hasPrefix(".") else { continue }
                let sourceItem = imagesRoot.appendingPathComponent(name)
                let destItem = destinationImagesURL.appendingPathComponent(name)
                do {
                    try fm.copyItem(at: sourceItem, to: destItem)
                } catch {
                    failedNames.append(name)
                    lastErrorDescription = error.localizedDescription
                }
            }

            if !evictedNames.isEmpty {
                copyError = "One or more iCloud image attachments are not downloaded yet (\(evictedNames.joined(separator: ", "))). Download requested; retry after iCloud finishes syncing."
            } else if !failedNames.isEmpty {
                let detail = lastErrorDescription ?? "copy failed"
                copyError = "Could not copy \(failedNames.count) image attachment(s): \(detail)"
            }
        }

        if let coordinationError {
            return "Could not coordinate reading image attachments: \(coordinationError.localizedDescription)"
        }
        return copyError
    }
}
