import AppKit
import ExpanderEngine
import Sparkle

/// Wraps Sparkle 2's `SPUStandardUpdaterController` for signed, in-place app updates.
///
/// Privacy & safety invariants:
/// - System profile telemetry is always disabled (`sendsSystemProfile = false`).
/// - Automatic background checks default to enabled (opt-out in Preferences -> General) and
///   synchronize with `UpdatePreferences.automaticCheckEnabled`.
/// - Under `xctest` or unpackaged builds without `SUFeedURL`, the Sparkle updater does not start
///   so headless test suites never trigger updater UI or configuration alerts.
@MainActor
final class SparkleUpdaterController: NSObject, SPUUpdaterDelegate {

    static let shared = SparkleUpdaterController()

    private var updaterController: SPUStandardUpdaterController?
    private var isStarted = false

    private override init() {
        super.init()
    }

    var isRunningUnderTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    var hasConfiguredFeed: Bool {
        guard let feedURL = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String else {
            return false
        }
        return !feedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canStartUpdater: Bool {
        !isRunningUnderTests && hasConfiguredFeed
    }

    var automaticallyChecksForUpdates: Bool {
        get {
            updaterController?.updater.automaticallyChecksForUpdates ?? UpdatePreferences.automaticCheckEnabled
        }
        set {
            UpdatePreferences.automaticCheckEnabled = newValue
            updaterController?.updater.automaticallyChecksForUpdates = newValue
        }
    }

    var lastUpdateCheckDate: Date? {
        updaterController?.updater.lastUpdateCheckDate ?? UpdatePreferences.lastSuccessfulCheck
    }

    var canCheckForUpdates: Bool {
        updaterController?.updater.canCheckForUpdates ?? canStartUpdater
    }

    /// Initializes and starts Sparkle's updater controller when running from a configured app bundle.
    func start() {
        guard canStartUpdater else {
            DevTypeLog.updates.info("Sparkle updater skipped (unpackaged or test environment)")
            return
        }

        let controller: SPUStandardUpdaterController
        if let existing = updaterController {
            controller = existing
        } else {
            let created = SPUStandardUpdaterController(
                startingUpdater: false,
                updaterDelegate: self,
                userDriverDelegate: nil
            )
            updaterController = created
            controller = created
        }

        // Enforce zero-telemetry policy regardless of any prior defaults.
        controller.updater.sendsSystemProfile = false
        controller.updater.automaticallyChecksForUpdates = UpdatePreferences.automaticCheckEnabled

        guard !isStarted else { return }
        controller.startUpdater()
        isStarted = true
        DevTypeLog.updates.info(
            "Sparkle updater started (automaticChecks=\(controller.updater.automaticallyChecksForUpdates, privacy: .public))"
        )
    }

    /// Runs a user-initiated interactive update check via Sparkle 2.
    func checkForUpdates(_ sender: Any? = nil) {
        if !isStarted {
            start()
        }
        guard let controller = updaterController else {
            DevTypeLog.updates.info("Manual update check skipped (Sparkle updater unavailable)")
            return
        }
        // DevType runs as an LSUIElement menu-bar app; bring Sparkle's dialog to the foreground.
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(sender)
    }

    // MARK: - SPUUpdaterDelegate

    nonisolated func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: Error?
    ) {
        let completedAt = updater.lastUpdateCheckDate ?? Date()
        let errorDescription = error?.localizedDescription
        Task { @MainActor in
            if let errorDescription {
                DevTypeLog.updates.error(
                    "Sparkle update cycle failed: \(errorDescription, privacy: .public)"
                )
                return
            }
            UpdatePreferences.lastSuccessfulCheck = completedAt
            NotificationCenter.default.post(name: UpdatePreferences.didChangeNotification, object: nil)
        }
    }
}

/// Coordinates Sparkle 2 automatic and manual update checks for DevType's UI surfaces.
@MainActor
enum UpdateFlow {

    private static var loc: LocalizationManager { .shared }

    /// Shared Sparkle 2 controller backing both background and manual update checks.
    static var updater: SparkleUpdaterController { .shared }

    /// True while a tracked manual update operation is active in `AsyncOperationCenter`.
    static var isManualCheckActive: Bool {
        AsyncOperationCenter.shared.isRunning(.updateCheck)
    }

    /// Timestamp of the last completed update check, preferring Sparkle's recorded date.
    static var lastUpdateCheckDate: Date? {
        updater.lastUpdateCheckDate
    }

    // MARK: - Lifecycle & preferences

    /// Starts Sparkle 2 at app launch, honoring the user's opt-out automatic-check setting.
    static func start() {
        updater.start()
    }

    /// Updates both persisted preferences and Sparkle's live automatic-check scheduler.
    static func setAutomaticChecksEnabled(_ enabled: Bool) {
        updater.automaticallyChecksForUpdates = enabled
    }

    // MARK: - Manual

    /// Runs a user-initiated Sparkle 2 update check from the menu bar or Preferences.
    static func checkManually(sender: Any? = nil) {
        updater.checkForUpdates(sender)
    }

    /// Runs a manual update check. When `checker` is `nil` (production), delegates to Sparkle 2;
    /// when a test injects `checker`, tracks single-flight execution in `AsyncOperationCenter`.
    static func checkManually(
        window: NSWindow? = nil,
        operationCenter: AsyncOperationCenter,
        checker: (@Sendable () async -> UpdateCheckOutcome)?
    ) {
        guard let checker else {
            checkManually(sender: nil)
            return
        }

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

        Task { @MainActor in
            defer { operationCenter.finish(id: opID) }
            _ = await checker()
        }
    }

    // MARK: - Automatic

    /// Ensures Sparkle's background scheduler is active when automatic checks are enabled.
    /// Stays silent and never publishes to `AsyncOperationCenter` or the floating HUD.
    static func checkAutomaticallyIfDue() {
        guard UpdatePreferences.automaticCheckEnabled else { return }
        updater.start()
    }
}
