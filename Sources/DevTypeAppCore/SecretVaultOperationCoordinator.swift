import AppKit
import ExpanderEngine

/// Single-flight coordinator for all async secret vault workflows: Touch ID / password preference
/// toggles, encrypted `.devtypevault` export, restore, and explicit vault reset.
///
/// The app uses one process-wide instance (`shared`): the status-menu toggle, Preferences →
/// Snippets and the Secrets window all route through it, so single-flight holds across surfaces
/// and two of them can never put up overlapping authentication prompts.
///
/// Decouples async completion handling from transient UI (such as `SecretProtectionPopoverController`
/// or modal alerts), enforces single-flight execution via an explicit state machine, and
/// automatically refreshes `VaultHealthMonitor`, secret list state, and vault sync status when
/// restore or reset mutates the vault.
final class SecretVaultOperationCoordinator {
    enum Operation: Equatable {
        case toggleBiometry
        case exportVault
        case restoreVault
        case resetVault
    }

    struct AccessibilityStatus: Equatable {
        /// Localization key for the spinner's accessibility label (non-empty in all states).
        let spinnerLabelKey: String
        /// Localization key announced via VoiceOver on transition into this state (`nil` for `.idle`).
        let announcementKey: String?
        /// Announcement priority passed to `SecretVaultAccessibilityCoordinator`.
        let priority: NSAccessibilityPriorityLevel

        func spinnerLabel(loc: LocalizationManager = .shared) -> String {
            loc.s(spinnerLabelKey)
        }

        func announcementMessage(loc: LocalizationManager = .shared) -> String? {
            announcementKey.map { loc.s($0) }
        }
    }

    enum State: Equatable {
        case idle
        case authorizing(Operation)
        case running(Operation)

        var accessibilityStatus: AccessibilityStatus {
            switch self {
            case .idle:
                return AccessibilityStatus(
                    spinnerLabelKey: "secrets.vault.busy.idle",
                    announcementKey: nil,
                    priority: .medium
                )
            case .authorizing(.toggleBiometry):
                return AccessibilityStatus(
                    spinnerLabelKey: "secrets.vault.busy.authorizingBiometry",
                    announcementKey: "secrets.vault.busy.authorizingBiometry",
                    priority: .medium
                )
            case .authorizing(.exportVault):
                return AccessibilityStatus(
                    spinnerLabelKey: "secrets.vault.busy.authorizingExport",
                    announcementKey: "secrets.vault.busy.authorizingExport",
                    priority: .medium
                )
            case .authorizing(.restoreVault):
                return AccessibilityStatus(
                    spinnerLabelKey: "secrets.vault.busy.authorizingRestore",
                    announcementKey: "secrets.vault.busy.authorizingRestore",
                    priority: .medium
                )
            case .authorizing(.resetVault):
                return AccessibilityStatus(
                    spinnerLabelKey: "secrets.vault.busy.authorizingReset",
                    announcementKey: "secrets.vault.busy.authorizingReset",
                    priority: .medium
                )
            case .running(.toggleBiometry):
                return AccessibilityStatus(
                    spinnerLabelKey: "secrets.vault.busy.updatingBiometry",
                    announcementKey: "secrets.vault.busy.updatingBiometry",
                    priority: .medium
                )
            case .running(.exportVault):
                return AccessibilityStatus(
                    spinnerLabelKey: "secrets.vault.busy.exporting",
                    announcementKey: "secrets.vault.busy.exporting",
                    priority: .medium
                )
            case .running(.restoreVault):
                return AccessibilityStatus(
                    spinnerLabelKey: "secrets.vault.busy.restoring",
                    announcementKey: "secrets.vault.busy.restoring",
                    priority: .medium
                )
            case .running(.resetVault):
                return AccessibilityStatus(
                    spinnerLabelKey: "secrets.vault.busy.resetting",
                    announcementKey: "secrets.vault.busy.resetting",
                    priority: .medium
                )
            }
        }
    }

