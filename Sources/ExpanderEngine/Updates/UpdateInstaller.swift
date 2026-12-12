import AppKit
import CryptoKit
import Foundation

/// Progress stages emitted by `UpdateInstaller` while installing a release.
public enum UpdateInstallStage: Equatable, Sendable {
    case checkingBundlePath
    case downloadingChecksum
    case downloadingDMG(fraction: Double)
    case verifyingChecksum
    case mountingImage
    case verifyingSignature
    case preparingSwap
    case relaunching
}

/// Why the running app bundle cannot be replaced in place.
public enum ReadOnlyBundleReason: Equatable, Sendable {
    case appTranslocated
    case nonWritableLocation
}

/// Successful completion outcomes of `UpdateInstaller.install`.
public enum UpdateInstallOutcome: Equatable, Sendable {
    /// A detached swap-and-relaunch helper has been spawned and the current app is terminating.
    case relaunchScheduled(targetBundlePath: String)
    /// The running bundle is read-only or translocated; the verified DMG was opened cleanly instead.
    case openedVerifiedDMG(dmgPath: String, reason: ReadOnlyBundleReason)
}

/// Failure modes for native in-app DMG updates.
public enum UpdateInstallError: Error, Equatable, Sendable {
    case missingReleaseAssets
    case untrustedAssetURL
    case offline
    case timedOut
    case httpError(status: Int)
    case downloadTooLarge
    case malformedChecksumFile
    case checksumMismatch(expected: String, actual: String)
    case mountFailed(reason: String)
    case missingAppInImage
    case invalidBundleIdentifier(found: String?)
    case codeSignatureVerificationFailed(reason: String)
    case gatekeeperAssessmentFailed(reason: String)
    case designatedRequirementUnavailable(target: String)
    case weakDesignatedRequirement(requirement: String)
    case designatedRequirementMismatch(expected: String, actual: String)
    case swapHelperFailed(reason: String)
    case cancelled
    case fileSystemError(reason: String)

    /// Concise, user-facing description. Never includes raw URLs or untrusted payload bytes.
    public var userMessage: String {
        switch self {
        case .missingReleaseAssets:
            return "This release does not include verifiable installer assets."
        case .untrustedAssetURL:
            return "The update download URL failed security verification."
        case .offline:
            return "No internet connection."
        case .timedOut:
            return "The update download timed out."
        case .httpError(let status):
            return "The update server returned an error (HTTP \(status))."
        case .downloadTooLarge:
            return "The downloaded update exceeded the maximum allowed size."
        case .malformedChecksumFile:
            return "The release checksum file could not be read."
        case .checksumMismatch:
            return "The downloaded update failed SHA-256 integrity verification."
        case .mountFailed:
            return "The downloaded disk image could not be mounted."
        case .missingAppInImage:
            return "The downloaded disk image did not contain DevType.app."
        case .invalidBundleIdentifier:
            return "The downloaded app bundle identifier did not match DevType."
        case .codeSignatureVerificationFailed:
            return "The downloaded app failed code signature verification."
        case .gatekeeperAssessmentFailed:
            return "The downloaded app did not pass macOS Gatekeeper assessment."
        case .designatedRequirementUnavailable:
            return "DevType could not verify the signing identity for a safe upgrade."
        case .weakDesignatedRequirement:
            return "The downloaded app is not signed with a trusted Developer ID certificate."
        case .designatedRequirementMismatch:
            return "The downloaded app's signing identity does not match the installed app."
        case .swapHelperFailed:
            return "DevType could not start the update installer helper."
        case .cancelled:
            return "The update was cancelled."
        case .fileSystemError:
            return "A file system error interrupted the update."
        }
    }
}

/// Enforces HTTPS-only redirects and strips cookies/credentials across GitHub release asset redirects.
private final class UpdateDownloadSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard request.url?.scheme?.lowercased() == "https" else {
            completionHandler(nil)
            return
        }
        var sanitized = request
        sanitized.setValue("DevType", forHTTPHeaderField: "User-Agent")
        sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        completionHandler(sanitized)
    }
}

