import AppKit
import Darwin
import Foundation

/// An attachment whose display image does not replace the file it came from.
///
/// Assigning `image` to a plain `NSTextAttachment` swaps its file wrapper for a re-encoded
/// "Attachment.png", which loses the user's bytes, file type and animation frames.
final class SourcePreservingTextAttachment: NSTextAttachment {
    private var displayImage: NSImage?

    override var image: NSImage? {
        get { displayImage }
        set { displayImage = newValue }
    }
}

/// Persistent storage for managed `.rtfd` rich-text snippet packages.
///
/// Each rich-text snippet persists its styled text (`TXT.rtf`) and inline image
/// attachments in a self-contained `<UUID>.rtfd` bundle inside a dedicated
/// `RichText/` directory alongside the active snippet library.
///
/// Security invariants:
/// - Every embedded image attachment is validated against `ImageAttachmentStore`
///   byte, dimension, pixel, and frame limits before saving or loading.
/// - Arbitrary file wrappers, nested subdirectories, special files, and symlink
///   traversal are rejected on both write and read (`O_NOFOLLOW` + `lstat`/`fstat`).
public final class RichTextDocumentStore {
    public static let shared = RichTextDocumentStore()

    /// Posted after the store starts pointing at a new directory.
    /// `userInfo["directory"]` holds the new `URL`.
    public static let didChangeDirectoryNotification = Notification.Name("devtype.richTextStore.didChangeDirectory")

    /// Posted on the main queue when an evicted iCloud `.rtfd` package finishes
    /// materializing on disk. `userInfo["path"]` holds the package file name (`String`)
    /// and `userInfo["url"]` holds the materialized package `URL`.
    public static let didMaterializePackageNotification = Notification.Name("devtype.richTextStore.didMaterializePackage")

    public static let packageExtension = "rtfd"
    public static let rtfBodyFileName = "TXT.rtf"
    public static let altTextManifestFileName = "alt-text.json"

    /// Hard bounds on RTFD package contents. Mutable `internal static var` for tests only.
    static var maxRTFBytes = 10 * 1_024 * 1_024
    static var maxAltTextManifestBytes = 64 * 1_024
    static var maxPackageBytes = 64 * 1_024 * 1_024
    static var maxAttachmentCount = 64

    /// Public read-only view of the maximum inline image attachments permitted in one RTFD document.
    public static var maximumAttachmentCount: Int { maxAttachmentCount }

    /// Validates raw image bytes against `ImageAttachmentStore` byte, dimension, pixel, and frame limits.
    public static func validateAttachmentImageData(_ data: Data) -> Bool {
        // Same checks `validateFileWrapper` applies to every embedded attachment.
        guard data.count <= ImageAttachmentStore.maxImportedImageBytes else { return false }
        guard (try? ImageAttachmentStore.validateDecodedImageSize(
            data,
            sourceDescription: "rich-text attachment"
        )) != nil else { return false }
        return NSImage(data: data) != nil
    }

    public enum StoreError: LocalizedError, Equatable {
        case invalidDocument(String)
        case missingRTFBody
        case unsupportedAttachment(String)
        case unsafeWrapper(String)
        case oversizedDocument(String)
        case attachmentValidationFailed(ImageAttachmentStore.StoreError)
        case saveFailed(String)

        public var errorDescription: String? {
            switch self {
            case .invalidDocument(let detail):
                return "Could not read rich-text document: \(detail)"
            case .missingRTFBody:
                return "Rich-text package is missing TXT.rtf."
            case .unsupportedAttachment(let name):
                return "Unsupported attachment inside rich-text package: \(name)"
            case .unsafeWrapper(let name):
                return "Unsafe file wrapper or symlink inside rich-text package: \(name)"
            case .oversizedDocument(let detail):
                return "Rich-text document exceeds storage limits: \(detail)"
            case .attachmentValidationFailed(let error):
                return error.localizedDescription
            case .saveFailed(let path):
                return "Could not save rich-text package to: \(path)"
            }
        }
    }

    /// Structured outcome of staging `.rtfd` package copies between library locations.
    public struct PackageMigrationResult: Equatable {
        public let copiedCount: Int
        public let skippedExistingCount: Int
        public let evictedCount: Int
        public let failedCount: Int
        public let failedPackages: [String]
        public let directoryCreationError: String?

        public var succeeded: Bool {
            directoryCreationError == nil && evictedCount == 0 && failedCount == 0
        }

        public init(
            copiedCount: Int = 0,
            skippedExistingCount: Int = 0,
            evictedCount: Int = 0,
            failedCount: Int = 0,
            failedFiles: [String] = [],
            directoryCreationError: String? = nil
        ) {
            self.copiedCount = copiedCount
            self.skippedExistingCount = skippedExistingCount
            self.evictedCount = evictedCount
            self.failedCount = failedCount
            self.failedPackages = failedFiles
            self.directoryCreationError = directoryCreationError
        }
    }

    /// Validated, value-semantic `.rtfd` package ready to be persisted without re-decoding.
    public struct PreparedDocument: Equatable {
        /// Map of validated file name -> raw regular-file bytes (always includes `TXT.rtf`).
        let entries: [String: Data]
        /// Plain-text mirror stripped of attachment placeholder characters.
        public let plainTextFallback: String

        fileprivate init(entries: [String: Data], plainTextFallback: String) {
            self.entries = entries
            self.plainTextFallback = plainTextFallback
        }

