import AppKit
import ExpanderEngine

/// Immutable readiness snapshot shared across Home, `AISandboxSheet`, `SecretManagerViewController`,
/// and `AppDelegate+Secrets` so every onboarding surface agrees on AI availability, vault setup
/// state, keyboard focus target, and Getting Started checklist presentation.
struct OnboardingReadinessSnapshot: Equatable {
    enum AIReadiness: Equatable {
        enum LaunchAction: Equatable {
            case openPreferences
            case openSandbox
        }

        case disabled
        case localOnly(AIModelAvailability.Reason)
        case ready

        var launchAction: LaunchAction {
            switch self {
            case .disabled:
                return .openPreferences
            case .localOnly, .ready:
                return .openSandbox
            }
        }

        var canRunTransforms: Bool {
            switch self {
            case .disabled:
                return false
            case .localOnly, .ready:
                return true
            }
        }

        var showsPreferencesAction: Bool {
            switch self {
            case .disabled, .localOnly:
                return true
            case .ready:
                return false
            }
        }

        var isShortcutMuted: Bool {
            self == .disabled
        }

        var statusSymbolName: String {
            switch self {
            case .ready:
                return "checkmark.seal"
            case .disabled, .localOnly:
                return "exclamationmark.triangle.fill"
            }
        }

        var statusIconColor: NSColor {
            switch self {
            case .ready:
                return DevTypeTheme.accent
            case .disabled, .localOnly:
                return DevTypeTheme.statusOrange
            }
        }

        func statusText(loc: LocalizationManager = .shared) -> String {
            switch self {
            case .disabled:
                return loc.s("home.checklist.ai.status.disabled")
            case .ready:
                return loc.s("home.checklist.ai.status.ready")
            case .localOnly(.unsupportedOS):
                return loc.s("home.checklist.ai.status.requiresMacOS26")
            case .localOnly(let reason):
                return loc.s(
                    "home.checklist.ai.status.localOnly",
                    AITransformFlow.localizedAvailability(reason, loc: loc)
                )
            }
        }
    }

    enum VaultFocusTarget: Equatable {
        case enableProtection
        case addSecret
        case secretsTable
    }

    struct VaultReadiness: Equatable {
        let availability: BiometricGate.Availability
        let requireBiometry: Bool
        let secretCount: Int
        let isProtectionSatisfied: Bool
        let hasSecrets: Bool
        let isConfigured: Bool
        let shouldShowSetupBanner: Bool
        let initialFocusTarget: VaultFocusTarget

        func subtitle(loc: LocalizationManager = .shared) -> String {
            switch availability {
            case .biometry(let name):
                return requireBiometry
                    ? loc.s("home.checklist.vault.status.biometryEnabled", name)
                    : loc.s("home.checklist.vault.status.biometryDisabled", name)
            case .passwordOnly:
                return loc.s(
                    requireBiometry
                        ? "home.checklist.vault.status.passwordEnabled"
                        : "home.checklist.vault.status.passwordDisabled"
                )
            case .unavailable:
                return loc.s("home.checklist.vault.status.unavailable")
            }
        }
    }

    enum ChecklistPresentation: Equatable {
        case hidden
        case inProgress
        case completedSummary

        init(_ storeState: OnboardingChecklistStore.PresentationState) {
            switch storeState {
            case .hidden:
                self = .hidden
            case .inProgress:
                self = .inProgress
            case .completedSummary:
                self = .completedSummary
            }
        }
    }

    struct ChecklistReadiness: Equatable {
        let completedCount: Int
        let totalCount: Int
        let isDismissed: Bool
        let isLiveExpansionCompleted: Bool
        let isLiveExpansionCompletedInSetup: Bool
        let isCustomSnippetCreated: Bool
        let isSearchPaletteOpened: Bool
        let isAITransformCompleted: Bool
        let isSecretVaultConfigured: Bool
        let presentation: ChecklistPresentation
    }

    let ai: AIReadiness
    let vault: VaultReadiness
    let checklist: ChecklistReadiness
}

