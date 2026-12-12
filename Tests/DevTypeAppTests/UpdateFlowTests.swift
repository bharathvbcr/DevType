import AppKit
import Foundation
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class UpdateFlowTests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        DevTypeAlert.scrollablePresenterOverride = nil
        super.tearDown()
    }

    func testPresentSilentWhenNothingToReportSuppressesAlerts() {
        var alertPresented = false
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            alertPresented = true
        }
        DevTypeAlert.scrollablePresenterOverride = { _, _, _, _, _, _, _, _ in
            alertPresented = true
        }

        let currentVersion = AppVersion("1.0.0")!
        let latestVersion = AppVersion("1.0.0")!
        let release = ReleaseInfo(
            version: latestVersion,
            tagName: "v1.0.0",
            name: "Release",
            notes: "Notes",
            releaseURL: URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/v1.0.0")!,
            publishedAt: Date()
        )

        UpdateFlow.present(.skipped(release), window: nil, silentWhenNothingToReport: true)
        XCTAssertFalse(alertPresented)

        UpdateFlow.present(.upToDate(current: currentVersion, latest: latestVersion), window: nil, silentWhenNothingToReport: true)
        XCTAssertFalse(alertPresented)

        UpdateFlow.present(.undeterminedLocalVersion(raw: "custom-build"), window: nil, silentWhenNothingToReport: true)
        XCTAssertFalse(alertPresented)

        UpdateFlow.present(.failed(.timedOut), window: nil, silentWhenNothingToReport: true)
        XCTAssertFalse(alertPresented)
    }

    func testPresentUpdateAvailableWithNotesAndButtons() {
        let newerVersion = AppVersion("1.1.0")!
        let release = ReleaseInfo(
            version: newerVersion,
            tagName: "v1.1.0",
            name: "Release 1.1.0",
            notes: "Bug fixes and improvements",
            releaseURL: URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/v1.1.0")!,
            publishedAt: Date()
        )

        var scrollableCapturedTitle: String?
        var scrollableCapturedNotes: String?
        var scrollableCapturedButtons: [String]?
        var scrollableCallback: ((Int) -> Void)?

        DevTypeAlert.scrollablePresenterOverride = { title, _, _, notes, _, buttons, _, handler in
            scrollableCapturedTitle = title
            scrollableCapturedNotes = notes
            scrollableCapturedButtons = buttons
            scrollableCallback = handler
        }

        UpdateFlow.present(.updateAvailable(release), window: nil, silentWhenNothingToReport: false)

        XCTAssertNotNil(scrollableCapturedTitle)
        XCTAssertEqual(scrollableCapturedNotes, "Bug fixes and improvements")
        XCTAssertEqual(scrollableCapturedButtons?.count, 3)

        // Exercise skip button callback (index 1)
        scrollableCallback?(1)
        XCTAssertTrue(UpdatePreferences.isSkipped(release.version))

        // Reset skip for isolation
        UserDefaults.standard.removeObject(forKey: "DevTypeSkippedUpdateVersion")
    }

    func testPresentUpdateAvailableWithEmptyNotes() {
        let newerVersion = AppVersion("1.2.0")!
        let emptyNotesRelease = ReleaseInfo(
            version: newerVersion,
            tagName: "v1.2.0",
            name: nil,
            notes: "",
            releaseURL: URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/v1.2.0")!,
            publishedAt: nil
        )

        var scrollableCapturedNotes: String?
        DevTypeAlert.scrollablePresenterOverride = { _, _, _, notes, _, _, _, _ in
            scrollableCapturedNotes = notes
        }

        UpdateFlow.present(.updateAvailable(emptyNotesRelease), window: nil, silentWhenNothingToReport: false)

        XCTAssertEqual(scrollableCapturedNotes, LocalizationManager.shared.s("updates.releaseNotes.empty"))
    }

    func testPresentUpToDateNormalAndDevBuild() {
        let currentVersion = AppVersion("1.0.0")!
        let latestVersion = AppVersion("1.0.0")!

        var capturedStyle: NSAlert.Style?
        var capturedMessage: String?

        DevTypeAlert.presenterOverride = { _, message, style, _, _, _ in
            capturedMessage = message
            capturedStyle = style
        }

        UpdateFlow.present(
            .upToDate(current: currentVersion, latest: latestVersion),
            window: nil,
            silentWhenNothingToReport: false
        )

        XCTAssertEqual(capturedStyle, .informational)
        XCTAssertTrue(capturedMessage?.contains("1.0.0") == true)

        // Development build ahead of release
        let devVersion = AppVersion("2.0.0-dev")!
        UpdateFlow.present(
            .upToDate(current: devVersion, latest: latestVersion),
            window: nil,
            silentWhenNothingToReport: false
        )

        XCTAssertEqual(capturedStyle, .informational)
        XCTAssertTrue(capturedMessage?.contains("2.0.0-dev") == true)
    }

    func testPresentUndeterminedLocalVersionAndFailed() {
        var capturedStyle: NSAlert.Style?
        DevTypeAlert.presenterOverride = { _, _, style, _, _, _ in
            capturedStyle = style
        }

        UpdateFlow.present(.undeterminedLocalVersion(raw: nil), window: nil, silentWhenNothingToReport: false)
        XCTAssertEqual(capturedStyle, .warning)

        UpdateFlow.present(.failed(.offline), window: nil, silentWhenNothingToReport: false)
        XCTAssertEqual(capturedStyle, .warning)
    }

    func testCheckAutomaticallyIfDueSuppressedWhenDisabled() {
        let original = UpdatePreferences.automaticCheckEnabled
        defer { UpdatePreferences.automaticCheckEnabled = original }

        UpdatePreferences.automaticCheckEnabled = false
        UpdateFlow.checkAutomaticallyIfDue()
        // No crash, returns immediately
    }

    func testCheckAutomaticallyIfDueWhenEnabled() {
        let original = UpdatePreferences.automaticCheckEnabled
        defer { UpdatePreferences.automaticCheckEnabled = original }

        UpdatePreferences.automaticCheckEnabled = true
        UpdateFlow.checkAutomaticallyIfDue()
    }

    func testCheckManuallyAndConcurrency() {
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in }
        UpdateFlow.checkManually()
        // Rapid second call tests the guard !isChecking else { return }
        UpdateFlow.checkManually()
    }

    func testPresentUpdateAvailableDefaultButtonBranch() {
        let release = ReleaseInfo(
            version: AppVersion("2.0.0")!,
            tagName: "v2.0.0",
            name: "V2",
            notes: "Notes",
            releaseURL: URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/v2.0.0")!,
            publishedAt: Date()
        )

        var callback: ((Int) -> Void)?
        DevTypeAlert.scrollablePresenterOverride = { _, _, _, _, _, _, _, handler in
            callback = handler
        }

        UpdateFlow.present(.updateAvailable(release), window: nil, silentWhenNothingToReport: false)
        callback?(2) // exercises default: break
    }

    func testPresentUpdateAvailableWithInstallableAssetsUsesInstallPrimaryAndViewReleaseFallback() throws {
        let release = ReleaseInfo(
            version: try XCTUnwrap(AppVersion("2.1.0")),
            tagName: "v2.1.0",
            name: "DevType v2.1.0",
            notes: "Notarized release",
            releaseURL: try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/v2.1.0")),
            publishedAt: Date(),
            dmgDownloadURL: try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/download/v2.1.0/DevType-2.1.0.dmg")),
            checksumDownloadURL: try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/download/v2.1.0/DevType-2.1.0.dmg.sha256"))
        )

        var capturedButtons: [String]?
        var capturedCallback: ((Int) -> Void)?
        DevTypeAlert.scrollablePresenterOverride = { _, _, _, _, _, buttons, _, handler in
            capturedButtons = buttons
            capturedCallback = handler
        }

        let center = AsyncOperationCenter()
        let installCalled = expectation(description: "installer invoked on primary action")
        UpdateFlow.present(
            .updateAvailable(release),
            window: nil,
            silentWhenNothingToReport: false,
            operationCenter: center
        ) { targetRelease, progress in
            XCTAssertEqual(targetRelease, release)
            progress(.downloadingDMG(fraction: 0.5))
            installCalled.fulfill()
            return .relaunchScheduled(targetBundlePath: "/Applications/DevType.app")
        }

        XCTAssertEqual(
            capturedButtons,
            [
                LocalizationManager.shared.s("updates.button.installAndRelaunch"),
                LocalizationManager.shared.s("updates.button.skipVersion"),
                LocalizationManager.shared.s("updates.button.later"),
                LocalizationManager.shared.s("updates.button.viewRelease")
            ]
        )

        capturedCallback?(0)
        wait(for: [installCalled], timeout: 1.0)
    }

    func testInstallUpdateReportsProgressAndFailureOffersRetryAndViewRelease() throws {
        let release = ReleaseInfo(
            version: try XCTUnwrap(AppVersion("2.2.0")),
            tagName: "v2.2.0",
            name: "DevType v2.2.0",
            notes: "Notes",
            releaseURL: try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/v2.2.0")),
            publishedAt: Date(),
            dmgDownloadURL: try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/download/v2.2.0/DevType-2.2.0.dmg")),
            checksumDownloadURL: try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/download/v2.2.0/DevType-2.2.0.dmg.sha256"))
        )

        let center = AsyncOperationCenter()
        let sawInstallOp = expectation(description: "observed active updateInstall operation")
        let sawFailureAlert = expectation(description: "observed install failure alert")
        var observedFailureButtons: [String] = []

        var fulfilledOp = false
        let token = center.addObserver(deliverInitial: false) { ops in
            if !fulfilledOp, ops.contains(where: { $0.kind == .updateInstall }) {
                fulfilledOp = true
                sawInstallOp.fulfill()
            }
        }
        defer { center.removeObserver(token) }

        DevTypeAlert.presenterOverride = { _, _, style, buttons, _, _ in
            XCTAssertEqual(style, .warning)
            observedFailureButtons = buttons
            sawFailureAlert.fulfill()
        }

        UpdateFlow.installUpdate(release, window: nil, operationCenter: center) { _, progress in
            progress(.downloadingDMG(fraction: 0.25))
            progress(.verifyingChecksum)
            throw UpdateInstallError.checksumMismatch(expected: "aaa", actual: "bbb")
        }

        wait(for: [sawInstallOp, sawFailureAlert], timeout: 1.0)
        XCTAssertEqual(
            observedFailureButtons,
            [
                LocalizationManager.shared.s("common.retry"),
                LocalizationManager.shared.s("updates.button.viewRelease"),
                LocalizationManager.shared.s("common.cancel")
            ]
        )
        XCTAssertFalse(center.isRunning(.updateInstall))
    }

    func testInstallUpdateShowsReadOnlyFallbackAlert() throws {
        let release = ReleaseInfo(
            version: try XCTUnwrap(AppVersion("2.3.0")),
            tagName: "v2.3.0",
            name: "DevType v2.3.0",
            notes: "Notes",
            releaseURL: try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/v2.3.0")),
            publishedAt: Date(),
            dmgDownloadURL: try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/download/v2.3.0/DevType-2.3.0.dmg")),
            checksumDownloadURL: try XCTUnwrap(URL(string: "https://github.com/bharathvbcr/DevType/releases/download/v2.3.0/DevType-2.3.0.dmg.sha256"))
        )

        let center = AsyncOperationCenter()
        let alertShown = expectation(description: "read-only fallback alert shown")
        var capturedTitle: String?

        DevTypeAlert.presenterOverride = { title, _, style, _, _, _ in
            XCTAssertEqual(style, .informational)
            capturedTitle = title
            alertShown.fulfill()
        }

        UpdateFlow.installUpdate(release, window: nil, operationCenter: center) { _, _ in
            .openedVerifiedDMG(dmgPath: "/tmp/DevType-2.3.0.dmg", reason: .appTranslocated)
        }

        wait(for: [alertShown], timeout: 1.0)
        XCTAssertEqual(capturedTitle, LocalizationManager.shared.s("updates.install.readOnly.title"))
    }
}
