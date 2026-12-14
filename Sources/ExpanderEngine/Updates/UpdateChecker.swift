import Foundation

/// A verified release asset entry parsed from a GitHub Release payload.
public struct ReleaseAsset: Equatable, Sendable {
    /// Strict asset filename (`DevType-X.Y.Z.dmg` or `DevType-X.Y.Z.dmg.sha256`).
    public let name: String
    /// Canonical `https://github.com/<owner>/<repo>/releases/download/<tag>/<name>` URL.
    public let downloadURL: URL
    /// Declared byte size from GitHub Releases metadata, when present.
    public let size: Int64?
    /// Lowercase 64-character hex SHA-256 digest when provided by the GitHub API (`sha256:...`).
    public let digestSHA256: String?

    public init(
        name: String,
        downloadURL: URL,
        size: Int64? = nil,
        digestSHA256: String? = nil
    ) {
        self.name = name
        self.downloadURL = downloadURL
        self.size = size
        self.digestSHA256 = digestSHA256
    }
}

/// What a release looks like once parsed out of the GitHub Releases payload.
public struct ReleaseInfo: Equatable, Sendable {
    /// Parsed from the release's `tag_name`.
    public let version: AppVersion
    /// The tag exactly as GitHub reports it (`v1.3.0`).
    public let tagName: String
    /// Human-readable release name, when GitHub has one.
    public let name: String?
    /// Curated release notes body. Truncated to `UpdateChecker.maximumNotesCharacters`.
    public let notes: String
    /// The release page. Always a `github.com` URL on the configured repository — see
    /// `UpdateChecker.sanitizedReleaseURL(from:)`.
    public let releaseURL: URL
    /// Publication timestamp, when parseable.
    public let publishedAt: Date?
    /// Canonical DMG asset (`DevType-X.Y.Z.dmg`), when present in the release inventory.
    public let dmgAsset: ReleaseAsset?
    /// Canonical companion checksum asset (`DevType-X.Y.Z.dmg.sha256`), when present.
    public let checksumAsset: ReleaseAsset?
    /// Resolved lowercase SHA-256 hex digest of the DMG asset, when known.
    public let assetDigestSHA256: String?
    /// Optional build number (`CFBundleVersion`) extracted from release metadata, when present.
    public let buildNumber: String?
    /// True when this release shares the running version's tag but has different published bytes
    /// or build metadata (a `DEVTYPE_ALLOW_REPUBLISH=1` hotfix).
    public let isRepublished: Bool

    /// True when the release includes both the canonical DMG and its `.sha256` companion asset
    /// required for verified in-app installation.
    public var canInstallInApp: Bool {
        dmgAsset != nil && checksumAsset != nil
    }

    public init(
        version: AppVersion,
        tagName: String,
        name: String?,
        notes: String,
        releaseURL: URL,
        publishedAt: Date?,
        dmgAsset: ReleaseAsset? = nil,
        checksumAsset: ReleaseAsset? = nil,
        assetDigestSHA256: String? = nil,
        buildNumber: String? = nil,
        isRepublished: Bool = false
    ) {
        self.version = version
        self.tagName = tagName
        self.name = name
        self.notes = notes
        self.releaseURL = releaseURL
        self.publishedAt = publishedAt
        self.dmgAsset = dmgAsset
        self.checksumAsset = checksumAsset
        self.assetDigestSHA256 = assetDigestSHA256 ?? dmgAsset?.digestSHA256
        self.buildNumber = buildNumber
        self.isRepublished = isRepublished
    }

    /// Returns a copy with resolved digest / republished metadata attached.
    public func withMetadata(
        assetDigestSHA256: String? = nil,
        isRepublished: Bool? = nil
    ) -> ReleaseInfo {
        ReleaseInfo(
            version: version,
            tagName: tagName,
            name: name,
            notes: notes,
            releaseURL: releaseURL,
            publishedAt: publishedAt,
            dmgAsset: dmgAsset,
            checksumAsset: checksumAsset,
            assetDigestSHA256: assetDigestSHA256 ?? self.assetDigestSHA256,
            buildNumber: buildNumber,
            isRepublished: isRepublished ?? self.isRepublished
        )
    }
}