        var totalBytes: Int {
            entries.values.reduce(0) { $0 + $1.count }
        }
    }

    public struct OrphanCollectionReport: Equatable {
        public let removed: [String]
        public let protectedByBackups: [String]

        public init(
            removed: [String] = [],
            protectedByBackups: [String] = []
        ) {
            self.removed = removed
            self.protectedByBackups = protectedByBackups
        }
    }

    private let lock = NSLock()
    private let explicitDirectory: URL?
    private let removeItemAtURL: (URL) throws -> Void
    private var overrideDirectory: URL?

    private let materializeQueue = DispatchQueue(label: "devtype.richTextStore.materialize", qos: .utility)
    private let materializationLock = NSLock()
    private var inFlightMaterializations: Set<String> = []

    /// Test seams for deterministic background materialization tests.
    static var ubiquitousDownloadTimeout: TimeInterval = SnippetStore.ubiquitousDownloadTimeout
    static var materializationPollInterval: TimeInterval = 0.1
    static var startUbiquitousDownload: (URL) throws -> Void = {
        try FileManager.default.startDownloadingUbiquitousItem(at: $0)
    }

    public init(directory: URL? = nil) {
        self.explicitDirectory = directory
        self.removeItemAtURL = { try FileManager.default.removeItem(at: $0) }
    }

    init(
        directory: URL? = nil,
        removeItemAtURL: @escaping (URL) throws -> Void
    ) {
        self.explicitDirectory = directory
        self.removeItemAtURL = removeItemAtURL
    }

    init(
        adoptedDirectory: URL,
        removeItemAtURL: @escaping (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    ) {
        self.explicitDirectory = nil
        self.overrideDirectory = adoptedDirectory
        self.removeItemAtURL = removeItemAtURL
    }

    public var richTextDirectory: URL { resolvedDirectory() }

    private func resolvedDirectory() -> URL {
        lock.lock()
        let pinned = explicitDirectory
        let adopted = overrideDirectory
        lock.unlock()

        if let pinned { return pinned }
        if let adopted { return adopted }
        if let env = ProcessInfo.processInfo.environment[SnippetStore.storeDirEnvKey], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
                .appendingPathComponent(LibraryPackage.richTextDirectoryName, isDirectory: true)
        }
        if let active = SnippetStore.activeLibraryDirectory {
            if LibraryDirectoryFormat.isDirectoryLibrary(at: active) {
                return LibraryLocation.directory(active).effectiveRichTextDirectory
            }
            return active.appendingPathComponent(LibraryPackage.richTextDirectoryName, isDirectory: true)
        }
        return SnippetStore.defaultLocalSupportDirectory
            .appendingPathComponent(LibraryPackage.richTextDirectoryName, isDirectory: true)
    }

    func forgetAdoptedLibraryLocationForTesting() {
        lock.lock()
        overrideDirectory = nil
        lock.unlock()
    }

    // MARK: - Library Location & Migration

    @discardableResult
    public func adoptLibraryLocation(
        _ location: LibraryLocation,
        migratingFrom oldDirectory: URL? = nil,
        migrate: Bool = true
    ) -> PackageMigrationResult {
        adoptRichTextDirectory(
            location.effectiveRichTextDirectory,
            migratingFrom: oldDirectory,
            migrate: migrate
        )
    }

    @discardableResult
    public func adoptRichTextDirectory(
        _ targetDirectory: URL,
        migratingFrom oldDirectory: URL? = nil,
        migrate: Bool = true
    ) -> PackageMigrationResult {
        let previous = oldDirectory ?? resolvedDirectory()

        lock.lock()
        let isPinned = explicitDirectory != nil
        if !isPinned { overrideDirectory = targetDirectory }
        lock.unlock()
        guard !isPinned else { return PackageMigrationResult() }

        let migration: PackageMigrationResult
        if migrate && previous.standardizedFileURL.path != targetDirectory.standardizedFileURL.path {
            migration = stagePackageMigration(from: previous, to: targetDirectory)
        } else {
            migration = PackageMigrationResult()
        }

        NotificationCenter.default.post(
            name: Self.didChangeDirectoryNotification,
            object: self,
            userInfo: ["directory": targetDirectory]
        )
        return migration
    }

    public func stagePackageMigration(from source: URL, to target: URL) -> PackageMigrationResult {
        stagePackageMigrationWithRollback(from: source, to: target).result
    }

