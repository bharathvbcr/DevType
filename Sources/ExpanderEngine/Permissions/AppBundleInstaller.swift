import Foundation

/// Result of attempting to copy the running `.app` bundle into `/Applications/DevType.app`
/// and relaunch it from the canonical path.
public enum AppBundleInstallResult: Equatable {
    case installedAndRelaunched(destinationURL: URL)
    case alreadyAtDestination
    case notPackagedAppBundle
    case destinationAlreadyExists(destinationURL: URL)
    case destinationNotWritable(destinationDirectory: URL)
    case copyFailed(reason: String)
    case relaunchFailed(destinationURL: URL)
}

/// Strictly local-first helper that copies a temporary packaged `.app` bundle (for example
/// from a mounted DMG, `~/Downloads`, or `.build`) into `/Applications/DevType.app` and
/// relaunches from the canonical path.
///
/// Always copies rather than moves so read-only disk images work safely, refuses silent
/// overwrites when `/Applications/DevType.app` already exists, and fails closed when
/// `/Applications` is not writable so the caller can guide the user via Finder.
public enum AppBundleInstaller {

    /// Formats `bundleURL` for compact display in the helper panel (abbreviating the user's
    /// home directory prefix to `~`).
    public static func displayPath(
        for bundleURL: URL,
        homeDirectoryPath: String = NSHomeDirectory()
    ) -> String {
        let normalized = ProcessIdentity.normalizedBundlePath(bundleURL.path)
        let normalizedHome = ProcessIdentity.normalizedBundlePath(homeDirectoryPath)
        if !normalizedHome.isEmpty {
            if normalized == normalizedHome {
                return "~"
            }
            if normalized.hasPrefix(normalizedHome + "/") {
                return "~" + String(normalized.dropFirst(normalizedHome.count))
            }
        }
        return normalized
    }

    /// Copies `sourceBundleURL` into `destinationBundleURL` (default `/Applications/DevType.app`)
    /// and invokes `relaunch` on the installed copy.
    public static func installAndRelaunch(
        sourceBundleURL: URL = Bundle.main.bundleURL,
        destinationBundleURL: URL = URL(fileURLWithPath: ProcessIdentity.preferredInstalledAppPath),
        fileManager: FileManager = .default,
        relaunch: (URL) -> Bool = { AppRelauncher.relaunch(bundleURL: $0) }
    ) -> AppBundleInstallResult {
        guard ProcessIdentity.isPackagedAppBundle(bundlePath: sourceBundleURL.path),
              fileManager.fileExists(atPath: sourceBundleURL.path) else {
            return .notPackagedAppBundle
        }

        let normalizedSource = ProcessIdentity.normalizedBundlePath(sourceBundleURL.path)
        let normalizedDestination = ProcessIdentity.normalizedBundlePath(destinationBundleURL.path)
        if normalizedSource == normalizedDestination {
            return .alreadyAtDestination
        }

        if itemExists(at: destinationBundleURL, fileManager: fileManager) {
            DevTypeLog.app.notice(
                "[Install] refusing silent overwrite: destination already exists \(DevTypeLog.publicPathMetadata(destinationBundleURL.path), privacy: .public)"
            )
            return .destinationAlreadyExists(destinationURL: destinationBundleURL)
        }

        let destinationDirectory = destinationBundleURL.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: destinationDirectory.path) else {
            DevTypeLog.app.notice(
                "[Install] destination directory not writable \(DevTypeLog.publicPathMetadata(destinationDirectory.path), privacy: .public)"
            )
            return .destinationNotWritable(destinationDirectory: destinationDirectory)
        }

        let stagingURL = destinationDirectory.appendingPathComponent(
            ".DevType-install-\(UUID().uuidString).app"
        )
        do {
            try fileManager.copyItem(at: sourceBundleURL, to: stagingURL)
            if itemExists(at: destinationBundleURL, fileManager: fileManager) {
                try? fileManager.removeItem(at: stagingURL)
                return .destinationAlreadyExists(destinationURL: destinationBundleURL)
            }
            try fileManager.moveItem(at: stagingURL, to: destinationBundleURL)
        } catch {
            try? fileManager.removeItem(at: stagingURL)
            if isPermissionError(error) {
                DevTypeLog.app.notice(
                    "[Install] write permission denied copying to destination \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                return .destinationNotWritable(destinationDirectory: destinationDirectory)
            }
            DevTypeLog.app.error(
                "[Install] failed to copy bundle \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return .copyFailed(reason: error.localizedDescription)
        }

        DevTypeLog.app.info(
            "[Install] copied app bundle to \(DevTypeLog.publicPathMetadata(destinationBundleURL.path), privacy: .public)"
        )

        guard relaunch(destinationBundleURL) else {
            return .relaunchFailed(destinationURL: destinationBundleURL)
        }
        return .installedAndRelaunched(destinationURL: destinationBundleURL)
    }

    private static func itemExists(at url: URL, fileManager: FileManager) -> Bool {
        fileManager.fileExists(atPath: url.path)
            || (try? fileManager.attributesOfItem(atPath: url.path)) != nil
    }

    private static func isPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileWriteNoPermissionError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain,
           nsError.code == Int(EACCES) || nsError.code == Int(EPERM) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isPermissionError(underlying)
        }
        return false
    }
}
