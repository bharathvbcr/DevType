import Foundation

/// Strongly typed representation of a DevType snippet library location on disk.
///
/// Distinguishes monolithic JSON files, `.devtype` package bundles, and per-group
/// directory libraries so callers never infer the library root or `Images/` folder
/// by calling `deletingLastPathComponent()` on an untyped URL.
public enum LibraryLocation: Equatable, Hashable {
    /// Storage layout used inside a `.devtype` package bundle.
    public enum PackageLayout: Equatable, Hashable {
        /// Single `snippets.json` file inside the package (default, compatible with older builds).
        case monolithicFile
        /// Deterministic per-group files (`manifest.json`, `secrets.json`, `groups/*.json`) inside the package.
        case perGroup
    }

    /// A standalone JSON file (the default local `snippets.json` or a legacy loose synced `.json`).
    case monolithicFile(URL)
    /// A `.devtype` macOS package bundle (`<packageURL>/snippets.json` or `manifest.json` + `groups/`,
    /// `<packageURL>/Images/`, and package sidecars).
    case package(packageURL: URL, layout: PackageLayout = .monolithicFile)
    /// A per-group plain-text library directory (`<rootDirectory>/manifest.json`, `groups/`, `Images/`).
    case directory(URL)

    /// Resolves a raw library URL into its typed `LibraryLocation`.
    ///
    /// - `.devtype` package directories and files inside a `.devtype` package resolve to `.package`,
    ///   using `.perGroup` when `manifest.json` or `groups/` is present inside the package.
    /// - Existing per-group directory libraries (detected by `LibraryDirectoryFormat.isDirectoryLibrary`)
    ///   resolve to `.directory`.
    /// - All other URLs resolve to `.monolithicFile`.
    public static func resolve(from rawURL: URL) -> LibraryLocation {
        if let packageURL = LibraryPackage.packageURL(forLibraryFile: rawURL) {
            return .package(packageURL: packageURL, layout: packageLayout(at: packageURL))
        }
        if LibraryDirectoryFormat.isDirectoryLibrary(at: rawURL) {
            return .directory(rawURL)
        }
        return .monolithicFile(rawURL)
    }

    /// The layout a `.devtype` package is read as. `manifest.json` (or its iCloud placeholder) is
    /// what makes a package per-group; a `snippets.json` beside a leftover `groups/` folder with
    /// no manifest is a single-file package whose layout switch was interrupted after the
    /// manifest was moved aside, so the complete `snippets.json` wins. Only a package with
    /// neither file falls back to `groups/` as the marker.
    public static func packageLayout(at packageURL: URL) -> PackageLayout {
        let fm = FileManager.default
        if hasPerGroupManifest(at: packageURL) { return .perGroup }
        if fm.fileExists(atPath: LibraryPackage.snippetsFileURL(in: packageURL).path) { return .monolithicFile }
        return LibraryDirectoryFormat.hasPerGroupMarkers(at: packageURL) ? .perGroup : .monolithicFile
    }

    /// True when a package holds both `snippets.json` and `manifest.json`: two competing sources.
    /// The store loads the per-group side but refuses to save until one is removed.
    public static func packageHasBothLayouts(at packageURL: URL) -> Bool {
        hasPerGroupManifest(at: packageURL)
            && FileManager.default.fileExists(atPath: LibraryPackage.snippetsFileURL(in: packageURL).path)
    }

    private static func hasPerGroupManifest(at packageURL: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: LibraryDirectoryFormat.manifestURL(in: packageURL).path)
            || fm.fileExists(atPath: packageURL
                .appendingPathComponent(".\(LibraryDirectoryFormat.manifestFileName).icloud").path)
    }

    /// Primary storage URL read and written by `SnippetStore`:
    /// - `.monolithicFile`: the JSON file URL itself.
    /// - `.package(..., .monolithicFile)`: `<packageURL>/snippets.json`.
    /// - `.package(..., .perGroup)`: the `.devtype` package directory root itself.
    /// - `.directory`: the library directory root itself.
    public var storageURL: URL {
        switch self {
        case .monolithicFile(let fileURL):
            return fileURL
        case .package(let packageURL, let layout):
            switch layout {
            case .monolithicFile:
                return LibraryPackage.snippetsFileURL(in: packageURL)
            case .perGroup:
                return packageURL
            }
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
        case .package(let packageURL, _):
            return packageURL
        case .directory(let directoryURL):
            return directoryURL
        }
    }

    /// The `Images/` directory associated with this library location.
    public var imagesDirectory: URL {
        switch self {
        case .package(let packageURL, _):
            return LibraryPackage.imagesDirectoryURL(in: packageURL)
        case .monolithicFile, .directory:
            return rootDirectory.appendingPathComponent(LibraryPackage.imagesDirectoryName, isDirectory: true)
        }
    }

    /// The `Images/` directory to read and write on disk. Builds before `LibraryLocation` pointed
    /// the active-library directory of a per-group directory library at the directory's *parent*,
    /// so its images live in `<parent>/Images`. When that folder exists and the library's own
    /// `Images/` does not, keep using it: an upgrade must not leave existing attachments behind.
    /// Every other location (and a directory library with its own `Images/`) uses `imagesDirectory`.
    public var effectiveImagesDirectory: URL {
        guard case .directory(let root) = self else { return imagesDirectory }
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: imagesDirectory.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return imagesDirectory
        }
        let legacy = root.deletingLastPathComponent()
            .appendingPathComponent(LibraryPackage.imagesDirectoryName, isDirectory: true)
        if fileManager.fileExists(atPath: legacy.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return legacy
        }
        return imagesDirectory
    }

    /// The `RichText/` directory associated with this library location.
    public var richTextDirectory: URL {
        switch self {
        case .package(let packageURL, _):
            return LibraryPackage.richTextDirectoryURL(in: packageURL)
        case .monolithicFile, .directory:
            return rootDirectory.appendingPathComponent(LibraryPackage.richTextDirectoryName, isDirectory: true)
        }
    }

    /// The `RichText/` directory to read and write on disk.
    public var effectiveRichTextDirectory: URL {
        richTextDirectory
    }

    /// The `.devtype` package bundle URL when this location is a package, or `nil` otherwise.
    public var packageURL: URL? {
        if case .package(let packageURL, _) = self {
            return packageURL
        }
        return nil
    }

    /// Backward-compatible path persisted in `SnippetStore.DeviceStateKey.storeLocationPath`.
    ///
    /// For monolithic `.package`, this is `<packageURL>/snippets.json` so pre-package builds keep
    /// opening the same library; for per-group `.package` and `.directory`, it is the directory path
    /// itself; for `.monolithicFile`, it is the JSON file path.
    public var persistedPath: String {
        storageURL.path
    }

    /// User-facing location URL: the `.devtype` bundle for packages, otherwise `storageURL`.
    public var displayURL: URL {
        packageURL ?? storageURL
    }

    /// True when the active library uses the per-group directory layout (`manifest.json` + `groups/`),
    /// whether standalone or inside a `.devtype` package.
    public var isDirectory: Bool {
        switch self {
        case .directory:
            return true
        case .package(_, let layout):
            return layout == .perGroup
        case .monolithicFile:
            return false
        }
    }

    public var isPackage: Bool {
        packageURL != nil
    }

    public var isPerGroupPackage: Bool {
        if case .package(_, .perGroup) = self { return true }
        return false
    }

    public var isLegacyLooseSnippetsLocation: Bool {
        if case .monolithicFile(let fileURL) = self {
            return LibraryPackage.isLegacyLooseSnippetsLocation(fileURL)
        }
        return false
    }
}
