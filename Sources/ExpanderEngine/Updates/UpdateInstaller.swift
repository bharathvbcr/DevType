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
            return "The downloaded application is not signed by the same developer as the installed DevType."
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
    public static let maximumDMGBytes: Int64 = 250 * 1_024 * 1_024
    public static let maximumChecksumBytes: Int64 = Int64(UpdateChecker.maximumChecksumBytes)

    private let session: URLSession
    private let redirectDelegate: GitHubAssetRedirectDelegate?
    private let runProcess: ProcessRunner
    private let runningAppURL: URL?

    /// - Parameter runningAppURL: the bundle whose signing identity a new build must match
    ///   (see `verifySigningIdentityMatchesRunningApp`); `nil` outside a packaged app.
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

    /// Confirms clean launch of an upgraded build. Keeps the rollback backup available for manual rollback.
    public static func confirmCleanLaunch(currentVersion: AppVersion? = AppVersion.current()) {
        UpdatePreferences.confirmCleanLaunch(currentVersion: currentVersion)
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
            try await verifySigningIdentityMatchesRunningApp(appURL)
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
            try await verifySigningIdentityMatchesRunningApp(stagingURL)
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

        if let expectedVersion {
            UpdatePreferences.recordInstalledUpdate(
                version: expectedVersion,
                assetSHA256: verifiedSHA256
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

    /// Detached `/bin/sh` program behind `spawnRelaunchHelper`.
    ///
    /// Positional parameters: `$1` PID to wait for, `$2` app to open, `$3` rollback backup
    /// (may be empty), `$4` poll interval, `$5` poll ceiling, `$6` opener executable.
    ///
    /// Same rule as `AppRelauncher.waiterScript`: if the old process is still alive when the
    /// ceiling expires (terminate vetoed by a sheet, say), the helper exits without opening
    /// anything, because a second instance under the same TCC identity is the state the event
    /// tap breaks in. It opens without `-n` for the same reason: `-n` forces a new instance
    /// even when one is running.
    public static let relaunchHelperScript = """
    pid="$1"; app="$2"; prev="$3"; poll="$4"; limit="$5"; opener="$6"; i=0
    while kill -0 "$pid" 2>/dev/null; do
      if [ "$i" -ge "$limit" ]; then break; fi
      sleep "$poll"
      i=$((i + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      exit 0
    fi
    if ! "$opener" "$app"; then
      if [ -n "$prev" ] && [ -d "$prev" ]; then
        invalid="${app}.launchfailed.$$"
        if mv "$app" "$invalid" && mv "$prev" "$app"; then
          rm -rf "$invalid"
          "$opener" "$app" || true
        fi
      fi
    fi
    """

    /// Full `/bin/sh` argument vector for the relaunch helper, exposed for tests.
    static func relaunchHelperArguments(
        appURL: URL,
        previousBackupURL: URL?,
        currentPID: Int32,
        pollInterval: String = relaunchPollInterval,
        maxPolls: Int = relaunchMaxPolls,
        opener: String = "/usr/bin/open"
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
            opener
        ]
    }

    /// Spawns a detached helper process that waits for `currentPID` to exit, launches `appURL`,
    /// and restores `previousBackupURL` automatically if launching the new bundle fails. If the
    /// process outlives the wait, the helper gives up instead of starting a second instance.
    public static func spawnRelaunchHelper(
        appURL: URL,
        previousBackupURL: URL?,
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = relaunchHelperArguments(
            appURL: appURL,
            previousBackupURL: previousBackupURL,
            currentPID: currentPID
        )
        process.standardInput = nil
        process.standardOutput = nil
        process.standardError = nil
        do {
            try process.run()
        } catch {
            throw UpdateInstallError.relaunchFailed
        }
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

    /// When the running DevType is signed with a Developer ID, requires `candidateURL` to carry
    /// the identical designated requirement (same identifier, same Developer ID team).
    ///
    /// Opportunistic by design: an ad-hoc or development build has a CDHash-pinned requirement
    /// that no other build can match, so the check is skipped there and the mandatory
    /// unnotarized-release confirmation in `UpdateFlow` remains the guard. Once the running app
    /// is Developer ID signed, an update signed by anyone else (or whose requirement cannot be
    /// read) is refused before it touches the installed bundle; `codesign --verify` alone only
    /// proves the bundle is intact, not who signed it.
    public func verifySigningIdentityMatchesRunningApp(_ candidateURL: URL) async throws {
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