/// Shared coordinator that computes `OnboardingReadinessSnapshot` from `OnboardingChecklistStore`,
/// AI preferences/availability, biometric availability/preference, and secret count, subscribing on
/// the main queue so open windows refresh together without re-entrant loops.
final class OnboardingReadinessCoordinator {
    static let shared = OnboardingReadinessCoordinator()

    private let checklistStore: OnboardingChecklistStore
    private let store: SnippetStore?
    private let biometricGate: BiometricGate?
    private let notificationCenter: NotificationCenter
    private let aiEnabledProvider: () -> Bool
    private let aiAvailabilityProvider: () -> AIModelAvailability
    private let biometricAvailabilityProvider: () -> BiometricGate.Availability
    private let requireBiometryProvider: (BiometricGate.Availability) -> Bool
    private let secretCountProvider: () -> Int

    private var currentSnapshot: OnboardingReadinessSnapshot
    private var observers: [UUID: (OnboardingReadinessSnapshot) -> Void] = [:]
    private var checklistObserver: NSObjectProtocol?
    private var preferencesObserver: NSObjectProtocol?
    private var biometricObserver: UUID?
    private var storeListener: UUID?
    private var isRefreshing = false

    var snapshot: OnboardingReadinessSnapshot {
        currentSnapshot
    }

    init(
        checklistStore: OnboardingChecklistStore = .shared,
        store: SnippetStore? = .shared,
        biometricGate: BiometricGate? = .shared,
        notificationCenter: NotificationCenter = .default,
        aiEnabledProvider: @escaping () -> Bool = { AIPreferences.isEnabled },
        aiAvailabilityProvider: @escaping () -> AIModelAvailability = { AITextTransformSupport.availability },
        biometricAvailabilityProvider: (() -> BiometricGate.Availability)? = nil,
        requireBiometryProvider: @escaping (BiometricGate.Availability) -> Bool = { availability in
            SecretPreferences.requireBiometry(availability: availability)
        },
        secretCountProvider: (() -> Int)? = nil
    ) {
        let resolvedBiometricProvider: () -> BiometricGate.Availability = biometricAvailabilityProvider ?? {
            biometricGate?.availability() ?? .unavailable
        }
        let resolvedSecretCountProvider: () -> Int = secretCountProvider ?? {
            store?.loadSecrets().count ?? 0
        }

        self.checklistStore = checklistStore
        self.store = store
        self.biometricGate = biometricGate
        self.notificationCenter = notificationCenter
        self.aiEnabledProvider = aiEnabledProvider
        self.aiAvailabilityProvider = aiAvailabilityProvider
        self.biometricAvailabilityProvider = resolvedBiometricProvider
        self.requireBiometryProvider = requireBiometryProvider
        self.secretCountProvider = resolvedSecretCountProvider

        let initialAvailability = resolvedBiometricProvider()
        self.currentSnapshot = Self.computeSnapshot(
            checklistStore: checklistStore,
            aiEnabled: aiEnabledProvider(),
            aiAvailability: aiAvailabilityProvider(),
            biometricAvailability: initialAvailability,
            requireBiometry: requireBiometryProvider(initialAvailability),
            secretCount: resolvedSecretCountProvider()
        )

        installSubscriptions()
    }

    deinit {
        if let checklistObserver { notificationCenter.removeObserver(checklistObserver) }
        if let preferencesObserver { notificationCenter.removeObserver(preferencesObserver) }
        if let biometricObserver { biometricGate?.removeStateObserver(biometricObserver) }
        if let storeListener { store?.removeListener(token: storeListener) }
    }

    @discardableResult
    func addObserver(_ observer: @escaping (OnboardingReadinessSnapshot) -> Void) -> UUID {
        let token = UUID()
        observers[token] = observer
        return token
    }

    func removeObserver(_ token: UUID) {
        observers.removeValue(forKey: token)
    }

