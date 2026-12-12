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

    private static var loc: LocalizationManager { .shared }

    /// True while a user-initiated manual update check is active.
    static var isManualCheckActive: Bool {
        AsyncOperationCenter.shared.isRunning(.updateCheck)
    }

    /// True while an in-app update download/verification/install is active.
    static var isInstallActive: Bool {
        AsyncOperationCenter.shared.isRunning(.updateInstall)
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
        guard !operationCenter.isRunning(.updateInstall) else { return }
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
            present(outcome, window: window, silentWhenNothingToReport: false, operationCenter: operationCenter)
        }
    }

    // MARK: - Automatic

    /// Runs a check only if automatic checks are enabled and the interval has elapsed, and surfaces
    /// only a genuine update. Stays silent and never publishes to `AsyncOperationCenter` or the
    /// floating HUD.
    static func checkAutomaticallyIfDue() {
        guard UpdatePreferences.automaticCheckEnabled else { return }
        guard !isAutomaticCheckInFlight,
              !AsyncOperationCenter.shared.isRunning(.updateCheck),
              !AsyncOperationCenter.shared.isRunning(.updateInstall) else { return }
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
        silentWhenNothingToReport: Bool,
        operationCenter: AsyncOperationCenter = .shared,
        installer: (@Sendable (ReleaseInfo, @escaping @Sendable (UpdateInstallStage) -> Void) async throws -> UpdateInstallOutcome)? = nil
    ) {
        switch outcome {
        case .updateAvailable(let release):
            presentUpdateAvailable(
                release,
                window: window,
                operationCenter: operationCenter,
                installer: installer
            )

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

    private static func presentUpdateAvailable(
        _ release: ReleaseInfo,
        window: NSWindow?,
        operationCenter: AsyncOperationCenter = .shared,
        installer: (@Sendable (ReleaseInfo, @escaping @Sendable (UpdateInstallStage) -> Void) async throws -> UpdateInstallOutcome)? = nil
    ) {
        let currentDescription = AppVersion.current()?.rawValue ?? "—"
        let canInstallInApp = release.hasInstallableAssets
        let message = loc.s(
            canInstallInApp ? "updates.available.installableMessage" : "updates.available.message",
            currentDescription
        )
        let releaseNotes = release.notes.isEmpty
            ? loc.s("updates.releaseNotes.empty")
            : release.notes

        let buttons: [String] = canInstallInApp
            ? [
                loc.s("updates.button.installAndRelaunch"),
                loc.s("updates.button.skipVersion"),
                loc.s("updates.button.later"),
                loc.s("updates.button.viewRelease")
            ]
            : [
                loc.s("updates.button.viewRelease"),
                loc.s("updates.button.skipVersion"),
                loc.s("updates.button.later")
            ]

        DevTypeAlert.presentScrollable(
            title: loc.s("updates.available.title", release.version.releaseCore),
            message: message,
            scrollTitle: loc.s("updates.releaseNotes.title"),
            scrollableText: releaseNotes,
            style: .informational,
            buttons: buttons,
            window: window
        ) { index in
            if canInstallInApp {
                switch index {
                case 0:
                    installUpdate(
                        release,
                        window: window,
                        operationCenter: operationCenter,
                        installer: installer
                    )
                case 1:
                    UpdatePreferences.skip(release.version)
                    DevTypeLog.updates.info("user skipped \(release.tagName, privacy: .public)")
                case 3:
                    NSWorkspace.shared.open(release.releaseURL)
                default:
                    break
                }
            } else {
                switch index {
                case 0:
                    NSWorkspace.shared.open(release.releaseURL)
                case 1:
                    UpdatePreferences.skip(release.version)
                    DevTypeLog.updates.info("user skipped \(release.tagName, privacy: .public)")
                default:
                    break
                }
            }
        }
    }

    // MARK: - In-App Installation

    /// Downloads, verifies, and installs `release` while reporting progress to `AsyncOperationCenter`.
    static func installUpdate(
        _ release: ReleaseInfo,
        window: NSWindow? = nil,
        operationCenter: AsyncOperationCenter = .shared,
        installer: (@Sendable (ReleaseInfo, @escaping @Sendable (UpdateInstallStage) -> Void) async throws -> UpdateInstallOutcome)? = nil
    ) {
        var installTask: Task<Void, Never>?
        guard let opID = operationCenter.begin(
            kind: .updateInstall,
            title: loc.s("activity.op.updateInstall.title", release.version.releaseCore),
            detail: loc.s("activity.op.updateInstall.preparing"),
            progress: .indeterminate,
            showsInFloatingHUD: true,
            blocksPreferencesLocalization: false,
            singleFlight: true,
            onCancel: {
                installTask?.cancel()
            }
        ) else { return }

        let runInstall: @Sendable (ReleaseInfo, @escaping @Sendable (UpdateInstallStage) -> Void) async throws -> UpdateInstallOutcome =
            installer ?? { targetRelease, progress in
                try await UpdateInstaller.shared.install(release: targetRelease, progress: progress)
            }

        installTask = Task { @MainActor in
            defer { operationCenter.finish(id: opID) }
            do {
                let outcome = try await runInstall(release) { stage in
                    Task { @MainActor in
                        applyInstallProgress(stage, operationID: opID, operationCenter: operationCenter)
                    }
                }
                guard !Task.isCancelled else { return }
                switch outcome {
                case .relaunchScheduled:
                    break
                case .openedVerifiedDMG(_, let reason):
                    let messageKey = reason == .appTranslocated
                        ? "updates.install.readOnly.translocatedMessage"
                        : "updates.install.readOnly.nonWritableMessage"
                    DevTypeAlert.info(
                        title: loc.s("updates.install.readOnly.title"),
                        message: loc.s(messageKey),
                        window: window
                    )
                }
            } catch let error as UpdateInstallError {
                if error == .cancelled || Task.isCancelled {
                    return
                }
                DevTypeLog.updates.error(
                    "update install failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                presentInstallFailure(
                    error: error,
                    release: release,
                    window: window,
                    operationCenter: operationCenter,
                    installer: installer
                )
            } catch is CancellationError {
                return
            } catch {
                DevTypeLog.updates.error(
                    "update install failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                presentInstallFailure(
                    error: .fileSystemError(reason: error.localizedDescription),
                    release: release,
                    window: window,
                    operationCenter: operationCenter,
                    installer: installer
                )
            }
        }
    }

    private static func applyInstallProgress(
        _ stage: UpdateInstallStage,
        operationID: UUID,
        operationCenter: AsyncOperationCenter
    ) {
        switch stage {
        case .checkingBundlePath:
            operationCenter.updateProgress(
                id: operationID,
                progress: .indeterminate,
                detail: loc.s("activity.op.updateInstall.preparing")
            )
        case .downloadingChecksum:
            operationCenter.updateProgress(
                id: operationID,
                progress: .indeterminate,
                detail: loc.s("activity.op.updateInstall.downloadingChecksum")
            )
        case .downloadingDMG(let fraction):
            let clamped = min(max(fraction, 0), 1)
            let percent = Int((clamped * 100).rounded())
            operationCenter.updateProgress(
                id: operationID,
                progress: .determinate(clamped),
                detail: loc.s("activity.op.updateInstall.downloadingProgress", percent)
            )
        case .verifyingChecksum:
            operationCenter.updateProgress(
                id: operationID,
                progress: .indeterminate,
                detail: loc.s("activity.op.updateInstall.verifyingChecksum")
            )
        case .mountingImage:
            operationCenter.updateProgress(
                id: operationID,
                progress: .indeterminate,
                detail: loc.s("activity.op.updateInstall.mounting")
            )
        case .verifyingSignature:
            operationCenter.updateProgress(
                id: operationID,
                progress: .indeterminate,
                detail: loc.s("activity.op.updateInstall.verifyingSignature")
            )
        case .preparingSwap:
            operationCenter.updateProgress(
                id: operationID,
                progress: .indeterminate,
                detail: loc.s("activity.op.updateInstall.installing")
            )
        case .relaunching:
            operationCenter.updateProgress(
                id: operationID,
                progress: .indeterminate,
                detail: loc.s("activity.op.updateInstall.relaunching")
            )
        }
    }

    private static func presentInstallFailure(
        error: UpdateInstallError,
        release: ReleaseInfo,
        window: NSWindow?,
        operationCenter: AsyncOperationCenter,
        installer: (@Sendable (ReleaseInfo, @escaping @Sendable (UpdateInstallStage) -> Void) async throws -> UpdateInstallOutcome)?
    ) {
        DevTypeAlert.present(
            title: loc.s("updates.install.failed.title"),
            message: loc.s("updates.install.failed.message", error.userMessage),
            style: .warning,
            buttons: [
                loc.s("common.retry"),
                loc.s("updates.button.viewRelease"),
                loc.s("common.cancel")
            ],
            window: window
        ) { index in
            switch index {
            case 0:
                installUpdate(
                    release,
                    window: window,
                    operationCenter: operationCenter,
                    installer: installer
                )
            case 1:
                NSWorkspace.shared.open(release.releaseURL)
            default:
                break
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
