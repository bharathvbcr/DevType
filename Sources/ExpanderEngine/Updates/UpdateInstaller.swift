import CryptoKit
import Foundation

/// Gatekeeper trust classification for a downloaded and code-signature-verified app bundle.
public enum UpdateTrustStatus: Equatable, Sendable {
    /// Passed `spctl --assess --type execute` (Developer ID + notarized).
    case notarized
    /// Passed `codesign --verify` and bundle identity checks, but not notarized by Apple
    /// (for example, CI builds published with `DEVTYPE_SKIP_NOTARIZE=1`).
    case unnotarized(reason: String)
}

/// Fine-grained progress stages reported to `AsyncOperationCenter` during an in-app update.
public enum UpdateInstallProgress: Equatable, Sendable {
    case downloadingChecksum
    case downloadingDMG(fraction: Double?)
    case verifyingChecksum
    case inspectingBundle
    case installing
    case relaunching
}

/// Metadata for the verified previous-version backup kept in `SupportDirectory.updateRollback`.
public struct PreviousBackupInfo: Equatable, Sendable {
    public let backupURL: URL
    public let version: String
    public let buildNumber: String?

    public init(backupURL: URL, version: String, buildNumber: String?) {
        self.backupURL = backupURL
        self.version = version
        self.buildNumber = buildNumber
    }
}

/// Cause recorded by the detached relaunch helper when it automatically restores a backup bundle.
public enum AutomaticRollbackReason: String, Equatable, Sendable {
    case openFailed = "open_failed"
    case startupCrash = "startup_crash"
    case startupTimeout = "startup_timeout"
    case unknown
}

/// Summary of an automatic rollback performed by the detached relaunch helper before the restored
/// version launched.
public struct AutomaticRollbackInfo: Equatable, Sendable {
    public let failedVersion: String?
    public let restoredVersion: String?
    public let reason: AutomaticRollbackReason

    public init(
        failedVersion: String?,
        restoredVersion: String?,
        reason: AutomaticRollbackReason
    ) {
        self.failedVersion = failedVersion
        self.restoredVersion = restoredVersion
        self.reason = reason
    }
}

/// A downloaded, checksum-verified, mounted, and signature-inspected release ready to install.
public struct StagedUpdate: Sendable {
    public let release: ReleaseInfo
    public let stagingDirectory: URL
    public let mountPoint: URL
    public let stagedAppURL: URL
    public let verifiedSHA256: String
    public let trustStatus: UpdateTrustStatus

    public init(
        release: ReleaseInfo,
        stagingDirectory: URL,
        mountPoint: URL,
        stagedAppURL: URL,
        verifiedSHA256: String,
        trustStatus: UpdateTrustStatus
    ) {
        self.release = release
        self.stagingDirectory = stagingDirectory
        self.mountPoint = mountPoint
        self.stagedAppURL = stagedAppURL
        self.verifiedSHA256 = verifiedSHA256
        self.trustStatus = trustStatus
    }
}

public enum UpdateInstallError: Error, Equatable, Sendable {
    case missingReleaseAssets
    case untrustedDownloadURL
    case downloadFailed(status: Int?)
    case downloadTooLarge
    case invalidChecksumFile
    case checksumMismatch
    case mountFailed
    case missingAppBundle
    case invalidBundleIdentity(found: String?)
    case invalidCodeSignature
    case signingIdentityMismatch
    case targetNotInstalledBundle
    case destinationNotWritable
    case stagingFailed
    case swapFailed(rolledBack: Bool)
    case postInstallValidationFailed(rolledBack: Bool)
    case noPreviousBackup
    case rollbackFailed
    case relaunchFailed
    case cancelled

    /// Short, user-safe description suitable for alerts and logs (never contains raw paths or URLs).
    public var userMessage: String {
        switch self {
        case .missingReleaseAssets:
            return "This release does not include a downloadable installer and checksum."
        case .untrustedDownloadURL:
            return "The release download URL did not match the official DevType repository."
        case .downloadFailed(let status):
            if let status {
                return "Downloading the update failed (HTTP \(status))."
            }
            return "Downloading the update failed due to a network error."
        case .downloadTooLarge:
            return "The update download exceeded the maximum allowed size."
        case .invalidChecksumFile:
            return "The release checksum file could not be verified."
        case .checksumMismatch:
            return "The downloaded update did not match its SHA-256 checksum."
        case .mountFailed:
            return "The downloaded disk image could not be mounted."
        case .missingAppBundle:
            return "The disk image did not contain DevType.app."
        case .invalidBundleIdentity:
            return "The downloaded application bundle identity did not match DevType."
        case .invalidCodeSignature:
            return "The downloaded application failed code signature verification."
        case .signingIdentityMismatch:
            return "The downloaded application is not signed by DevType's developer."
        case .targetNotInstalledBundle:
            return "In-app updates require running a packaged DevType.app bundle."
        case .destinationNotWritable:
            return "DevType does not have permission to update its current installation folder."
        case .stagingFailed:
            return "Could not stage the new version beside the current app."
        case .swapFailed(let rolledBack):
            return rolledBack
                ? "Replacing the app failed; your previous version was restored automatically."
                : "Replacing the app failed and automatic rollback could not complete."
        case .postInstallValidationFailed(let rolledBack):
            return rolledBack
                ? "The installed update failed validation; your previous version was restored."
                : "The installed update failed validation and automatic rollback could not complete."
        case .noPreviousBackup:
            return "No verified previous version backup was found."
        case .rollbackFailed:
            return "Could not restore the previous version."
        case .relaunchFailed:
            return "The update was installed, but DevType could not relaunch automatically."
        case .cancelled:
            return "The update was cancelled."
        }
    }
}

/// Output captured from a subprocess invocation (`hdiutil`, `codesign`, `spctl`, `ditto`).
public struct UpdateProcessResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public init(exitCode: Int32, stdout: Data = Data(), stderr: Data = Data()) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var stdoutString: String {
        String(data: stdout, encoding: .utf8) ?? ""
    }

    public var stderrString: String {
        String(data: stderr, encoding: .utf8) ?? ""
    }
}

/// Restricts asset download redirects to HTTPS on `github.com` and `*.githubusercontent.com`.
private final class GitHubAssetRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, UpdateInstaller.isAllowedDownloadRedirectURL(url) else {
            completionHandler(nil)
            return
        }
        var sanitized = request
        sanitized.setValue(UpdateChecker.userAgent, forHTTPHeaderField: "User-Agent")
        completionHandler(sanitized)
    }
}

