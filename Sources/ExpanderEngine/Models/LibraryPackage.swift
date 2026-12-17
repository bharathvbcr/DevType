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
/// - `injection-policies.json`
/// - `app-rules.json`
/// - `secrets.syncvault` (optional, opt-in passphrase-encrypted sync vault)
///
/// Live `secrets.enc` and the device-local encryption key never enter the package.
public enum LibraryPackage {
    public static let fileExtension = "devtype"
    public static let defaultPackageName = "DevTypeLibrary.devtype"
    public static let utiIdentifier = "com.devtype.library-package"

    public static let snippetsFileName = "snippets.json"
    public static let imagesDirectoryName = "Images"
    public static let richTextDirectoryName = "RichText"
    public static let mutedAppsFileName = "muted-apps.json"
    public static let preferencesFileName = "preferences.json"
    public static let injectionPoliciesFileName = "injection-policies.json"
    public static let appRulesFileName = "app-rules.json"
    public static let secretSyncVaultFileName = "secrets.syncvault"

    public static let maxSidecarBytes = 4 * 1_024 * 1_024

    /// Why a package member could not be read. `notRegularFile` covers a symlink, FIFO, device
    /// or directory at a member path (opened with `O_NOFOLLOW`, checked with `fstat`).
    public enum MemberReadError: Error, Equatable {
        case notFileURL
        case notRegularFile
        case oversized
        case unreadable
    }

    public static func isPackageURL(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == fileExtension
    }

    public static func isPackageZipURL(_ url: URL) -> Bool {
        url.lastPathComponent.lowercased().hasSuffix(".\(fileExtension).zip")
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
            return snippetsFileURL(in: url)
        }
        return url
    }

    public static func snippetsFileURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(snippetsFileName, isDirectory: false)
    }

    public static func imagesDirectoryURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(imagesDirectoryName, isDirectory: true)
    }

    public static func richTextDirectoryURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(richTextDirectoryName, isDirectory: true)
    }

    public static func mutedAppsFileURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(mutedAppsFileName, isDirectory: false)
    }

    public static func preferencesFileURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(preferencesFileName, isDirectory: false)
    }

    public static func injectionPoliciesFileURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(injectionPoliciesFileName, isDirectory: false)
    }

    public static func appRulesFileURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(appRulesFileName, isDirectory: false)
    }

    public static func secretSyncVaultURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(secretSyncVaultFileName, isDirectory: false)
    }

    public static func isLegacyLooseSnippetsLocation(_ url: URL) -> Bool {
        !isPackageURL(url) && packageURL(forLibraryFile: url) == nil && url.pathExtension.lowercased() == "json"
    }

    /// Creates the `.devtype` package directory and its `Images/` subdirectory if absent.
    public static func ensurePackageStructure(at packageURL: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: packageURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: imagesDirectoryURL(in: packageURL), withIntermediateDirectories: true)
    }

    /// Opens a package member without following symlinks (`O_NOFOLLOW`), verifies with `fstat`
    /// that it is a regular file within `maxBytes`, and reads at most `maxBytes` bytes.
    public static func readBoundedMember(at url: URL, maxBytes: Int) throws -> Data {
        guard url.isFileURL else { throw MemberReadError.notFileURL }
        guard maxBytes >= 0 else { throw MemberReadError.oversized }

        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw MemberReadError.notRegularFile
            }
            throw MemberReadError.unreadable
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw MemberReadError.unreadable
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw MemberReadError.notRegularFile
        }
        guard info.st_size >= 0 else {
            throw MemberReadError.unreadable
        }
        if info.st_size > Int64(maxBytes) {
            throw MemberReadError.oversized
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
            throw MemberReadError.unreadable
        }

        guard data.count <= maxBytes else {
            throw MemberReadError.oversized
        }
        return data
    }

    /// Performs a coordinated read of a package member using `NSFileCoordinator` and `O_NOFOLLOW`.
    public static func coordinatedReadMember(at url: URL, maxBytes: Int) throws -> Data {
        var result: Data?
        var readError: Error?
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { actualURL in
            do {
                result = try readBoundedMember(at: actualURL, maxBytes: maxBytes)
            } catch {
                readError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let readError { throw readError }
        guard let result else { throw MemberReadError.unreadable }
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
