import XCTest
@testable import ExpanderEngine

/// Payload parsing, URL sanitization, and skip/interval policy for the update checker.
///
/// These drive `parseRelease` and the preference layer directly rather than the network: the
/// point is to pin down what DevType does with a *hostile or malformed* release payload, which is
/// not reproducible against the live GitHub API.
final class UpdateCheckerTests: XCTestCase {

    private var savedDefaults: [String: Any] = [:]

    private static let allKeys = [
        UpdatePreferences.automaticCheckEnabledKey,
        UpdatePreferences.lastCheckDateKey,
        UpdatePreferences.lastFoundVersionKey,
        UpdatePreferences.skippedVersionKey,
        UpdatePreferences.lastFailureDateKey,
        UpdatePreferences.lastFailureMessageKey,
        UpdatePreferences.lastFoundAssetSHA256Key,
        UpdatePreferences.lastFoundRepublishedKey,
        UpdatePreferences.installedAssetSHA256Key,
        UpdatePreferences.installedVersionKey,
        UpdatePreferences.skippedAssetSHA256Key,
        UpdatePreferences.pendingCleanLaunchVersionKey
    ]

    override func setUp() {
        super.setUp()
        // These write to `UserDefaults.standard`; snapshot and restore so the suite leaves the
        // developer's own preferences untouched.
        for key in Self.allKeys {
            if let value = UserDefaults.standard.object(forKey: key) {
                savedDefaults[key] = value
            }
        }
        UpdatePreferences.reset()
    }

    override func tearDown() {
        UpdatePreferences.reset()
        for (key, value) in savedDefaults {
            UserDefaults.standard.set(value, forKey: key)
        }
        savedDefaults = [:]
        super.tearDown()
    }

    // MARK: - Payload parsing

    private func payload(
        tag: String = "v1.3.0",
        htmlURL: String? = "https://github.com/bharathvbcr/DevType/releases/tag/v1.3.0",
        body: String? = "Fixed things.",
        name: String? = "DevType v1.3.0",
        publishedAt: String? = "2026-08-01T12:00:00Z"
    ) -> Data {
        var json: [String: Any] = ["tag_name": tag]
        if let htmlURL { json["html_url"] = htmlURL }
        if let body { json["body"] = body }
        if let name { json["name"] = name }
        if let publishedAt { json["published_at"] = publishedAt }
        return try! JSONSerialization.data(withJSONObject: json)
    }

    func testParsesWellFormedRelease() throws {
        let release = try UpdateChecker.parseRelease(from: payload())
        XCTAssertEqual(release.tagName, "v1.3.0")
        XCTAssertEqual(release.version.releaseCore, "1.3.0")
        XCTAssertEqual(release.name, "DevType v1.3.0")
        XCTAssertEqual(release.notes, "Fixed things.")
        XCTAssertEqual(release.releaseURL.absoluteString,
                       "https://github.com/bharathvbcr/DevType/releases/tag/v1.3.0")
        XCTAssertNotNil(release.publishedAt)
    }

    func testRejectsNonObjectPayload() {
        XCTAssertThrowsError(try UpdateChecker.parseRelease(from: Data("[]".utf8)))
        XCTAssertThrowsError(try UpdateChecker.parseRelease(from: Data("not json".utf8)))
        XCTAssertThrowsError(try UpdateChecker.parseRelease(from: Data()))
    }

    func testRejectsMissingOrUnparseableTag() {
        let noTag = try! JSONSerialization.data(withJSONObject: ["body": "x"])
        XCTAssertThrowsError(try UpdateChecker.parseRelease(from: noTag)) { error in
            XCTAssertEqual(error as? UpdateCheckError, .malformedResponse(reason: "missing tag_name"))
        }
        XCTAssertThrowsError(try UpdateChecker.parseRelease(from: payload(tag: "nightly"))) { error in
            XCTAssertEqual(error as? UpdateCheckError, .malformedResponse(reason: "unparseable tag_name"))
        }
        XCTAssertThrowsError(try UpdateChecker.parseRelease(from: payload(tag: "   ")))
    }

    func testMissingBodyAndNameAreTolerated() throws {
        let release = try UpdateChecker.parseRelease(from: payload(body: nil, name: nil, publishedAt: nil))
        XCTAssertEqual(release.notes, "", "absent notes are empty, not a parse failure")
        XCTAssertNil(release.name)
        XCTAssertNil(release.publishedAt)
    }

