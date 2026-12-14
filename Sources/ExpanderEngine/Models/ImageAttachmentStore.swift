import AppKit
import Darwin
import Foundation
import ImageIO

/// Persistent storage for snippet image attachments.
///
/// Images are copied into a dedicated `Images/` directory next to the snippet
/// store so snippets stay self-contained (Espanso `image_path` targets and
/// user-picked files are duplicated, not referenced). `SnippetModel.imagePath`
/// stores just the file name inside this directory; absolute paths are passed
/// through for backwards compatibility.
///
/// §3.7: the directory is resolved **on every access** from
/// `SnippetStore.activeLibraryDirectory`. It used to be captured once in `init`,
/// and because this is a singleton that meant the very first access froze it at
/// the default local Application Support path forever — so after
/// `saveSnippetsAs(toDirectory:)` moved the library into iCloud, snippets synced
/// but images did not, and every image snippet was broken on a second Mac.
public final class ImageAttachmentStore {
    public static let shared = ImageAttachmentStore()

    /// §3.7: posted after the store starts pointing at a new directory.
    /// `userInfo["directory"]` holds the new `URL`.
    public static let didChangeDirectoryNotification = Notification.Name("devtype.imageStore.didChangeDirectory")

    public enum StoreError: LocalizedError, Equatable {
        case unreadableImage(String)
        case unsupportedImageType(String)
        /// §hardening: the payload exceeded `maxImportedImageBytes`. Sources come
        /// from untrusted imports (Espanso `image_path`), so a multi-GB "image" is
        /// refused before it is decoded or copied.
        case oversizedImage(String)
        case oversizedImageDimensions
        case saveFailed(String)

        public var errorDescription: String? {
            switch self {
            case .unreadableImage(let p): return "Could not read image: \(p)"
            case .unsupportedImageType(let ext): return "Unsupported image type: \(ext)"
            case .oversizedImage(let p): return "Image exceeds the \(maxImportedImageBytes / 1_000_000) MB attachment limit: \(p)"
            case .oversizedImageDimensions:
                return "Image dimensions, frames, or decode work exceed the attachment limits."
            case .saveFailed(let p): return "Could not save image to: \(p)"
            }
        }
    }

