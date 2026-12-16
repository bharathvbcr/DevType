import AppKit
import Foundation

/// Relocates a packaged `DevType.app` bundle from a transient location (Downloads, Desktop,
/// mounted DMG, or App Translocation) into `/Applications/DevType.app` (falling back to
/// `~/Applications/DevType.app` when `/Applications` is not writable).
///
/// File operations are designed to run off the main thread via `relocateAsync(...)` and never
/// request elevated privileges silently or overwrite a running copy at the destination. A
/// confirmed replacement moves the displaced copy to the Trash instead of deleting it, and a
/// development package (`.build/DevType.app`) is never relocated.
public struct AppBundleRelocator {
    public enum OperationKind: Equatable, Sendable {
        case copy
        case move
    }

    public struct Plan: Equatable, Sendable {
        public let sourceURL: URL
        public let destinationURL: URL
        public let operation: OperationKind
        public let destinationExists: Bool
        public let usesUserApplicationsFallback: Bool

        public init(
            sourceURL: URL,
            destinationURL: URL,
            operation: OperationKind,
            destinationExists: Bool,
            usesUserApplicationsFallback: Bool
        ) {
            self.sourceURL = sourceURL
            self.destinationURL = destinationURL
            self.operation = operation
            self.destinationExists = destinationExists
            self.usesUserApplicationsFallback = usesUserApplicationsFallback
        }
    }

    public enum RelocationError: Error, Equatable, Sendable {
        case invalidSourceBundle(path: String)
        case alreadyInstalledAtPreferredPath(path: String)
        case noWritableApplicationsDirectory
        case destinationRunning(path: String)
        case destinationExistsRequiresConfirmation(destinationURL: URL)
        case fileOperationFailed(operation: OperationKind, reason: String)
        case destinationVerificationFailed(path: String)
        /// The source is a development package (`.build/DevType.app`). Moving it would replace the
        /// installed copy with a dev build, so relocation is never offered for it.
        case developmentBundle(path: String)
    }

    public static let defaultBundleName = "DevType.app"

    private let fileManager: FileManager
    private let homeDirectory: String
    private let systemApplicationsDirectory: URL
    private let userApplicationsDirectory: URL
    private let bundleName: String
    private let runningBundlePathsProvider: () -> [String]
    private let isVolumeReadOnlyProvider: (URL) -> Bool
    private let volumeIdentifierProvider: (URL) -> String?
    private let isWritablePathProvider: (String) -> Bool
    private let trashItemProvider: (URL) throws -> URL?