    func testOversizedNotesAreTruncated() throws {
        let huge = String(repeating: "A", count: UpdateChecker.maximumNotesCharacters + 5_000)
        let release = try UpdateChecker.parseRelease(from: payload(body: huge))
        XCTAssertLessThanOrEqual(
            release.notes.count, UpdateChecker.maximumNotesCharacters + 5,
            "notes are bounded before they reach a fixed-size panel"
        )
        XCTAssertTrue(release.notes.hasSuffix("…"))
    }

    // MARK: - URL sanitization

    // `releaseURL` is handed to `NSWorkspace.open`. A payload must not be able to steer that
    // at a non-GitHub host, another repository, or a non-https scheme.

    func testRejectsForeignHostAndFallsBackToCanonicalTagURL() throws {
        let release = try UpdateChecker.parseRelease(
            from: payload(htmlURL: "https://evil.example.com/pwn")
        )
        XCTAssertEqual(release.releaseURL.host, "github.com")
        XCTAssertEqual(release.releaseURL.absoluteString,
                       "https://github.com/bharathvbcr/DevType/releases/tag/v1.3.0")
    }

    func testRejectsNonHTTPSSchemes() {
        for hostile in [
            "javascript:alert(1)",
            "file:///Applications/Calculator.app",
            "http://github.com/bharathvbcr/DevType/releases/tag/v1.3.0"
        ] {
            let url = UpdateChecker.sanitizedReleaseURL(from: hostile, tagName: "v1.3.0")
            XCTAssertEqual(url?.scheme, "https", "\(hostile) must not survive sanitization")
            XCTAssertEqual(url?.host, "github.com")
        }
    }

    func testRejectsOtherRepositoriesOnGitHub() {
        let url = UpdateChecker.sanitizedReleaseURL(
            from: "https://github.com/attacker/malware/releases/tag/v1.3.0",
            tagName: "v1.3.0"
        )
        XCTAssertEqual(url?.path, "/bharathvbcr/DevType/releases/tag/v1.3.0")
    }

    func testRejectsDotSegmentEscapeFromConfiguredRepository() {
        for hostile in [
            "https://github.com/bharathvbcr/DevType/releases/tag/../../attacker/repo",
            "https://github.com/bharathvbcr/DevType/releases/tag/%2e%2e/%2e%2e/attacker/repo"
        ] {
            let url = UpdateChecker.sanitizedReleaseURL(from: hostile, tagName: "v1.3.0")
            XCTAssertEqual(
                url?.absoluteString,
                "https://github.com/bharathvbcr/DevType/releases/tag/v1.3.0",
                "dot segments must not escape the configured release path: \(hostile)"
            )
        }
    }

    func testAcceptsLegitimateGitHubURL() {
        let legit = "https://github.com/bharathvbcr/DevType/releases/tag/v9.9.9"
        let url = UpdateChecker.sanitizedReleaseURL(from: legit, tagName: "v9.9.9")
        XCTAssertEqual(url?.absoluteString, legit)
    }

    func testNilCandidateFallsBackCleanly() {
        let url = UpdateChecker.sanitizedReleaseURL(from: nil, tagName: "v2.0.0")
        XCTAssertEqual(url?.absoluteString,
                       "https://github.com/bharathvbcr/DevType/releases/tag/v2.0.0")
    }

    func testRejectsTagsOutsideTheReleaseWorkflowContract() {
        for tag in ["1.3.0", "v1.3", "v1.3.0-rc.1", "v1.3.0/../../attacker"] {
            XCTAssertThrowsError(try UpdateChecker.parseRelease(from: payload(tag: tag)), tag)
            XCTAssertNil(UpdateChecker.sanitizedReleaseURL(from: nil, tagName: tag), tag)
        }
    }

    // MARK: - Skip policy

    func testSkippingSuppressesThatVersionOnly() {
        UpdatePreferences.skip(AppVersion("1.3.0")!)
        XCTAssertTrue(UpdatePreferences.isSkipped(AppVersion("1.3.0")!))
        XCTAssertTrue(UpdatePreferences.isSkipped(AppVersion("v1.3.0")!),
                      "skip compares versions, not strings")
        XCTAssertFalse(UpdatePreferences.isSkipped(AppVersion("1.4.0")!),
                       "skipping one version must not mute every future release")
        XCTAssertTrue(UpdatePreferences.isSkipped(AppVersion("1.2.0")!),
                      "an older release than the skipped one stays suppressed")
    }