/// Native staged in-app updater and rollback engine for DevType.
///
/// Mirrors `Scripts/install-app.sh`'s backup-then-swap workflow (keeping the backup in
/// `SupportDirectory.updateRollback` rather than beside the bundle), while
/// enforcing canonical GitHub release URLs, bounded streaming downloads, SHA-256 checksum
/// verification, bundle identity checks, code-signature verification, and Gatekeeper trust
/// inspection before touching the installed app bundle.
public actor UpdateInstaller {
    public typealias ProcessRunner = @Sendable (_ executablePath: String, _ arguments: [String]) async throws -> UpdateProcessResult

    public static let shared = UpdateInstaller()

    public static let expectedBundleIdentifier = "com.devtype.app"
    public static let expectedExecutableName = "DevType"
    /// Apple developer team that signs every DevType build. Changing teams needs a release signed
    /// by the old team that accepts the new one, or installed copies cannot update.
    public static let developerTeamIdentifier = "HAUHVD8M37"
    static let developerRequirement = "anchor apple generic and identifier \"\(expectedBundleIdentifier)\" "
        + "and certificate leaf[subject.OU] = \"\(developerTeamIdentifier)\""
    public static let maximumDMGBytes: Int64 = 250 * 1_024 * 1_024
    public static let maximumChecksumBytes: Int64 = Int64(UpdateChecker.maximumChecksumBytes)

    private let session: URLSession
    private let redirectDelegate: GitHubAssetRedirectDelegate?
    private let runProcess: ProcessRunner
    private let runningAppURL: URL?

    /// - Parameter runningAppURL: the bundle whose signing identity a new build must match
    ///   (see `verifyDeveloperSignature`); `nil` outside a packaged app.
    public init(
        session: URLSession? = nil,
        processRunner: ProcessRunner? = nil,
        runningAppURL: URL? = UpdateInstaller.currentInstalledAppURL()
    ) {
        self.runningAppURL = runningAppURL
        if let session {
            self.session = session
            self.redirectDelegate = nil
        } else {
            let delegate = GitHubAssetRedirectDelegate()
            self.redirectDelegate = delegate
            self.session = UpdateChecker.makeEphemeralSession(
                timeoutForRequest: 30,
                timeoutForResource: 300,
                delegate: delegate
            )
        }
        self.runProcess = processRunner ?? Self.defaultProcessRunner
    }

    // MARK: - Canonical URL & Path Helpers

    /// Returns true if a redirect destination during asset download is HTTPS on GitHub's
    /// official release hosting domains (`github.com` or `*.githubusercontent.com`).
    public static func isAllowedDownloadRedirectURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if host == "github.com" || host == "githubusercontent.com" {
            return true
        }
        return host.hasSuffix(".githubusercontent.com")
    }

    /// Returns where the previous version of `targetAppURL` is kept for rollback:
    /// `~/Library/Application Support/DevType/UpdateRollback/<name>.app`.
    ///
    /// Not beside the installed bundle. A `DevType.app.previous` in /Applications is a second,
    /// older DevType that Spotlight, Launchpad and Finder all offer to launch, and it would stay
    /// there indefinitely because nothing removes it once the update is confirmed. Moving the
    /// bundle there may cross volumes, in which case `FileManager.moveItem` copies and removes;
    /// the swap of the new bundle into place stays a same-directory rename.
    public static func previousBackupURL(for targetAppURL: URL) -> URL {
        SupportDirectory.updateRollback
            .appendingPathComponent(targetAppURL.lastPathComponent, isDirectory: true)
    }

    /// Resolves the running packaged `.app` bundle URL, or `nil` for unpackaged `swift run` builds.
    public static func currentInstalledAppURL(bundle: Bundle = .main) -> URL? {
        let url = bundle.bundleURL
        guard url.pathExtension == "app",
              bundle.bundleIdentifier == expectedBundleIdentifier else {
            return nil
        }
        return url
    }

    /// File-backed clean-launch marker stored in `SupportDirectory.updateRollback` (`0o700`) so the
    /// detached relaunch watchdog can observe startup confirmation without depending on `UserDefaults`
    /// or `cfprefsd` cache flushes.
    public static let pendingCleanLaunchMarkerFileName = "pending-clean-launch.marker"

    /// File-backed marker written by the detached relaunch helper whenever it automatically restores
    /// the backup bundle (on opener failure, post-launch crash, or startup timeout).
    public static let rollbackCompletedMarkerFileName = "rollback-completed.marker"

    /// Returns the clean-launch marker URL inside `rollbackDirectory`.
    public static func pendingCleanLaunchMarkerURL(
        in rollbackDirectory: URL = SupportDirectory.updateRollback
    ) -> URL {
        rollbackDirectory.appendingPathComponent(pendingCleanLaunchMarkerFileName, isDirectory: false)
    }

    /// Returns the rollback-completed marker URL inside `rollbackDirectory`.
    public static func rollbackCompletedMarkerURL(
        in rollbackDirectory: URL = SupportDirectory.updateRollback
    ) -> URL {
        rollbackDirectory.appendingPathComponent(rollbackCompletedMarkerFileName, isDirectory: false)
    }

    /// Writes the file-backed clean-launch marker with owner-only directory (`0o700`) and file
    /// (`0o600`) permissions, and clears any stale rollback-completed marker from an earlier run.
    @discardableResult
    static func writePendingCleanLaunchMarker(
        version: String,
        in rollbackDirectory: URL = SupportDirectory.updateRollback
    ) -> Bool {
        let fm = FileManager.default
        let markerURL = pendingCleanLaunchMarkerURL(in: rollbackDirectory)
        let completedURL = rollbackCompletedMarkerURL(in: rollbackDirectory)
        try? fm.removeItem(at: completedURL)
        do {
            try fm.createDirectory(
                at: rollbackDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rollbackDirectory.path)
            let payload = Data((version.trimmingCharacters(in: .whitespacesAndNewlines) + "\n").utf8)
            try payload.write(to: markerURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: markerURL.path)
            return true
        } catch {
            DevTypeLog.updates.error(
                "failed to write clean-launch marker \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return false
        }
    }

    /// What `confirmCleanLaunch` did with the file-backed clean-launch marker.
    public enum CleanLaunchMarkerResolution: Equatable, Sendable {
        /// No marker was present.
        case noMarker
        /// The marker matched the running version (or was empty/corrupt) and was removed.
        case cleared
        /// The marker names another version, so it was left for the watchdog of that install.
        case keptForDifferentVersion(markerVersion: String, runningVersion: String?)
    }

    /// Removes the file-backed clean-launch marker when it matches `currentVersion` (or is corrupt).
    /// A marker naming a different version is left in place and logged, because the relaunch
    /// watchdog keys its rollback decision on that file.
    private static func clearPendingCleanLaunchMarkerIfMatching(
        currentVersion: AppVersion?,
        markerURL: URL
    ) -> CleanLaunchMarkerResolution {
        let fm = FileManager.default
        guard fm.fileExists(atPath: markerURL.path) else { return .noMarker }
        let raw = (try? String(contentsOf: markerURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty {
            try? fm.removeItem(at: markerURL)
            return .cleared
        }
        guard let markerVersion = AppVersion(raw) else {
            try? fm.removeItem(at: markerURL)
            return .cleared
        }
        if let currentVersion,
           AppVersion.compare(currentVersion, markerVersion) == .orderedSame {
            try? fm.removeItem(at: markerURL)
            return .cleared
        }
        DevTypeLog.updates.notice(
            "clean-launch marker left in place: marker version=\(raw, privacy: .public) running version=\(currentVersion?.rawValue ?? "unknown", privacy: .public)"
        )
        return .keptForDifferentVersion(markerVersion: raw, runningVersion: currentVersion?.rawValue)
    }

    /// Confirms clean launch of an upgraded build by clearing both `UpdatePreferences.pendingCleanLaunchVersion`
    /// and the file-backed clean-launch marker. Keeps the rollback backup available for manual rollback.
    @discardableResult
    public static func confirmCleanLaunch(
        currentVersion: AppVersion? = AppVersion.current(),
        markerURL: URL = pendingCleanLaunchMarkerURL()
    ) -> CleanLaunchMarkerResolution {
        UpdatePreferences.confirmCleanLaunch(currentVersion: currentVersion)
        return clearPendingCleanLaunchMarkerIfMatching(currentVersion: currentVersion, markerURL: markerURL)
    }

    private static let relaunchHandoffLock = NSLock()
    private static var relaunchHandoffActive = false

    static var isRelaunchHandoffActive: Bool {
        relaunchHandoffLock.lock()
        defer { relaunchHandoffLock.unlock() }
        return relaunchHandoffActive
    }

    private static func markRelaunchHandoffActive() {
        relaunchHandoffLock.lock()
        relaunchHandoffActive = true
        relaunchHandoffLock.unlock()
    }

    static func resetRelaunchHandoffForTesting() {
        relaunchHandoffLock.lock()
        relaunchHandoffActive = false
        relaunchHandoffLock.unlock()
    }

    /// Clears the file-backed clean-launch marker on an intentional clean termination
    /// (`applicationWillTerminate`) when it matches `currentVersion` and no update relaunch
    /// handoff is active, so quitting DevType during startup does not trigger a false rollback
    /// while quitting the outgoing build to relaunch an update leaves the marker for the watchdog.
    public static func noteCleanTermination(
        currentVersion: AppVersion? = AppVersion.current(),
        markerURL: URL = pendingCleanLaunchMarkerURL()
    ) {
        if isRelaunchHandoffActive {
            DevTypeLog.updates.notice(
                "clean-launch marker left in place during update relaunch handoff"
            )
            return
        }
        _ = clearPendingCleanLaunchMarkerIfMatching(currentVersion: currentVersion, markerURL: markerURL)
    }

    /// Reads and consumes the rollback-completed marker written by the detached relaunch helper,
    /// reconciles stored `UpdatePreferences` metadata, and suppresses automatic re-prompting for
    /// the failed version so the restored app does not enter a re-install loop.
    @discardableResult
    public static func reconcileAutomaticRollbackIfNeeded(
        currentVersion: AppVersion? = AppVersion.current(),
        rollbackDirectory: URL = SupportDirectory.updateRollback
    ) -> AutomaticRollbackInfo? {
        let fm = FileManager.default
        let completedURL = rollbackCompletedMarkerURL(in: rollbackDirectory)
        guard fm.fileExists(atPath: completedURL.path) else { return nil }

        let contents = (try? String(contentsOf: completedURL, encoding: .utf8)) ?? ""
        try? fm.removeItem(at: completedURL)
        try? fm.removeItem(at: pendingCleanLaunchMarkerURL(in: rollbackDirectory))

        var parsedVersion: String?
        var parsedReason: AutomaticRollbackReason = .unknown
        for line in contents.split(whereSeparator: \.isNewline) {
            let text = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("version=") {
                let value = String(text.dropFirst("version=".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    parsedVersion = value
                }
            } else if text.hasPrefix("reason=") {
                let value = String(text.dropFirst("reason=".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                parsedReason = AutomaticRollbackReason(rawValue: value) ?? .unknown
            }
        }

        let failedVersionString = parsedVersion ?? UpdatePreferences.pendingCleanLaunchVersion
        let failedAssetSHA256 = UpdatePreferences.installedAssetSHA256

        UpdatePreferences.pendingCleanLaunchVersion = nil
        UpdatePreferences.installedAssetSHA256 = nil
        UpdatePreferences.installedVersion = currentVersion?.rawValue

        if let failedVersionString, let failedVersion = AppVersion(failedVersionString) {
            UpdatePreferences.skip(failedVersion, assetSHA256: failedAssetSHA256)
        } else {
            NotificationCenter.default.post(name: UpdatePreferences.didChangeNotification, object: nil)
        }

        DevTypeLog.updates.notice(
            "reconciled automatic rollback failedVersion=\(failedVersionString ?? "unknown", privacy: .public) restoredVersion=\(currentVersion?.rawValue ?? "unknown", privacy: .public) reason=\(parsedReason.rawValue, privacy: .public)"
        )

        return AutomaticRollbackInfo(
            failedVersion: failedVersionString,
            restoredVersion: currentVersion?.rawValue,
            reason: parsedReason
        )
    }

    // MARK: - Stage 1: Download, Verify Checksum, Mount & Inspect

    /// Downloads the release DMG and `.sha256` companion asset into a temporary staging folder,
    /// verifies the SHA-256 checksum, mounts the DMG read-only, verifies bundle identity and
    /// code signature, and classifies Gatekeeper trust status.
    ///
    /// On any failure, detaches any mount and deletes the temporary staging folder before throwing.
    /// On success, the caller MUST call `cleanup(_:)` when finished (whether installed or cancelled).
    public func downloadAndStage(
        release: ReleaseInfo,
        onProgress: (@Sendable (UpdateInstallProgress) -> Void)? = nil
    ) async throws -> StagedUpdate {
        guard let dmgAsset = release.dmgAsset,
              let checksumAsset = release.checksumAsset else {
            throw UpdateInstallError.missingReleaseAssets
        }

        // Re-validate canonical GitHub release URLs defensively before touching the network.
        guard UpdateChecker.sanitizedAssetDownloadURL(
                  from: dmgAsset.downloadURL.absoluteString,
                  tagName: release.tagName,
                  assetName: dmgAsset.name
              ) != nil,
              UpdateChecker.sanitizedAssetDownloadURL(
                  from: checksumAsset.downloadURL.absoluteString,
                  tagName: release.tagName,
                  assetName: checksumAsset.name
              ) != nil else {
            throw UpdateInstallError.untrustedDownloadURL
        }

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        var mountedPoint: URL?
        do {
            onProgress?(.downloadingChecksum)
            let checksumFileURL = stagingDir.appendingPathComponent(checksumAsset.name)
            try await downloadFile(
                from: checksumAsset.downloadURL,
                to: checksumFileURL,
                maxBytes: Self.maximumChecksumBytes,
                onProgress: nil
            )

            guard let checksumContents = try? String(contentsOf: checksumFileURL, encoding: .utf8),
                  let expectedDigest = UpdateChecker.parseChecksumFile(
                      checksumContents,
                      expectedAssetName: dmgAsset.name
                  ) else {
                throw UpdateInstallError.invalidChecksumFile
            }

            onProgress?(.downloadingDMG(fraction: 0))
            let dmgFileURL = stagingDir.appendingPathComponent(dmgAsset.name)
            try await downloadFile(
                from: dmgAsset.downloadURL,
                to: dmgFileURL,
                maxBytes: Self.maximumDMGBytes
            ) { received, expected in
                if let expected, expected > 0 {
                    let fraction = min(max(Double(received) / Double(expected), 0), 1)
                    onProgress?(.downloadingDMG(fraction: fraction))
                } else {
                    onProgress?(.downloadingDMG(fraction: nil))
                }
            }

            onProgress?(.verifyingChecksum)
            let actualDigest = try Self.sha256Hex(ofFileAt: dmgFileURL)
            guard actualDigest == expectedDigest else {
                DevTypeLog.updates.error("downloaded DMG failed SHA-256 verification")
                throw UpdateInstallError.checksumMismatch
            }

            onProgress?(.inspectingBundle)
            let mountPoint = try await mountDMG(at: dmgFileURL)
            mountedPoint = mountPoint

            let appURL = mountPoint.appendingPathComponent("DevType.app", isDirectory: true)
            guard FileManager.default.fileExists(atPath: appURL.path) else {
                throw UpdateInstallError.missingAppBundle
            }

            try await validateAppBundle(at: appURL, expectedVersion: release.version)
            try await verifyDeveloperSignature(appURL)
            let trustStatus = await assessGatekeeperTrust(at: appURL)

            return StagedUpdate(
                release: release,
                stagingDirectory: stagingDir,
                mountPoint: mountPoint,
                stagedAppURL: appURL,
                verifiedSHA256: actualDigest,
                trustStatus: trustStatus
            )
        } catch {
            await cleanupPaths(mountPoint: mountedPoint, stagingDirectory: stagingDir)
            throw error
        }
    }

    /// Detaches the mounted DMG and deletes the temporary staging directory.
    public func cleanup(_ staged: StagedUpdate) async {
        await cleanupPaths(mountPoint: staged.mountPoint, stagingDirectory: staged.stagingDirectory)
    }

    private func cleanupPaths(mountPoint: URL?, stagingDirectory: URL) async {
        if let mountPoint {
            _ = try? await runProcess("/usr/bin/hdiutil", ["detach", "-force", mountPoint.path])
        }
        try? FileManager.default.removeItem(at: stagingDirectory)
    }

    // MARK: - Stage 2: Rollback Backup, Atomic Swap & Validation

    /// Installs a verified staged app bundle over `targetAppURL` using the backup-then-swap
    /// workflow from `Scripts/install-app.sh`.
    ///
    /// Preserves the prior bundle at `previousBackupURL(for:)`, validates the installed bundle
    /// after swap, and restores that backup automatically if swap or validation fails.
    public func installStagedBundle(
        from sourceAppURL: URL,
        to targetAppURL: URL,
        expectedVersion: AppVersion? = nil,
        verifiedSHA256: String? = nil,
        onProgress: (@Sendable (UpdateInstallProgress) -> Void)? = nil
    ) async throws {
        let fm = FileManager.default

        // Refuse to replace anything that is not an installed DevType.app bundle.
        guard targetAppURL.pathExtension == "app",
              fm.fileExists(atPath: targetAppURL.path) else {
            throw UpdateInstallError.targetNotInstalledBundle
        }
        let existingID = Self.bundleIdentifier(at: targetAppURL)
        guard existingID == Self.expectedBundleIdentifier else {
            throw UpdateInstallError.invalidBundleIdentity(found: existingID)
        }

        let parentDir = targetAppURL.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parentDir.path) else {
            throw UpdateInstallError.destinationNotWritable
        }

        onProgress?(.installing)

        // 1. Stage the new app beside the destination via `ditto` (same filesystem -> atomic rename).
        let stagingURL = Self.uniqueAdjacentURL(for: targetAppURL, suffix: ".new")
        let dittoResult = try await runProcess("/usr/bin/ditto", [sourceAppURL.path, stagingURL.path])
        guard dittoResult.exitCode == 0 else {
            try? fm.removeItem(at: stagingURL)
            throw UpdateInstallError.stagingFailed
        }

        do {
            try await validateAppBundle(at: stagingURL, expectedVersion: expectedVersion)
            try await verifyDeveloperSignature(stagingURL)
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw error
        }

        // 2. Preserve the existing destination in the rollback folder.
        let previousURL = Self.previousBackupURL(for: targetAppURL)
        do {
            try fm.createDirectory(
                at: previousURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw UpdateInstallError.stagingFailed
        }
        var displacedOldPreviousURL: URL?
        if fm.fileExists(atPath: previousURL.path) {
            let displaced = Self.uniqueAdjacentURL(for: previousURL, suffix: ".old")
            do {
                try fm.moveItem(at: previousURL, to: displaced)
                displacedOldPreviousURL = displaced
            } catch {
                try? fm.removeItem(at: stagingURL)
                throw UpdateInstallError.stagingFailed
            }
        }

        do {
            try fm.moveItem(at: targetAppURL, to: previousURL)
        } catch {
            try? fm.removeItem(at: stagingURL)
            if let displacedOldPreviousURL {
                try? fm.moveItem(at: displacedOldPreviousURL, to: previousURL)
            }
            throw UpdateInstallError.swapFailed(rolledBack: true)
        }

        // 3. Atomically move staged bundle into destination.
        do {
            try fm.moveItem(at: stagingURL, to: targetAppURL)
        } catch {
            try? fm.removeItem(at: stagingURL)
            let restored = (try? fm.moveItem(at: previousURL, to: targetAppURL)) != nil
            if restored, let displacedOldPreviousURL {
                try? fm.moveItem(at: displacedOldPreviousURL, to: previousURL)
            }
            throw UpdateInstallError.swapFailed(rolledBack: restored)
        }

        // 4. Validate the installed bundle; automatically restore the backup if validation fails.
        do {
            try await validateAppBundle(at: targetAppURL, expectedVersion: expectedVersion)
        } catch {
            let invalidURL = Self.uniqueAdjacentURL(for: targetAppURL, suffix: ".invalid")
            guard (try? fm.moveItem(at: targetAppURL, to: invalidURL)) != nil else {
                throw UpdateInstallError.postInstallValidationFailed(rolledBack: false)
            }
            let restored = (try? fm.moveItem(at: previousURL, to: targetAppURL)) != nil
            if restored {
                try? fm.removeItem(at: invalidURL)
                if let displacedOldPreviousURL {
                    try? fm.moveItem(at: displacedOldPreviousURL, to: previousURL)
                }
            }
            throw UpdateInstallError.postInstallValidationFailed(rolledBack: restored)
        }

        // Clean up any displaced older backup now that the new swap is verified.
        // Keep the current rollback backup intact until clean launch and for manual rollback.
        if let displacedOldPreviousURL {
            try? fm.removeItem(at: displacedOldPreviousURL)
        }

        let installedVersionString = expectedVersion?.rawValue
            ?? (Self.infoDictionary(at: targetAppURL)?["CFBundleShortVersionString"] as? String)
        if let expectedVersion {
            UpdatePreferences.recordInstalledUpdate(
                version: expectedVersion,
                assetSHA256: verifiedSHA256
            )
        }
        if let installedVersionString, !installedVersionString.isEmpty {
            Self.writePendingCleanLaunchMarker(
                version: installedVersionString,
                in: previousURL.deletingLastPathComponent()
            )
        }
    }

    // MARK: - Rollback

    /// Returns metadata for the verified rollback backup of `targetAppURL`, or `nil` if
    /// no backup exists or it fails bundle identity / code signature verification.
    public func verifiedPreviousBackup(
        for targetAppURL: URL? = UpdateInstaller.currentInstalledAppURL()
    ) async -> PreviousBackupInfo? {
        guard let targetAppURL else { return nil }
        let backupURL = Self.previousBackupURL(for: targetAppURL)
        guard FileManager.default.fileExists(atPath: backupURL.path) else { return nil }

        do {
            try await validateAppBundle(at: backupURL, expectedVersion: nil)
        } catch {
            return nil
        }

        guard let plist = Self.infoDictionary(at: backupURL),
              let version = plist["CFBundleShortVersionString"] as? String,
              !version.isEmpty else {
            return nil
        }
        let buildNumber = plist["CFBundleVersion"] as? String
        return PreviousBackupInfo(
            backupURL: backupURL,
            version: version,
            buildNumber: buildNumber
        )
    }

    /// Restores the verified rollback backup into `targetAppURL`.
    public func rollbackToPrevious(
        targetAppURL: URL
    ) async throws -> PreviousBackupInfo {
        let fm = FileManager.default
        guard let backup = await verifiedPreviousBackup(for: targetAppURL) else {
            throw UpdateInstallError.noPreviousBackup
        }

        let parentDir = targetAppURL.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parentDir.path) else {
            throw UpdateInstallError.destinationNotWritable
        }

        let displacedCurrentURL = Self.uniqueAdjacentURL(for: targetAppURL, suffix: ".rolledback")
        do {
            try fm.moveItem(at: targetAppURL, to: displacedCurrentURL)
        } catch {
            throw UpdateInstallError.rollbackFailed
        }

        do {
            try fm.moveItem(at: backup.backupURL, to: targetAppURL)
        } catch {
            try? fm.moveItem(at: displacedCurrentURL, to: targetAppURL)
            throw UpdateInstallError.rollbackFailed
        }

        do {
            try await validateAppBundle(at: targetAppURL, expectedVersion: nil)
        } catch {
            let invalidURL = Self.uniqueAdjacentURL(for: targetAppURL, suffix: ".invalid")
            if (try? fm.moveItem(at: targetAppURL, to: invalidURL)) != nil {
                try? fm.moveItem(at: displacedCurrentURL, to: targetAppURL)
                try? fm.removeItem(at: invalidURL)
            }
            throw UpdateInstallError.rollbackFailed
        }

        try? fm.removeItem(at: displacedCurrentURL)
        let rollbackDir = backup.backupURL.deletingLastPathComponent()
        try? fm.removeItem(at: Self.pendingCleanLaunchMarkerURL(in: rollbackDir))
        try? fm.removeItem(at: Self.rollbackCompletedMarkerURL(in: rollbackDir))
        UpdatePreferences.pendingCleanLaunchVersion = nil
        UpdatePreferences.installedAssetSHA256 = nil
        UpdatePreferences.installedVersion = backup.version
        NotificationCenter.default.post(name: UpdatePreferences.didChangeNotification, object: nil)
        return backup
    }

    // MARK: - Relaunch

    /// Seconds between liveness polls of the quitting DevType process.
    public static let relaunchPollInterval = "0.1"

    /// Poll ceiling (300 x 0.1 s = 30 s, matching `AppRelauncher.maxWaitSeconds`).
    public static let relaunchMaxPolls = 300

    /// Startup watchdog poll ceiling (1800 x 0.1 s = 180 s) for waiting on the new build to
    /// appear after `/usr/bin/open` returns and confirm clean launch.
    ///
    /// Deliberately much longer than the 30 s old-PID wait: the first launch of a freshly swapped
    /// bundle can sit in a Gatekeeper assessment before its process exists, and the helper treats
    /// "never seen running" at the ceiling as a failed start and restores the backup. A ceiling
    /// that a slow but healthy first launch can outlast would roll a good update back.
    public static let relaunchWatchdogMaxPolls = 1_800

    /// Detached `/bin/sh` program behind `spawnRelaunchHelper`.
    ///
    /// Positional parameters:
    /// - `$1` PID to wait for
    /// - `$2` app bundle to open
    /// - `$3` rollback backup bundle (may be empty)
    /// - `$4` poll interval in seconds
    /// - `$5` poll ceiling for the old PID
    /// - `$6` opener executable (`/usr/bin/open`)
    /// - `$7` clean-launch pending marker file (may be empty to skip post-launch watchdog)
    /// - `$8` rollback-completed marker file (may be empty)
    /// - `$9` startup watchdog poll ceiling (defaults to `$5` if omitted)
    /// - `${10}` optional process-liveness probe executable for deterministic tests
    ///
    /// Same rule as `AppRelauncher.waiterScript`: if the old process is still alive when the
    /// ceiling expires (terminate vetoed by a sheet, say), the helper exits without opening
    /// anything, because a second instance under the same TCC identity is the state the event
    /// tap breaks in. It opens without `-n` for the same reason: `-n` forces a new instance
    /// even when one is running.
    ///
    /// After opening `$app`, when `$marker` and `$prev` are both present, the helper monitors
    /// the newly launched build until `$marker` is cleared by `UpdateInstaller.confirmCleanLaunch()`.
    /// If the new build exits before clearing `$marker` or fails to start within `$watchdog_limit`,
    /// the helper restores `$prev` back into `$app`, records `$rollback_marker`, and relaunches it.
    /// If the new build is still alive when the window expires (for example, delayed by Gatekeeper),
    /// the helper exits cleanly without triggering a false rollback or starting a second instance.
    public static let relaunchHelperScript = """
    pid="$1"; app="$2"; prev="$3"; poll="$4"; limit="$5"; opener="$6"
    marker="$7"; rollback_marker="$8"; watchdog_limit="$9"; probe="${10}"
    if [ -z "$watchdog_limit" ]; then watchdog_limit="$limit"; fi

    is_app_running() {
      if [ -n "$probe" ]; then
        "$probe" "$app"
        return $?
      fi
      TARGET_EXEC="${app}/Contents/MacOS/" ps ax -o pid=,args= 2>/dev/null | TARGET_EXEC="${app}/Contents/MacOS/" awk -v self="$$" '
        BEGIN { target = ENVIRON["TARGET_EXEC"] }
        {
          p = $1
          sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", $0)
          if (p != self && index($0, target) > 0) { found = 1; exit 0 }
        }
        END { exit(found ? 0 : 1) }
      '
    }

    restore_backup() {
      rb_reason="$1"
      if [ -z "$prev" ] || [ ! -d "$prev" ]; then
        return 1
      fi
      if is_app_running; then
        return 1
      fi
      rb_failed=""
      if [ -n "$marker" ] && [ -f "$marker" ]; then
        rb_failed="$(tr -d '\\r\\n' < "$marker" 2>/dev/null || true)"
      fi
      rb_invalid="${app}.launchfailed.$$"
      if mv "$app" "$rb_invalid"; then
        if mv "$prev" "$app"; then
          rm -rf "$rb_invalid"
          if [ -n "$marker" ]; then
            rm -f "$marker" 2>/dev/null || true
          fi
          if [ -n "$rollback_marker" ]; then
            rb_dir="$(dirname "$rollback_marker")"
            mkdir -p "$rb_dir" 2>/dev/null || true
            chmod 700 "$rb_dir" 2>/dev/null || true
            (umask 077 && printf 'version=%s\\nreason=%s\\n' "$rb_failed" "$rb_reason" > "$rollback_marker") 2>/dev/null || true
          fi
          "$opener" "$app" || true
          return 0
        else
          mv "$rb_invalid" "$app" 2>/dev/null || true
          return 1
        fi
      fi
      return 1
    }

    i=0
    while kill -0 "$pid" 2>/dev/null; do
      if [ "$i" -ge "$limit" ]; then break; fi
      sleep "$poll"
      i=$((i + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      exit 0
    fi

    if ! "$opener" "$app"; then
      restore_backup "open_failed" || true
      exit 0
    fi

    if [ -z "$marker" ] || [ ! -f "$marker" ] || [ -z "$prev" ] || [ ! -d "$prev" ]; then
      exit 0
    fi

    seen_running=0
    j=0
    while [ "$j" -lt "$watchdog_limit" ]; do
      if [ ! -f "$marker" ]; then
        exit 0
      fi
      if is_app_running; then
        if [ "$seen_running" -eq 0 ]; then
          seen_running=1
          j=0
        fi
      elif [ "$seen_running" -eq 1 ]; then
        if [ ! -f "$marker" ]; then
          exit 0
        fi
        restore_backup "startup_crash" || true
        exit 0
      fi
      sleep "$poll"
      j=$((j + 1))
    done

    if [ ! -f "$marker" ]; then
      exit 0
    fi
    if [ "$seen_running" -eq 0 ] && ! is_app_running; then
      restore_backup "startup_timeout" || true
    fi
    """

    /// Full `/bin/sh` argument vector for the relaunch helper, exposed for tests.
    static func relaunchHelperArguments(
        appURL: URL,
        previousBackupURL: URL?,
        currentPID: Int32,
        pollInterval: String = relaunchPollInterval,
        maxPolls: Int = relaunchMaxPolls,
        opener: String = "/usr/bin/open",
        cleanLaunchMarkerURL: URL? = nil,
        rollbackCompletedMarkerURL: URL? = nil,
        watchdogMaxPolls: Int = relaunchWatchdogMaxPolls,
        processProbe: String? = nil
    ) -> [String] {
        [
            "-c",
            relaunchHelperScript,
            "sh",
            String(currentPID),
            appURL.path,
            previousBackupURL?.path ?? "",
            pollInterval,
            String(max(1, maxPolls)),
            opener,
            cleanLaunchMarkerURL?.path ?? "",
            rollbackCompletedMarkerURL?.path ?? "",
            String(max(1, watchdogMaxPolls)),
            processProbe ?? ""
        ]
    }

    /// Spawns a detached helper process that waits for `currentPID` to exit, launches `appURL`,
    /// monitors startup until the clean-launch marker clears, and restores `previousBackupURL`
    /// automatically if launching or starting the new bundle fails. If the old process outlives
    /// the wait, the helper gives up instead of starting a second instance.
    public static func spawnRelaunchHelper(
        appURL: URL,
        previousBackupURL: URL?,
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) throws {
        _ = try spawnRelaunchHelperProcess(
            appURL: appURL,
            previousBackupURL: previousBackupURL,
            currentPID: currentPID
        )
    }

    static func spawnRelaunchHelperProcess(
        appURL: URL,
        previousBackupURL: URL?,
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        pollInterval: String = relaunchPollInterval,
        maxPolls: Int = relaunchMaxPolls,
        opener: String = "/usr/bin/open",
        watchdogMaxPolls: Int = relaunchWatchdogMaxPolls,
        processProbe: String? = nil
    ) throws -> Process {
        let rollbackDir = previousBackupURL?.deletingLastPathComponent()
        let cleanLaunchMarker = rollbackDir.map { pendingCleanLaunchMarkerURL(in: $0) }
        let rollbackCompletedMarker = rollbackDir.map { rollbackCompletedMarkerURL(in: $0) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = relaunchHelperArguments(
            appURL: appURL,
            previousBackupURL: previousBackupURL,
            currentPID: currentPID,
            pollInterval: pollInterval,
            maxPolls: maxPolls,
            opener: opener,
            cleanLaunchMarkerURL: cleanLaunchMarker,
            rollbackCompletedMarkerURL: rollbackCompletedMarker,
            watchdogMaxPolls: watchdogMaxPolls,
            processProbe: processProbe
        )
        process.standardInput = nil
        process.standardOutput = nil
        process.standardError = nil
        do {
            try process.run()
        } catch {
            throw UpdateInstallError.relaunchFailed
        }
        if previousBackupURL != nil {
            markRelaunchHandoffActive()
        }
        return process
    }

    // MARK: - Verification Helpers

    /// Computes lowercase hex SHA-256 of a file incrementally using CryptoKit.
    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 64 * 1_024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Validates bundle Info.plist identity, executable presence, optional version match, and
    /// strict code signature verification (`codesign --verify --deep --strict` + identifier match).
    public func validateAppBundle(at appURL: URL, expectedVersion: AppVersion?) async throws {
        guard let plist = Self.infoDictionary(at: appURL) else {
            throw UpdateInstallError.invalidBundleIdentity(found: nil)
        }

        let bundleID = plist["CFBundleIdentifier"] as? String
        guard bundleID == Self.expectedBundleIdentifier else {
            throw UpdateInstallError.invalidBundleIdentity(found: bundleID)
        }

        let executableName = plist["CFBundleExecutable"] as? String
        guard executableName == Self.expectedExecutableName else {
            throw UpdateInstallError.invalidBundleIdentity(found: bundleID)
        }

        let executableURL = appURL
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(Self.expectedExecutableName)
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw UpdateInstallError.invalidBundleIdentity(found: bundleID)
        }

        if let expectedVersion {
            guard let rawVersion = plist["CFBundleShortVersionString"] as? String,
                  let parsed = AppVersion(rawVersion),
                  AppVersion.compare(parsed, expectedVersion) == .orderedSame else {
                throw UpdateInstallError.invalidBundleIdentity(found: bundleID)
            }
        }

        let verifyResult = try await runProcess(
            "/usr/bin/codesign",
            ["--verify", "--deep", "--strict", appURL.path]
        )
        guard verifyResult.exitCode == 0 else {
            throw UpdateInstallError.invalidCodeSignature
        }

        let infoResult = try await runProcess("/usr/bin/codesign", ["-dvvv", appURL.path])
        let combined = infoResult.stdoutString + "\n" + infoResult.stderrString
        guard Self.codesignIdentifier(from: combined) == Self.expectedBundleIdentifier else {
            throw UpdateInstallError.invalidCodeSignature
        }
    }

    /// Requires `candidateURL` to be signed by DevType's own Apple developer team, whatever the
    /// running copy is signed with. The checksum comes from the same GitHub release as the
    /// download, so it cannot show who built it; this can. An ad-hoc signed or unsigned build is
    /// refused.
    public func verifyDeveloperSignature(_ candidateURL: URL) async throws {
        let result = try await runProcess(
            "/usr/bin/codesign",
            ["--verify", "--strict", "-R", "=\(Self.developerRequirement)", candidateURL.path]
        )
        guard result.exitCode == 0 else {
            DevTypeLog.updates.error("update bundle is not signed by the DevType developer team")
            throw UpdateInstallError.signingIdentityMismatch
        }
        try await verifySigningIdentityMatchesRunningApp(candidateURL)
    }

    /// When the running DevType is signed with a Developer ID, also requires `candidateURL` to
    /// carry the identical designated requirement, so a Developer ID copy is never replaced by a
    /// development build of the same team. A development build skips this second check.
    private func verifySigningIdentityMatchesRunningApp(_ candidateURL: URL) async throws {
        guard let runningAppURL,
              let runningRequirement = await designatedRequirement(at: runningAppURL),
              Self.isDeveloperIDDesignatedRequirement(runningRequirement) else {
            return
        }
        guard let candidateRequirement = await designatedRequirement(at: candidateURL),
              candidateRequirement == runningRequirement else {
            DevTypeLog.updates.error("update bundle designated requirement does not match the running app")
            throw UpdateInstallError.signingIdentityMismatch
        }
    }

    /// Reads a bundle's designated requirement via `codesign -d -r-`.
    func designatedRequirement(at appURL: URL) async -> String? {
        guard let result = try? await runProcess("/usr/bin/codesign", ["-d", "-r-", appURL.path]),
              result.exitCode == 0 else {
            return nil
        }
        return ProcessIdentity.parseDesignatedRequirement(
            fromCodesignRequirementOutput: result.stdoutString + "\n" + result.stderrString
        )
    }

    /// True only for a certificate-pinned Developer ID Application requirement for
    /// `com.devtype.app` — never an ad-hoc / CDHash-pinned one. (Ported from #183.)
    public static func isDeveloperIDDesignatedRequirement(_ requirement: String) -> Bool {
        let trimmed = requirement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.lowercased().contains("cdhash") else { return false }
        let hasExpectedIdentifier = trimmed.contains("identifier \"\(expectedBundleIdentifier)\"")
        let hasAppleAnchor = trimmed.contains("anchor apple generic")
        // Apple Developer ID Certification Authority (1.2.840.113635.100.6.2.6) and the
        // Developer ID Application leaf marker (1.2.840.113635.100.6.1.13).
        let hasDeveloperIDOIDs = trimmed.contains("1.2.840.113635.100.6.2.6")
            && trimmed.contains("1.2.840.113635.100.6.1.13")
        return hasExpectedIdentifier && hasAppleAnchor && hasDeveloperIDOIDs
    }

    /// Assesses Gatekeeper notarization trust via `spctl --assess --type execute`.
    public func assessGatekeeperTrust(at appURL: URL) async -> UpdateTrustStatus {
        guard let result = try? await runProcess(
            "/usr/sbin/spctl",
            ["--assess", "--type", "execute", "--verbose=4", appURL.path]
        ) else {
            return .unnotarized(reason: "Gatekeeper assessment could not be executed.")
        }
        if result.exitCode == 0 {
            return .notarized
        }
        let output = (result.stderrString + "\n" + result.stdoutString)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = output.isEmpty
            ? "This build is not notarized by Apple."
            : String(output.prefix(240))
        return .unnotarized(reason: summary)
    }

    private func mountDMG(at dmgURL: URL) async throws -> URL {
        let result = try await runProcess(
            "/usr/bin/hdiutil",
            ["attach", "-nobrowse", "-readonly", "-plist", dmgURL.path]
        )
        guard result.exitCode == 0,
              let mountPoint = Self.parseHdiutilMountPoint(from: result.stdout) else {
            throw UpdateInstallError.mountFailed
        }
        return mountPoint
    }

    /// Parses the mount point from `hdiutil attach -plist` output.
    static func parseHdiutilMountPoint(from plistData: Data) -> URL? {
        guard let root = try? PropertyListSerialization.propertyList(
                  from: plistData,
                  options: [],
                  format: nil
              ) as? [String: Any],
              let entities = root["system-entities"] as? [[String: Any]] else {
            return nil
        }
        for entity in entities {
            if let mountPoint = entity["mount-point"] as? String, !mountPoint.isEmpty {
                return URL(fileURLWithPath: mountPoint, isDirectory: true)
            }
        }
        return nil
    }

    static func codesignIdentifier(from output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) where line.hasPrefix("Identifier=") {
            return String(line.dropFirst("Identifier=".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    static func infoDictionary(at appURL: URL) -> [String: Any]? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ) as? [String: Any] else {
            return nil
        }
        return dict
    }

    static func bundleIdentifier(at appURL: URL) -> String? {
        infoDictionary(at: appURL)?["CFBundleIdentifier"] as? String
    }

    static func uniqueAdjacentURL(for target: URL, suffix: String) -> URL {
        let parent = target.deletingLastPathComponent()
        let baseName = target.lastPathComponent
        return parent.appendingPathComponent("\(baseName)\(suffix).\(UUID().uuidString)", isDirectory: true)
    }

    // MARK: - Bounded Streaming Download

    private func downloadFile(
        from url: URL,
        to destinationURL: URL,
        maxBytes: Int64,
        onProgress: ((Int64, Int64?) -> Void)?
    ) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(UpdateChecker.userAgent, forHTTPHeaderField: "User-Agent")

        let stream: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (stream, response) = try await session.bytes(for: request)
        } catch is CancellationError {
            throw UpdateInstallError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw UpdateInstallError.cancelled
        } catch {
            throw UpdateInstallError.downloadFailed(status: nil)
        }

        if let responseURL = response.url, !Self.isAllowedDownloadRedirectURL(responseURL) {
            stream.task.cancel()
            throw UpdateInstallError.untrustedDownloadURL
        }

        guard let http = response as? HTTPURLResponse else {
            stream.task.cancel()
            throw UpdateInstallError.downloadFailed(status: nil)
        }
        guard (200...299).contains(http.statusCode) else {
            stream.task.cancel()
            throw UpdateInstallError.downloadFailed(status: http.statusCode)
        }

        let expectedLength: Int64? = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        if let expectedLength, expectedLength > maxBytes {
            stream.task.cancel()
            throw UpdateInstallError.downloadTooLarge
        }

        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil) else {
            stream.task.cancel()
            throw UpdateInstallError.stagingFailed
        }
        let handle = try FileHandle(forWritingTo: destinationURL)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(64 * 1_024)
        var totalReceived: Int64 = 0
        var lastReportedBytes: Int64 = 0

        do {
            for try await byte in stream {
                if Task.isCancelled {
                    stream.task.cancel()
                    throw UpdateInstallError.cancelled
                }
                buffer.append(byte)
                totalReceived += 1
                if totalReceived > maxBytes {
                    stream.task.cancel()
                    throw UpdateInstallError.downloadTooLarge
                }
                if buffer.count >= 64 * 1_024 {
                    try handle.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                    if totalReceived - lastReportedBytes >= 128 * 1_024 {
                        lastReportedBytes = totalReceived
                        onProgress?(totalReceived, expectedLength)
                    }
                }
            }
            if !buffer.isEmpty {
                try handle.write(contentsOf: buffer)
            }
            onProgress?(totalReceived, expectedLength)
        } catch let error as UpdateInstallError {
            throw error
        } catch is CancellationError {
            throw UpdateInstallError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw UpdateInstallError.cancelled
        } catch {
            throw UpdateInstallError.downloadFailed(status: nil)
        }
    }

    // MARK: - Subprocess Execution

    private static let defaultProcessRunner: ProcessRunner = { executablePath, arguments in
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let stdoutQueue = DispatchQueue(label: "com.devtype.update.stdout")
            let stderrQueue = DispatchQueue(label: "com.devtype.update.stderr")
            let group = DispatchGroup()

            var stdoutData = Data()
            var stderrData = Data()

            group.enter()
            stdoutQueue.async {
                stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }

            group.enter()
            stderrQueue.async {
                stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }

            process.terminationHandler = { finishedProcess in
                group.notify(queue: DispatchQueue.global(qos: .utility)) {
                    continuation.resume(returning: UpdateProcessResult(
                        exitCode: finishedProcess.terminationStatus,
                        stdout: stdoutData,
                        stderr: stderrData
                    ))
                }
            }

            do {
                try process.run()
            } catch {
                stdoutPipe.fileHandleForWriting.closeFile()
                stderrPipe.fileHandleForWriting.closeFile()
                continuation.resume(throwing: error)
            }
        }
    }
}
