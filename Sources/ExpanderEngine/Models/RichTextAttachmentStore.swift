import AppKit
import Foundation

/// Persistent sidecar storage for rich-text (`.rtfd`) snippet bundles.
///
/// Mirrors `ImageAttachmentStore`: `.rtfd` packages live in a dedicated `RichText/`
/// directory beside the active snippet library so binary rich-text payloads and
/// inline images never bloat library JSON. `SnippetModel.richTextBundlePath`
/// stores only the `.rtfd` package name inside this directory.
public final class RichTextAttachmentStore {
    public static let shared = RichTextAttachmentStore()

    public static let didChangeDirectoryNotification = Notification.Name("devtype.richTextStore.didChangeDirectory")

    public enum StoreError: LocalizedError, Equatable {
        case unreadableBundle(String)
        case unsupportedBundleType(String)
        case oversizedBundle(String)
        case saveFailed(String)

        public var errorDescription: String? {
            switch self {
            case .unreadableBundle(let p):
                return "Could not read rich text bundle: \(p)"
            case .unsupportedBundleType(let ext):
                return "Unsupported rich text bundle type: \(ext)"
            case .oversizedBundle(let p):
                return "Rich text bundle exceeds the \(maxRichTextBundleBytes / 1_000_000) MB attachment limit: \(p)"
            case .saveFailed(let p):
                return "Could not save rich text bundle to: \(p)"
            }
        }
    }

    public static let bundleExtension = "rtfd"

    /// Hard ceiling on the total serialized/on-disk size of a single `.rtfd`
    /// bundle so `PasteboardBroker` avoids clipboard residency timeouts and
    /// untrusted imports cannot exhaust disk or memory.
    ///
    /// Mutable `internal static var` for tests only; production code treats it as a constant.
    internal static var maxRichTextBundleBytes = 10 * 1024 * 1024

    /// Validated in-memory RTFD payload used by import staging/previews.
    /// Holding this value performs no persistent write until promoted via `save(prepared:)`.
    internal struct PreparedRichText: Equatable {
        let rtfdData: Data

        fileprivate init(rtfdData: Data) {
            self.rtfdData = rtfdData
        }
    }

    internal enum DeletionResult: Equatable {
        case removed
        case failed
    }

    private static let rejectedPathPlaceholder = ".devtype-invalid-rtfd-path"

    private let lock = NSLock()
    private let explicitDirectory: URL?
    private let removeItemAtURL: (URL) throws -> Void
    private var overrideDirectory: URL?

    public init(directory: URL? = nil) {
        self.explicitDirectory = directory
        self.removeItemAtURL = { try FileManager.default.removeItem(at: $0) }
    }