    /// `referencedPackageNames` names the packages the library being moved still uses. Those must
    /// all arrive or the move fails closed. Any other package (an orphan a backup may still name)
    /// is copied when it can be, but an evicted or invalid one is skipped and logged instead of
    /// blocking the move. `nil` treats every package as referenced.
    func stagePackageMigrationWithRollback(
        from source: URL,
        to target: URL,
        referencedPackageNames: Set<String>? = nil,
        copyItem: ((URL, URL) throws -> Void)? = nil
    ) -> (result: PackageMigrationResult, rollback: () -> Void) {
        let isRequired: (String) -> Bool = { name in referencedPackageNames?.contains(name) ?? true }
        let performCopy: (URL, URL) throws -> Void = copyItem ?? { src, dst in
            try FileManager.default.copyItem(at: src, to: dst)
        }
        if source.standardizedFileURL.path == target.standardizedFileURL.path {
            return (PackageMigrationResult(), {})
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else {
            return (PackageMigrationResult(), {})
        }

        let allEvicted = evictedPackageURLs(in: source)
        let evicted = allEvicted.filter { isRequired(Self.packageName(containing: $0, in: source)) }
        let skippedEvicted = Set(allEvicted.map { Self.packageName(containing: $0, in: source) })
        if !evicted.isEmpty {
            return (
                PackageMigrationResult(
                    evictedCount: evicted.count,
                    failedFiles: evicted.map(\.lastPathComponent)
                ),
                {}
            )
        }

        let names: [String]
        do {
            names = try fm.contentsOfDirectory(atPath: source.path).sorted()
        } catch {
            DevTypeLog.store.error(
                "[Store] Could not read source RichText directory \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return (
                PackageMigrationResult(
                    failedCount: 1,
                    failedFiles: [source.lastPathComponent],
                    directoryCreationError: error.localizedDescription
                ),
                {}
            )
        }

        let packageNames = names.filter {
            !$0.hasPrefix(".") && ($0 as NSString).pathExtension.lowercased() == Self.packageExtension
        }
        guard !packageNames.isEmpty else {
            return (PackageMigrationResult(), {})
        }

        let targetExistedBefore = fm.fileExists(atPath: target.path)
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
        } catch {
            DevTypeLog.store.error(
                "[Store] Could not create RichText directory \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return (
                PackageMigrationResult(directoryCreationError: error.localizedDescription),
                {}
            )
        }

        var copied = 0
        var skippedExisting = 0
        var failedCount = 0
        var failedFiles: [String] = []
        var newlyCopiedURLs: [URL] = []

        for name in packageNames {
            let sourcePackage = source.appendingPathComponent(name, isDirectory: true)
            let destination = target.appendingPathComponent(name, isDirectory: true)
            if fm.fileExists(atPath: destination.path) {
                skippedExisting += 1
                continue
            }
            if skippedEvicted.contains(name) {
                DevTypeLog.store.notice("[Store] Skipped an unreferenced RTFD package still in iCloud during migration")
                continue
            }
            // Refuse symlinks or unsafe wrappers before copying across libraries.
            do {
                _ = try Self.readValidatedEntries(fromPackageAt: sourcePackage)
                try performCopy(sourcePackage, destination)
                copied += 1
                newlyCopiedURLs.append(destination)
            } catch where !isRequired(name) {
                DevTypeLog.store.error(
                    "[Store] Skipped an unreferenced RTFD package that could not be migrated \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
            } catch {
                failedCount += 1
                failedFiles.append(name)
                DevTypeLog.store.error(
                    "[Store] Could not migrate RTFD package \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
            }
        }

        let rollback: () -> Void = {
            let fileManager = FileManager.default
            for url in newlyCopiedURLs {
                try? fileManager.removeItem(at: url)
            }
            if !targetExistedBefore,
               let remaining = try? fileManager.contentsOfDirectory(atPath: target.path),
               remaining.isEmpty {
                try? fileManager.removeItem(at: target)
            }
        }

        let result = PackageMigrationResult(
            copiedCount: copied,
            skippedExistingCount: skippedExisting,
            evictedCount: 0,
            failedCount: failedCount,
            failedFiles: failedFiles
        )
        if !result.succeeded {
            rollback()
            return (result, {})
        }
        return (result, rollback)
    }

    /// The top-level `.rtfd` package name that `url` (a package or a member inside one) belongs to.
    static func packageName(containing url: URL, in directory: URL) -> String {
        let base = directory.standardizedFileURL.pathComponents
        let parts = url.standardizedFileURL.pathComponents
        guard parts.count > base.count, Array(parts.prefix(base.count)) == base else { return url.lastPathComponent }
        return parts[base.count]
    }

    /// Package names the given library references, for `stagePackageMigrationWithRollback`.
    public static func referencedPackageNames(in groups: [SnippetGroup]) -> Set<String> {
        Set(groups.flatMap(\.snippets).map(\.rtfdPath).filter { !$0.isEmpty }.map { ($0 as NSString).lastPathComponent })
    }

    // MARK: - iCloud Eviction & Prefetch

    /// Lists evicted `.rtfd` package URLs (or evicted members inside `.rtfd` packages) in `sourceDirectory`.
    public func evictedPackageURLs(in sourceDirectory: URL) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceDirectory.path),
              let names = try? fm.contentsOfDirectory(atPath: sourceDirectory.path) else {
            return []
        }
        var evicted: [URL] = []
        for name in names.sorted() {
            if let logical = ImageAttachmentStore.logicalFileName(fromUbiquitousPlaceholder: name),
               (logical as NSString).pathExtension.lowercased() == Self.packageExtension {
                let logicalURL = sourceDirectory.appendingPathComponent(logical, isDirectory: true)
                if !fm.fileExists(atPath: logicalURL.path) {
                    evicted.append(logicalURL)
                }
                continue
            }
            guard !name.hasPrefix("."),
                  (name as NSString).pathExtension.lowercased() == Self.packageExtension else {
                continue
            }
            let packageURL = sourceDirectory.appendingPathComponent(name, isDirectory: true)
            evicted.append(contentsOf: Self.evictedMemberURLs(inPackageAt: packageURL))
        }
        return evicted
    }