    /// Extensions we accept when attaching/importing images.
    public static let supportedExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "tiff", "bmp", "webp", "heic"]

    /// §hardening: hard ceiling on the byte size of an image accepted into the
    /// store, for both file imports (`importImage(from:)`) and raw payloads
    /// (`save(data:)`). The source of an import is dictated by untrusted configs,
    /// so the size is stat'ed *before* any decode/copy work happens.
    ///
    /// Deliberately a mutable `internal static var`: production code must treat
    /// it as a constant; only tests lower it (`@testable`) to exercise the
    /// refusal path without writing multi-GB fixtures.
    internal static var maxImportedImageBytes = 25 * 1024 * 1024
    /// Metadata-first decode bounds. Compressed byte size alone is insufficient:
    /// a tiny PNG/TIFF header can claim a bitmap large enough to exhaust memory
    /// when AppKit decodes it.
    internal static let maxImportedImageDimension = 16_384
    /// Mutable only so tests can exercise the pixel branch with a tiny valid
    /// image; production treats this as a constant like the byte ceiling above.
    internal static var maxImportedImagePixels = 64 * 1024 * 1024
    /// Multi-image containers are parsed by AppKit as one attachment. Bound both
    /// their metadata walk and their aggregate decoded pixel work. The aggregate
    /// budget is twice the per-frame ceiling: 128 megapixels in production.
    internal static let maxImportedImageFrameCount = 512
    internal static var maxImportedImageAggregatePixels: Int {
        guard maxImportedImagePixels <= Int.max / 2 else { return Int.max }
        return maxImportedImagePixels * 2
    }

    /// Validated, value-semantic attachment payload used by import previews.
    /// Holding this value performs no persistent write; a confirmed library
    /// commit promotes it with `save(prepared:)` and can roll that write back.
    internal struct PreparedImage: Equatable {
        let data: Data
        let preferredExtension: String

        /// Suppresses the memberwise init so unvalidated bytes cannot be wrapped outside this file.
        fileprivate init(data: Data, preferredExtension: String) {
            self.data = data
            self.preferredExtension = preferredExtension
        }
    }

    /// Report returned by `adoptLibraryLocation` / `migrateImages` so relocation
    /// callers can surface evicted or failed image copies instead of silently dropping them.
    public struct ImageMigrationReport: Equatable {
        public let copiedCount: Int
        public let failedNames: [String]
        public let evictedNames: [String]
        public let errorMessage: String?

        public var succeeded: Bool {
            failedNames.isEmpty && evictedNames.isEmpty && errorMessage == nil
        }

        public static let empty = ImageMigrationReport(
            copiedCount: 0,
            failedNames: [],
            evictedNames: [],
            errorMessage: nil
        )
    }

    /// Dedicated background queue for requesting iCloud materialization of evicted
    /// image attachments without blocking snippet expansion.
    private static let ubiquitousDownloadQueue = DispatchQueue(
        label: "devtype.imagestore.ubiquitous-download",
        qos: .utility
    )

    /// §3.7: returned by `url(forImagePath:)` when the path fails containment
    /// validation. Deterministic, inside the store, and can never exist — callers
    /// fail closed instead of reaching outside the store.
    private static let rejectedPathPlaceholder = ".devtype-invalid-image-path"

    private let lock = NSLock()
    /// Pinned at construction (tests, importers). When set, the store never
    /// follows the library location.
    private let explicitDirectory: URL?
    private let removeItemAtURL: (URL) throws -> Void
    private let startDownloadingUbiquitousItem: (URL) throws -> Void
    /// Last directory adopted via `adoptLibraryLocation`.
    private var overrideDirectory: URL?

    /// - Parameter directory: override for tests; defaults to the Images folder
    ///   beside the active snippet store (or `DEVTYPE_STORE_DIR/Images`).
    public init(directory: URL? = nil) {
        self.explicitDirectory = directory
        self.removeItemAtURL = { try FileManager.default.removeItem(at: $0) }
        self.startDownloadingUbiquitousItem = { try FileManager.default.startDownloadingUbiquitousItem(at: $0) }
    }

    /// Fault-injection seam for transactional import cleanup tests. Production
    /// callers keep using the source-compatible public initializer above.
    internal init(
        directory: URL? = nil,
        removeItemAtURL: @escaping (URL) throws -> Void
    ) {
        self.explicitDirectory = directory
        self.removeItemAtURL = removeItemAtURL
        self.startDownloadingUbiquitousItem = { try FileManager.default.startDownloadingUbiquitousItem(at: $0) }
    }

    /// Test seam for observing/injecting iCloud download requests on evicted images.
    internal static func makeForTesting(
        directory: URL? = nil,
        startDownloadingUbiquitousItem: @escaping (URL) throws -> Void
    ) -> ImageAttachmentStore {
        ImageAttachmentStore(
            directory: directory,
            removeItemAtURL: { try FileManager.default.removeItem(at: $0) },
            startDownloadingUbiquitousItem: startDownloadingUbiquitousItem
        )
    }

    private init(
        directory: URL?,
        removeItemAtURL: @escaping (URL) throws -> Void,
        startDownloadingUbiquitousItem: @escaping (URL) throws -> Void
    ) {
        self.explicitDirectory = directory
        self.removeItemAtURL = removeItemAtURL
        self.startDownloadingUbiquitousItem = startDownloadingUbiquitousItem
    }

    public var imagesDirectory: URL { resolvedDirectory() }

    /// §3.7: resolution order — pinned directory, adopted directory, environment
    /// override, active library location, default local support directory.
    private func resolvedDirectory() -> URL {
        lock.lock()
        let pinned = explicitDirectory
        let adopted = overrideDirectory
        lock.unlock()

        if let pinned { return pinned }
        if let adopted { return adopted }
        if let env = ProcessInfo.processInfo.environment[SnippetStore.storeDirEnvKey], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
                .appendingPathComponent("Images", isDirectory: true)
        }
        if let active = SnippetStore.activeLibraryDirectory {
            return active.appendingPathComponent("Images", isDirectory: true)
        }
        return SnippetStore.defaultLocalSupportDirectory
            .appendingPathComponent("Images", isDirectory: true)
    }

    /// §3.7: point the store at the directory beside `libraryFileURL` (or inside a
    /// `.snippetslibrary` package), copying any images that lived beside the previous
    /// library via `NSFileCoordinator` when `migrateImages` is `true`. Called by
    /// `SnippetStore.relocate` so images follow the library to and from iCloud.
    /// A store constructed with an explicit directory ignores this.
    @discardableResult
    public func adoptLibraryLocation(
        _ libraryFileURL: URL,
        migratingFrom oldImagesDirectory: URL? = nil,
        migrateImages shouldMigrate: Bool = true
    ) -> ImageMigrationReport {
        let target = SnippetLibraryPackage.imagesDirectoryURL(for: libraryFileURL)
        let previous = oldImagesDirectory ?? resolvedDirectory()

        lock.lock()
        let isPinned = explicitDirectory != nil
        if !isPinned { overrideDirectory = target }
        lock.unlock()
        guard !isPinned else { return .empty }

        let report: ImageMigrationReport
        if shouldMigrate, previous.standardizedFileURL.path != target.standardizedFileURL.path {
            report = migrateImages(from: previous, to: target)
        } else {
            report = .empty
        }

        NotificationCenter.default.post(
            name: Self.didChangeDirectoryNotification,
            object: self,
            userInfo: ["directory": target]
        )
        return report
    }

    /// Copies (never moves) images under `NSFileCoordinator` so iCloud materializes
    /// package/directory contents and the previous location keeps working as a fallback
    /// if the relocation is later undone. Reports evicted `.icloud` placeholders and
    /// copy failures back to the caller instead of silently dropping them.
    internal func migrateImages(from source: URL, to target: URL) -> ImageMigrationReport {
        let fm = FileManager.default
        let sourceParent = source.deletingLastPathComponent()
        let isFromPackage = SnippetLibraryPackage.isPackageURL(sourceParent)
        let coordinatedReadURL = isFromPackage ? sourceParent : source
        guard fm.fileExists(atPath: coordinatedReadURL.path) else {
            return .empty
        }

        var report = ImageMigrationReport.empty
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(
            readingItemAt: coordinatedReadURL,
            options: [],
            error: &coordinationError
        ) { actualReadURL in
            let actualSource = isFromPackage
                ? actualReadURL.appendingPathComponent(SnippetLibraryPackage.imagesDirectoryName, isDirectory: true)
                : actualReadURL
            guard fm.fileExists(atPath: actualSource.path) else {
                report = .empty
                return
            }

            let names: [String]
            do {
                names = try fm.contentsOfDirectory(atPath: actualSource.path).sorted()
            } catch {
                DevTypeLog.store.error(
                    "[Store] Could not list image directory \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                report = ImageMigrationReport(
                    copiedCount: 0,
                    failedNames: [],
                    evictedNames: [],
                    errorMessage: "Could not read image attachments: \(error.localizedDescription)"
                )
                return
            }
            guard !names.isEmpty else {
                report = .empty
                return
            }

            do {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
            } catch {
                DevTypeLog.store.error(
                    "[Store] Could not create image directory \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                report = ImageMigrationReport(
                    copiedCount: 0,
                    failedNames: [],
                    evictedNames: [],
                    errorMessage: "Could not create destination Images folder: \(error.localizedDescription)"
                )
                return
            }

            var copied = 0
            var failedNames: [String] = []
            var evictedNames: [String] = []
            var lastErrorDescription: String?

            for name in names {
                if let originalName = SnippetLibraryPackage.evictedOriginalName(forPlaceholder: name) {
                    let originalURL = actualSource.appendingPathComponent(originalName)
                    try? self.startDownloadingUbiquitousItem(originalURL)
                    evictedNames.append(originalName)
                    continue
                }
                guard !name.hasPrefix(".") else { continue }
                let destination = target.appendingPathComponent(name)
                guard !fm.fileExists(atPath: destination.path) else { continue }
                do {
                    try fm.copyItem(at: actualSource.appendingPathComponent(name), to: destination)
                    copied += 1
                } catch {
                    failedNames.append(name)
                    lastErrorDescription = error.localizedDescription
                    DevTypeLog.store.error(
                        "[Store] Could not migrate image \(DevTypeLog.errorMetadata(error), privacy: .public)"
                    )
                }
            }

            var messages: [String] = []
            if !evictedNames.isEmpty {
                messages.append(
                    "Evicted iCloud image(s) were not downloaded yet (\(evictedNames.joined(separator: ", "))). Download has been requested."
                )
            }
            if !failedNames.isEmpty {
                let detail = lastErrorDescription ?? "copy failed"
                messages.append("Could not copy \(failedNames.count) image attachment(s): \(detail)")
            }
            let errorMessage = messages.isEmpty ? nil : messages.joined(separator: " ")

            DevTypeLog.store.notice(
                "[Store] Migrated \(copied, privacy: .public) image attachment(s) \(DevTypeLog.publicPathMetadata(target.path), privacy: .public)"
            )
            report = ImageMigrationReport(
                copiedCount: copied,
                failedNames: failedNames,
                evictedNames: evictedNames,
                errorMessage: errorMessage
            )
        }

        if let coordinationError {
            DevTypeLog.store.error(
                "[Store] File coordination failed while migrating images \(DevTypeLog.errorMetadata(coordinationError), privacy: .public)"
            )
            return ImageMigrationReport(
                copiedCount: 0,
                failedNames: [],
                evictedNames: [],
                errorMessage: "Could not coordinate image migration: \(coordinationError.localizedDescription)"
            )
        }
        return report
    }

    /// Copies an image file into the store. Returns the stored file name.
    ///
    /// §hardening: the source is stat'ed first and refused above
    /// `maxImportedImageBytes` — before `NSImage` decoding or any copy, so an
    /// untrusted `image_path` cannot make the importer read a payload bomb.
    @discardableResult
    public func importImage(from sourceURL: URL) throws -> String {
        try importImage(
            from: sourceURL,
            inspectMetadata: Self.defaultInspectMetadata,
            decode: Self.defaultDecodeImage
        )
    }

    @discardableResult
    internal func importImage(
        from sourceURL: URL,
        inspectMetadata: (Data, String) throws -> Void,
        decode: (Data) -> NSImage?
    ) throws -> String {
        try save(prepared: try prepareImage(
            from: sourceURL,
            inspectMetadata: inspectMetadata,
            decode: decode
        ))
    }

    /// Reads and validates an attachment without touching the persistent image
    /// directory. The bounded read closes the stat/read race in which a source
    /// could grow after the initial size check.
    internal func prepareImage(from sourceURL: URL) throws -> PreparedImage {
        try prepareImage(
            from: sourceURL,
            inspectMetadata: Self.defaultInspectMetadata,
            decode: Self.defaultDecodeImage
        )
    }

    internal func prepareImage(
        from sourceURL: URL,
        inspectMetadata: (Data, String) throws -> Void,
        decode: (Data) -> NSImage?
    ) throws -> PreparedImage {
        let ext = sourceURL.pathExtension.lowercased()
        guard Self.supportedExtensions.contains(ext) else {
            throw StoreError.unsupportedImageType(ext.isEmpty ? sourceURL.lastPathComponent : ext)
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
        guard attributes?[.type] as? FileAttributeType == .typeRegular else {
            throw StoreError.unreadableImage(sourceURL.path)
        }
        let byteCount = (attributes?[.size] as? Int64) ?? 0
        guard byteCount <= Self.maxImportedImageBytes else {
            throw StoreError.oversizedImage(sourceURL.path)
        }

        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: sourceURL)
            defer { try? handle.close() }
            data = try handle.read(upToCount: Self.maxImportedImageBytes + 1) ?? Data()
        } catch {
            throw StoreError.unreadableImage(sourceURL.path)
        }
        guard data.count <= Self.maxImportedImageBytes else {
            throw StoreError.oversizedImage(sourceURL.path)
        }
        let normalized = try acceptImagePayload(
            data,
            preferredExtension: ext,
            sourceDescription: sourceURL.path,
            inspectMetadata: inspectMetadata,
            decode: decode
        )
        return PreparedImage(data: data, preferredExtension: normalized)
    }

    @discardableResult
    internal func save(prepared: PreparedImage) throws -> String {
        // The ceiling is mutable and can drop between prepare and commit. Refuse the
        // write without walking metadata or decoding again.
        guard prepared.data.count <= Self.maxImportedImageBytes else {
            throw StoreError.oversizedImage("\(prepared.data.count) bytes")
        }
        return try writeImageBytes(prepared.data, preferredExtension: prepared.preferredExtension)
    }

    /// Writes raw image data into the store. Returns the stored file name.
    @discardableResult
    public func save(data: Data, preferredExtension: String = "png") throws -> String {
        try save(
            data: data,
            preferredExtension: preferredExtension,
            inspectMetadata: Self.defaultInspectMetadata,
            decode: Self.defaultDecodeImage
        )
    }

    @discardableResult
    internal func save(
        data: Data,
        preferredExtension: String = "png",
        inspectMetadata: (Data, String) throws -> Void,
        decode: (Data) -> NSImage?
    ) throws -> String {
        let ext = try acceptImagePayload(
            data,
            preferredExtension: preferredExtension,
            sourceDescription: "\(data.count) bytes",
            inspectMetadata: inspectMetadata,
            decode: decode
        )
        return try writeImageBytes(data, preferredExtension: ext)
    }

    private static func defaultInspectMetadata(_ data: Data, _ sourceDescription: String) throws {
        try validateDecodedImageSize(data, sourceDescription: sourceDescription)
    }

    private static func defaultDecodeImage(_ data: Data) -> NSImage? {
        NSImage(data: data)
    }

    /// Extension, byte cap, ImageIO metadata, then AppKit decode. Metadata failure
    /// throws before `decode` runs.
    private func acceptImagePayload(
        _ data: Data,
        preferredExtension: String,
        sourceDescription: String,
        inspectMetadata: (Data, String) throws -> Void,
        decode: (Data) -> NSImage?
    ) throws -> String {
        let ext = preferredExtension.lowercased()
        guard Self.supportedExtensions.contains(ext) else {
            throw StoreError.unsupportedImageType(ext)
        }
        guard data.count <= Self.maxImportedImageBytes else {
            throw StoreError.oversizedImage(sourceDescription)
        }
        try inspectMetadata(data, sourceDescription)
        guard decode(data) != nil else {
            throw StoreError.unreadableImage(sourceDescription)
        }
        return ext
    }

    private func writeImageBytes(_ data: Data, preferredExtension: String) throws -> String {
        let directory = resolvedDirectory()
        try ensureDirectory(directory)
        let fileName = "\(UUID().uuidString).\(preferredExtension)"
        let target = directory.appendingPathComponent(fileName)
        do {
            try data.write(to: target, options: .atomic)
        } catch {
            throw StoreError.saveFailed(target.path)
        }
        return fileName
    }

    private static func normalizedPathComponents(of url: URL) -> [String] {
        var parts = (url.standardizedFileURL.path as NSString).pathComponents
        if parts.count > 1, parts.last == "/" {
            parts.removeLast()
        }
        return parts
    }

    /// Strictly store-confined resolution for managed attachments.
    ///
    /// Rejects absolute paths, a leading backslash (a Windows-rooted path from an imported
    /// config), traversal segments, NUL bytes, and any symlink or intermediate directory
    /// symlink inside or escaping the canonical `Images/` directory. Used by destructive,
    /// duplication, and export paths. An interior backslash is not a separator on macOS: it is
    /// an ordinary character in one file name inside the store, and the exporter writes such a
    /// file under a sanitized name rather than refusing the whole export.
    public func containedURL(forImagePath path: String) -> URL? {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.hasPrefix("\\"),
              !path.contains("\0"),
              !path.contains("..") else {
            return nil
        }

        let storeRoot = resolvedDirectory().standardizedFileURL
        let candidate = storeRoot.appendingPathComponent(path).standardizedFileURL
        let storeParts = Self.normalizedPathComponents(of: storeRoot)
        let candidateParts = Self.normalizedPathComponents(of: candidate)
        guard candidateParts.count > storeParts.count,
              Array(candidateParts.prefix(storeParts.count)) == storeParts else {
            return nil
        }

        let canonicalRoot = storeRoot.resolvingSymlinksInPath().standardizedFileURL
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootParts = Self.normalizedPathComponents(of: canonicalRoot)
        let resolvedParts = Self.normalizedPathComponents(of: resolvedCandidate)
        guard resolvedParts.count > canonicalRootParts.count,
              Array(resolvedParts.prefix(canonicalRootParts.count)) == canonicalRootParts else {
            return nil
        }

        // Walk each relative component inside `canonicalRoot` with `lstat` so
        // dangling symlinks (which `resolvingSymlinksInPath()` does not expand)
        // and intra-store symlinks are also rejected.
        var probe = canonicalRoot
        for component in candidateParts.dropFirst(storeParts.count) {
            probe.appendPathComponent(component)
            var info = stat()
            if lstat(probe.path, &info) == 0 {
                if (info.st_mode & S_IFMT) == S_IFLNK {
                    return nil
                }
            } else if errno == ENOENT {
                break
            } else {
                return nil
            }
        }

        return resolvedCandidate
    }

    /// §3.7: containment-checked resolution for read-only display and paste callers.
    /// Relative paths are strictly confined via `containedURL(forImagePath:)`.
    /// Legacy absolute paths are restricted to existing regular files with supported
    /// image extensions (rejecting symlinks and non-regular files) and must never be
    /// used by deletion, duplication, or export.
    public func resolvedURL(forImagePath path: String) -> URL? {
        guard !path.isEmpty, !path.contains("\0") else { return nil }
        if path.hasPrefix("/") {
            guard !path.contains("\\"),
                  !(path as NSString).pathComponents.contains("..") else {
                return nil
            }
            let candidate = URL(fileURLWithPath: path)
            let ext = candidate.pathExtension.lowercased()
            guard Self.supportedExtensions.contains(ext) else { return nil }
            var info = stat()
            guard lstat(candidate.path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG else {
                return nil
            }
            return candidate
        }
        return containedURL(forImagePath: path)
    }

    /// Resolves a stored `imagePath` (file name) to a file URL.
    /// Absolute paths pass through untouched.
    public func url(forImagePath path: String) -> URL {
        if let resolved = resolvedURL(forImagePath: path) { return resolved }
        return resolvedDirectory().appendingPathComponent(Self.rejectedPathPlaceholder)
    }

    /// Loads an image from a file URL through the bounded descriptor, byte-cap,
    /// and ImageIO metadata-validation path. Returns `nil` for symlinks,
    /// non-regular files (e.g. FIFOs, directories, devices), payloads above
    /// `maxImportedImageBytes`, or images failing metadata bounds.
    public func loadImage(at url: URL) -> NSImage? {
        Self.loadBoundedImage(at: url)
    }

    public func loadImage(path: String) -> NSImage? {
        guard !path.isEmpty, let url = resolvedURL(forImagePath: path) else { return nil }
        if let image = Self.loadBoundedImage(at: url) {
            return image
        }
        requestDownloadIfEvicted(at: url)
        return nil
    }

    /// Returns the iCloud evicted placeholder URL (`.<name>.icloud`) for an image URL.
    internal static func evictedPlaceholderURL(for url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    /// Returns `true` when `url` does not exist locally but has a regular-file
    /// `.icloud` placeholder or lives in a ubiquitous iCloud container.
    internal static func isEvictedUbiquitousImage(at url: URL) -> Bool {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path) else { return false }
        let placeholder = evictedPlaceholderURL(for: url)
        var info = stat()
        if lstat(placeholder.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG {
            return true
        }
        return SnippetStore.isUbiquitousLocation(url)
    }

    /// Requests asynchronous iCloud materialization for an evicted image attachment
    /// so subsequent expansions can load it without blocking the current expansion.
    private func requestDownloadIfEvicted(at url: URL) {
        guard Self.isEvictedUbiquitousImage(at: url) else { return }
        let downloader = startDownloadingUbiquitousItem
        Self.ubiquitousDownloadQueue.async {
            do {
                try downloader(url)
                DevTypeLog.store.notice(
                    "[Store] Requested iCloud download for evicted image \(url.lastPathComponent, privacy: .public)"
                )
            } catch {
                DevTypeLog.store.error(
                    "[Store] startDownloadingUbiquitousItem failed for image \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
            }
        }
    }

    /// Opens `url` without following symlinks or blocking on special files,
    /// checks `fstat` for a regular file within `maxImportedImageBytes`, reads
    /// at most `maxImportedImageBytes + 1` bytes, validates ImageIO metadata,
    /// and decodes via AppKit only after all bounds succeed.
    internal static func loadBoundedImage(
        at url: URL,
        inspectMetadata: (Data, String) throws -> Void = defaultInspectMetadata,
        decode: (Data) -> NSImage? = defaultDecodeImage
    ) -> NSImage? {
        guard url.isFileURL else { return nil }
        let maxBytes = maxImportedImageBytes
        guard maxBytes >= 0 else { return nil }

        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= Int64(maxBytes) else {
            return nil
        }

        let readLimit = maxBytes == Int.max ? Int.max : maxBytes + 1
        var data = Data()
        do {
            while data.count <= maxBytes {
                let remaining = readLimit - data.count
                guard remaining > 0 else { break }
                let count = min(65_536, remaining)
                guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { break }
                data.append(chunk)
            }
        } catch {
            return nil
        }

        guard data.count <= maxBytes else { return nil }
        do {
            try inspectMetadata(data, url.path)
        } catch {
            return nil
        }
        return decode(data)
    }

    public func deleteImage(path: String) {
        _ = deleteImageReportingResult(path: path)
    }

    internal enum DeletionResult: Equatable {
        case removed
        case failed
    }

    /// Result-bearing variant used by import transactions. It deliberately does
    /// not log the path or filesystem error: the transaction emits aggregate,
    /// content-free attempted/removed/failed counts instead.
    @discardableResult
    internal func deleteImageReportingResult(path: String) -> DeletionResult {
        guard !path.isEmpty, !path.hasPrefix("/") else { return .failed }
        guard let url = containedURL(forImagePath: path) else {
            // §3.7: `hasPrefix("/")` alone was the only guard here, so a relative
            // traversal deleted files outside the store.
            DevTypeLog.store.error(
                "[Store] Refused to delete image outside the attachment store \(DevTypeLog.publicPathMetadata(path), privacy: .public)"
            )
            return .failed
        }
        do {
            try removeItemAtURL(url)
            return .removed
        } catch {
            return .failed
        }
    }

    // MARK: - Orphan collection (§3.7)

    /// §3.7: removes stored images no snippet references any more. Nothing in the
    /// app did this before — `SnippetEditorSheet` only deleted on *replace*, so
    /// deleting a snippet leaked its attachment forever.
    ///
    /// - Parameters:
    ///   - referencedPaths: every `SnippetModel.imagePath` still in the library.
    ///   - dryRun: report what would be removed without touching the disk.
    /// - Returns: the file names removed (or that would be), sorted.
    @discardableResult
    public func collectOrphans(referencedPaths: Set<String>, dryRun: Bool = false) -> [String] {
        let directory = resolvedDirectory()
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }

        var referencedNames = Set<String>()
        for path in referencedPaths where !path.isEmpty && !path.hasPrefix("/") {
            referencedNames.insert((path as NSString).lastPathComponent)
        }

        var removed: [String] = []
        var failedRemovals = 0
        var lastFailure: Error?
        for name in names {
            guard !name.hasPrefix("."), !referencedNames.contains(name) else { continue }
            // Only ever touch files we could have written ourselves.
            guard Self.supportedExtensions.contains((name as NSString).pathExtension.lowercased()) else { continue }
            if dryRun {
                removed.append(name)
                continue
            }
            do {
                try removeItemAtURL(directory.appendingPathComponent(name))
                removed.append(name)
            } catch {
                failedRemovals += 1
                lastFailure = error
            }
        }
        if let lastFailure {
            PersistedFileLoader.report(
                "[Store] Failed to remove \(failedRemovals) orphaned image attachment(s) \(DevTypeLog.errorMetadata(lastFailure))"
            )
        }
        if !removed.isEmpty && !dryRun {
            DevTypeLog.store.notice(
                "[Store] Collected \(removed.count, privacy: .public) orphaned image attachment(s)"
            )
        }
        return removed.sorted()
    }

    @discardableResult
    public func collectOrphans(for groups: [SnippetGroup], dryRun: Bool = false) -> [String] {
        let referenced = Set(groups.flatMap(\.snippets).map(\.imagePath).filter { !$0.isEmpty })
        return collectOrphans(referencedPaths: referenced, dryRun: dryRun)
    }

    private func ensureDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Reads every frame's width/height from ImageIO without constructing an
    /// AppKit image. A first-frame-only check lets a later TIFF/GIF/HEIC frame
    /// carry the decompression bomb. Division guards attacker-controlled
    /// multiplication, and the aggregate ceiling bounds multi-frame decode work.
    internal static func validateDecodedImageSize(
        _ data: Data,
        sourceDescription: String
    ) throws {
        let metadataOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, metadataOptions) else {
            throw StoreError.unreadableImage(sourceDescription)
        }

        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else {
            throw StoreError.unreadableImage(sourceDescription)
        }
        guard maxImportedImageFrameCount > 0,
              maxImportedImagePixels > 0,
              maxImportedImageAggregatePixels > 0,
              frameCount <= maxImportedImageFrameCount else {
            throw StoreError.oversizedImageDimensions
        }

        let maxDimension = UInt64(maxImportedImageDimension)
        let maxPixels = UInt64(maxImportedImagePixels)
        var remainingAggregatePixels = UInt64(maxImportedImageAggregatePixels)

        for frameIndex in 0 ..< frameCount {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(
                source,
                frameIndex,
                metadataOptions
            ) as NSDictionary?,
                let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.uint64Value,
                let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.uint64Value,
                width > 0,
                height > 0 else {
                throw StoreError.unreadableImage(sourceDescription)
            }

            guard width <= maxDimension,
                  height <= maxDimension,
                  width <= maxPixels,
                  height <= maxPixels / width else {
                throw StoreError.oversizedImageDimensions
            }

            let framePixels = width * height
            guard framePixels <= remainingAggregatePixels else {
                throw StoreError.oversizedImageDimensions
            }
            remainingAggregatePixels -= framePixels
        }
    }
}