    @discardableResult
    func refresh(
        reconcileVault: Bool = true,
        secretCountOverride: Int? = nil
    ) -> OnboardingReadinessSnapshot {
        guard !isRefreshing else {
            return currentSnapshot
        }
        isRefreshing = true
        defer { isRefreshing = false }

        let secretCount = max(0, secretCountOverride ?? secretCountProvider())
        let availability = biometricAvailabilityProvider()
        let requireBiometry = requireBiometryProvider(availability)

        if reconcileVault && !checklistStore.isSecretVaultConfigured {
            if OnboardingChecklistStore.shouldMarkSecretVaultConfigured(
                hasSecrets: secretCount > 0,
                availability: availability,
                requireBiometry: requireBiometry
            ) {
                checklistStore.markSecretVaultConfigured()
            }
        }

        let updated = Self.computeSnapshot(
            checklistStore: checklistStore,
            aiEnabled: aiEnabledProvider(),
            aiAvailability: aiAvailabilityProvider(),
            biometricAvailability: availability,
            requireBiometry: requireBiometry,
            secretCount: secretCount
        )

        let didChange = updated != currentSnapshot
        currentSnapshot = updated

        if didChange {
            for observer in observers.values {
                observer(updated)
            }
        }

        return updated
    }

    private func installSubscriptions() {
        checklistObserver = notificationCenter.addObserver(
            forName: OnboardingChecklistStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }

        preferencesObserver = notificationCenter.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }

        biometricObserver = biometricGate?.addStateObserver { [weak self] _ in
            if Thread.isMainThread {
                self?.refresh()
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.refresh()
                }
            }
        }

        storeListener = store?.addGroupListener { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                self?.refresh()
            }
        }
    }

    private static func computeSnapshot(
        checklistStore: OnboardingChecklistStore,
        aiEnabled: Bool,
        aiAvailability: AIModelAvailability,
        biometricAvailability: BiometricGate.Availability,
        requireBiometry: Bool,
        secretCount: Int
    ) -> OnboardingReadinessSnapshot {
        let aiReadiness: OnboardingReadinessSnapshot.AIReadiness
        if !aiEnabled {
            aiReadiness = .disabled
        } else {
            switch aiAvailability {
            case .available:
                aiReadiness = .ready
            case .unavailable(let reason):
                aiReadiness = .localOnly(reason)
            }
        }

        let normalizedSecretCount = max(0, secretCount)
        let hasSecrets = normalizedSecretCount > 0
        let isProtectionSatisfied = !biometricAvailability.canGate || requireBiometry
        let isVaultConfigured = checklistStore.isSecretVaultConfigured
            || OnboardingChecklistStore.shouldMarkSecretVaultConfigured(
                hasSecrets: hasSecrets,
                availability: biometricAvailability,
                requireBiometry: requireBiometry
            )
        let shouldShowSetupBanner = !isVaultConfigured

        let initialFocusTarget: OnboardingReadinessSnapshot.VaultFocusTarget
        if shouldShowSetupBanner && !hasSecrets {
            initialFocusTarget = isProtectionSatisfied ? .addSecret : .enableProtection
        } else {
            initialFocusTarget = .secretsTable
        }

        let vaultReadiness = OnboardingReadinessSnapshot.VaultReadiness(
            availability: biometricAvailability,
            requireBiometry: requireBiometry,
            secretCount: normalizedSecretCount,
            isProtectionSatisfied: isProtectionSatisfied,
            hasSecrets: hasSecrets,
            isConfigured: isVaultConfigured,
            shouldShowSetupBanner: shouldShowSetupBanner,
            initialFocusTarget: initialFocusTarget
        )

        let checklistReadiness = OnboardingReadinessSnapshot.ChecklistReadiness(
            completedCount: checklistStore.completedCount,
            totalCount: OnboardingChecklistStore.totalMilestoneCount,
            isDismissed: checklistStore.isDismissed,
            isLiveExpansionCompleted: checklistStore.isLiveExpansionCompleted,
            isLiveExpansionCompletedInSetup: checklistStore.isLiveExpansionCompletedInSetup,
            isCustomSnippetCreated: checklistStore.isCustomSnippetCreated,
            isSearchPaletteOpened: checklistStore.isSearchPaletteOpened,
            isAITransformCompleted: checklistStore.isAITransformCompleted,
            isSecretVaultConfigured: checklistStore.isSecretVaultConfigured,
            presentation: OnboardingReadinessSnapshot.ChecklistPresentation(checklistStore.presentationState)
        )

        return OnboardingReadinessSnapshot(
            ai: aiReadiness,
            vault: vaultReadiness,
            checklist: checklistReadiness
        )
    }
}