    private static func evictedMemberURLs(inPackageAt packageURL: URL) -> [URL] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(atPath: packageURL.path) else {
            return []
        }
        var evicted: [URL] = []
        for child in children.sorted() {
            guard let logical = ImageAttachmentStore.logicalFileName(fromUbiquitousPlaceholder: child) else {
                continue
            }
            let logicalURL = packageURL.appendingPathComponent(logical)
            if !fm.fileExists(atPath: logicalURL.path) {
                evicted.append(logicalURL)
            }
        }
        return evicted
    }

    /// Requests non-blocking iCloud materialization for every evicted `.rtfd` package referenced by `groups`.
    public func prefetchReferencedPackages(in groups: [SnippetGroup]) {
        let referenced = Set(
            groups
                .flatMap(\.snippets)
                .map(\.rtfdPath)
                .filter { !$0.isEmpty && !$0.hasPrefix("/") }
        )
        prefetchPackages(for: referenced)
    }

    public func prefetchPackages(for paths: Set<String>) {
        for path in paths.sorted() {
            guard let url = containedURL(forRTFDPath: path) else { continue }
            triggerPackageMaterializationIfNeeded(at: url, rtfdPath: path)
        }
    }

    private func triggerPackageMaterializationIfNeeded(at packageURL: URL, rtfdPath: String) {
        let fm = FileManager.default
        var targetsToDownload: [URL] = []

        var info = stat()
        if lstat(packageURL.path, &info) != 0 {
            if errno == ENOENT {
                let placeholder = ImageAttachmentStore.ubiquitousPlaceholderURL(for: packageURL)
                if fm.fileExists(atPath: placeholder.path) || SnippetStore.isUbiquitousLocation(packageURL) {
                    targetsToDownload.append(packageURL)
                }
            }
        } else if (info.st_mode & S_IFMT) == S_IFDIR {
            let evictedMembers = Self.evictedMemberURLs(inPackageAt: packageURL)
            if !evictedMembers.isEmpty {
                targetsToDownload.append(contentsOf: evictedMembers)
            }
        }

        guard !targetsToDownload.isEmpty else { return }

        let key = packageURL.standardizedFileURL.path
        materializationLock.lock()
        let inserted = inFlightMaterializations.insert(key).inserted
        materializationLock.unlock()
        guard inserted else { return }

        for target in targetsToDownload {
            do {
                try Self.startUbiquitousDownload(target)
            } catch {
                materializationLock.lock()
                inFlightMaterializations.remove(key)
                materializationLock.unlock()
                DevTypeLog.store.error(
                    "[Store] startDownloadingUbiquitousItem failed for RTFD package \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                return
            }
        }

        let timeout = max(0, Self.ubiquitousDownloadTimeout)
        let interval = max(0.01, Self.materializationPollInterval)
        let deadline = Date().addingTimeInterval(timeout)
        materializeQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.materializationLock.lock()
                self.inFlightMaterializations.remove(key)
                self.materializationLock.unlock()
            }
            let fileManager = FileManager.default
            func isPackageReady() -> Bool {
                guard fileManager.fileExists(atPath: packageURL.path) else { return false }
                let rtfURL = packageURL.appendingPathComponent(Self.rtfBodyFileName)
                guard fileManager.fileExists(atPath: rtfURL.path) else { return false }
                return Self.evictedMemberURLs(inPackageAt: packageURL).isEmpty
            }
            var ready = isPackageReady()
            while !ready && Date() < deadline {
                Thread.sleep(forTimeInterval: interval)
                ready = isPackageReady()
            }
            guard ready else { return }
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: Self.didMaterializePackageNotification,
                    object: self,
                    userInfo: ["path": rtfdPath, "url": packageURL]
                )
            }
        }
    }

    // MARK: - Containment

    private static func normalizedPathComponents(of url: URL) -> [String] {
        var parts = (url.standardizedFileURL.path as NSString).pathComponents
        if parts.count > 1, parts.last == "/" {
            parts.removeLast()
        }
        return parts
    }

    /// Strictly store-confined resolution for managed `.rtfd` packages.
    /// Rejects absolute paths, traversal segments, NUL bytes, non-`.rtfd` names,
    /// and any symlink along the path inside the `RichText/` store.
    public func containedURL(forRTFDPath path: String, in directory: URL? = nil) -> URL? {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.hasPrefix("\\"),
              !path.contains("/"),
              !path.contains("\\"),
              !path.contains("\0"),
              !path.contains(".."),
              !path.hasPrefix("."),
              (path as NSString).pathExtension.lowercased() == Self.packageExtension else {
            return nil
        }

        let storeRoot = (directory ?? resolvedDirectory()).standardizedFileURL
        let candidate = storeRoot.appendingPathComponent(path, isDirectory: true).standardizedFileURL
        let storeParts = Self.normalizedPathComponents(of: storeRoot)
        let candidateParts = Self.normalizedPathComponents(of: candidate)
        guard candidateParts.count == storeParts.count + 1,
              Array(candidateParts.prefix(storeParts.count)) == storeParts else {
            return nil
        }

        let canonicalRoot = storeRoot.resolvingSymlinksInPath().standardizedFileURL
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootParts = Self.normalizedPathComponents(of: canonicalRoot)
        let resolvedParts = Self.normalizedPathComponents(of: resolvedCandidate)
        guard resolvedParts.count == canonicalRootParts.count + 1,
              Array(resolvedParts.prefix(canonicalRootParts.count)) == canonicalRootParts else {
            return nil
        }

        let probe = canonicalRoot.appendingPathComponent(path, isDirectory: true)
        var info = stat()
        if lstat(probe.path, &info) == 0 {
            if (info.st_mode & S_IFMT) == S_IFLNK {
                return nil
            }
        } else if errno != ENOENT {
            return nil
        }

        return resolvedCandidate
    }

    // MARK: - Validation, Prepare, Save, Load

    /// Validates an `NSAttributedString` and converts it to a `PreparedDocument` whose
    /// `TXT.rtf` and every embedded image attachment have been checked against all
    /// `ImageAttachmentStore` byte, dimension, pixel, and frame limits.
    public static func prepareDocument(
        from attributedString: NSAttributedString
    ) throws -> PreparedDocument {
        // The alt text manifest is keyed by filename, so give every attachment its own name first.
        let attributedString = Self.withUniqueAttachmentNames(attributedString)
        let fullRange = NSRange(location: 0, length: attributedString.length)
        let wrapper: FileWrapper
        do {
            wrapper = try attributedString.fileWrapper(
                from: fullRange,
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
            )
        } catch {
            throw StoreError.invalidDocument(error.localizedDescription)
        }
        var entries = try validateFileWrapper(wrapper)
        let altTextByFilename = extractAttachmentAltText(from: attributedString)
        if !altTextByFilename.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let manifestData: Data
            do {
                manifestData = try encoder.encode(altTextByFilename)
            } catch {
                throw StoreError.invalidDocument(error.localizedDescription)
            }
            guard manifestData.count <= maxAltTextManifestBytes else {
                throw StoreError.oversizedDocument("\(altTextManifestFileName) exceeds \(maxAltTextManifestBytes) bytes")
            }
            let currentBytes = entries.values.reduce(0) { $0 + $1.count }
            guard currentBytes <= maxPackageBytes - manifestData.count else {
                throw StoreError.oversizedDocument("package exceeds \(maxPackageBytes) bytes")
            }
            entries[Self.altTextManifestFileName] = manifestData
        }
        let plainFallback = RTFDRichTextCompiler.plainTextFallback(from: attributedString)
        return PreparedDocument(entries: entries, plainTextFallback: plainFallback)
    }

    private static func withUniqueAttachmentNames(_ source: NSAttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: source)
        var used: Set<String> = []
        source.enumerateAttribute(.attachment, in: NSRange(location: 0, length: source.length)) { value, range, _ in
            guard let attachment = value as? NSTextAttachment,
                  let data = attachment.fileWrapper?.regularFileContents else { return }
            let original = attachment.fileWrapper?.preferredFilename ?? "Attachment.png"
            let base = (original as NSString).deletingPathExtension
            let ext = (original as NSString).pathExtension
            var name = original
            var counter = 2
            while !used.insert(name.lowercased()).inserted {
                name = ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)"
                counter += 1
            }
            let altText = attachment.image?.accessibilityDescription
                ?? source.attribute(.toolTip, at: range.location, effectiveRange: nil) as? String
            let wrapper = FileWrapper(regularFileWithContents: data)
            wrapper.preferredFilename = name
            result.addAttribute(.attachment, value: NSTextAttachment(fileWrapper: wrapper), range: range)
            if let altText { result.addAttribute(.toolTip, value: altText, range: range) }
        }
        return result
    }

    private static func extractAttachmentAltText(from attributedString: NSAttributedString) -> [String: String] {
        var altTextByFilename: [String: String] = [:]
        let fullRange = NSRange(location: 0, length: attributedString.length)
        attributedString.enumerateAttribute(.attachment, in: fullRange, options: []) { value, range, _ in
            guard let attachment = value as? NSTextAttachment,
                  let filename = attachment.fileWrapper?.preferredFilename ?? attachment.fileWrapper?.filename,
                  !filename.isEmpty else {
                return
            }
            let imageDesc = attachment.image?.accessibilityDescription?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let toolTipDesc = (attributedString.attribute(.toolTip, at: range.location, effectiveRange: nil) as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let imageDesc, !imageDesc.isEmpty {
                altTextByFilename[filename] = imageDesc
            } else if let toolTipDesc, !toolTipDesc.isEmpty {
                altTextByFilename[filename] = toolTipDesc
            }
        }
        return altTextByFilename
    }

    /// Validates raw `.rtfd` package members carried by an export (`RichText/<name>.rtfd/*` in a
    /// `.devtype` package or `.devtype.zip`) with the same member rules as a package on disk.
    public static func prepareDocument(fromPackageEntries rawEntries: [String: Data]) throws -> PreparedDocument {
        var entries: [String: Data] = [:]
        var totalBytes = 0
        var attachmentCount = 0
        for (name, data) in rawEntries.sorted(by: { $0.key < $1.key }) {
            try validateChildFileName(name)
            try validateMemberBytes(
                name: name,
                data: data,
                totalBytes: &totalBytes,
                attachmentCount: &attachmentCount
            )
            entries[name] = data
        }
        guard entries[rtfBodyFileName] != nil else { throw StoreError.missingRTFBody }
        guard let attributed = buildAttributedString(fromValidatedEntries: entries) else {
            throw StoreError.invalidDocument("Could not decode validated RTFD package")
        }
        return PreparedDocument(
            entries: entries,
            plainTextFallback: RTFDRichTextCompiler.plainTextFallback(from: attributed)
        )
    }

    /// The validated members of a managed package, for export. Throws when the package is
    /// missing, evicted, outside the store, or fails validation.
    public func exportEntries(forRTFDPath path: String) throws -> [String: Data] {
        guard let url = containedURL(forRTFDPath: path) else { throw StoreError.unsafeWrapper(path) }
        return try Self.readValidatedEntries(fromPackageAt: url)
    }

    /// True for a single managed package name (`<name>.rtfd`) that is safe as a path component.
    public static func isSafePackageName(_ name: String) -> Bool {
        !name.isEmpty
            && !name.hasPrefix(".")
            && !name.contains("/")
            && !name.contains("\\")
            && !name.contains("\0")
            && !name.contains("..")
            && (name as NSString).pathExtension.lowercased() == packageExtension
    }

    /// Validates an `NSFileWrapper` representing an `.rtfd` directory bundle.
    static func validateFileWrapper(_ wrapper: FileWrapper) throws -> [String: Data] {
        guard wrapper.isDirectory, !wrapper.isSymbolicLink, let children = wrapper.fileWrappers else {
            throw StoreError.unsafeWrapper("root")
        }

        var entries: [String: Data] = [:]
        var totalBytes = 0
        var attachmentCount = 0

        for (rawName, child) in children.sorted(by: { $0.key < $1.key }) {
            try validateChildFileName(rawName)
            guard child.isRegularFile, !child.isSymbolicLink, !child.isDirectory else {
                throw StoreError.unsafeWrapper(rawName)
            }
            guard let data = child.regularFileContents else {
                throw StoreError.invalidDocument(rawName)
            }
            try validateMemberBytes(
                name: rawName,
                data: data,
                totalBytes: &totalBytes,
                attachmentCount: &attachmentCount
            )
            entries[rawName] = data
        }

        guard entries[Self.rtfBodyFileName] != nil else {
            throw StoreError.missingRTFBody
        }
        return entries
    }

    /// Reads and validates an `.rtfd` package directory from disk using `O_NOFOLLOW`
    /// and `fstat` on every entry, preventing symlink traversal and arbitrary file wrappers.
    static func readValidatedEntries(fromPackageAt packageURL: URL) throws -> [String: Data] {
        guard packageURL.isFileURL else {
            throw StoreError.invalidDocument("non-file URL")
        }

        var dirInfo = stat()
        guard lstat(packageURL.path, &dirInfo) == 0 else {
            throw StoreError.invalidDocument(packageURL.lastPathComponent)
        }
        guard (dirInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw StoreError.unsafeWrapper(packageURL.lastPathComponent)
        }

        let fm = FileManager.default
        let names: [String]
        do {
            names = try fm.contentsOfDirectory(atPath: packageURL.path).sorted()
        } catch {
            throw StoreError.invalidDocument(error.localizedDescription)
        }

        var entries: [String: Data] = [:]
        var totalBytes = 0
        var attachmentCount = 0

        for name in names {
            if ImageAttachmentStore.logicalFileName(fromUbiquitousPlaceholder: name) != nil {
                throw StoreError.invalidDocument("evicted iCloud member: \(name)")
            }
            try validateChildFileName(name)
            let childURL = packageURL.appendingPathComponent(name, isDirectory: false)
            let cap: Int
            if name == Self.rtfBodyFileName {
                cap = maxRTFBytes
            } else if name == Self.altTextManifestFileName {
                cap = maxAltTextManifestBytes
            } else {
                cap = ImageAttachmentStore.maxImportedImageBytes
            }
            let data = try readBoundedRegularFile(at: childURL, maxBytes: cap, name: name)
            try validateMemberBytes(
                name: name,
                data: data,
                totalBytes: &totalBytes,
                attachmentCount: &attachmentCount
            )
            entries[name] = data
        }

        guard entries[Self.rtfBodyFileName] != nil else {
            throw StoreError.missingRTFBody
        }
        return entries
    }

    private static func validateChildFileName(_ name: String) throws {
        guard !name.isEmpty,
              !name.hasPrefix("."),
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains("\0"),
              !name.contains("..") else {
            throw StoreError.unsafeWrapper(name)
        }
    }

    private static func validateMemberBytes(
        name: String,
        data: Data,
        totalBytes: inout Int,
        attachmentCount: inout Int
    ) throws {
        if name == rtfBodyFileName {
            guard data.count <= maxRTFBytes else {
                throw StoreError.oversizedDocument("\(rtfBodyFileName) exceeds \(maxRTFBytes) bytes")
            }
        } else if name == altTextManifestFileName {
            guard data.count <= maxAltTextManifestBytes else {
                throw StoreError.oversizedDocument("\(altTextManifestFileName) exceeds \(maxAltTextManifestBytes) bytes")
            }
            guard (try? JSONDecoder().decode([String: String].self, from: data)) != nil else {
                throw StoreError.invalidDocument(name)
            }
        } else {
            attachmentCount += 1
            guard attachmentCount <= maxAttachmentCount else {
                throw StoreError.oversizedDocument("attachment count exceeds \(maxAttachmentCount)")
            }
            let ext = (name as NSString).pathExtension.lowercased()
            guard ImageAttachmentStore.supportedExtensions.contains(ext) else {
                throw StoreError.unsupportedAttachment(name)
            }
            guard data.count <= ImageAttachmentStore.maxImportedImageBytes else {
                throw StoreError.attachmentValidationFailed(.oversizedImage(name))
            }
            do {
                try ImageAttachmentStore.validateDecodedImageSize(data, sourceDescription: name)
            } catch let error as ImageAttachmentStore.StoreError {
                throw StoreError.attachmentValidationFailed(error)
            } catch {
                throw StoreError.invalidDocument(name)
            }
            guard NSImage(data: data) != nil else {
                throw StoreError.attachmentValidationFailed(.unreadableImage(name))
            }
        }

        guard totalBytes <= maxPackageBytes - data.count else {
            throw StoreError.oversizedDocument("package exceeds \(maxPackageBytes) bytes")
        }
        totalBytes += data.count
    }

    private static func readBoundedRegularFile(at url: URL, maxBytes: Int, name: String) throws -> Data {
        guard maxBytes >= 0 else { throw StoreError.oversizedDocument(name) }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw StoreError.unsafeWrapper(name)
            }
            throw StoreError.invalidDocument(name)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw StoreError.invalidDocument(name)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw StoreError.unsafeWrapper(name)
        }
        guard info.st_size >= 0, info.st_size <= Int64(maxBytes) else {
            if name == Self.rtfBodyFileName || name == Self.altTextManifestFileName {
                throw StoreError.oversizedDocument(name)
            }
            throw StoreError.attachmentValidationFailed(.oversizedImage(name))
        }

        let readLimit = maxBytes == Int.max ? Int.max : maxBytes + 1
        var data = Data()
        do {
            while data.count < readLimit {
                let remaining = readLimit - data.count
                let chunkSize = min(65_536, remaining)
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    break
                }
                data.append(chunk)
            }
        } catch {
            throw StoreError.invalidDocument(name)
        }

        guard data.count <= maxBytes else {
            if name == Self.rtfBodyFileName || name == Self.altTextManifestFileName {
                throw StoreError.oversizedDocument(name)
            }
            throw StoreError.attachmentValidationFailed(.oversizedImage(name))
        }
        return data
    }

    /// Validates and persists `attributedString` as a new `<UUID>.rtfd` package.
    @discardableResult
    public func save(attributedString: NSAttributedString) throws -> String {
        let prepared = try Self.prepareDocument(from: attributedString)
        return try save(prepared: prepared)
    }

    /// Persists a previously validated `PreparedDocument` atomically as a `<UUID>.rtfd` package.
    @discardableResult
    public func save(prepared: PreparedDocument) throws -> String {
        guard prepared.totalBytes <= Self.maxPackageBytes else {
            throw StoreError.oversizedDocument("\(prepared.totalBytes) bytes")
        }
        guard prepared.entries[Self.rtfBodyFileName] != nil else {
            throw StoreError.missingRTFBody
        }

        let directory = resolvedDirectory()
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw StoreError.saveFailed(directory.path)
        }

        let fileName = "\(UUID().uuidString).\(Self.packageExtension)"
        let stagingName = ".tmp-\(UUID().uuidString).\(Self.packageExtension)"
        let stagingURL = directory.appendingPathComponent(stagingName, isDirectory: true)
        let targetURL = directory.appendingPathComponent(fileName, isDirectory: true)

        do {
            try fm.createDirectory(at: stagingURL, withIntermediateDirectories: true)
            for (name, bytes) in prepared.entries.sorted(by: { $0.key < $1.key }) {
                let memberURL = stagingURL.appendingPathComponent(name, isDirectory: false)
                try bytes.write(to: memberURL, options: .atomic)
            }
            try fm.moveItem(at: stagingURL, to: targetURL)
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw StoreError.saveFailed(targetURL.path)
        }
        return fileName
    }

    /// Resolves a managed `.rtfd` package URL inside `directory` (or the active primary store).
    public func resolvedPackageURL(forRTFDPath path: String, in directory: URL? = nil) -> URL? {
        containedURL(forRTFDPath: path, in: directory)
    }

    /// Loads and validates an `.rtfd` package from the store by its managed file name.
    /// Triggers non-blocking iCloud materialization if the package or any member is evicted.
    public func loadAttributedString(path: String, in directory: URL? = nil) -> NSAttributedString? {
        guard !path.isEmpty, let url = containedURL(forRTFDPath: path, in: directory) else { return nil }
        if let loaded = Self.loadValidatedAttributedString(at: url) {
            return loaded
        }
        triggerPackageMaterializationIfNeeded(at: url, rtfdPath: path)
        return nil
    }

    /// Returns whether a materialized `.rtfd` package directory currently exists on disk.
    public func packageExists(path: String, in directory: URL? = nil) -> Bool {
        guard !path.isEmpty, let url = containedURL(forRTFDPath: path, in: directory) else { return false }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Returns whether `path` is currently represented by an evicted iCloud `.icloud` placeholder.
    public func isPackageEvicted(path: String) -> Bool {
        guard !path.isEmpty, let url = containedURL(forRTFDPath: path) else { return false }
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            return !Self.evictedMemberURLs(inPackageAt: url).isEmpty
        }
        let placeholder = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")
        return fm.fileExists(atPath: placeholder.path)
    }

    func loadAttributedStringThrowing(path: String) throws -> NSAttributedString {
        guard !path.isEmpty, let url = containedURL(forRTFDPath: path) else {
            throw StoreError.unsafeWrapper(path)
        }
        let entries = try Self.readValidatedEntries(fromPackageAt: url)
        guard let attributed = Self.buildAttributedString(fromValidatedEntries: entries) else {
            throw StoreError.invalidDocument("Could not decode validated RTFD package")
        }
        return attributed
    }

    /// Loads and validates an `.rtfd` package at `url` through `O_NOFOLLOW` + ImageIO bounds.
    public static func loadValidatedAttributedString(at packageURL: URL) -> NSAttributedString? {
        guard let entries = try? readValidatedEntries(fromPackageAt: packageURL) else {
            return nil
        }
        return buildAttributedString(fromValidatedEntries: entries)
    }

    static func buildAttributedString(fromValidatedEntries entries: [String: Data]) -> NSAttributedString? {
        var wrappers: [String: FileWrapper] = [:]
        for (name, data) in entries where name != Self.altTextManifestFileName {
            let child = FileWrapper(regularFileWithContents: data)
            child.preferredFilename = name
            wrappers[name] = child
        }
        let dirWrapper = FileWrapper(directoryWithFileWrappers: wrappers)
        guard let decoded = NSAttributedString(rtfdFileWrapper: dirWrapper, documentAttributes: nil) else {
            return nil
        }
        guard let manifestData = entries[Self.altTextManifestFileName],
              let altTextByFilename = try? JSONDecoder().decode([String: String].self, from: manifestData),
              !altTextByFilename.isEmpty else {
            return decoded
        }
        let mutable = NSMutableAttributedString(attributedString: decoded)
        let fullRange = NSRange(location: 0, length: mutable.length)
        mutable.enumerateAttribute(.attachment, in: fullRange, options: []) { value, range, _ in
            guard let attachment = value as? NSTextAttachment,
                  let filename = attachment.fileWrapper?.preferredFilename ?? attachment.fileWrapper?.filename,
                  let customAlt = altTextByFilename[filename]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !customAlt.isEmpty else {
                return
            }
            let displayed = Self.attachmentWithDisplayImage(attachment)
            displayed.image?.accessibilityDescription = customAlt
            mutable.addAttribute(.attachment, value: displayed, range: range)
            mutable.addAttribute(.toolTip, value: customAlt, range: range)
        }
        return mutable
    }

    /// `attachment` with a readable `image`, keeping its file wrapper untouched.
    public static func attachmentWithDisplayImage(_ attachment: NSTextAttachment) -> NSTextAttachment {
        guard attachment.image == nil,
              let wrapper = attachment.fileWrapper,
              let data = wrapper.regularFileContents else {
            return attachment
        }
        let preserving = SourcePreservingTextAttachment(fileWrapper: wrapper)
        preserving.bounds = attachment.bounds
        preserving.image = NSImage(data: data)
        return preserving
    }

    // MARK: - Deletion & Orphan Collection

    public func deletePackage(path: String) {
        _ = deletePackageReportingResult(path: path)
    }

    enum DeletionResult: Equatable {
        case removed
        case failed
    }

    @discardableResult
    func deletePackageReportingResult(path: String) -> DeletionResult {
        guard !path.isEmpty, !path.hasPrefix("/") else { return .failed }
        guard let url = containedURL(forRTFDPath: path) else {
            DevTypeLog.store.error(
                "[Store] Refused to delete RTFD package outside store \(DevTypeLog.publicPathMetadata(path), privacy: .public)"
            )
            return .failed
        }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try removeItemAtURL(url)
            }
            return .removed
        } catch {
            return .failed
        }
    }

    @discardableResult
    public func collectOrphans(
        liveReferencedPaths: Set<String>,
        backupReferencedPaths: Set<String> = [],
        dryRun: Bool = false,
        modifiedBefore cutoff: Date? = nil
    ) -> OrphanCollectionReport {
        let directory = resolvedDirectory()
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else {
            return OrphanCollectionReport()
        }

        var liveNames = Set<String>()
        for path in liveReferencedPaths where !path.isEmpty && !path.hasPrefix("/") {
            liveNames.insert((path as NSString).lastPathComponent)
        }
        var backupNames = Set<String>()
        for path in backupReferencedPaths where !path.isEmpty && !path.hasPrefix("/") {
            backupNames.insert((path as NSString).lastPathComponent)
        }

        var removed: [String] = []
        var protectedByBackups: [String] = []
        var failedRemovals = 0
        var lastFailure: Error?

        for name in names {
            guard !name.hasPrefix(".") else { continue }
            guard (name as NSString).pathExtension.lowercased() == Self.packageExtension else { continue }
            if liveNames.contains(name) { continue }
            if backupNames.contains(name) {
                protectedByBackups.append(name)
                continue
            }
            let itemURL = directory.appendingPathComponent(name, isDirectory: true)
            if let cutoff {
                let modified = (try? itemURL
                    .resourceValues(forKeys: [.contentModificationDateKey]))?
                                    .contentModificationDate
                guard let modified, modified < cutoff else { continue }
            }
            if dryRun {
                removed.append(name)
                continue
            }
            do {
                try removeItemAtURL(itemURL)
                removed.append(name)
            } catch {
                failedRemovals += 1
                lastFailure = error
            }
        }

        if let lastFailure {
            PersistedFileLoader.report(
                "[Store] Failed to remove \(failedRemovals) orphaned RTFD package(s) \(DevTypeLog.errorMetadata(lastFailure))"
            )
        }
        if !removed.isEmpty && !dryRun {
            DevTypeLog.store.notice(
                "[Store] Collected \(removed.count, privacy: .public) orphaned RTFD package(s)"
            )
        }

        return OrphanCollectionReport(
            removed: removed.sorted(),
            protectedByBackups: protectedByBackups.sorted()
        )
    }

    @discardableResult
    public func collectOrphans(for groups: [SnippetGroup], dryRun: Bool = false) -> [String] {
        let referenced = Set(groups.flatMap(\.snippets).map(\.rtfdPath).filter { !$0.isEmpty })
        return collectOrphans(liveReferencedPaths: referenced, dryRun: dryRun).removed
    }
}