    typealias BiometryRequestHandler = (
        _ requested: Bool,
        _ defaults: UserDefaults,
        _ gate: BiometricGate,
        _ completion: @escaping (SecretPreferences.BiometryChangeResult) -> Void
    ) -> Void

    typealias ExportFlowHandler = (
        _ window: NSWindow?,
        _ store: SnippetStore,
        _ secretStore: SecretStore,
        _ gate: BiometricGate,
        _ loc: LocalizationManager,
        _ onStateChange: @escaping (State) -> Void,
        _ onFinished: @escaping () -> Void
    ) -> Void

    typealias RestoreFlowHandler = (
        _ window: NSWindow?,
        _ store: SnippetStore,
        _ secretStore: SecretStore,
        _ loc: LocalizationManager,
        _ onRestored: @escaping () -> Void,
        _ onFinished: @escaping () -> Void
    ) -> Void

    typealias ResetFlowHandler = (
        _ window: NSWindow?,
        _ secretStore: SecretStore,
        _ loc: LocalizationManager,
        _ onReset: @escaping () -> Void,
        _ onFinished: @escaping () -> Void
    ) -> Void

    private let store: SnippetStore
    private let secretStore: SecretStore
    let biometricGate: BiometricGate
    let defaults: UserDefaults
    private let vaultMonitor: VaultHealthMonitor
    private let loc: LocalizationManager
    private let accessibilityCoordinator: SecretVaultAccessibilityCoordinator
    private let biometryRequester: BiometryRequestHandler
    private let biometryFailureHandler: ((String) -> Void)?
    private let exportHandler: ExportFlowHandler
    private let restoreHandler: RestoreFlowHandler
    private let resetHandler: ResetFlowHandler

    var onBiometryUpdated: ((SecretPreferences.BiometryChangeResult) -> Void)?
    var onReload: (() -> Void)?
    var onRefreshVaultHealthBanner: (() -> Void)?
    var onRefreshSyncStatus: (() -> Void)?

    private var stateObservers: [UUID: (State) -> Void] = [:]
    private(set) var state: State = .idle {
        didSet {
            guard state != oldValue else { return }
            let status = state.accessibilityStatus
            if let announcementKey = status.announcementKey {
                accessibilityCoordinator.announceLocalized(
                    key: announcementKey,
                    priority: status.priority,
                    deduplicate: false
                )
            }
            for observer in stateObservers.values {
                observer(state)
            }
        }
    }

    var isBusy: Bool { state != .idle }

    /// The instance AppDelegate, Preferences and the Secrets window share in the running app.
    static let shared = SecretVaultOperationCoordinator()

    init(
        store: SnippetStore = .shared,
        secretStore: SecretStore? = nil,
        biometricGate: BiometricGate = .shared,
        defaults: UserDefaults = .standard,
        vaultMonitor: VaultHealthMonitor = .shared,
        loc: LocalizationManager = .shared,
        accessibilityCoordinator: SecretVaultAccessibilityCoordinator = .shared,
        biometryRequester: @escaping BiometryRequestHandler = { requested, defaults, gate, completion in
            SecretPreferences.requestRequireBiometry(
                requested,
                defaults: defaults,
                gate: gate,
                completion: completion
            )
        },
        biometryFailureHandler: ((String) -> Void)? = nil,
        exportHandler: @escaping ExportFlowHandler = { window, store, secretStore, gate, loc, onStateChange, onFinished in
            SecretVaultFlow.beginExport(
                from: window,
                store: store,
                secretStore: secretStore,
                gate: gate,
                loc: loc,
                onStateChange: onStateChange,
                onFinished: onFinished
            )
        },
        restoreHandler: @escaping RestoreFlowHandler = { window, store, secretStore, loc, onRestored, onFinished in
            SecretVaultFlow.beginRestore(
                from: window,
                store: store,
                secretStore: secretStore,
                loc: loc,
                onRestored: onRestored,
                onFinished: onFinished
            )
        },
        resetHandler: @escaping ResetFlowHandler = { window, secretStore, loc, onReset, onFinished in
            SecretVaultFlow.beginReset(
                from: window,
                secretStore: secretStore,
                loc: loc,
                onReset: onReset,
                onFinished: onFinished
            )
        }
    ) {
        self.store = store
        self.secretStore = secretStore ?? store.secretStore
        self.biometricGate = biometricGate
        self.defaults = defaults
        self.vaultMonitor = vaultMonitor
        self.loc = loc
        self.accessibilityCoordinator = accessibilityCoordinator
        self.biometryRequester = biometryRequester
        self.biometryFailureHandler = biometryFailureHandler
        self.exportHandler = exportHandler
        self.restoreHandler = restoreHandler
        self.resetHandler = resetHandler
    }