/// The result of one check.
///
/// Failure cases are **distinct from** `.upToDate` on purpose. A check that could not run must
/// never render the same "You're up to date" UI as a check that ran and confirmed it — that is
/// how a silently broken updater comes to mean "no updates exist" and users sit on a version
/// with a known bug for months.
public enum UpdateCheckOutcome: Equatable, Sendable {
    /// A newer release exists and the user has not skipped it.
    case updateAvailable(ReleaseInfo)
    /// The check ran and the running build is current (or ahead of) the latest release.
    case upToDate(current: AppVersion, latest: AppVersion)
    /// A newer release exists but the user chose "Skip This Version".
    case skipped(ReleaseInfo)
    /// The running build's own version could not be determined, so no comparison is meaningful.
    case undeterminedLocalVersion(raw: String?)
    /// The check did not complete.
    case failed(UpdateCheckError)
}

public enum UpdateCheckError: Error, Equatable, Sendable {
    case offline
    case timedOut
    case rateLimited
    case notFound
    case httpError(status: Int)
    case malformedResponse(reason: String)
    case responseTooLarge
    case cancelled

    /// A short, non-technical sentence for the UI. Never contains a URL or raw payload.
    public var userMessage: String {
        switch self {
        case .offline:
            return "No internet connection."
        case .timedOut:
            return "The update check timed out."
        case .rateLimited:
            return "GitHub rate limit reached. Try again later."
        case .notFound:
            return "No published releases were found."
        case .httpError(let status):
            return "GitHub returned an error (HTTP \(status))."
        case .malformedResponse:
            return "The release information could not be read."
        case .responseTooLarge:
            return "The release information was unexpectedly large."
        case .cancelled:
            return "The update check was cancelled."
        }
    }
}

