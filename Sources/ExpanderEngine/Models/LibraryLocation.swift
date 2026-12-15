import Foundation

/// Strongly typed representation of a DevType snippet library location on disk.
///
/// Distinguishes monolithic JSON files, `.devtype` package bundles, and per-group
/// directory libraries so callers never infer the library root or `Images/` folder
/// by calling `deletingLastPathComponent()` on an untyped URL.
public enum LibraryLocation: Equatable, Hashable {
    /// A standalone JSON file (the default local `snippets.json` or a legacy loose synced `.json`).
    case monolithicFile(URL)
    /// A `.devtype` macOS package bundle (`<packageURL>/snippets.json`, `<packageURL>/Images/`, sidecars).
    case package(packageURL: URL)
    /// A per-group plain-text library directory (`<rootDirectory>/manifest.json`, `groups/`, `Images/`).
    case directory(URL)

    /// Resolves a raw library URL into its typed `LibraryLocation`.
    ///
    /// - `.devtype` package directories and files inside a `.devtype` package resolve to `.package`.
    /// - Existing per-group directory libraries (detected by `LibraryDirectoryFormat.isDirectoryLibrary`)
    ///   resolve to `.directory`.
    /// - All other URLs resolve to `.monolithicFile`.
    public static func resolve(from rawURL: URL) -> LibraryLocation {
        if let packageURL = LibraryPackage.packageURL(forLibraryFile: rawURL) {
            return .package(packageURL: packageURL)
        }
        if LibraryDirectoryFormat.isDirectoryLibrary(at: rawURL) {
            return .directory(rawURL)
        }
        return .monolithicFile(rawURL)
    }

    /// Primary storage URL read and written by `SnippetStore`:
    /// - `.monolithicFile`: the JSON file URL itself.
    /// - `.package`: `<packageURL>/snippets.json`.
    /// - `.directory`: the library directory root itself.
    public var storageURL: URL {
        switch self {
        case .monolithicFile(let fileURL):
            return fileURL
        case .package(let packageURL):
            return LibraryPackage.snippetsFileURL(in: packageURL)
        case .directory(let directoryURL):
            return directoryURL
        }
    }

    /// The directory that owns this library and its sibling `Images/` folder:
    /// - `.monolithicFile`: the parent directory containing the JSON file.
    /// - `.package`: the `.devtype` package directory itself.
    /// - `.directory`: the per-group library directory itself.
    public var rootDirectory: URL {
        switch self {
        case .monolithicFile(let fileURL):
            return fileURL.deletingLastPathComponent()
        case .package(let packageURL):
            return packageURL
        case .directory(let directoryURL):
            return directoryURL
        }
    }

    /// The `Images/` directory associated with this library location.
    public var imagesDirectory: URL {
        switch self {
        case .package(let packageURL):
            return LibraryPackage.imagesDirectoryURL(in: packageURL)
        case .monolithicFile, .directory:
            return rootDirectory.appendingPathComponent(LibraryPackage.imagesDirectoryName, isDirectory: true)
        }
    }

    /// The `.devtype` package bundle URL when this location is a package, or `nil` otherwise.
    public var packageURL: URL? {
        if case .package(let packageURL) = self {
            return packageURL
        }
        return nil
    }

    /// Backward-compatible path persisted in `SnippetStore.DeviceStateKey.storeLocationPath`.
    ///
    /// For `.package`, this is `<packageURL>/snippets.json` so pre-package builds keep opening
    /// the same library; for `.directory`, it is the directory path itself; for `.monolithicFile`,
    /// it is the JSON file path.
    public var persistedPath: String {
        storageURL.path
    }

    /// User-facing location URL: the `.devtype` bundle for packages, otherwise `storageURL`.
    public var displayURL: URL {
        packageURL ?? storageURL
    }

    public var isDirectory: Bool {
        if case .directory = self { return true }
        return false
    }

    public var isPackage: Bool {
        packageURL != nil
    }

    public var isLegacyLooseSnippetsLocation: Bool {
        if case .monolithicFile(let fileURL) = self {
            return LibraryPackage.isLegacyLooseSnippetsLocation(fileURL)
        }
        return false
    }
}