    func testNothingIsSkippedByDefault() {
        XCTAssertFalse(UpdatePreferences.isSkipped(AppVersion("1.0.0")!))
    }

    func testGarbageSkipValueDoesNotSuppressUpdates() {
        // Fail open on unparseable state: a corrupt preference must not silently mute updates.
        UserDefaults.standard.set("garbage", forKey: UpdatePreferences.skippedVersionKey)
        XCTAssertFalse(UpdatePreferences.isSkipped(AppVersion("1.3.0")!))
    }

    // MARK: - Automatic check policy

    func testAutomaticCheckIsOnByDefaultAndStopsWhenDisabled() {
        XCTAssertTrue(UpdatePreferences.automaticCheckEnabled,
                      "automatic checks default to on (opt-out) on fresh installs")
        XCTAssertTrue(UpdatePreferences.isAutomaticCheckDue(),
                      "due on fresh installs before any check has completed")

        UpdatePreferences.automaticCheckEnabled = false
        XCTAssertFalse(UpdatePreferences.automaticCheckEnabled)
        XCTAssertFalse(UpdatePreferences.isAutomaticCheckDue(),
                       "never due once the user turns off automatic checks")
    }

    func testRecordLaunchedVersionDetectsUpgradesWithoutFalsePositiveOnFirstLaunch() {
        XCTAssertNil(UpdatePreferences.lastLaunchedVersion)
        XCTAssertFalse(UpdatePreferences.recordLaunchedVersion(nil))
        XCTAssertFalse(UpdatePreferences.recordLaunchedVersion("   "))
        XCTAssertFalse(UpdatePreferences.recordLaunchedVersion("1.2.0"),
                       "first recorded launch must not be treated as a version change")
        XCTAssertEqual(UpdatePreferences.lastLaunchedVersion, "1.2.0")
        XCTAssertFalse(UpdatePreferences.recordLaunchedVersion("1.2.0"),
                       "relaunching the same version is not a version change")
        XCTAssertTrue(UpdatePreferences.recordLaunchedVersion("1.3.0"),
                      "launching a newer version must flag a version change")
        XCTAssertEqual(UpdatePreferences.lastLaunchedVersion, "1.3.0")
        XCTAssertFalse(UpdatePreferences.recordLaunchedVersion("1.3.0"))
    }

    func testAutomaticCheckDueOnlyAfterInterval() {
        UpdatePreferences.automaticCheckEnabled = true
        XCTAssertTrue(UpdatePreferences.isAutomaticCheckDue(), "due when never checked")

        let now = Date()
        UpdatePreferences.lastSuccessfulCheck = now
        XCTAssertFalse(UpdatePreferences.isAutomaticCheckDue(now: now.addingTimeInterval(60)))
        XCTAssertTrue(UpdatePreferences.isAutomaticCheckDue(
            now: now.addingTimeInterval(UpdatePreferences.automaticCheckInterval + 1)
        ))
    }

    func testClockMovedBackwardsDoesNotBlockChecksForever() {
        UpdatePreferences.automaticCheckEnabled = true
        let now = Date()
        // A timezone edit or NTP correction can leave the stored timestamp in the future.
        UpdatePreferences.lastSuccessfulCheck = now.addingTimeInterval(90 * 24 * 60 * 60)
        XCTAssertTrue(UpdatePreferences.isAutomaticCheckDue(now: now),
                      "a future timestamp must not wedge checking for 90 days")
    }

    func testLastCheckRoundTripsAndClears() {
        XCTAssertNil(UpdatePreferences.lastSuccessfulCheck)
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        UpdatePreferences.lastSuccessfulCheck = stamp
        XCTAssertEqual(
            UpdatePreferences.lastSuccessfulCheck?.timeIntervalSince1970 ?? 0,
            stamp.timeIntervalSince1970,
            accuracy: 0.001
        )
        UpdatePreferences.lastSuccessfulCheck = nil
        XCTAssertNil(UpdatePreferences.lastSuccessfulCheck)
    }

    func testRecordingSuccessfulCheckPublishesOnlyAfterTimestampAndVersionAreCoherent() {
        let stamp = Date(timeIntervalSince1970: 1_800_000_123)
        let version = AppVersion("2.4.6")!
        let observed = expectation(
            forNotification: UpdatePreferences.didChangeNotification,
            object: nil
        ) { _ in
            XCTAssertEqual(
                UpdatePreferences.lastSuccessfulCheck?.timeIntervalSince1970 ?? 0,
                stamp.timeIntervalSince1970,
                accuracy: 0.001
            )
            XCTAssertEqual(UpdatePreferences.lastFoundVersion, version.rawValue)
            return true
        }

        UpdatePreferences.recordSuccessfulCheck(at: stamp, latestVersion: version)

        wait(for: [observed], timeout: 0.5)
    }

