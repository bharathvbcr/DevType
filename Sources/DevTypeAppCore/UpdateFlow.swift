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

    /// True while an in-app update download/installation is active.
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
            let outcome = await runCheck()
            let terminalOutcome: AsyncOperationTerminalOutcome
            if case .failed = outcome {
                terminalOutcome = .failed
            } else {
                terminalOutcome = .completed
            }
            operationCenter.finish(id: opID, outcome: terminalOutcome)
            present(outcome, window: window, silentWhenNothingToReport: false)
        }
    }

    // MARK: - Automatic

    /// Runs a check only if automatic checks are on (the default; users can opt out) and the
    /// interval has elapsed, and surfaces only a
    /// genuine update. Stays silent and never publishes to `AsyncOperationCenter` or the floating HUD.
    /// Background failures are recorded in `UpdatePreferences` for Preferences without showing
    /// a modal alert.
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
            if silentWhenNothingToReport {
                UpdatePreferences.recordFailure(message: error.userMessage)
                return
            }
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
        let canInstall = release.canInstallInApp && UpdateInstaller.currentInstalledAppURL() != nil
        let message: String
        if release.isRepublished {
            message = loc.s("updates.available.republishedMessage", currentDescription)
        } else if canInstall {
            message = loc.s("updates.available.installMessage", currentDescription)
        } else {
            message = loc.s("updates.available.message", currentDescription)
        }
        let releaseNotes = release.notes.isEmpty
            ? loc.s("updates.releaseNotes.empty")
            : release.notes

        let primaryButton = canInstall
            ? loc.s("updates.button.installUpdate")
            : loc.s("updates.button.viewRelease")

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
                if canInstall {
                    installUpdate(release, window: window)
                } else {
                    // `releaseURL` was constrained to https://github.com/<owner>/<repo>/… by
                    // `UpdateChecker.sanitizedReleaseURL`, so a hostile payload cannot steer this.
                    NSWorkspace.shared.open(release.releaseURL)
                }
            case 1:
                UpdatePreferences.skip(release.version, assetSHA256: release.assetDigestSHA256)
                DevTypeLog.updates.info("user skipped \(release.tagName, privacy: .public)")
            default:
                break
            }
        }
    }

    // MARK: - Native Staged In-App Install

    /// Downloads, verifies, stages, and installs `release` with progress in `AsyncOperationCenter`.
    static func installUpdate(
        _ release: ReleaseInfo,
        window: NSWindow? = nil,
        operationCenter: AsyncOperationCenter = .shared,
        installer: UpdateInstaller = .shared
    ) {
        guard let targetAppURL = UpdateInstaller.currentInstalledAppURL() else {
            DevTypeAlert.warn(
                title: loc.s("updates.install.failedTitle"),
                message: UpdateInstallError.targetNotInstalledBundle.userMessage,
                window: window
            )
            return
        }

        var installTask: Task<Void, Never>?
        guard let opID = operationCenter.begin(
            kind: .updateInstall,
            title: loc.s("activity.op.updateInstall.title", release.version.releaseCore),
            detail: loc.s("activity.op.updateInstall.downloading"),
            progress: .indeterminate,
            showsInFloatingHUD: true,
            blocksPreferencesLocalization: false,
            singleFlight: true,
            onCancel: {
                installTask?.cancel()
            }
        ) else { return }

        installTask = Task { @MainActor in
            do {
                let staged = try await installer.downloadAndStage(release: release) { progress in
                    Task { @MainActor in
                        applyInstallProgress(progress, opID: opID, operationCenter: operationCenter)
                    }
                }

                switch staged.trustStatus {
                case .notarized:
                    await completeStagedInstall(
                        staged,
                        targetAppURL: targetAppURL,
                        opID: opID,
                        operationCenter: operationCenter,
                        installer: installer,
                        window: window
                    )
                case .unnotarized(let reason):
                    presentUnnotarizedConfirmation(
                        staged: staged,
                        reason: reason,
                        targetAppURL: targetAppURL,
                        opID: opID,
                        operationCenter: operationCenter,
                        installer: installer,
                        window: window
                    )
                }
            } catch let error as UpdateInstallError {
                operationCenter.finish(id: opID, outcome: error == .cancelled ? .cancelled : .failed)
                if error == .cancelled {
                    DevTypeLog.updates.info("in-app update cancelled by user")
                    return
                }
                DevTypeLog.updates.error(
                    "in-app update failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                presentInstallFailure(error.userMessage, release: release, window: window)
            } catch {
                operationCenter.finish(id: opID, outcome: .failed)
                DevTypeLog.updates.error(
                    "in-app update failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                presentInstallFailure(
                    UpdateInstallError.stagingFailed.userMessage,
                    release: release,
                    window: window
                )
            }
        }
    }

    private static func applyInstallProgress(
        _ progress: UpdateInstallProgress,
        opID: UUID,
        operationCenter: AsyncOperationCenter
    ) {
        switch progress {
        case .downloadingChecksum:
            operationCenter.updateProgress(
                id: opID,
                progress: .indeterminate,
                detail: loc.s("activity.op.updateInstall.checksum")
            )
        case .downloadingDMG(let fraction):
            let opProgress: AsyncOperationProgress = fraction.map { .determinate($0) } ?? .indeterminate
            operationCenter.updateProgress(
                id: opID,
                progress: opProgress,
                detail: loc.s("activity.op.updateInstall.downloading")
            )
        case .verifyingChecksum:
            operationCenter.updateProgress(
                id: opID,
                progress: .indeterminate,
                detail: loc.s("activity.op.updateInstall.verifying")
            )
        case .inspectingBundle:
            operationCenter.updateProgress(
                id: opID,
                progress: .indeterminate,
                detail: loc.s("activity.op.updateInstall.inspecting")
            )
        case .installing:
            operationCenter.updateProgress(
                id: opID,
                progress: .indeterminate,
                detail: loc.s("activity.op.updateInstall.installing")
            )
        case .relaunching:
            operationCenter.updateProgress(
                id: opID,
                progress: .determinate(1),
                detail: loc.s("activity.op.updateInstall.relaunching")
            )
        }
    }

    static func presentUnnotarizedConfirmation(
        staged: StagedUpdate,
        reason: String,
        targetAppURL: URL,
        opID: UUID,
        operationCenter: AsyncOperationCenter,
        installer: UpdateInstaller,
        window: NSWindow?
    ) {
        DevTypeLog.updates.notice("staged release \(staged.release.tagName, privacy: .public) is not notarized")
        DevTypeAlert.present(
            title: loc.s("updates.unnotarized.title", staged.release.version.releaseCore),
            message: loc.s("updates.unnotarized.message"),
            style: .warning,
            buttons: [
                loc.s("updates.unnotarized.installAnyway"),
                loc.s("updates.button.viewRelease"),
                loc.s("common.cancel")
            ],
            window: window
        ) { index in
            switch index {
            case 0:
                Task { @MainActor in
                    await completeStagedInstall(
                        staged,
                        targetAppURL: targetAppURL,
                        opID: opID,
                        operationCenter: operationCenter,
                        installer: installer,
                        window: window
                    )
                }
            case 1:
                Task { @MainActor in
                    await installer.cleanup(staged)
                    operationCenter.finish(id: opID, outcome: .cancelled)
                    NSWorkspace.shared.open(staged.release.releaseURL)
                }
            default:
                Task { @MainActor in
                    await installer.cleanup(staged)
                    operationCenter.finish(id: opID, outcome: .cancelled)
                }
            }
        }
    }

    private static func completeStagedInstall(
        _ staged: StagedUpdate,
        targetAppURL: URL,
        opID: UUID,
        operationCenter: AsyncOperationCenter,
        installer: UpdateInstaller,
        window: NSWindow?
    ) async {
        var terminalOutcome: AsyncOperationTerminalOutcome = .completed
        defer {
            operationCenter.finish(id: opID, outcome: terminalOutcome)
        }

        do {
            try await installer.installStagedBundle(
                from: staged.stagedAppURL,
                to: targetAppURL,
                expectedVersion: staged.release.version,
                verifiedSHA256: staged.verifiedSHA256
            ) { progress in
                Task { @MainActor in
                    applyInstallProgress(progress, opID: opID, operationCenter: operationCenter)
                }
            }
            await installer.cleanup(staged)

            applyInstallProgress(.relaunching, opID: opID, operationCenter: operationCenter)
            try UpdateInstaller.spawnRelaunchHelper(
                appURL: targetAppURL,
                previousBackupURL: UpdateInstaller.previousBackupURL(for: targetAppURL)
            )
            NSApp.terminate(nil)
        } catch let error as UpdateInstallError {
            terminalOutcome = error == .cancelled ? .cancelled : .failed
            await installer.cleanup(staged)
            DevTypeLog.updates.error(
                "staged install failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            presentInstallFailure(error.userMessage, release: staged.release, window: window)
        } catch {
            terminalOutcome = .failed
            await installer.cleanup(staged)
            DevTypeLog.updates.error(
                "staged install failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            presentInstallFailure(
                UpdateInstallError.swapFailed(rolledBack: false).userMessage,
                release: staged.release,
                window: window
            )
        }
    }

    private static func presentInstallFailure(_ message: String, release: ReleaseInfo, window: NSWindow?) {
        DevTypeAlert.present(
            title: loc.s("updates.install.failedTitle"),
            message: message,
            style: .warning,
            buttons: [
                loc.s("updates.button.viewRelease"),
                loc.s("common.ok")
            ],
            window: window
        ) { index in
            if index == 0 {
                NSWorkspace.shared.open(release.releaseURL)
            }
        }
    }

    // MARK: - Rollback

    /// Displays a concise recovery notice after the detached relaunch watchdog automatically
    /// restored the previous verified bundle.
    static func presentAutomaticRollbackNotice(
        _ info: AutomaticRollbackInfo,
        window: NSWindow? = nil
    ) {
        let title = loc.s("updates.autoRollback.title")
        let message: String
        if let failed = info.failedVersion, !failed.isEmpty,
           let restored = info.restoredVersion, !restored.isEmpty {
            message = loc.s("updates.autoRollback.messageWithVersions", failed, restored)
        } else if let restored = info.restoredVersion, !restored.isEmpty {
            message = loc.s("updates.autoRollback.messageRestoredOnly", restored)
        } else {
            message = loc.s("updates.autoRollback.messageGeneric")
        }
        DevTypeAlert.warn(
            title: title,
            message: message,
            window: window
        )
    }

    /// Prompts for confirmation and restores the verified rollback backup, then relaunches.
    static func rollbackToPreviousVersion(
        backup: PreviousBackupInfo,
        window: NSWindow? = nil,
        installer: UpdateInstaller = .shared
    ) {
        guard let targetAppURL = UpdateInstaller.currentInstalledAppURL() else {
            DevTypeAlert.warn(
                title: loc.s("updates.rollback.failedTitle"),
                message: UpdateInstallError.targetNotInstalledBundle.userMessage,
                window: window
            )
            return
        }

        DevTypeAlert.confirm(
            title: loc.s("updates.rollback.confirmTitle", backup.version),
            message: loc.s("updates.rollback.confirmMessage", backup.version),
            confirmTitle: loc.s("updates.rollback.confirmButton"),
            destructive: true,
            style: .warning,
            window: window
        ) {
            Task { @MainActor in
                do {
                    _ = try await installer.rollbackToPrevious(targetAppURL: targetAppURL)
                    try UpdateInstaller.spawnRelaunchHelper(appURL: targetAppURL, previousBackupURL: nil)
                    NSApp.terminate(nil)
                } catch let error as UpdateInstallError {
                    DevTypeLog.updates.error(
                        "rollback failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
                    )
                    DevTypeAlert.warn(
                        title: loc.s("updates.rollback.failedTitle"),
                        message: error.userMessage,
                        window: window
                    )
                } catch {
                    DevTypeLog.updates.error(
                        "rollback failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
                    )
                    DevTypeAlert.warn(
                        title: loc.s("updates.rollback.failedTitle"),
                        message: UpdateInstallError.rollbackFailed.userMessage,
                        window: window
                    )
                }
            }
        }
    }

    // MARK: - Offline Installed Release Notes

    /// Displays the bundled curated release notes for the currently installed version offline.
    static func presentInstalledReleaseNotes(
        window: NSWindow? = nil,
        bundle: Bundle = .main
    ) {
        let version = AppVersion.current(bundle: bundle)?.releaseCore
            ?? AppVersion.current(bundle: bundle)?.rawValue
            ?? "—"
        let notes = ReleaseNotesProvider.loadBundledReleaseNotes(bundle: bundle)
            ?? loc.s("updates.installedNotes.unavailable")

        DevTypeAlert.presentScrollable(
            title: loc.s("updates.installedNotes.title", version),
            message: loc.s("updates.installedNotes.message", version),
            scrollTitle: loc.s("updates.releaseNotes.title"),
            scrollableText: notes,
            style: .informational,
            buttons: [loc.s("common.ok")],
            window: window
        )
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
