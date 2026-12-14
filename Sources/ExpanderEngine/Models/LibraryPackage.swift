import Darwin
import Foundation

/// Canonical layout and bounded `O_NOFOLLOW` reader for `.devtype` macOS package bundles.
///
/// A `.devtype` package (`com.devtype.library-package`, conforming to `com.apple.package`)
/// consolidates all portable library state into one Finder package:
/// - `snippets.json`
/// - `Images/`
/// - `muted-apps.json`
/// - `preferences.json`
/// - `secrets.syncvault` (optional, opt-in passphrase-encrypted sync vault)
///
/// Live `secrets.enc` and the device-local encryption key never enter the package.
public enum LibraryPackage {
    public static let pathExtension = "devtype"
    public static let defaultPackageName = "DevTypeLibrary.devtype"
    public static let utiIdentifier = "com.devtype.library-package"

    public static let snippetsFileName = "snippets.json"
    public static let imagesDirectoryName = "Images"
    public static let mutedAppsFileName = "muted-apps.json"
    public static let preferencesFileName = "preferences.json"
    public static let syncVaultFileName = "secrets.syncvault"

    public static let maxMetadataMemberBytes = 4 * 1_024 * 1_024

    public enum ReadError: Error, Equatable {
        case notFileURL
        case symlinkOrSpecialFile
        case oversized(byteCount: Int, limit: Int)
        case unreadable
    }

    public static func isPackageURL(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == pathExtension
    }

    public static func isPackageZipURL(_ url: URL) -> Bool {
        url.lastPathComponent.lowercased().hasSuffix(".\(pathExtension).zip")
    }

    public static func packageURL(in parentDirectory: URL, name: String = defaultPackageName) -> URL {
        if isPackageURL(parentDirectory) {
            return parentDirectory
        }
        return parentDirectory.appendingPathComponent(name, isDirectory: true)
    }

    public static func packageURL(forLibraryFile fileURL: URL) -> URL? {
        if isPackageURL(fileURL) {
            return fileURL
        }
        let parent = fileURL.deletingLastPathComponent()
        return isPackageURL(parent) ? parent : nil
    }

    public static func resolveSnippetsFileURL(from url: URL) -> URL {
        if isPackageURL(url) {
            return snippetsURL(in: url)
        }
        return url
    }

    public static func snippetsURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(snippetsFileName, isDirectory: false)
    }

    public static func imagesURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(imagesDirectoryName, isDirectory: true)
    }

    public static func mutedAppsURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(mutedAppsFileName, isDirectory: false)
    }

    public static func preferencesURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(preferencesFileName, isDirectory: false)
    }

    public static func syncVaultURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(syncVaultFileName, isDirectory: false)
    }

    public static func isLegacyLooseSnippetsLocation(_ url: URL) -> Bool {
        !isPackageURL(url) && packageURL(forLibraryFile: url) == nil && url.pathExtension.lowercased() == "json"
    }

    /// Creates the `.devtype` package directory and its `Images/` subdirectory if absent.
    public static func ensurePackageStructure(at packageURL: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: packageURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: imagesURL(in: packageURL), withIntermediateDirectories: true)
    }

    /// Opens a package member without following symlinks (`O_NOFOLLOW`), verifies with `fstat`
    /// that it is a regular file within `maximumBytes`, and reads at most `maximumBytes` bytes.
    public static func readBoundedMember(at url: URL, maximumBytes: Int) throws -> Data {
        guard url.isFileURL else { throw ReadError.notFileURL }
        guard maximumBytes >= 0 else { throw ReadError.oversized(byteCount: 0, limit: maximumBytes) }

        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw ReadError.symlinkOrSpecialFile
            }
            throw ReadError.unreadable
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw ReadError.unreadable
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw ReadError.symlinkOrSpecialFile
        }
        guard info.st_size >= 0 else {
            throw ReadError.unreadable
        }
        if info.st_size > Int64(maximumBytes) {
            throw ReadError.oversized(
                byteCount: Int(min(info.st_size, Int64(Int.max))),
                limit: maximumBytes
            )
        }

        let readLimit = maximumBytes == Int.max ? Int.max : maximumBytes + 1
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
            throw ReadError.unreadable
        }

        guard data.count <= maximumBytes else {
            throw ReadError.oversized(byteCount: data.count, limit: maximumBytes)
        }
        return data
    }

    /// Performs a coordinated read of a package member using `NSFileCoordinator` and `O_NOFOLLOW`.
    public static func coordinatedReadMember(at url: URL, maximumBytes: Int) throws -> Data {
        var result: Data?
        var readError: Error?
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { actualURL in
            do {
                result = try readBoundedMember(at: actualURL, maximumBytes: maximumBytes)
            } catch {
                readError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let readError { throw readError }
        guard let result else { throw ReadError.unreadable }
        return result
    }

    /// Performs a coordinated atomic write of a package member using `NSFileCoordinator`.
    public static func coordinatedWriteMember(
        _ data: Data,
        to url: URL,
        ownerOnlyPermissions: Bool = false
    ) throws {
        var writeError: Error?
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { actualURL in
            do {
                try FileManager.default.createDirectory(
                    at: actualURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if ownerOnlyPermissions {
                    try FilePermissions.atomicWrite(data, to: actualURL)
                } else {
                    try data.write(to: actualURL, options: .atomic)
                }
            } catch {
                writeError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }
}