    // MARK: - Outcome distinctness

    func testFailureIsNeverEqualToUpToDate() {
        // The invariant that keeps a broken updater from reading as "no updates exist".
        let current = AppVersion("1.0.0")!
        let upToDate = UpdateCheckOutcome.upToDate(current: current, latest: current)
        for failure in [
            UpdateCheckOutcome.failed(.offline),
            .failed(.timedOut),
            .failed(.rateLimited),
            .failed(.notFound),
            .failed(.responseTooLarge),
            .undeterminedLocalVersion(raw: nil)
        ] {
            XCTAssertNotEqual(failure, upToDate)
        }
    }

    func testEveryErrorHasANonEmptyUserMessage() {
        for error: UpdateCheckError in [
            .offline, .timedOut, .rateLimited, .notFound,
            .httpError(status: 500), .malformedResponse(reason: "x"),
            .responseTooLarge, .cancelled
        ] {
            XCTAssertFalse(error.userMessage.isEmpty)
            XCTAssertFalse(error.userMessage.contains("http"),
                           "user-facing text carries no URLs or raw payload")
        }
    }

    // MARK: - Release assets, checksums, and republished tags

    func testParsesCanonicalDMGAndChecksumAssets() throws {
        let digest = String(repeating: "a", count: 64)
        let json: [String: Any] = [
            "tag_name": "v1.6.1",
            "html_url": "https://github.com/bharathvbcr/DevType/releases/tag/v1.6.1",
            "body": "Notes\nBuild: 420",
            "assets": [
                [
                    "name": "DevType-1.6.1.dmg",
                    "browser_download_url": "https://github.com/bharathvbcr/DevType/releases/download/v1.6.1/DevType-1.6.1.dmg",
                    "size": 12_345_678,
                    "digest": "sha256:\(digest)"
                ],
                [
                    "name": "DevType-1.6.1.dmg.sha256",
                    "browser_download_url": "https://github.com/bharathvbcr/DevType/releases/download/v1.6.1/DevType-1.6.1.dmg.sha256",
                    "size": 86
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let release = try UpdateChecker.parseRelease(from: data)

        XCTAssertTrue(release.canInstallInApp)
        XCTAssertEqual(release.dmgAsset?.name, "DevType-1.6.1.dmg")
        XCTAssertEqual(release.checksumAsset?.name, "DevType-1.6.1.dmg.sha256")
        XCTAssertEqual(release.assetDigestSHA256, digest)
        XCTAssertEqual(release.buildNumber, "420")
    }

    func testRejectsHostileAssetDownloadURLs() throws {
        let json: [String: Any] = [
            "tag_name": "v1.6.1",
            "html_url": "https://github.com/bharathvbcr/DevType/releases/tag/v1.6.1",
            "assets": [
                [
                    "name": "DevType-1.6.1.dmg",
                    "browser_download_url": "https://evil.example.com/DevType-1.6.1.dmg"
                ],
                [
                    "name": "DevType-1.6.1.dmg.sha256",
                    "browser_download_url": "https://github.com/attacker/DevType/releases/download/v1.6.1/DevType-1.6.1.dmg.sha256"
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let release = try UpdateChecker.parseRelease(from: data)

        XCTAssertFalse(release.canInstallInApp)
        XCTAssertNil(release.dmgAsset)
        XCTAssertNil(release.checksumAsset)
    }

    func testChecksumFileParsing() {
        let validHex = String(repeating: "f", count: 64)
        XCTAssertEqual(
            UpdateChecker.parseChecksumFile("\(validHex)  DevType-1.6.1.dmg\n", expectedAssetName: "DevType-1.6.1.dmg"),
            validHex
        )
        XCTAssertEqual(
            UpdateChecker.parseChecksumFile("\(validHex.uppercased()) *dist/DevType-1.6.1.dmg", expectedAssetName: "DevType-1.6.1.dmg"),
            validHex
        )
        XCTAssertEqual(
            UpdateChecker.parseChecksumFile(validHex, expectedAssetName: "DevType-1.6.1.dmg"),
            validHex
        )
        XCTAssertNil(
            UpdateChecker.parseChecksumFile("\(validHex)  OtherApp-1.6.1.dmg", expectedAssetName: "DevType-1.6.1.dmg")
        )
        XCTAssertNil(
            UpdateChecker.parseChecksumFile("not-a-hash  DevType-1.6.1.dmg", expectedAssetName: "DevType-1.6.1.dmg")
        )
    }

    func testDetectsRepublishedReleaseByDigestAndBuildNumber() throws {
        let version = try XCTUnwrap(AppVersion("1.6.1"))
        let url = try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/v1.6.1"))
        let digestA = String(repeating: "a", count: 64)
        let digestB = String(repeating: "b", count: 64)

        let releaseSameDigest = ReleaseInfo(
            version: version,
            tagName: "v1.6.1",
            name: nil,
            notes: "",
            releaseURL: url,
            publishedAt: nil,
            assetDigestSHA256: digestA,
            buildNumber: "100"
        )
        XCTAssertFalse(
            UpdateChecker.isRepublishedRelease(
                release: releaseSameDigest,
                currentVersion: version,
                currentBuildNumber: "100",
                installedAssetSHA256: digestA,
                installedVersion: "1.6.1"
            )
        )

        let releaseNewDigest = releaseSameDigest.withMetadata(assetDigestSHA256: digestB)
        XCTAssertTrue(
            UpdateChecker.isRepublishedRelease(
                release: releaseNewDigest,
                currentVersion: version,
                currentBuildNumber: "100",
                installedAssetSHA256: digestA,
                installedVersion: "1.6.1"
            )
        )

        let releaseHigherBuild = ReleaseInfo(
            version: version,
            tagName: "v1.6.1",
            name: nil,
            notes: "",
            releaseURL: url,
            publishedAt: nil,
            buildNumber: "105"
        )
        XCTAssertTrue(
            UpdateChecker.isRepublishedRelease(
                release: releaseHigherBuild,
                currentVersion: version,
                currentBuildNumber: "100",
                installedAssetSHA256: nil,
                installedVersion: nil
            )
        )
    }

    func testFailureRecordingPreservesLastSuccessAndClearsOnSuccess() throws {
        let successStamp = Date(timeIntervalSince1970: 1_800_000_000)
        let version = try XCTUnwrap(AppVersion("1.6.1"))
        UpdatePreferences.recordSuccessfulCheck(at: successStamp, latestVersion: version)

        let failureStamp = Date(timeIntervalSince1970: 1_800_050_000)
        UpdatePreferences.recordFailure(at: failureStamp, message: "No internet connection.")

        XCTAssertEqual(
            UpdatePreferences.lastSuccessfulCheck?.timeIntervalSince1970 ?? 0,
            successStamp.timeIntervalSince1970,
            accuracy: 0.001
        )
        XCTAssertEqual(UpdatePreferences.lastAutomaticCheckFailureMessage, "No internet connection.")
        XCTAssertEqual(
            UpdatePreferences.lastAutomaticCheckFailureDate?.timeIntervalSince1970 ?? 0,
            failureStamp.timeIntervalSince1970,
            accuracy: 0.001
        )

        UpdatePreferences.recordSuccessfulCheck(at: failureStamp.addingTimeInterval(60), latestVersion: version)
        XCTAssertNil(UpdatePreferences.lastAutomaticCheckFailureMessage)
        XCTAssertNil(UpdatePreferences.lastAutomaticCheckFailureDate)
    }

    func testPendingUpdateVersionRespectsSkipAndRepublish() throws {
        let current = try XCTUnwrap(AppVersion("1.6.0"))
        let newer = try XCTUnwrap(AppVersion("1.6.1"))
        UpdatePreferences.recordSuccessfulCheck(latestVersion: newer)
        XCTAssertEqual(UpdatePreferences.pendingUpdateVersion(currentVersion: current), newer)

        UpdatePreferences.skip(newer)
        XCTAssertNil(UpdatePreferences.pendingUpdateVersion(currentVersion: current))

        let digestNew = String(repeating: "c", count: 64)
        UpdatePreferences.reset()
        UpdatePreferences.recordSuccessfulCheck(
            latestVersion: current,
            assetSHA256: digestNew,
            isRepublished: true
        )
        XCTAssertEqual(UpdatePreferences.pendingUpdateVersion(currentVersion: current), current)
    }
}