    public init(
        fileManager: FileManager = .default,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        systemApplicationsDirectory: URL = URL(fileURLWithPath: "/Applications", isDirectory: true),
        userApplicationsDirectory: URL? = nil,
        bundleName: String = AppBundleRelocator.defaultBundleName,
        runningBundlePathsProvider: (() -> [String])? = nil,
        isVolumeReadOnlyProvider: ((URL) -> Bool)? = nil,
        volumeIdentifierProvider: ((URL) -> String?)? = nil,
        isWritablePathProvider: ((String) -> Bool)? = nil,
        trashItemProvider: ((URL) throws -> URL?)? = nil
    ) {
        self.fileManager = fileManager
        self.homeDirectory = homeDirectory
        self.systemApplicationsDirectory = systemApplicationsDirectory
        self.userApplicationsDirectory = userApplicationsDirectory
            ?? URL(fileURLWithPath: homeDirectory, isDirectory: true)
                .appendingPathComponent("Applications", isDirectory: true)
        self.bundleName = bundleName
        self.runningBundlePathsProvider = runningBundlePathsProvider ?? {
            NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path }
        }
        self.isVolumeReadOnlyProvider = isVolumeReadOnlyProvider ?? Self.defaultIsVolumeReadOnly
        self.volumeIdentifierProvider = volumeIdentifierProvider ?? Self.defaultVolumeIdentifier
        self.isWritablePathProvider = isWritablePathProvider ?? { path in
            fileManager.isWritableFile(atPath: path)
        }
        self.trashItemProvider = trashItemProvider ?? { url in
            var resultingURL: NSURL?
            try fileManager.trashItem(at: url, resultingItemURL: &resultingURL)
            return resultingURL as URL?
        }
    }

    /// Whether Welcome should offer "Move to Applications & Relaunch" for a bundle. Only a
    /// packaged copy running from a transient location qualifies; a development package
    /// (`.build/DevType.app`) is reported as relocated for TCC purposes but is never moved, so a
    /// dev build cannot replace the installed app.
    public static func offersMove(installState: BundleInstallState, bundlePath: String) -> Bool {
        guard installState == .relocatedAppBundle else { return false }
        return !isDevelopmentBundle(path: bundlePath)
    }

    static func isDevelopmentBundle(path: String) -> Bool {
        ProcessIdentity.isDevelopmentAppBundlePath(path)
            || ProcessIdentity.isDevelopmentAppBundlePath(ProcessIdentity.normalizedBundlePath(path))
    }

    /// Validates `sourceURL`, selects `/Applications/DevType.app` or falls back to
    /// `~/Applications/DevType.app`, checks for a running sibling at the destination, and
    /// determines whether to copy or move the bundle.
    public func plan(forSourceURL sourceURL: URL) -> Result<Plan, RelocationError> {
        let normalizedSourcePath = ProcessIdentity.normalizedBundlePath(sourceURL.path)
        let normalizedSourceURL = URL(fileURLWithPath: normalizedSourcePath, isDirectory: true)

        guard isValidAppBundle(at: normalizedSourceURL) else {
            return .failure(.invalidSourceBundle(path: normalizedSourcePath))
        }

        if Self.isDevelopmentBundle(path: sourceURL.path) {
            return .failure(.developmentBundle(path: normalizedSourcePath))
        }

        if ProcessIdentity.isInstalledAtPreferredPath(
            bundlePath: normalizedSourcePath,
            homeDirectory: homeDirectory
        ) {
            return .failure(.alreadyInstalledAtPreferredPath(path: normalizedSourcePath))
        }

        guard let target = resolveTargetDestination() else {
            return .failure(.noWritableApplicationsDirectory)
        }

        if isDestinationRunning(target.destinationURL) {
            return .failure(.destinationRunning(path: target.destinationURL.path))
        }

        let operation = preferredOperation(
            forSourceURL: normalizedSourceURL,
            destinationURL: target.destinationURL
        )

        return .success(
            Plan(
                sourceURL: normalizedSourceURL,
                destinationURL: target.destinationURL,
                operation: operation,
                destinationExists: target.destinationExists,
                usesUserApplicationsFallback: target.usesUserApplicationsFallback
            )
        )
    }

    /// Chooses `.copy` for read-only volumes, mounted DMGs (`/Volumes/...`), App Translocation
    /// mounts, cross-volume destinations, or non-writable source parent directories; otherwise
    /// chooses `.move`.
    public func preferredOperation(
        forSourceURL sourceURL: URL,
        destinationURL: URL
    ) -> OperationKind {
        let sourcePath = sourceURL.path
        if Self.isAppTranslocationPath(sourcePath) || Self.isMountedVolumePath(sourcePath) {
            return .copy
        }
        if isVolumeReadOnlyProvider(sourceURL) {
            return .copy
        }
        let sourceParent = sourceURL.deletingLastPathComponent()
        if !isWritablePathProvider(sourceParent.path) {
            return .copy
        }
        let destinationParent = destinationURL.deletingLastPathComponent()
        let probeDestination = existingAncestorURL(for: destinationParent)
        if let sourceVolume = volumeIdentifierProvider(sourceURL),
           let destinationVolume = volumeIdentifierProvider(probeDestination),
           sourceVolume != destinationVolume {
            return .copy
        }
        return .move
    }

    /// Performs the planned bundle copy or move synchronously. Callers on the main thread
    /// should use `relocateAsync(...)` instead so blocking I/O never stalls the UI.
    public func relocate(
        plan: Plan,
        replaceExisting: Bool
    ) -> Result<URL, RelocationError> {
        guard isValidAppBundle(at: plan.sourceURL) else {
            return .failure(.invalidSourceBundle(path: plan.sourceURL.path))
        }

        if Self.isDevelopmentBundle(path: plan.sourceURL.path) {
            return .failure(.developmentBundle(path: plan.sourceURL.path))
        }

        let destinationExistsNow = fileManager.fileExists(atPath: plan.destinationURL.path)
        if destinationExistsNow && !replaceExisting {
            return .failure(.destinationExistsRequiresConfirmation(destinationURL: plan.destinationURL))
        }

        if isDestinationRunning(plan.destinationURL) {
            return .failure(.destinationRunning(path: plan.destinationURL.path))
        }

        let destinationDirectory = plan.destinationURL.deletingLastPathComponent()
        do {
            if !fileManager.fileExists(atPath: destinationDirectory.path) {
                try fileManager.createDirectory(
                    at: destinationDirectory,
                    withIntermediateDirectories: true
                )
            }
        } catch {
            return .failure(.fileOperationFailed(
                operation: plan.operation,
                reason: error.localizedDescription
            ))
        }

        // The staging name keeps the bundle's `.app` extension: `isValidAppBundle` checks the
        // staged copy before it is installed and only accepts `.app` paths.
        let stagingURL = destinationDirectory.appendingPathComponent(
            ".staging-\(UUID().uuidString)-\(bundleName)",
            isDirectory: true
        )

        var movedSourceToStaging = false
        do {
            if destinationExistsNow {
                switch plan.operation {
                case .copy:
                    try fileManager.copyItem(at: plan.sourceURL, to: stagingURL)
                case .move:
                    try fileManager.moveItem(at: plan.sourceURL, to: stagingURL)
                    movedSourceToStaging = true
                }
                guard isValidAppBundle(at: stagingURL) else {
                    rollbackStaging(
                        stagingURL: stagingURL,
                        originalSourceURL: plan.sourceURL,
                        movedSourceToStaging: movedSourceToStaging
                    )
                    return .failure(.destinationVerificationFailed(path: plan.destinationURL.path))
                }
                // Move the displaced copy to the Trash rather than deleting it, so a mistaken
                // replacement stays recoverable. If installing the staged bundle then fails,
                // put the displaced copy back before the staging rollback below runs.
                let trashedURL = try trashItemProvider(plan.destinationURL)
                do {
                    try fileManager.moveItem(at: stagingURL, to: plan.destinationURL)
                } catch {
                    if let trashedURL, !fileManager.fileExists(atPath: plan.destinationURL.path) {
                        try? fileManager.moveItem(at: trashedURL, to: plan.destinationURL)
                    }
                    throw error
                }
                DevTypeLog.app.info(
                    "[App] displaced bundle moved to Trash \(DevTypeLog.publicPathMetadata(plan.destinationURL.path), privacy: .public)"
                )
            } else {
                switch plan.operation {
                case .copy:
                    try fileManager.copyItem(at: plan.sourceURL, to: stagingURL)
                    guard isValidAppBundle(at: stagingURL) else {
                        try? fileManager.removeItem(at: stagingURL)
                        return .failure(.destinationVerificationFailed(path: plan.destinationURL.path))
                    }
                    try fileManager.moveItem(at: stagingURL, to: plan.destinationURL)
                case .move:
                    try fileManager.moveItem(at: plan.sourceURL, to: plan.destinationURL)
                }
            }
        } catch {
            rollbackStaging(
                stagingURL: stagingURL,
                originalSourceURL: plan.sourceURL,
                movedSourceToStaging: movedSourceToStaging
            )
            DevTypeLog.app.error(
                "[App] bundle relocation failed op=\(String(describing: plan.operation), privacy: .public) \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return .failure(.fileOperationFailed(
                operation: plan.operation,
                reason: error.localizedDescription
            ))
        }

        guard isValidAppBundle(at: plan.destinationURL) else {
            return .failure(.destinationVerificationFailed(path: plan.destinationURL.path))
        }

        DevTypeLog.app.info(
            "[App] bundle relocated op=\(String(describing: plan.operation), privacy: .public) \(DevTypeLog.publicPathMetadata(plan.destinationURL.path), privacy: .public)"
        )
        return .success(plan.destinationURL)
    }

    /// Executes `relocate(plan:replaceExisting:)` on `workQueue` (off the main thread) and
    /// delivers the result on `completionQueue` (defaults to `.main`).
    public func relocateAsync(
        plan: Plan,
        replaceExisting: Bool,
        workQueue: DispatchQueue = .global(qos: .userInitiated),
        completionQueue: DispatchQueue = .main,
        completion: @escaping (Result<URL, RelocationError>) -> Void
    ) {
        workQueue.async {
            let result = self.relocate(plan: plan, replaceExisting: replaceExisting)
            completionQueue.async {
                completion(result)
            }
        }
    }

    // MARK: - Helpers

    public static func isAppTranslocationPath(_ path: String) -> Bool {
        path.contains("/AppTranslocation/")
    }

    public static func isMountedVolumePath(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/")
    }

    private func isValidAppBundle(at url: URL) -> Bool {
        guard ProcessIdentity.isPackagedAppBundle(bundlePath: url.path) else {
            return false
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return false
        }
        let infoPlistPath = url.appendingPathComponent("Contents/Info.plist").path
        return fileManager.fileExists(atPath: infoPlistPath)
    }

    private func resolveTargetDestination() -> (
        destinationURL: URL,
        destinationExists: Bool,
        usesUserApplicationsFallback: Bool
    )? {
        let systemDestination = systemApplicationsDirectory.appendingPathComponent(
            bundleName,
            isDirectory: true
        )
        if canInstall(into: systemApplicationsDirectory, destinationURL: systemDestination, allowCreateDirectory: false) {
            return (
                destinationURL: systemDestination,
                destinationExists: fileManager.fileExists(atPath: systemDestination.path),
                usesUserApplicationsFallback: false
            )
        }

        let userDestination = userApplicationsDirectory.appendingPathComponent(
            bundleName,
            isDirectory: true
        )
        if canInstall(into: userApplicationsDirectory, destinationURL: userDestination, allowCreateDirectory: true) {
            return (
                destinationURL: userDestination,
                destinationExists: fileManager.fileExists(atPath: userDestination.path),
                usesUserApplicationsFallback: true
            )
        }

        return nil
    }

    private func canInstall(
        into directory: URL,
        destinationURL: URL,
        allowCreateDirectory: Bool
    ) -> Bool {
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: directory.path, isDirectory: &isDir) {
            guard isDir.boolValue, isWritablePathProvider(directory.path) else {
                return false
            }
            if fileManager.fileExists(atPath: destinationURL.path) {
                return isWritablePathProvider(destinationURL.path)
            }
            return true
        }
        guard allowCreateDirectory else { return false }
        let parent = existingAncestorURL(for: directory.deletingLastPathComponent())
        return isWritablePathProvider(parent.path)
    }

    private func isDestinationRunning(_ destinationURL: URL) -> Bool {
        let normalizedDestination = ProcessIdentity.normalizedBundlePath(destinationURL.path)
        return runningBundlePathsProvider().contains { path in
            ProcessIdentity.normalizedBundlePath(path) == normalizedDestination
        }
    }

    private func existingAncestorURL(for url: URL) -> URL {
        var current = url
        while !fileManager.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path || parent.path.isEmpty {
                break
            }
            current = parent
        }
        return current
    }

    private func rollbackStaging(
        stagingURL: URL,
        originalSourceURL: URL,
        movedSourceToStaging: Bool
    ) {
        guard fileManager.fileExists(atPath: stagingURL.path) else { return }
        if movedSourceToStaging && !fileManager.fileExists(atPath: originalSourceURL.path) {
            try? fileManager.moveItem(at: stagingURL, to: originalSourceURL)
        } else {
            try? fileManager.removeItem(at: stagingURL)
        }
    }

    private static func defaultIsVolumeReadOnly(for url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]) else {
            return false
        }
        return values.volumeIsReadOnly ?? false
    }

    private static func defaultVolumeIdentifier(for url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]) else {
            return nil
        }
        return values.volumeUUIDString
    }
}
