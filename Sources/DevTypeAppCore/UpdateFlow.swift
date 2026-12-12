import AppKit
import ExpanderEngine

/// Presentation layer for `UpdateChecker` — turns an outcome into UI.
///
/// The split is deliberate: `UpdateChecker` decides *what is true* and is fully testable without
/// a window server, while this type decides *what the user sees* and touches AppKit only.
///
/// Two entry points, with different noise budgets:
///
/// - `checkManually` — the user clicked "Check for Updates…". Every outcome gets an alert,
///   including "up to date" and every failure, because silence after an explicit request reads
///   as a broken app.
/// - `checkAutomaticallyIfDue` — a background check on launch. It speaks **only** when there is
///   an update to report. Failures are logged, never surfaced: a laptop that opened on a plane
///   must not greet its owner with a network error they did not ask for.
@MainActor
enum UpdateFlow {

    /// Guards silent background checks without publishing them to `AsyncOperationCenter`.
    private static var isAutomaticCheckInFlight = false
    /// Active in-app verified DMG download task, cancelled when the user cancels from the HUD.
    private static var activeDownloadTask: Task<Void, Never>?

    private static var loc: LocalizationManager { .shared }

    /// True while a user-initiated manual update check is active.
    static var isManualCheckActive: Bool {
        AsyncOperationCenter.shared.isRunning(.updateCheck)
    }

    // MARK: - Manual

    /// Runs a check in response to an explicit user action and reports every outcome.
    static func checkManually(window: NSWindow? = nil) {
        checkManually(window: window, operationCenter: .shared, checker: nil)
    }

    /// Testable manual check entry point backed by `AsyncOperationCenter`.
    static func checkManually(
        window: NSWindow? = nil,
        operationCenter: AsyncOperationCenter,
        checker: (@Sendable () async -> UpdateCheckOutcome)?
    ) {
        // A second click while the first request is in flight would stack a second alert behind
        // the first; the menu item and Preferences button disable during a check, and single-flight
        // registration in `AsyncOperationCenter` backstops that.
        guard let opID = operationCenter.begin(
            kind: .updateCheck,
            title: loc.s("activity.op.updateCheck.title"),
            detail: loc.s("activity.op.updateCheck.detail"),
            progress: .indeterminate,
            showsInFloatingHUD: true,
            blocksPreferencesLocalization: false,
            singleFlight: true,
            onCancel: nil
        ) else { return }

        let runCheck: @Sendable () async -> UpdateCheckOutcome = checker ?? {
            // Manual checks ignore the skip list: asking explicitly overrides a past "skip",
            // otherwise the menu item would silently do nothing for a skipped version.
            await UpdateChecker.shared.check(honorSkip: false)
        }

        Task { @MainActor in
            defer { operationCenter.finish(id: opID) }
            let outcome = await runCheck()
            present(outcome, window: window, silentWhenNothingToReport: false)
        }
    }

    // MARK: - Automatic

    /// Runs a check only if the user opted in and the interval has elapsed, and surfaces only a
    /// genuine update. Stays silent and never publishes to `AsyncOperationCenter` or the floating HUD.
    static func checkAutomaticallyIfDue() {
        guard UpdatePreferences.automaticCheckEnabled else { return }
        guard !isAutomaticCheckInFlight, !AsyncOperationCenter.shared.isRunning(.updateCheck) else { return }
        isAutomaticCheckInFlight = true

        Task { @MainActor in
            defer { isAutomaticCheckInFlight = false }
            guard let outcome = await UpdateChecker.shared.checkIfDue() else { return }
            present(outcome, window: nil, silentWhenNothingToReport: true)
        }
    }

    // MARK: - Presentation