/// Checks GitHub Releases for a newer or republished DevType release, and exposes the
/// verified release asset pair (`DevType-X.Y.Z.dmg` and `.sha256`) for `UpdateInstaller`.
///
/// Privacy: an ephemeral session with no cookie, cache, or credential storage; a static
/// `User-Agent` carrying no version, machine, or install identifier; no request body; and
/// nothing sent anywhere except the public releases endpoint of the configured repository.
public actor UpdateChecker {

    public static let shared = UpdateChecker()

    /// Owner/repo the checker talks to. Matches the `origin` remote and the release workflow.
    public static let repositoryOwner = "bharathvbcr"
    public static let repositoryName = "DevType"

    /// Static version-free User-Agent sent on every update check and asset download.
    public static let userAgent = "DevType"

    /// Release notes are shown in a fixed-size panel; a multi-megabyte body would be a memory
    /// and layout problem, not a feature. Bodies longer than this are truncated for display.
    public static let maximumNotesCharacters = 8_000

    /// Hard ceiling on the response DevType will read. The latest-release payload is a few KB;
    /// this bounds a hostile or malfunctioning endpoint rather than trusting `Content-Length`.
    public static let maximumResponseBytes = 512 * 1024

    /// Hard ceiling on a companion `.sha256` checksum asset (~85 bytes expected).
    public static let maximumChecksumBytes = 4 * 1024

    private let session: URLSession
    private let endpoint: URL

    /// Builds DevType's privacy-preserving ephemeral session: no cookies, no credential storage,
    /// no disk/memory cache. Shared by `UpdateChecker` and `UpdateInstaller`.
    public static func makeEphemeralSession(
        timeoutForRequest: TimeInterval = 10,
        timeoutForResource: TimeInterval = 20,
        delegate: URLSessionDelegate? = nil
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeoutForRequest
        config.timeoutIntervalForResource = timeoutForResource
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    public init(
        endpoint: URL? = nil,
        session: URLSession? = nil
    ) {
        self.endpoint = endpoint ?? URL(
            string: "https://api.github.com/repos/\(Self.repositoryOwner)/\(Self.repositoryName)/releases/latest"
        )!

        if let session {
            self.session = session
        } else {
            self.session = Self.makeEphemeralSession()
        }
    }

    // MARK: - Public API

    /// Runs a check and classifies the result.
    ///
    /// `currentVersion` defaults to the running bundle's. On success the last-check timestamp and
    /// last-found version are recorded; on failure neither is touched, so a stale "checked today"
    /// can never be produced by a check that did not complete.
    ///
    /// When the remote tag version matches `currentVersion`, `check` also inspects asset SHA-256
    /// digest and build number metadata so releases republished with `DEVTYPE_ALLOW_REPUBLISH=1`
    /// are detected rather than reported as `.upToDate`.
    public func check(
        currentVersion: AppVersion? = AppVersion.current(),
        currentBuildNumber: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
        installedAssetSHA256: String? = UpdatePreferences.installedAssetSHA256,
        honorSkip: Bool = true
    ) async -> UpdateCheckOutcome {
        guard let currentVersion else {
            let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            DevTypeLog.updates.error("update check aborted: local version unparseable")
            return .undeterminedLocalVersion(raw: raw)
        }

        var release: ReleaseInfo
        do {
            release = try await fetchLatestRelease()
        } catch let error as UpdateCheckError {
            DevTypeLog.updates.error(
                "update check failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return .failed(error)
        } catch {
            return .failed(.malformedResponse(reason: "unexpected error"))
        }

        let versionComparison = AppVersion.compare(release.version, currentVersion)

        // When the tag matches the running version, resolve the companion `.sha256` digest
        // (if not already provided by the GitHub API `digest` field) to detect republished builds.
        if versionComparison == .orderedSame,
           release.assetDigestSHA256 == nil,
           let checksumAsset = release.checksumAsset,
           let dmgAsset = release.dmgAsset {
            if let digest = try? await fetchChecksumDigest(
                from: checksumAsset.downloadURL,
                expectedAssetName: dmgAsset.name
            ) {
                release = release.withMetadata(assetDigestSHA256: digest)
            }
        }

        let isRepublished = Self.isRepublishedRelease(
            release: release,
            currentVersion: currentVersion,
            currentBuildNumber: currentBuildNumber,
            installedAssetSHA256: installedAssetSHA256,
            installedVersion: UpdatePreferences.installedVersion
        )
        if isRepublished {
            release = release.withMetadata(isRepublished: true)
        }

        UpdatePreferences.recordSuccessfulCheck(
            latestVersion: release.version,
            assetSHA256: release.assetDigestSHA256,
            isRepublished: isRepublished
        )

        guard versionComparison == .orderedDescending || isRepublished else {
            DevTypeLog.updates.info("up to date (local ahead of or equal to latest release)")
            return .upToDate(current: currentVersion, latest: release.version)
        }

        if honorSkip, UpdatePreferences.isSkipped(release.version, assetSHA256: release.assetDigestSHA256) {
            return .skipped(release)
        }
        return .updateAvailable(release)
    }

    /// Runs a check only if automatic checks are on (default on; the user can turn them off) and
    /// the interval has elapsed.
    /// Returns `nil` when no check was attempted, so a caller cannot mistake "did not run" for
    /// an outcome.
    public func checkIfDue(currentVersion: AppVersion? = AppVersion.current()) async -> UpdateCheckOutcome? {
        guard UpdatePreferences.isAutomaticCheckDue() else { return nil }
        return await check(currentVersion: currentVersion)
    }

    /// Evaluates whether a release with the same tag version as `currentVersion` is a republished
    /// build (`DEVTYPE_ALLOW_REPUBLISH=1`) based on asset SHA-256 digest or build number.
    static func isRepublishedRelease(
        release: ReleaseInfo,
        currentVersion: AppVersion,
        currentBuildNumber: String?,
        installedAssetSHA256: String?,
        installedVersion: String?
    ) -> Bool {
        guard AppVersion.compare(release.version, currentVersion) == .orderedSame else {
            return false
        }

        // 1. Compare DMG SHA-256 digest when we know the digest of the installed build for this version.
        if let remoteDigest = release.assetDigestSHA256?.lowercased(), !remoteDigest.isEmpty,
           let localDigest = installedAssetSHA256?.lowercased(), !localDigest.isEmpty {
            let localMatchesCurrentVersion: Bool
            if let installedVersion, let parsedInstalled = AppVersion(installedVersion) {
                localMatchesCurrentVersion = AppVersion.compare(parsedInstalled, currentVersion) == .orderedSame
            } else {
                localMatchesCurrentVersion = true
            }
            if localMatchesCurrentVersion && remoteDigest != localDigest {
                return true
            }
        }

        // 2. Compare monotonic CFBundleVersion build numbers when both are present and numeric.
        if let remoteBuildStr = release.buildNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
           let localBuildStr = currentBuildNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
           let remoteBuild = Int(remoteBuildStr),
           let localBuild = Int(localBuildStr),
           remoteBuild > localBuild {
            return true
        }

        return false
    }

    // MARK: - Networking

    private func fetchLatestRelease() async throws -> ReleaseInfo {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        // Static and version-free: GitHub requires a User-Agent, and this sends the minimum that
        // satisfies it without turning every check into a version/install fingerprint.
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await readBounded(request: request, maxBytes: Self.maximumResponseBytes)
        } catch let error as UpdateCheckError {
            throw error
        } catch is CancellationError {
            throw UpdateCheckError.cancelled
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                throw UpdateCheckError.offline
            case .timedOut:
                throw UpdateCheckError.timedOut
            case .cancelled:
                throw UpdateCheckError.cancelled
            default:
                throw UpdateCheckError.malformedResponse(reason: "transport error")
            }
        }

        guard let http = response as? HTTPURLResponse else {
            throw UpdateCheckError.malformedResponse(reason: "not an HTTP response")
        }

        switch http.statusCode {
        case 200...299:
            break
        case 404:
            // The repository has no published (non-draft, non-prerelease) release yet.
            throw UpdateCheckError.notFound
        case 403, 429:
            // GitHub signals anonymous rate limiting with 403 + a zeroed remaining header.
            let remaining = http.value(forHTTPHeaderField: "x-ratelimit-remaining")
            if http.statusCode == 429 || remaining == "0" {
                throw UpdateCheckError.rateLimited
            }
            throw UpdateCheckError.httpError(status: http.statusCode)
        default:
            throw UpdateCheckError.httpError(status: http.statusCode)
        }

        return try Self.parseRelease(from: data)
    }

    private func fetchChecksumDigest(from url: URL, expectedAssetName: String) async throws -> String? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await readBounded(request: request, maxBytes: Self.maximumChecksumBytes)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return Self.parseChecksumFile(text, expectedAssetName: expectedAssetName)
    }

    /// Reads the response while enforcing `maxBytes`.
    ///
    /// Streams rather than using `data(for:)` so an oversized body is abandoned mid-flight
    /// instead of being fully buffered and only then rejected.
    private func readBounded(request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse) {
        let (stream, response) = try await session.bytes(for: request)

        // Trust the declared length only to reject early; the streaming cap below is what
        // actually enforces the bound.
        if response.expectedContentLength > Int64(maxBytes) {
            stream.task.cancel()
            throw UpdateCheckError.responseTooLarge
        }

        var data = Data()
        data.reserveCapacity(min(16 * 1024, maxBytes))
        for try await byte in stream {
            if Task.isCancelled {
                stream.task.cancel()
                throw UpdateCheckError.cancelled
            }
            data.append(byte)
            if data.count > maxBytes {
                stream.task.cancel()
                throw UpdateCheckError.responseTooLarge
            }
        }
        return (data, response)
    }

    // MARK: - Parsing

    /// Parses GitHub's latest-release JSON. `internal` so tests can drive it with fixtures
    /// instead of the network.
    static func parseRelease(from data: Data) throws -> ReleaseInfo {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let json = object as? [String: Any] else {
            throw UpdateCheckError.malformedResponse(reason: "not a JSON object")
        }

        guard let tagName = (json["tag_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !tagName.isEmpty else {
            throw UpdateCheckError.malformedResponse(reason: "missing tag_name")
        }
        guard isStrictReleaseTag(tagName) else {
            throw UpdateCheckError.malformedResponse(reason: "unparseable tag_name")
        }
        guard let version = AppVersion(tagName) else {
            throw UpdateCheckError.malformedResponse(reason: "unparseable tag_name")
        }

        guard let releaseURL = sanitizedReleaseURL(from: json["html_url"] as? String, tagName: tagName) else {
            throw UpdateCheckError.malformedResponse(reason: "unusable html_url")
        }

        let rawBody = (json["body"] as? String) ?? ""
        let buildNumber = extractBuildNumber(from: rawBody)
        var notes = rawBody
        if notes.count > maximumNotesCharacters {
            notes = String(notes.prefix(maximumNotesCharacters)) + "\n\n…"
        }

        let name = (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        var publishedAt: Date?
        if let published = json["published_at"] as? String {
            let formatter = ISO8601DateFormatter()
            publishedAt = formatter.date(from: published)
        }

        let expectedDMGName = "DevType-\(version.releaseCore).dmg"
        let expectedChecksumName = "\(expectedDMGName).sha256"
        var dmgAsset: ReleaseAsset?
        var checksumAsset: ReleaseAsset?

        if let rawAssets = json["assets"] as? [[String: Any]] {
            for assetJSON in rawAssets {
                guard let assetName = (assetJSON["name"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                    !assetName.isEmpty else { continue }
                let candidateURL = assetJSON["browser_download_url"] as? String
                let size = (assetJSON["size"] as? NSNumber)?.int64Value
                let digest = parseAPIDigest(assetJSON["digest"] as? String)

                if assetName == expectedDMGName,
                   let safeURL = sanitizedAssetDownloadURL(
                    from: candidateURL,
                    tagName: tagName,
                    assetName: expectedDMGName
                   ) {
                    dmgAsset = ReleaseAsset(
                        name: expectedDMGName,
                        downloadURL: safeURL,
                        size: size,
                        digestSHA256: digest
                    )
                } else if assetName == expectedChecksumName,
                          let safeURL = sanitizedAssetDownloadURL(
                            from: candidateURL,
                            tagName: tagName,
                            assetName: expectedChecksumName
                          ) {
                    checksumAsset = ReleaseAsset(
                        name: expectedChecksumName,
                        downloadURL: safeURL,
                        size: size,
                        digestSHA256: digest
                    )
                }
            }
        }

        return ReleaseInfo(
            version: version,
            tagName: tagName,
            name: name,
            notes: notes,
            releaseURL: releaseURL,
            publishedAt: publishedAt,
            dmgAsset: dmgAsset,
            checksumAsset: checksumAsset,
            assetDigestSHA256: dmgAsset?.digestSHA256,
            buildNumber: buildNumber
        )
    }

    /// Parses a `shasum -a 256` companion file (`<64-hex>  DevType-X.Y.Z.dmg` or bare `<64-hex>`).
    /// Returns the lowercase 64-char hex digest, or `nil` if malformed or filename mismatches.
    public static func parseChecksumFile(_ contents: String, expectedAssetName: String) -> String? {
        let lines = contents
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard lines.count == 1, let line = lines.first else { return nil }

        let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true) {
            $0 == " " || $0 == "\t"
        }
        guard let rawHash = parts.first else { return nil }
        let hash = String(rawHash).lowercased()
        guard isValidSHA256Hex(hash) else { return nil }

        if parts.count == 2 {
            var filename = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            if filename.hasPrefix("*") {
                filename.removeFirst()
            }
            // Strip any leading path component (e.g. `dist/DevType-1.0.0.dmg`).
            let baseName = (filename as NSString).lastPathComponent
            guard baseName == expectedAssetName else { return nil }
        }

        return hash
    }

    /// Parses GitHub Releases API `asset.digest` (`"sha256:<64-hex>"`).
    static func parseAPIDigest(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.lowercased().hasPrefix("sha256:") else {
            return nil
        }
        let hex = String(raw.dropFirst("sha256:".count)).lowercased()
        return isValidSHA256Hex(hex) ? hex : nil
    }

    static func isValidSHA256Hex(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// Extracts an optional numeric build stamp (`Build: 1234` or `CFBundleVersion: 1234`)
    /// from release notes when present.
    static func extractBuildNumber(from body: String) -> String? {
        let pattern = #"(?im)^\s*(?:build|cfbundleversion)\s*:\s*([0-9]+)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: body,
                range: NSRange(body.startIndex..., in: body)
              ),
              let range = Range(match.range(at: 1), in: body) else {
            return nil
        }
        return String(body[range])
    }

    /// Accepts `html_url` only when it exactly matches the canonical release URL built locally;
    /// otherwise returns that canonical URL.
    ///
    /// The value ends up in `NSWorkspace.open`, so it is treated as untrusted input: a payload
    /// that returned a `javascript:` or `file://` URL, or pointed at another host entirely,
    /// must not become something DevType hands to the system to open.
    static func sanitizedReleaseURL(from candidate: String?, tagName: String) -> URL? {
        guard isStrictReleaseTag(tagName),
              let canonical = URL(
                string: "https://github.com/\(repositoryOwner)/\(repositoryName)/releases/tag/\(tagName)"
              ) else { return nil }

        // Returning the locally built URL even for an exact match means untrusted URL parsing
        // never supplies the value handed to NSWorkspace. Exact-string comparison rejects
        // dot-segment and percent-encoded path traversal without relying on URL normalization.
        guard candidate == canonical.absoluteString else { return canonical }
        return canonical
    }

    /// Accepts a release asset download URL only when `assetName` matches the strict
    /// `DevType-X.Y.Z.dmg(.sha256)` contract (`Scripts/verify-release-asset-list.sh`) and
    /// `candidate` exactly matches the canonical GitHub release download URL for `tagName`.
    /// Returns `nil` for hostile/mismatched URLs so the updater never downloads from another host.
    static func sanitizedAssetDownloadURL(
        from candidate: String?,
        tagName: String,
        assetName: String
    ) -> URL? {
        guard isStrictReleaseTag(tagName),
              isStrictReleaseAssetName(assetName, forTag: tagName),
              let canonical = URL(
                string: "https://github.com/\(repositoryOwner)/\(repositoryName)/releases/download/\(tagName)/\(assetName)"
              ) else {
            return nil
        }
        guard candidate == canonical.absoluteString else { return nil }
        return canonical
    }

    /// Matches the same strict asset inventory contract as `Scripts/verify-release-asset-list.sh`.
    private static func isStrictReleaseAssetName(_ assetName: String, forTag tagName: String) -> Bool {
        guard isStrictReleaseTag(tagName) else { return false }
        let versionCore = String(tagName.dropFirst())
        let expectedDMG = "DevType-\(versionCore).dmg"
        return assetName == expectedDMG || assetName == "\(expectedDMG).sha256"
    }

    /// Matches the same stable-release contract as `Scripts/release-preflight.sh`.
    /// GitHub's `releases/latest` excludes prereleases, so accepting development or shortened
    /// tags here would only broaden the navigation surface and make version ordering ambiguous.
    private static func isStrictReleaseTag(_ tagName: String) -> Bool {
        guard tagName.first == "v" else { return false }
        let components = tagName.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3 else { return false }
        return components.allSatisfy { component in
            !component.isEmpty && component.allSatisfy { $0.isASCII && $0.isNumber }
        }
    }
}