    internal init(
        directory: URL? = nil,
        removeItemAtURL: @escaping (URL) throws -> Void
    ) {
        self.explicitDirectory = directory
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
                .appendingPathComponent("RichText", isDirectory: true)
        }
        if let active = SnippetStore.activeLibraryDirectory {
            return active.appendingPathComponent("RichText", isDirectory: true)
        }
        return SnippetStore.defaultLocalSupportDirectory
            .appendingPathComponent("RichText", isDirectory: true)
    }

    /// Points the store at the `RichText/` directory beside `libraryFileURL`,
    /// copying any bundles from the previous location so rich snippets follow
    /// library relocation.
    public func adoptLibraryLocation(_ libraryFileURL: URL, migratingFrom oldRichTextDirectory: URL? = nil) {
        let target = libraryFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("RichText", isDirectory: true)
        let previous = oldRichTextDirectory ?? resolvedDirectory()

        lock.lock()
        let isPinned = explicitDirectory != nil
        if !isPinned { overrideDirectory = target }
        lock.unlock()
        guard !isPinned else { return }

        if previous.standardizedFileURL.path != target.standardizedFileURL.path {
            migrateBundles(from: previous, to: target)
        }

        NotificationCenter.default.post(
            name: Self.didChangeDirectoryNotification,
            object: self,
            userInfo: ["directory": target]
        )
    }

    private func migrateBundles(from source: URL, to target: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path),
              let names = try? fm.contentsOfDirectory(atPath: source.path),
              !names.isEmpty else {
            return
        }
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
        } catch {
            DevTypeLog.store.error(
                "[Store] Could not create rich text directory \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return
        }
        var copied = 0
        for name in names where !name.hasPrefix(".") {
            let destination = target.appendingPathComponent(name)
            guard !fm.fileExists(atPath: destination.path) else { continue }
            do {
                try fm.copyItem(at: source.appendingPathComponent(name), to: destination)
                copied += 1
            } catch {
                DevTypeLog.store.error(
                    "[Store] Could not migrate rich text bundle \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
            }
        }
        DevTypeLog.store.notice(
            "[Store] Migrated \(copied, privacy: .public) rich text bundle(s) \(DevTypeLog.publicPathMetadata(target.path), privacy: .public)"
        )
    }

    // MARK: - Plain text fallback helper

    /// Returns clean plain text for a rich document, stripping Unicode Object
    /// Replacement Characters (`U+FFFC`) produced by `NSTextAttachment` runs.
    public static func plainTextFallback(from attributedString: NSAttributedString) -> String {
        let attachmentChar = String(UnicodeScalar(NSTextAttachment.character)!)
        return attributedString.string.replacingOccurrences(of: attachmentChar, with: "")
    }

    // MARK: - Prepare & Save

    internal func prepare(attributedString: NSAttributedString) throws -> PreparedRichText {
        let fullRange = NSRange(location: 0, length: attributedString.length)
        let data: Data
        do {
            data = try attributedString.data(
                from: fullRange,
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
            )
        } catch {
            throw StoreError.unreadableBundle("attributedString")
        }
        guard data.count <= Self.maxRichTextBundleBytes else {
            throw StoreError.oversizedBundle("\(data.count) bytes")
        }
        return PreparedRichText(rtfdData: data)
    }

    @discardableResult
    internal func save(prepared: PreparedRichText) throws -> String {
        guard prepared.rtfdData.count <= Self.maxRichTextBundleBytes else {
            throw StoreError.oversizedBundle("\(prepared.rtfdData.count) bytes")
        }
        return try save(rtfdData: prepared.rtfdData)
    }

    /// Serializes an `NSAttributedString` (including any inline `NSTextAttachment`
    /// media) into a `.rtfd` package in the store and returns the package name.
    @discardableResult
    public func save(attributedString: NSAttributedString) throws -> String {
        let fullRange = NSRange(location: 0, length: attributedString.length)
        let wrapper: FileWrapper
        do {
            wrapper = try attributedString.fileWrapper(
                from: fullRange,
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
            )
        } catch {
            throw StoreError.saveFailed("fileWrapper")
        }
        return try save(fileWrapper: wrapper)
    }

    /// Writes serialized RTFD bytes (e.g. from `NSAttributedString.rtfd(from:documentAttributes:)`)
    /// into a `.rtfd` package directory in the store and returns the package name.
    @discardableResult
    public func save(rtfdData: Data) throws -> String {
        guard rtfdData.count <= Self.maxRichTextBundleBytes else {
            throw StoreError.oversizedBundle("\(rtfdData.count) bytes")
        }
        guard let attributed = NSAttributedString(rtfd: rtfdData, documentAttributes: nil) else {
            throw StoreError.unreadableBundle("\(rtfdData.count) bytes")
        }
        return try save(attributedString: attributed)
    }

    /// Writes a `.rtfd` `FileWrapper` into the store atomically after enforcing
    /// `maxRichTextBundleBytes`. Returns the stored `<UUID>.rtfd` package name.
    @discardableResult
    public func save(fileWrapper: FileWrapper) throws -> String {
        let totalBytes = Self.totalSize(of: fileWrapper, limit: Self.maxRichTextBundleBytes)
        guard totalBytes <= Self.maxRichTextBundleBytes else {
            throw StoreError.oversizedBundle("\(totalBytes) bytes")
        }

        let directory = resolvedDirectory()
        try ensureDirectory(directory)
        let bundleName = "\(UUID().uuidString).\(Self.bundleExtension)"
        let target = directory.appendingPathComponent(bundleName, isDirectory: true)
        do {
            try fileWrapper.write(to: target, options: .atomic, originalContentsURL: nil)
        } catch {
            throw StoreError.saveFailed(target.path)
        }
        return bundleName
    }

    // MARK: - Containment & Load

    /// Containment-checked resolution. Returns `nil` when `path` is empty,
    /// lacks the `.rtfd` extension, or escapes the store directory.
    public func resolvedURL(forBundlePath path: String) -> URL? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("..") else { return nil }
        guard (path as NSString).pathExtension.lowercased() == Self.bundleExtension else { return nil }

        let directory = resolvedDirectory().standardizedFileURL
        let candidate = directory.appendingPathComponent(path, isDirectory: true).standardizedFileURL
        let base = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        guard candidate.path.hasPrefix(base), candidate.path != directory.path else { return nil }
        return candidate
    }

    public func url(forBundlePath path: String) -> URL {
        if let resolved = resolvedURL(forBundlePath: path) { return resolved }
        return resolvedDirectory().appendingPathComponent(Self.rejectedPathPlaceholder, isDirectory: true)
    }

    /// Loads the stored `.rtfd` bundle as an `NSAttributedString`, enforcing
    /// containment and `maxRichTextBundleBytes`.
    public func loadAttributedString(path: String) -> NSAttributedString? {
        guard let url = resolvedURL(forBundlePath: path) else { return nil }
        guard let byteCount = Self.directorySize(at: url, limit: Self.maxRichTextBundleBytes),
              byteCount <= Self.maxRichTextBundleBytes else {
            return nil
        }
        guard let wrapper = try? FileWrapper(url: url, options: .immediate) else { return nil }
        return NSAttributedString(rtfdFileWrapper: wrapper, documentAttributes: nil)
    }

    /// Loads serialized RTFD bytes for a stored bundle, suitable for `NSPasteboard`.
    public func loadRTFDData(path: String) -> Data? {
        guard let attributed = loadAttributedString(path: path) else { return nil }
        let range = NSRange(location: 0, length: attributed.length)
        guard let data = attributed.rtfd(
            from: range,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        ), data.count <= Self.maxRichTextBundleBytes else {
            return nil
        }
        return data
    }

    // MARK: - Delete & Orphan Collection

    public func deleteBundle(path: String) {
        _ = deleteBundleReportingResult(path: path)
    }

    @discardableResult
    internal func deleteBundleReportingResult(path: String) -> DeletionResult {
        guard !path.isEmpty, !path.hasPrefix("/") else { return .failed }
        guard let url = resolvedURL(forBundlePath: path) else {
            DevTypeLog.store.error(
                "[Store] Refused to delete rich text bundle outside the store \(DevTypeLog.publicPathMetadata(path), privacy: .public)"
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
            guard (name as NSString).pathExtension.lowercased() == Self.bundleExtension else { continue }
            if dryRun {
                removed.append(name)
                continue
            }
            do {
                try removeItemAtURL(directory.appendingPathComponent(name, isDirectory: true))
                removed.append(name)
            } catch {
                failedRemovals += 1
                lastFailure = error
            }
        }
        if let lastFailure {
            PersistedFileLoader.report(
                "[Store] Failed to remove \(failedRemovals) orphaned rich text bundle(s) \(DevTypeLog.errorMetadata(lastFailure))"
            )
        }
        if !removed.isEmpty && !dryRun {
            DevTypeLog.store.notice(
                "[Store] Collected \(removed.count, privacy: .public) orphaned rich text bundle(s)"
            )
        }
        return removed.sorted()
    }

    @discardableResult
    public func collectOrphans(for groups: [SnippetGroup], dryRun: Bool = false) -> [String] {
        let referenced = Set(groups.flatMap(\.snippets).map(\.richTextBundlePath).filter { !$0.isEmpty })
        return collectOrphans(referencedPaths: referenced, dryRun: dryRun)
    }

    // MARK: - Size accounting helpers

    private func ensureDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private static func totalSize(of wrapper: FileWrapper, limit: Int) -> Int {
        if wrapper.isRegularFile {
            return wrapper.regularFileContents?.count ?? 0
        }
        if wrapper.isDirectory, let children = wrapper.fileWrappers {
            var total = 0
            for child in children.values {
                total += totalSize(of: child, limit: limit)
                if total > limit { return total }
            }
            return total
        }
        return 0
    }

    private static func directorySize(at url: URL, limit: Int) -> Int? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? Int) ?? 0
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return nil
        }
        var total = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]
            ) else {
                return nil
            }
            // Refuse symlinks inside a bundle so an untrusted .rtfd cannot read outside the store.
            if values.isSymbolicLink == true { return nil }
            if values.isRegularFile == true {
                total += values.fileSize ?? 0
                if total > limit { return total }
            }
        }
        return total
    }
}