    static func presentBiometricFailure(
        reason: String,
        loc: LocalizationManager = .shared,
        accessibilityCoordinator: SecretVaultAccessibilityCoordinator = .shared
    ) {
        let title = loc.s("secret.auth.failed")
        let detail = reason.isEmpty ? nil : reason
        accessibilityCoordinator.announceBiometricFailure(reason: detail)
        ToastPanel.show(
            title,
            detail: detail,
            symbol: "exclamationmark.lock.fill",
            preempt: true,
            announce: false
        )
    }

    @discardableResult
    func addStateObserver(_ observer: @escaping (State) -> Void) -> UUID {
        let token = UUID()
        stateObservers[token] = observer
        observer(state)
        return token
    }

    func removeStateObserver(_ token: UUID) {
        stateObservers.removeValue(forKey: token)
    }

    /// Requests a biometry requirement toggle under single-flight control. Because this
    /// coordinator outlives transient UI (such as `SecretProtectionPopoverController`), closing
    /// the popover during system authentication still presents failure feedback centrally and
    /// delivers the completion callback.
    @discardableResult
    func requestRequireBiometry(
        _ requested: Bool,
        completion: ((SecretPreferences.BiometryChangeResult) -> Void)? = nil
    ) -> Bool {
        guard state == .idle else { return false }
        state = .authorizing(.toggleBiometry)
        biometryRequester(requested, defaults, biometricGate) { [weak self] result in
            guard let self else { return }
            self.state = .idle
            if case .failed(let reason) = result.outcome {
                self.presentFailure(reason)
            }
            self.onBiometryUpdated?(result)
            completion?(result)
        }
        return true
    }

    private func presentFailure(_ reason: String) {
        if let biometryFailureHandler {
            biometryFailureHandler(reason)
            return
        }
        Self.presentBiometricFailure(
            reason: reason,
            loc: loc,
            accessibilityCoordinator: accessibilityCoordinator
        )
    }

    @discardableResult
    func beginExport(from window: NSWindow?) -> Bool {
        guard state == .idle else { return false }
        state = .authorizing(.exportVault)
        exportHandler(
            window,
            store,
            secretStore,
            biometricGate,
            loc,
            { [weak self] nextState in
                self?.state = nextState
            },
            { [weak self] in
                self?.state = .idle
            }
        )
        return true
    }

    @discardableResult
    func beginRestore(from window: NSWindow?) -> Bool {
        guard state == .idle else { return false }
        state = .running(.restoreVault)
        restoreHandler(
            window,
            store,
            secretStore,
            loc,
            { [weak self] in
                self?.synchronizeAfterVaultMutation()
            },
            { [weak self] in
                self?.state = .idle
            }
        )
        return true
    }

    @discardableResult
    func beginReset(from window: NSWindow?) -> Bool {
        guard state == .idle else { return false }
        state = .running(.resetVault)
        resetHandler(
            window,
            secretStore,
            loc,
            { [weak self] in
                self?.synchronizeAfterVaultMutation()
            },
            { [weak self] in
                self?.state = .idle
            }
        )
        return true
    }

    private func synchronizeAfterVaultMutation() {
        vaultMonitor.refresh()
        onReload?()
        onRefreshVaultHealthBanner?()
        onRefreshSyncStatus?()
    }
}