/// Downloads, verifies, and atomically installs notarized DevType DMG updates.
///
/// Privacy: uses an ephemeral `URLSession` with no cookie, cache, or credential storage and a
/// static `User-Agent: DevType` header, matching `UpdateChecker`.
///
/// Safety: enforces strict URL allowlisting, streaming byte ceilings, SHA-256 integrity
/// verification, read-only `hdiutil attach`, `CFBundleIdentifier == com.devtype.app`,
/// `codesign --verify --strict --deep`, `spctl --assess`, and a matching Developer ID designated
/// requirement before spawning the detached atomic-swap helper.
public actor UpdateInstaller {

    public static let shared = UpdateInstaller()

    public static let expectedBundleIdentifier = "com.devtype.app"

    /// Hard ceiling for `.dmg.sha256` files (normally < 120 bytes).
    public static let maximumChecksumBytes = 4 * 1024

    /// Hard ceiling for release DMG downloads (250 MiB).
    public static let maximumDMGBytes: Int64 = 250 * 1024 * 1024

    /// Subprocess timeout for `hdiutil`, `codesign`, and `spctl`.
    public static let verificationTimeout: TimeInterval = 30

    /// Seconds the detached swap helper waits between liveness polls of the parent PID.
    public static let pollInterval = "0.2"

    /// Extra settle delay after the parent exits before replacing and reopening the bundle.
    public static let settleDelay = "0.4"

    /// Ceiling in seconds for the detached swap helper waiting on parent exit.
    public static let maxWaitSeconds = 30

    /// Injectable dependencies for deterministic unit testing without touching the network,
    /// live `/Applications`, or `NSApp.terminate`.
    public struct Dependencies: Sendable {
        public var session: URLSession?
        public var runCommand: @Sendable (String, [String], TimeInterval, Bool) -> BoundedProcess.Result?
        public var readBundleIdentifier: @Sendable (URL) -> String?
        public var readDesignatedRequirement: @Sendable (String) -> String?
        public var launchSwapHelper: @Sendable ([String]) throws -> pid_t
        public var terminateApp: @Sendable () async -> Void
        public var openVerifiedDMG: @Sendable (URL) async -> Bool
        public var currentBundleURL: @Sendable () -> URL
        public var currentPID: @Sendable () -> pid_t
        public var detectReadOnlyReason: @Sendable (URL) -> ReadOnlyBundleReason?

        public init(
            session: URLSession? = nil,
            runCommand: @escaping @Sendable (String, [String], TimeInterval, Bool) -> BoundedProcess.Result? = {
                executable, arguments, timeout, mergeStandardError in
                BoundedProcess.run(
                    executable: executable,
                    arguments: arguments,
                    timeout: timeout,
                    mergeStandardError: mergeStandardError
                )
            },
            readBundleIdentifier: @escaping @Sendable (URL) -> String? = { appURL in
                UpdateInstaller.readBundleIdentifier(at: appURL)
            },
            readDesignatedRequirement: @escaping @Sendable (String) -> String? = { path in
                ProcessIdentity.readDesignatedRequirement(forPath: path)
            },
            launchSwapHelper: @escaping @Sendable ([String]) throws -> pid_t = { arguments in
                try UpdateInstaller.spawnSwapHelper(arguments: arguments)
            },
            terminateApp: @escaping @Sendable () async -> Void = {
                PermissionCoordinator.shared.cancelPendingWork()
                await MainActor.run {
                    NSApp.terminate(nil)
                }
            },
            openVerifiedDMG: @escaping @Sendable (URL) async -> Bool = { url in
                await MainActor.run {
                    NSWorkspace.shared.open(url)
                }
            },
            currentBundleURL: @escaping @Sendable () -> URL = {
                Bundle.main.bundleURL
            },
            currentPID: @escaping @Sendable () -> pid_t = {
                getpid()
            },
            detectReadOnlyReason: @escaping @Sendable (URL) -> ReadOnlyBundleReason? = { bundleURL in
                UpdateInstaller.detectReadOnlyBundleReason(bundleURL: bundleURL)
            }
        ) {
            self.session = session
            self.runCommand = runCommand
            self.readBundleIdentifier = readBundleIdentifier
            self.readDesignatedRequirement = readDesignatedRequirement
            self.launchSwapHelper = launchSwapHelper
            self.terminateApp = terminateApp
            self.openVerifiedDMG = openVerifiedDMG
            self.currentBundleURL = currentBundleURL
            self.currentPID = currentPID
            self.detectReadOnlyReason = detectReadOnlyReason
        }
    }

    private let session: URLSession
    private let sessionDelegate: UpdateDownloadSessionDelegate
    private let dependencies: Dependencies

    public init(dependencies: Dependencies = Dependencies()) {
        self.dependencies = dependencies
        let delegate = UpdateDownloadSessionDelegate()
        self.sessionDelegate = delegate

        if let injectedSession = dependencies.session {
            self.session = injectedSession
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.waitsForConnectivity = false
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 300
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.httpShouldSetCookies = false
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        }
    }

    // MARK: - Public Installation Flow

    /// Downloads, verifies, and installs `release`.
    ///
    /// On any verification or download error, all temporary files are removed and any mounted DMG
    /// is detached cleanly before throwing.
    public func install(
        release: ReleaseInfo,
        progress: (@Sendable (UpdateInstallStage) -> Void)? = nil
    ) async throws -> UpdateInstallOutcome {
        guard let rawDMGURL = release.dmgDownloadURL,
              let rawChecksumURL = release.checksumDownloadURL else {
            throw UpdateInstallError.missingReleaseAssets
        }

        let expectedDMGName = UpdateChecker.expectedDMGAssetName(for: release.version)
        let expectedChecksumName = UpdateChecker.expectedChecksumAssetName(for: release.version)

        guard let dmgURL = UpdateChecker.sanitizedAssetDownloadURL(
            from: rawDMGURL.absoluteString,
            tagName: release.tagName,
            assetName: expectedDMGName
        ),
        let checksumURL = UpdateChecker.sanitizedAssetDownloadURL(
            from: rawChecksumURL.absoluteString,
            tagName: release.tagName,
            assetName: expectedChecksumName
        ) else {
            throw UpdateInstallError.untrustedAssetURL
        }

        progress?(.checkingBundlePath)
        let runningBundleURL = dependencies.currentBundleURL()
        let readOnlyReason = dependencies.detectReadOnlyReason(runningBundleURL)

        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-update-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        } catch {
            throw UpdateInstallError.fileSystemError(reason: "could not create staging directory")
        }

        var keepTempDirectory = false
        var mountedVolumePath: String?
        var keepMountedVolume = false
        defer {
            if let mountPoint = mountedVolumePath, !keepMountedVolume {
                detachImage(at: mountPoint)
            }
            if !keepTempDirectory {
                try? FileManager.default.removeItem(at: tempDirectory)
            }
        }

        // 1. Download and parse SHA-256 checksum file.
        progress?(.downloadingChecksum)
        let checksumData = try await downloadBoundedData(
            from: checksumURL,
            maximumBytes: Self.maximumChecksumBytes
        )
        guard let checksumText = String(data: checksumData, encoding: .utf8),
              let expectedSHA256 = Self.parseSHA256File(checksumText, expectedFilename: expectedDMGName) else {
            throw UpdateInstallError.malformedChecksumFile
        }

        // 2. Stream DMG to disk while computing SHA-256 incrementally.
        let localDMGURL = tempDirectory.appendingPathComponent(expectedDMGName, isDirectory: false)
        progress?(.downloadingDMG(fraction: 0))
        let actualSHA256 = try await downloadFileAndHash(
            from: dmgURL,
            to: localDMGURL,
            maximumBytes: Self.maximumDMGBytes,
            onProgress: { fraction in
                progress?(.downloadingDMG(fraction: fraction))
            }
        )

        // 3. Verify SHA-256 digest before touching hdiutil.
        progress?(.verifyingChecksum)
        guard actualSHA256 == expectedSHA256 else {
            DevTypeLog.updates.error("update DMG SHA-256 mismatch")
            throw UpdateInstallError.checksumMismatch(expected: expectedSHA256, actual: actualSHA256)
        }

        // 4. Mount the verified DMG read-only without showing it in Finder.
        progress?(.mountingImage)
        let mountPoint = try mountReadOnlyImage(at: localDMGURL)
        mountedVolumePath = mountPoint

        // 5. Verify mounted DevType.app bundle ID, signature, Gatekeeper, and Developer ID identity.
        progress?(.verifyingSignature)
        let mountedAppURL = URL(fileURLWithPath: mountPoint, isDirectory: true)
            .appendingPathComponent("DevType.app", isDirectory: true)
        try validateMountedBundle(
            at: mountedAppURL,
            runningBundleURL: runningBundleURL,
            requireMatchingRunningRequirement: readOnlyReason == nil
        )

        // 6. If running from a read-only volume or App Translocation, avoid partial writes
        //    and open the verified DMG cleanly in Finder.
        if let readOnlyReason {
            detachImage(at: mountPoint)
            mountedVolumePath = nil
            keepTempDirectory = true
            let opened = await dependencies.openVerifiedDMG(localDMGURL)
            guard opened else {
                keepTempDirectory = false
                throw UpdateInstallError.fileSystemError(reason: "could not open verified disk image")
            }
            DevTypeLog.updates.info(
                "opened verified DMG for read-only install \(DevTypeLog.publicPathMetadata(localDMGURL.path), privacy: .public)"
            )
            return .openedVerifiedDMG(dmgPath: localDMGURL.path, reason: readOnlyReason)
        }

        // 7. Launch detached atomic swap-and-relaunch helper and terminate current app.
        progress?(.preparingSwap)
        let arguments = Self.swapHelperArguments(
            pid: dependencies.currentPID(),
            sourceAppPath: mountedAppURL.path,
            destinationAppPath: runningBundleURL.path,
            mountPoint: mountPoint,
            tempDirectoryPath: tempDirectory.path
        )

        do {
            let helperPID = try dependencies.launchSwapHelper(arguments)
            keepMountedVolume = true
            keepTempDirectory = true
            DevTypeLog.updates.info(
                "update swap helper spawned pid=\(helperPID, privacy: .public) \(DevTypeLog.publicPathMetadata(runningBundleURL.path), privacy: .public)"
            )
        } catch {
            throw UpdateInstallError.swapHelperFailed(reason: error.localizedDescription)
        }

        progress?(.relaunching)
        await dependencies.terminateApp()
        return .relaunchScheduled(targetBundlePath: runningBundleURL.path)
    }

    // MARK: - Networking

    private func makeRequest(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("DevType", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func downloadBoundedData(from url: URL, maximumBytes: Int) async throws -> Data {
        let request = makeRequest(for: url)
        let stream: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (stream, response) = try await session.bytes(for: request)
        } catch {
            throw Self.mapNetworkError(error)
        }

        try Self.validateHTTPResponse(response)

        if response.expectedContentLength > Int64(maximumBytes) {
            stream.task.cancel()
            throw UpdateInstallError.downloadTooLarge
        }

        var data = Data()
        data.reserveCapacity(min(maximumBytes, 4096))
        do {
            for try await byte in stream {
                if Task.isCancelled {
                    stream.task.cancel()
                    throw UpdateInstallError.cancelled
                }
                data.append(byte)
                if data.count > maximumBytes {
                    stream.task.cancel()
                    throw UpdateInstallError.downloadTooLarge
                }
            }
        } catch let error as UpdateInstallError {
            throw error
        } catch {
            throw Self.mapNetworkError(error)
        }
        return data
    }

    private func downloadFileAndHash(
        from url: URL,
        to destinationURL: URL,
        maximumBytes: Int64,
        onProgress: @Sendable (Double) -> Void
    ) async throws -> String {
        let request = makeRequest(for: url)
        let stream: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (stream, response) = try await session.bytes(for: request)
        } catch {
            throw Self.mapNetworkError(error)
        }

        try Self.validateHTTPResponse(response)

        let expectedLength = response.expectedContentLength
        if expectedLength > maximumBytes {
            stream.task.cancel()
            throw UpdateInstallError.downloadTooLarge
        }

        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil) else {
            stream.task.cancel()
            throw UpdateInstallError.fileSystemError(reason: "could not create temporary DMG file")
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: destinationURL)
        } catch {
            stream.task.cancel()
            throw UpdateInstallError.fileSystemError(reason: "could not open temporary DMG file")
        }
        defer {
            try? handle.close()
        }

        var hasher = SHA256()
        var chunk = Data()
        let chunkLimit = 64 * 1024
        chunk.reserveCapacity(chunkLimit)
        var totalBytes: Int64 = 0
        var lastReportedFraction: Double = 0

        do {
            for try await byte in stream {
                if Task.isCancelled {
                    stream.task.cancel()
                    throw UpdateInstallError.cancelled
                }
                totalBytes += 1
                if totalBytes > maximumBytes {
                    stream.task.cancel()
                    throw UpdateInstallError.downloadTooLarge
                }
                chunk.append(byte)
                if chunk.count >= chunkLimit {
                    try handle.write(contentsOf: chunk)
                    hasher.update(data: chunk)
                    chunk.removeAll(keepingCapacity: true)
                    if expectedLength > 0 {
                        let fraction = min(max(Double(totalBytes) / Double(expectedLength), 0), 1)
                        if fraction - lastReportedFraction >= 0.01 {
                            lastReportedFraction = fraction
                            onProgress(fraction)
                        }
                    }
                }
            }

            if !chunk.isEmpty {
                try handle.write(contentsOf: chunk)
                hasher.update(data: chunk)
                chunk.removeAll(keepingCapacity: false)
            }
            try handle.synchronize()
        } catch let error as UpdateInstallError {
            throw error
        } catch {
            throw Self.mapNetworkError(error)
        }

        onProgress(1)
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func validateHTTPResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw UpdateInstallError.httpError(status: 0)
        }
        guard (200...299).contains(http.statusCode) else {
            throw UpdateInstallError.httpError(status: http.statusCode)
        }
    }

    private static func mapNetworkError(_ error: Error) -> UpdateInstallError {
        if let installError = error as? UpdateInstallError {
            return installError
        }
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return .offline
            case .timedOut:
                return .timedOut
            case .cancelled:
                return .cancelled
            default:
                return .httpError(status: urlError.errorCode)
            }
        }
        return .fileSystemError(reason: "transfer interrupted")
    }

    // MARK: - Checksum Parsing

    /// Parses a `shasum -a 256` checksum file (`<64-hex>  <filename>`) for `expectedFilename`.
    public static func parseSHA256File(_ text: String, expectedFilename: String) -> String? {
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count == 1, let line = lines.first else { return nil }

        let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true) { $0 == " " || $0 == "\t" }
        guard parts.count == 2 else { return nil }

        let rawHash = String(parts[0]).lowercased()
        var filename = String(parts[1]).trimmingCharacters(in: .whitespaces)
        if filename.hasPrefix("*") {
            filename = String(filename.dropFirst())
        }

        guard rawHash.count == 64,
              rawHash.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }),
              filename == expectedFilename else {
            return nil
        }
        return rawHash
    }

    // MARK: - Read-Only / App Translocation Detection

    /// Detects whether the running app bundle is under App Translocation or on a read-only/non-writable path.
    public static func detectReadOnlyBundleReason(
        bundleURL: URL,
        fileManager: FileManager = .default
    ) -> ReadOnlyBundleReason? {
        let standardizedPath = bundleURL.standardizedFileURL.path
        if standardizedPath.contains("/AppTranslocation/") {
            return .appTranslocated
        }

        if let values = try? bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           values.volumeIsReadOnly == true {
            return .nonWritableLocation
        }

        let parentPath = bundleURL.deletingLastPathComponent().path
        if !fileManager.isWritableFile(atPath: parentPath) || !fileManager.isWritableFile(atPath: standardizedPath) {
            return .nonWritableLocation
        }
        return nil
    }

    // MARK: - DMG Mounting & Bundle Verification

    private func mountReadOnlyImage(at dmgURL: URL) throws -> String {
        guard let result = dependencies.runCommand(
            "/usr/bin/hdiutil",
            ["attach", "-nobrowse", "-readonly", "-plist", dmgURL.path],
            Self.verificationTimeout,
            false
        ), result.succeeded else {
            throw UpdateInstallError.mountFailed(reason: "hdiutil attach failed")
        }

        guard let mountPoint = Self.parseMountPoint(fromHdiutilPlist: result.output) else {
            throw UpdateInstallError.mountFailed(reason: "mount point missing from hdiutil output")
        }
        return mountPoint
    }

    private func detachImage(at mountPoint: String) {
        let graceful = dependencies.runCommand(
            "/usr/bin/hdiutil",
            ["detach", mountPoint, "-quiet"],
            Self.verificationTimeout,
            true
        )
        if graceful?.succeeded == true {
            return
        }
        _ = dependencies.runCommand(
            "/usr/bin/hdiutil",
            ["detach", "-force", mountPoint, "-quiet"],
            Self.verificationTimeout,
            true
        )
    }

    /// Extracts the first `mount-point` from `hdiutil attach -plist` output.
    public static func parseMountPoint(fromHdiutilPlist output: String) -> String? {
        guard let data = output.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let root = plist as? [String: Any],
              let entities = root["system-entities"] as? [[String: Any]] else {
            return nil
        }

        for entity in entities {
            if let mountPoint = entity["mount-point"] as? String, !mountPoint.isEmpty {
                return mountPoint
            }
        }
        return nil
    }

    /// Verifies the mounted `DevType.app` before swapping or exposing it to the user.
    func validateMountedBundle(
        at mountedAppURL: URL,
        runningBundleURL: URL,
        requireMatchingRunningRequirement: Bool
    ) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: mountedAppURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw UpdateInstallError.missingAppInImage
        }
        let resourceValues = try? mountedAppURL.resourceValues(forKeys: [.isSymbolicLinkKey])
        if resourceValues?.isSymbolicLink == true {
            throw UpdateInstallError.missingAppInImage
        }

        let bundleID = dependencies.readBundleIdentifier(mountedAppURL)
        guard bundleID == Self.expectedBundleIdentifier else {
            throw UpdateInstallError.invalidBundleIdentifier(found: bundleID)
        }

        guard let codesignResult = dependencies.runCommand(
            "/usr/bin/codesign",
            ["--verify", "--strict", "--deep", "--verbose=2", mountedAppURL.path],
            Self.verificationTimeout,
            true
        ), codesignResult.succeeded else {
            throw UpdateInstallError.codeSignatureVerificationFailed(reason: "codesign --verify failed")
        }

        guard let spctlResult = dependencies.runCommand(
            "/usr/sbin/spctl",
            ["--assess", "--type", "execute", "--verbose=2", mountedAppURL.path],
            Self.verificationTimeout,
            true
        ), spctlResult.succeeded else {
            throw UpdateInstallError.gatekeeperAssessmentFailed(reason: "spctl --assess failed")
        }

        guard let candidateRequirement = dependencies.readDesignatedRequirement(mountedAppURL.path),
              !candidateRequirement.isEmpty else {
            throw UpdateInstallError.designatedRequirementUnavailable(target: "downloaded")
        }

        guard Self.isDeveloperIDDesignatedRequirement(candidateRequirement) else {
            throw UpdateInstallError.weakDesignatedRequirement(requirement: candidateRequirement)
        }

        if requireMatchingRunningRequirement {
            guard let runningRequirement = dependencies.readDesignatedRequirement(runningBundleURL.path),
                  !runningRequirement.isEmpty else {
                throw UpdateInstallError.designatedRequirementUnavailable(target: "installed")
            }
            guard Self.isDeveloperIDDesignatedRequirement(runningRequirement),
                  candidateRequirement == runningRequirement else {
                throw UpdateInstallError.designatedRequirementMismatch(
                    expected: runningRequirement,
                    actual: candidateRequirement
                )
            }
        }
    }

    /// Reads `CFBundleIdentifier` from `<appURL>/Contents/Info.plist`.
    public static func readBundleIdentifier(at appURL: URL) -> String? {
        let plistURL = appURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any],
              let bundleID = dict["CFBundleIdentifier"] as? String,
              !bundleID.isEmpty else {
            return nil
        }
        return bundleID
    }

    /// Returns true only when `requirement` is a cert-pinned Developer ID Application designated
    /// requirement for `com.devtype.app` (never ad-hoc / CDHash-pinned).
    public static func isDeveloperIDDesignatedRequirement(_ requirement: String) -> Bool {
        let trimmed = requirement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let lowered = trimmed.lowercased()
        if lowered.contains("cdhash") {
            return false
        }

        let hasExpectedIdentifier = trimmed.contains("identifier \"\(expectedBundleIdentifier)\"")
        let hasAppleAnchor = trimmed.contains("anchor apple generic")
        // Apple Developer ID Certification Authority (1.2.840.113635.100.6.2.6) and
        // Developer ID Application leaf marker (1.2.840.113635.100.6.1.13).
        let hasDeveloperIDOID = trimmed.contains("1.2.840.113635.100.6.2.6")
            && trimmed.contains("1.2.840.113635.100.6.1.13")
        return hasExpectedIdentifier && hasAppleAnchor && hasDeveloperIDOID
    }

    // MARK: - Detached Atomic Swap & Relaunch Helper

    /// Detached POSIX `/bin/sh` helper mirroring `Scripts/install-app.sh`'s staged atomic swap and
    /// rollback flow, plus `AppRelauncher`'s PID-wait relaunch guard.
    ///
    /// Positional parameters (`$1`..`$8`):
    /// 1. `pid` — parent DevType PID to wait for
    /// 2. `src_app` — mounted `DevType.app` inside the read-only DMG
    /// 3. `dest_app` — installed `DevType.app` to replace atomically
    /// 4. `mount_point` — DMG mount point to detach after swap
    /// 5. `temp_dir` — temporary download staging directory to delete
    /// 6. `poll` — poll interval seconds
    /// 7. `settle` — post-exit settle delay seconds
    /// 8. `limit` — maximum poll iterations
    public static let swapHelperScript = """
    set -u
    pid="$1"
    src_app="$2"
    dest_app="$3"
    mount_point="$4"
    temp_dir="$5"
    poll="$6"
    settle="$7"
    limit="$8"
    bundle_id="com.devtype.app"

    cleanup_mount() {
      if [ -n "$mount_point" ] && [ -d "$mount_point" ]; then
        /usr/bin/hdiutil detach "$mount_point" -quiet >/dev/null 2>&1 || \
          /usr/bin/hdiutil detach -force "$mount_point" -quiet >/dev/null 2>&1 || true
      fi
      if [ -n "$temp_dir" ] && [ -d "$temp_dir" ]; then
        /bin/rm -rf "$temp_dir" >/dev/null 2>&1 || true
      fi
    }

    validate_bundle() {
      target="$1"
      [ -d "$target" ] || return 1
      /usr/bin/codesign --verify --strict --deep "$target" >/dev/null 2>&1 || return 1
      found_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/Contents/Info.plist" 2>/dev/null || true)"
      [ "$found_id" = "$bundle_id" ] || return 1
      return 0
    }

    waited=0
    while kill -0 "$pid" 2>/dev/null; do
      sleep "$poll"
      waited=$((waited + 1))
      if [ "$waited" -ge "$limit" ]; then break; fi
    done
    if kill -0 "$pid" 2>/dev/null; then
      cleanup_mount
      exit 0
    fi

    sleep "$settle"

    existing_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$dest_app/Contents/Info.plist" 2>/dev/null || true)"
    if [ "$existing_id" != "$bundle_id" ]; then
      cleanup_mount
      exit 1
    fi

    staging="${dest_app}.new.$$"
    previous="${dest_app}.previous.$$"
    invalid="${dest_app}.invalid.$$"

    /bin/rm -rf "$staging" >/dev/null 2>&1 || true
    if ! /usr/bin/ditto "$src_app" "$staging" >/dev/null 2>&1; then
      /bin/rm -rf "$staging" >/dev/null 2>&1 || true
      cleanup_mount
      /usr/bin/open "$dest_app" >/dev/null 2>&1 || true
      exit 1
    fi

    if ! validate_bundle "$staging"; then
      /bin/rm -rf "$staging" >/dev/null 2>&1 || true
      cleanup_mount
      /usr/bin/open "$dest_app" >/dev/null 2>&1 || true
      exit 1
    fi

    if ! /bin/mv "$dest_app" "$previous" >/dev/null 2>&1; then
      /bin/rm -rf "$staging" >/dev/null 2>&1 || true
      cleanup_mount
      /usr/bin/open "$dest_app" >/dev/null 2>&1 || true
      exit 1
    fi

    if ! /bin/mv "$staging" "$dest_app" >/dev/null 2>&1; then
      /bin/rm -rf "$staging" >/dev/null 2>&1 || true
      /bin/mv "$previous" "$dest_app" >/dev/null 2>&1 || true
      cleanup_mount
      /usr/bin/open "$dest_app" >/dev/null 2>&1 || true
      exit 1
    fi

    if ! validate_bundle "$dest_app"; then
      if /bin/mv "$dest_app" "$invalid" >/dev/null 2>&1; then
        /bin/mv "$previous" "$dest_app" >/dev/null 2>&1 || true
        /bin/rm -rf "$invalid" >/dev/null 2>&1 || true
      fi
      cleanup_mount
      /usr/bin/open "$dest_app" >/dev/null 2>&1 || true
      exit 1
    fi

    /bin/rm -rf "$previous" >/dev/null 2>&1 || true
    cleanup_mount
    exec /usr/bin/open "$dest_app"
    """

    /// Builds the full `/bin/sh` argument vector for the detached swap-and-relaunch helper.
    public static func swapHelperArguments(
        pid: pid_t,
        sourceAppPath: String,
        destinationAppPath: String,
        mountPoint: String,
        tempDirectoryPath: String
    ) -> [String] {
        let iterations = max(1, Int((Double(maxWaitSeconds) / (Double(pollInterval) ?? 0.2)).rounded()))
        return [
            "-c",
            swapHelperScript,
            "sh",
            String(pid),
            sourceAppPath,
            destinationAppPath,
            mountPoint,
            tempDirectoryPath,
            pollInterval,
            settleDelay,
            String(iterations)
        ]
    }

    private static func spawnSwapHelper(arguments: [String]) throws -> pid_t {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process.processIdentifier
    }

    /// Performs an atomic staged bundle swap with automatic rollback if post-swap validation fails.
    /// Used to verify the exact staging/swap/rollback contract deterministically in unit tests.
    static func performStagedSwap(
        sourceAppURL: URL,
        destinationURL: URL,
        fileManager: FileManager = .default,
        validateBundle: (URL) -> Bool
    ) throws {
        let parentURL = destinationURL.deletingLastPathComponent()
        let suffix = UUID().uuidString
        let stagingURL = parentURL.appendingPathComponent("\(destinationURL.lastPathComponent).new.\(suffix)", isDirectory: true)
        let previousURL = parentURL.appendingPathComponent("\(destinationURL.lastPathComponent).previous.\(suffix)", isDirectory: true)
        let invalidURL = parentURL.appendingPathComponent("\(destinationURL.lastPathComponent).invalid.\(suffix)", isDirectory: true)

        do {
            try fileManager.copyItem(at: sourceAppURL, to: stagingURL)
        } catch {
            try? fileManager.removeItem(at: stagingURL)
            throw UpdateInstallError.fileSystemError(reason: "could not stage replacement bundle")
        }

        guard validateBundle(stagingURL) else {
            try? fileManager.removeItem(at: stagingURL)
            throw UpdateInstallError.codeSignatureVerificationFailed(reason: "staged bundle validation failed")
        }

        let hadExisting = fileManager.fileExists(atPath: destinationURL.path)
        if hadExisting {
            do {
                try fileManager.moveItem(at: destinationURL, to: previousURL)
            } catch {
                try? fileManager.removeItem(at: stagingURL)
                throw UpdateInstallError.fileSystemError(reason: "could not preserve existing bundle")
            }
        }

        do {
            try fileManager.moveItem(at: stagingURL, to: destinationURL)
        } catch {
            try? fileManager.removeItem(at: stagingURL)
            if hadExisting {
                try? fileManager.moveItem(at: previousURL, to: destinationURL)
            }
            throw UpdateInstallError.fileSystemError(reason: "could not move staged bundle into place")
        }

        guard validateBundle(destinationURL) else {
            try? fileManager.moveItem(at: destinationURL, to: invalidURL)
            if hadExisting {
                try? fileManager.moveItem(at: previousURL, to: destinationURL)
            }
            try? fileManager.removeItem(at: invalidURL)
            throw UpdateInstallError.codeSignatureVerificationFailed(reason: "installed bundle validation failed")
        }

        if hadExisting {
            try? fileManager.removeItem(at: previousURL)
        }
    }
}