    static func present(
        _ outcome: UpdateCheckOutcome,
        window: NSWindow?,
        silentWhenNothingToReport: Bool
    ) {
        switch outcome {
        case .updateAvailable(let release):
            presentUpdateAvailable(release, window: window)

        case .skipped(let release):
            // Only reachable from an automatic check (manual passes `honorSkip: false`).
            DevTypeLog.updates.info("update \(release.tagName, privacy: .public) suppressed by skip")

        case .upToDate(let current, let latest):
            guard !silentWhenNothingToReport else { return }
            presentUpToDate(current: current, latest: latest, window: window)

        case .undeterminedLocalVersion(let raw):
            DevTypeLog.updates.error("local version undetermined (raw=\(raw ?? "nil", privacy: .public))")
            guard !silentWhenNothingToReport else { return }
            DevTypeAlert.warn(
                title: loc.s("updates.unknownVersion.title"),
                message: loc.s("updates.unknownVersion.message"),
                window: window
            )

        case .failed(let error):
            DevTypeLog.updates.error(
                "check failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            guard !silentWhenNothingToReport else { return }
            // Distinct title and copy from `upToDate` — a check that could not run must never
            // look like one that ran and found nothing.
            DevTypeAlert.warn(
                title: loc.s("updates.failed.title"),
                message: loc.s("updates.failed.message", error.userMessage),
                window: window
            )
        }
    }

    private static func presentUpdateAvailable(_ release: ReleaseInfo, window: NSWindow?) {
        let currentDescription = AppVersion.current()?.rawValue ?? "—"
        let canDownload = release.hasVerifiedDownloadAssets
        let message = loc.s(
            canDownload ? "updates.available.downloadMessage" : "updates.available.message",
            currentDescription
        )
        let releaseNotes = release.notes.isEmpty
            ? loc.s("updates.releaseNotes.empty")
            : release.notes
        let primaryButton = loc.s(
            canDownload ? "updates.button.downloadUpdate" : "updates.button.viewRelease"
        )

        DevTypeAlert.presentScrollable(
            title: loc.s("updates.available.title", release.version.releaseCore),
            message: message,
            scrollTitle: loc.s("updates.releaseNotes.title"),
            scrollableText: releaseNotes,
            style: .informational,
            buttons: [
                primaryButton,
                loc.s("updates.button.skipVersion"),
                loc.s("updates.button.later")
            ],
            window: window
        ) { index in
            switch index {
            case 0:
                if canDownload {
                    downloadUpdate(release, window: window)
                } else {
                    // `releaseURL` was constrained to https://github.com/<owner>/<repo>/… by
                    // `UpdateChecker.sanitizedReleaseURL`, so a hostile payload cannot steer this.
                    NSWorkspace.shared.open(release.releaseURL)
                }
            case 1:
                UpdatePreferences.skip(release.version)
                DevTypeLog.updates.info("user skipped \(release.tagName, privacy: .public)")
            default:
                break
            }
        }
    }

    /// Downloads the release DMG and companion `.dmg.sha256` into a temporary folder, verifies
    /// the SHA-256 checksum via `CryptoKit`, opens the verified DMG in Finder, and presents a
    /// "View Release" fallback alert if anything fails.
    static func downloadUpdate(
        _ release: ReleaseInfo,
        window: NSWindow? = nil,
        operationCenter: AsyncOperationCenter = .shared,
        downloader: (@Sendable (ReleaseInfo) async throws -> URL)? = nil,
        openURL: (@MainActor (URL) -> Void)? = nil
    ) {
        let open: @MainActor (URL) -> Void = openURL ?? { url in
            NSWorkspace.shared.open(url)
        }
        let runDownload: @Sendable (ReleaseInfo) async throws -> URL = downloader ?? { target in
            try await UpdateDownloader.shared.downloadAndVerify(release: target)
        }

        let opID = UUID()
        guard operationCenter.begin(
            id: opID,
            kind: .updateDownload,
            title: loc.s("activity.op.updateDownload.title"),
            detail: loc.s("activity.op.updateDownload.detail", release.version.releaseCore),
            progress: .indeterminate,
            showsInFloatingHUD: true,
            blocksPreferencesLocalization: false,
            singleFlight: true,
            onCancel: {
                activeDownloadTask?.cancel()
            }
        ) != nil else { return }

        activeDownloadTask = Task { @MainActor in
            defer {
                activeDownloadTask = nil
                operationCenter.finish(id: opID)
            }
            do {
                let verifiedDMGURL = try await runDownload(release)
                guard !Task.isCancelled else { return }
                open(verifiedDMGURL)
                DevTypeAlert.info(
                    title: loc.s("updates.download.ready.title"),
                    message: loc.s("updates.download.ready.message", release.version.releaseCore),
                    window: window
                )
            } catch let error as UpdateDownloadError where error == .cancelled {
                DevTypeLog.updates.info("update download cancelled for \(release.tagName, privacy: .public)")
            } catch is CancellationError {
                DevTypeLog.updates.info("update download cancelled for \(release.tagName, privacy: .public)")
            } catch {
                let reason = (error as? UpdateDownloadError)?.userMessage
                    ?? UpdateDownloadError.ioError.userMessage
                DevTypeLog.updates.error(
                    "update download failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                DevTypeAlert.confirm(
                    title: loc.s("updates.download.failed.title"),
                    message: loc.s("updates.download.failed.message", reason),
                    confirmTitle: loc.s("updates.button.viewRelease"),
                    cancelTitle: loc.s("common.cancel"),
                    style: .warning,
                    window: window
                ) {
                    MainActor.assumeIsolated {
                        open(release.releaseURL)
                    }
                }
            }
        }
    }

    private static func presentUpToDate(current: AppVersion, latest: AppVersion, window: NSWindow?) {
        // A build ahead of the newest tag is "up to date" but saying "x.y.z is the latest
        // release" there is simply wrong — the user is running something newer than that.
        let message: String
        if current.isDevelopmentBuild, AppVersion.compare(current, latest) == .orderedDescending {
            message = loc.s("updates.devBuild.message", current.rawValue, latest.releaseCore)
        } else {
            message = loc.s("updates.upToDate.message", latest.releaseCore)
        }
        DevTypeAlert.info(
            title: loc.s("updates.upToDate.title"),
            message: message,
            window: window
        )
    }
}
