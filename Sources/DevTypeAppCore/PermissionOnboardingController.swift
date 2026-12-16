import AppKit
import ExpanderEngine
import SwiftUI

/// First-run guided wizard: Welcome → Input Monitoring → Accessibility+Post → Done.
/// Rendered via SwiftUI `PermissionOnboardingView` inside `NSHostingController`.
final class PermissionOnboardingController: NSViewController, NSTextFieldDelegate, NSWindowDelegate {
    enum Step: Int, CaseIterable {
        case welcome
        case inputMonitoring
        case accessibilityAndPost
        case done
    }

    /// Deterministic step router that skips already-granted permission steps.
    ///
    /// Passing `after: nil` resolves the initial step on presentation: a launch with both
    /// Accessibility and Input Monitoring already granted opens directly on `.done`, while
    /// any missing required/recommended grant starts on `.welcome`.
    static func nextActionableStep(
        after currentStep: Step?,
        snapshot: PermissionSnapshot
    ) -> Step {
        switch currentStep {
        case nil:
            if snapshot.canListenTap && snapshot.canUseAX {
                return .done
            }
            return .welcome
        case .welcome:
            if !snapshot.canListenTap {
                return .inputMonitoring
            }
            if !snapshot.canUseAX {
                return .accessibilityAndPost
            }
            return .done
        case .inputMonitoring:
            if !snapshot.canUseAX {
                return .accessibilityAndPost
            }
            return .done
        case .accessibilityAndPost, .done:
            return .done
        }
    }

    /// Longest the wizard waits for `codesign` before it stops gating Finish on the hash.
    static let cdHashWatchdogInterval: TimeInterval = 15.0

    /// Cadence for re-rendering while the window is open. Grants can land without the app ever
    /// deactivating (a TCC prompt answered in place, `tccutil`, another window flipping a
    /// toggle), and `applicationDidBecomeActive` never fires for those.
    static let liveRefreshInterval: TimeInterval = PermissionLiveRefreshController.defaultInterval

    /// Settle before re-reading TCC after a Request — the daemon updates asynchronously.
    static let requestSettleInterval: TimeInterval = 1.0

    typealias SandboxChipExpansionHandler = (
        _ snippet: SnippetModel,
        _ resolved: MacroExpansionResult,
        _ plan: InjectionPlan,
        _ targetField: NSTextField,
        _ completion: @escaping (PermissionCoordinator.InjectOutcome) -> Void
    ) -> Void

    private let onDeferred: (() -> Void)?
    private let onFinished: (Bool) -> Void
    private let store: SnippetStore
    private let checklistStore: OnboardingChecklistStore
    private let permissionSnapshotProvider: () -> PermissionSnapshot
    private let isTapRunningProvider: () -> Bool
    private let runTestExpansionHandler: ((NSWindow?) -> Void)?
    private let sandboxChipExpansionHandler: SandboxChipExpansionHandler?
    private let openSettingsHandler: ((PermissionKind) -> Void)?
    private let settingsDeepLinker: SettingsDeepLinker
    private let relaunchHandler: (() -> Bool)?
    private let relaunchURLHandler: ((URL) -> Bool)?
    private let requestPermissionHandler: ((PermissionKind) -> Void)?
    private let bundleURLProvider: () -> URL
    private let bundleInstallStateProvider: (() -> BundleInstallState)?
    private let siblingPathsProvider: () -> [String]
    private let bundleRelocator: AppBundleRelocator
    private let relocateExecutor: (
        AppBundleRelocator.Plan,
        Bool,
        @escaping (Result<URL, AppBundleRelocator.RelocationError>) -> Void
    ) -> Void
    private let revealInFinderHandler: (URL) -> Void
    private let replaceConfirmationPresenter: ((NSWindow?, NSAlert, @escaping (NSApplication.ModalResponse) -> Void) -> Void)?
    private let requestSettleInterval: TimeInterval
    private let isTerminatingProvider: () -> Bool
    private let closeSheetPresenter: ((NSWindow, NSAlert, @escaping (NSApplication.ModalResponse) -> Void) -> Void)?
    private let defaults: UserDefaults
    private var allowProgrammaticWindowClose = false
    private var isPresentingCloseSheet = false
    private var isRelocatingBundle = false
    private var showRevealInFinderOnWelcome = false
    private var step: Step = .welcome
    private var lastObservedSnapshot: PermissionSnapshot
    /// Set when the user navigates backwards with `backAction()` so live refresh / app activation
    /// does not push them forward while they are inspecting an earlier step.
    private var autoAdvancePausedStep: Step?
    private var skippedInputMonitoringAutomatically = false

    let viewModel = PermissionOnboardingViewModel()
    private(set) var hostingController: NSHostingController<DevTypeEnvironmentRoot<PermissionOnboardingView>>?

    private let loc = LocalizationManager.shared
    private var permissionCopy: PermissionCopy.Localized {
        PermissionCopy.localized(using: loc)
    }

    private var isTroubleshootingExpanded = false

    // Off-hierarchy testing proxies kept in sync with `viewModel` for AppKit-level unit tests.
    private let primaryButtonProxy = CapsuleButton(title: "", style: .primary)
    private let secondaryButtonProxy = CapsuleButton(title: "", style: .secondary)
    private let utilityButtonProxy = CapsuleButton(title: "", style: .secondary)
    private let backButtonProxy = CapsuleButton(title: "", style: .secondary)
    private let cancelButtonProxy = DevTypeTheme.makeButton(title: "", target: nil, action: nil)
    private let limitedModeBannerProxy = NSView()
    private let limitedModeActionButtonProxy = CapsuleButton(title: "", style: .secondary)
    private let anomalyBannerProxy = NSView()
    private let sandboxFieldProxy = NSTextField()
    private let sandboxHintLabelProxy = NSTextField(wrappingLabelWithString: "")
    private let permissionActionBarProxy = PermissionActionBar()
    private let sandboxTestExpansionButtonProxy = CapsuleButton(title: "", style: .secondary)
    private let sandboxActionsStackProxy = NSStackView()
    private let sandboxVerifiedBadgeProxy = NSView()
    private let sandboxInactiveBadgeProxy = NSView()
    private var sandboxChipProxies: [StarterTriggerChipButton] = []
    private var sandboxStarterSnippets: [SnippetModel] = []
    private var selectedSandboxTrigger: String?
    private var hasPreparedDoneSandbox = false
    private var didVerifySandboxExpansion = false
    private var isSandboxLiveListeningActive = false
    private var lastSandboxLiveListeningActive: Bool?
    private var checklistObserver: NSObjectProtocol?

    private var cdHash: String?
    private var cdHashLoadFinished = false
    private var cdHashWatchdog: DispatchWorkItem?

    private var pendingRequestSettle: DispatchWorkItem?
    private var requestInFlight = false
    private var didAttemptInputMonitoringRequest = false
    private var didAttemptAccessibilityRequest = false

    /// Live re-render while visible, plus the state fingerprint that decides whether a tick is
    /// worth acting on. Re-rendering unconditionally would wipe the transient "still missing…"
    /// hints a moment after they appear.
    private var liveRefresh: PermissionLiveRefreshController?
    private var lastLiveRefreshDidAutoAdvance = false

    private var transientHint: (text: String, color: NSColor)?
    private var lastStatusSummaryForVoiceOver = ""
    private var lastAnnouncedStatus: String?
    private let presentationCoordinator: PermissionRequestPresentationCoordinator

    init(
        store: SnippetStore = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        defaults: UserDefaults = .standard,
        permissionSnapshotProvider: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
        isTapRunningProvider: @escaping () -> Bool = { EventTapEngine.shared.isTapRunning },
        runTestExpansionHandler: ((NSWindow?) -> Void)? = nil,
        sandboxChipExpansionHandler: SandboxChipExpansionHandler? = nil,
        openSettingsHandler: ((PermissionKind) -> Void)? = nil,
        settingsDeepLinker: SettingsDeepLinker = .shared,
        relaunchHandler: (() -> Bool)? = nil,
        relaunchURLHandler: ((URL) -> Bool)? = nil,
        requestPermissionHandler: ((PermissionKind) -> Void)? = nil,
        bundleURLProvider: @escaping () -> URL = { Bundle.main.bundleURL },
        bundleInstallStateProvider: (() -> BundleInstallState)? = nil,
        siblingPathsProvider: @escaping () -> [String] = { ProcessIdentity.shared.siblingPaths() },
        bundleRelocator: AppBundleRelocator = AppBundleRelocator(),
        relocateExecutor: ((
            AppBundleRelocator.Plan,
            Bool,
            @escaping (Result<URL, AppBundleRelocator.RelocationError>) -> Void
        ) -> Void)? = nil,
        revealInFinderHandler: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
        replaceConfirmationPresenter: ((NSWindow?, NSAlert, @escaping (NSApplication.ModalResponse) -> Void) -> Void)? = nil,
        dragCompanion: PermissionDragCompanionController? = nil,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        requestSettleInterval: TimeInterval = PermissionOnboardingController.requestSettleInterval,
        isTerminatingProvider: @escaping () -> Bool = { (NSApp.delegate as? AppDelegate)?.isTerminating ?? false },
        closeSheetPresenter: ((NSWindow, NSAlert, @escaping (NSApplication.ModalResponse) -> Void) -> Void)? = nil,
        onDeferred: (() -> Void)? = nil,
        onFinished: @escaping (Bool) -> Void
    ) {
        self.store = store
        self.checklistStore = checklistStore
        self.permissionSnapshotProvider = permissionSnapshotProvider
        self.isTapRunningProvider = isTapRunningProvider
        self.runTestExpansionHandler = runTestExpansionHandler
        self.sandboxChipExpansionHandler = sandboxChipExpansionHandler
        self.openSettingsHandler = openSettingsHandler
        self.settingsDeepLinker = settingsDeepLinker
        self.relaunchHandler = relaunchHandler
        self.relaunchURLHandler = relaunchURLHandler
        self.requestPermissionHandler = requestPermissionHandler
        self.bundleURLProvider = bundleURLProvider
        self.bundleInstallStateProvider = bundleInstallStateProvider
        self.siblingPathsProvider = siblingPathsProvider
        self.bundleRelocator = bundleRelocator
        self.relocateExecutor = relocateExecutor ?? { plan, replaceExisting, completion in
            bundleRelocator.relocateAsync(
                plan: plan,
                replaceExisting: replaceExisting,
                completion: completion
            )
        }
        self.revealInFinderHandler = revealInFinderHandler
        self.replaceConfirmationPresenter = replaceConfirmationPresenter
        self.requestSettleInterval = requestSettleInterval
        self.isTerminatingProvider = isTerminatingProvider
        self.closeSheetPresenter = closeSheetPresenter
        // The default helper reads the same snapshot seam as the wizard, not live TCC.
        let resolvedCompanion = dragCompanion ?? PermissionDragCompanionController(probe: permissionSnapshotProvider)
        self.presentationCoordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: resolvedCompanion,
            workspaceNotificationCenter: workspaceNotificationCenter
        )
        let initialSnapshot = permissionSnapshotProvider()
        self.lastObservedSnapshot = initialSnapshot
        self.step = Self.nextActionableStep(after: nil, snapshot: initialSnapshot)
        self.defaults = defaults
        self.onDeferred = onDeferred
        self.onFinished = onFinished
        super.init(nibName: nil, bundle: nil)
        wireViewModelCallbacks()
        configureTestingProxies()
        presentationCoordinator.anchorScreenProvider = { [weak self] in
            self?.view.window?.screen
        }
        presentationCoordinator.onPermissionGranted = { [weak self] kind, snapshot in
            self?.handleDragCompanionPermissionGranted(kind: kind, snapshot: snapshot)
        }
        liveRefresh = PermissionLiveRefreshController(
            interval: Self.liveRefreshInterval,
            isVisible: { [weak self] in
                self?.view.window?.isVisible == true
            },
            signatureProvider: { [weak self] in
                self?.currentRenderSignature() ?? ""
            },
            onSignatureChanged: { [weak self] in
                self?.applyLiveRefreshChange()
            }
        )
    }

    deinit {
        liveRefresh?.stop()
        if let checklistObserver {
            NotificationCenter.default.removeObserver(checklistObserver)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func wireViewModelCallbacks() {
        viewModel.onPrimary = { [weak self] in
            self?.primaryAction()
        }
        viewModel.onSecondary = { [weak self] in
            self?.secondaryAction()
        }
        viewModel.onUtility = { [weak self] in
            self?.utilityAction()
        }
        viewModel.onBack = { [weak self] in
            self?.backAction()
        }
        viewModel.onCancel = { [weak self] in
            self?.dismissOnboarding()
        }
        viewModel.onToggleTroubleshooting = { [weak self] in
            self?.toggleTroubleshootingDetails()
        }
        viewModel.onOpenHomeLimitedMode = { [weak self] in
            self?.limitedModeBannerAction()
        }
        viewModel.onSelectSandboxChip = { [weak self] trigger in
            self?.selectSandboxChip(trigger: trigger)
        }
        viewModel.onSandboxTextChanged = { [weak self] newValue in
            guard let self else { return }
            if self.sandboxFieldProxy.stringValue != newValue {
                self.sandboxFieldProxy.stringValue = newValue
            }
            self.checkSandboxFieldForExpansion()
        }
        viewModel.onSandboxSubmit = { [weak self] in
            guard let self else { return }
            if self.didVerifySandboxExpansion, self.viewModel.isPrimaryEnabled {
                self.primaryAction()
            }
        }
        viewModel.onSandboxRequestPermission = { [weak self] in
            guard let self, let kind = self.viewModel.sandboxRecoveryTargetKind else { return }
            self.requestPermission(for: kind)
        }
        viewModel.onSandboxTestExpansion = { [weak self] in
            self?.sandboxTestExpansionTapped()
        }
        viewModel.onSandboxOpenSettings = { [weak self] in
            guard let self, let kind = self.viewModel.sandboxRecoveryTargetKind else { return }
            self.openSettings(for: kind)
        }
    }

    private func configureTestingProxies() {
        primaryButtonProxy.target = self
        primaryButtonProxy.action = #selector(primaryAction)
        primaryButtonProxy.keyEquivalent = "\r"

        secondaryButtonProxy.target = self
        secondaryButtonProxy.action = #selector(secondaryAction)
        secondaryButtonProxy.keyEquivalent = ""

        utilityButtonProxy.target = self
        utilityButtonProxy.action = #selector(utilityAction)
        utilityButtonProxy.keyEquivalent = ""

        backButtonProxy.target = self
        backButtonProxy.action = #selector(backAction)
        backButtonProxy.keyEquivalent = ""

        cancelButtonProxy.target = self
        cancelButtonProxy.action = #selector(dismissOnboarding)
        cancelButtonProxy.keyEquivalent = "\u{1b}"

        limitedModeActionButtonProxy.target = self
        limitedModeActionButtonProxy.action = #selector(openHomeLimitedModeAction)
        limitedModeActionButtonProxy.keyEquivalent = ""

        sandboxFieldProxy.delegate = self

        permissionActionBarProxy.onRequest = { [weak self] kind in
            self?.requestPermission(for: kind)
        }
        permissionActionBarProxy.onOpenSettings = { [weak self] kind in
            self?.openSettings(for: kind)
        }

        sandboxTestExpansionButtonProxy.target = self
        sandboxTestExpansionButtonProxy.action = #selector(sandboxTestExpansionTapped)
        sandboxTestExpansionButtonProxy.keyEquivalent = ""
    }

    private func syncTestingProxies() {
        primaryButtonProxy.title = viewModel.primaryTitle
        primaryButtonProxy.isEnabled = viewModel.isPrimaryEnabled
        primaryButtonProxy.keyEquivalent = "\r"

        secondaryButtonProxy.title = viewModel.secondaryTitle
        secondaryButtonProxy.isEnabled = viewModel.isSecondaryEnabled
        secondaryButtonProxy.isHidden = !viewModel.isSecondaryVisible
        secondaryButtonProxy.keyEquivalent = ""

        utilityButtonProxy.title = viewModel.utilityTitle
        utilityButtonProxy.isEnabled = viewModel.isUtilityEnabled
        utilityButtonProxy.isHidden = !viewModel.isUtilityVisible
        utilityButtonProxy.keyEquivalent = ""

        backButtonProxy.title = viewModel.backTitle
        backButtonProxy.isHidden = !viewModel.isBackVisible
        backButtonProxy.keyEquivalent = ""

        cancelButtonProxy.title = viewModel.cancelTitle
        cancelButtonProxy.keyEquivalent = "\u{1b}"

        limitedModeBannerProxy.isHidden = !viewModel.isLimitedModeBannerVisible
        limitedModeActionButtonProxy.title = viewModel.limitedModeActionTitle
        limitedModeActionButtonProxy.isEnabled = viewModel.isLimitedModeActionEnabled
        limitedModeActionButtonProxy.isHidden = !viewModel.isLimitedModeActionVisible
        limitedModeActionButtonProxy.keyEquivalent = ""

        anomalyBannerProxy.isHidden = !viewModel.isAnomalyBannerVisible

        sandboxHintLabelProxy.stringValue = viewModel.sandboxHint
        sandboxFieldProxy.placeholderString = viewModel.sandboxPlaceholder
        sandboxTestExpansionButtonProxy.title = viewModel.sandboxTestExpansionTitle
        sandboxTestExpansionButtonProxy.isHidden = !viewModel.isSandboxTestExpansionVisible
        sandboxActionsStackProxy.isHidden = !viewModel.isSandboxActionsVisible
        sandboxVerifiedBadgeProxy.isHidden = !viewModel.isSandboxVerified
        sandboxInactiveBadgeProxy.isHidden = !viewModel.isSandboxInactiveBadgeVisible
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let host = NSHostingController(
            rootView: DevTypeEnvironmentRoot {
                PermissionOnboardingView(viewModel: self.viewModel)
            }
        )
        host.sizingOptions = []
        addChild(host)
        hostingController = host

        let hostedView = host.view
        hostedView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(hostedView)
        NSLayoutConstraint.activate([
            hostedView.topAnchor.constraint(equalTo: root.topAnchor),
            hostedView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            hostedView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            hostedView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        ProcessIdentity.shared.refreshCDHashAsync { [weak self] hash in
            guard let self else { return }
            self.cdHashWatchdog?.cancel()
            self.cdHashWatchdog = nil
            self.cdHash = hash
            self.cdHashLoadFinished = true
            self.render()
        }
        startCDHashWatchdog()
        ProcessIdentity.shared.refreshDevelopmentBundlePresenceAsync { [weak self] _ in
            self?.render()
        }
        installSandboxObservers()
        render()
    }

    /// Restarts a retained Setup window (`isReleasedWhenClosed = false`) when it is re-opened from
    /// the menu bar or the Home banner: the wizard begins again at the first actionable step for
    /// the current permissions instead of the step it was on when it was last closed, with no
    /// leftover hint, attempt state, or Back-navigation pause.
    func prepareForPresentation() {
        autoAdvancePausedStep = nil
        transientHint = nil
        didAttemptInputMonitoringRequest = false
        didAttemptAccessibilityRequest = false
        showRevealInFinderOnWelcome = false
        let snapshot = permissionSnapshotProvider()
        lastObservedSnapshot = snapshot
        step = Self.nextActionableStep(after: nil, snapshot: snapshot)
        if isViewLoaded {
            render()
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        viewModel.requestFocus(
            step == .done && isSandboxLiveListeningActive ? .sandboxField : .primaryButton
        )
        PermissionCoordinator.shared.refresh(presentTapFailureAlert: false)
        render()
        startLiveRefresh()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        presentationCoordinator.dismissImmediately()
        settingsDeepLinker.cancelPendingOpen()
        stopLiveRefresh()
        pendingRequestSettle?.cancel()
        pendingRequestSettle = nil
        requestInFlight = false
        cdHashWatchdog?.cancel()
        cdHashWatchdog = nil
    }

    private func startCDHashWatchdog() {
        cdHashWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.cdHashLoadFinished else { return }
            DevTypeLog.identity.error(
                "[Identity] CDHash load exceeded \(Self.cdHashWatchdogInterval, privacy: .public)s — unblocking Finish without a hash"
            )
            self.cdHashLoadFinished = true
            self.render()
        }
        cdHashWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cdHashWatchdogInterval, execute: work)
    }

    private func startLiveRefresh() {
        liveRefresh?.start()
    }

    private func applyLiveRefreshChange() {
        let snapshot = permissionSnapshotProvider()
        DevTypeLog.permission.debug("[Permission] onboarding live refresh — state changed")
        transientHint = nil
        lastLiveRefreshDidAutoAdvance = autoAdvanceIfGranted(using: snapshot)
        render()
    }

    private func stopLiveRefresh() {
        liveRefresh?.stop()
    }

    private func handleDragCompanionPermissionGranted(
        kind: PermissionKind,
        snapshot: PermissionSnapshot
    ) {
        DevTypeLog.permission.info(
            "[Permission] onboarding refreshing after drag companion detected grant kind=\(DevTypeLog.kindName(kind), privacy: .public)"
        )
        transientHint = nil
        autoAdvanceIfGranted(using: snapshot)
        if isViewLoaded {
            render()
        }
    }

    /// Advances to the next unsatisfied step when the active step's permission transitions from
    /// denied to granted, unless auto-advance is paused because the user arrived via Back.
    @discardableResult
    private func autoAdvanceIfGranted(using snapshot: PermissionSnapshot) -> Bool {
        defer { lastObservedSnapshot = snapshot }
        guard autoAdvancePausedStep != step else { return false }
        let didTransitionToGranted: Bool
        switch step {
        case .inputMonitoring:
            didTransitionToGranted = !lastObservedSnapshot.canListenTap && snapshot.canListenTap
        case .accessibilityAndPost:
            didTransitionToGranted = !lastObservedSnapshot.canUseAX && snapshot.canUseAX
        case .welcome, .done:
            didTransitionToGranted = false
        }
        guard didTransitionToGranted else { return false }
        let next = Self.nextActionableStep(after: step, snapshot: snapshot)
        guard next != step else { return false }
        DevTypeLog.permission.info(
            "[Permission] onboarding auto-advance \(String(describing: self.step), privacy: .public) → \(String(describing: next), privacy: .public)"
        )
        pendingRequestSettle?.cancel()
        pendingRequestSettle = nil
        requestInFlight = false
        presentationCoordinator.handlePermissionSnapshot(snapshot)
        transientHint = nil
        if step == .inputMonitoring && next == .accessibilityAndPost {
            skippedInputMonitoringAutomatically = false
        }
        step = next
        viewModel.requestFocus(.primaryButton)
        return true
    }

    private func currentBundleInstallState() -> BundleInstallState {
        bundleInstallStateProvider?()
            ?? ProcessIdentity.classifyBundleInstallState(bundlePath: bundleURLProvider().path)
    }

    /// Fingerprint of everything `render()` branches on.
    private func currentRenderSignature(snapshot: PermissionSnapshot? = nil) -> String {
        let resolved = snapshot ?? permissionSnapshotProvider()
        return [
            String(step.rawValue),
            String(resolved.canListenTap),
            String(resolved.canUseAX),
            String(resolved.canPostEvents),
            String(isTapRunningProvider()),
            String(cdHashLoadFinished),
            String(ProcessIdentity.shared.cachedDevelopmentBundlePresent),
            String(requestInFlight),
            String(didAttemptInputMonitoringRequest),
            String(didAttemptAccessibilityRequest),
            String(isRelocatingBundle),
            String(showRevealInFinderOnWelcome)
        ].joined(separator: "|")
    }

    /// Called from AppDelegate when returning from System Settings.
    func refreshFromAppActivation() {
        DevTypeLog.permission.info("[Permission] onboarding refresh from app activation")
        PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
        autoAdvanceIfGranted(using: permissionSnapshotProvider())
        render()
    }

    /// Re-render in the selected app language without restarting setup or dropping request state.
    func refreshLocalization() {
        guard isViewLoaded else { return }
        if let window = view.window {
            DevTypeTheme.styleWindow(window, title: loc.s("window.setup"))
        }
        viewModel.localizationVersion &+= 1
        presentationCoordinator.refreshLocalization()
        transientHint = nil
        render()
        viewModel.requestFocus(
            step == .done && isSandboxLiveListeningActive ? .sandboxField : .primaryButton
        )
    }

    private func updateStepIndicator() {
        viewModel.step = step
        viewModel.stepBadgeText = loc.s("onboarding.step", step.rawValue + 1, Step.allCases.count)
        viewModel.completedStepIndex = step.rawValue
    }

    private func updateTroubleshootingDisclosure() {
        viewModel.troubleshootingTitle = loc.s("onboarding.troubleshooting.title")
        viewModel.isTroubleshootingExpanded = isTroubleshootingExpanded
    }

    @objc private func toggleTroubleshootingDetails() {
        isTroubleshootingExpanded.toggle()
        updateTroubleshootingDisclosure()
    }

    private func render() {
        assertMainThread()
        let snapshot = permissionSnapshotProvider()
        presentationCoordinator.handlePermissionSnapshot(snapshot)
        liveRefresh?.recordSignature(currentRenderSignature(snapshot: snapshot))
        updateStepIndicator()
        updateTroubleshootingDisclosure()

        let identity = ProcessIdentity.shared
        let appPath = bundleURLProvider().path
        let bundleInstallState = currentBundleInstallState()
        let siblings = siblingPathsProvider()
        let appsExists = FileManager.default.fileExists(atPath: ProcessIdentity.preferredInstalledAppPath)
        let buildPresent = identity.cachedDevelopmentBundlePresent
        let runningIDs = NSWorkspace.shared.runningApplications.map(\.bundleIdentifier)
        let hashText = cdHashLoadFinished
            ? (cdHash ?? loc.s("onboarding.identity.unavailable"))
            : loc.s("onboarding.identity.loading")

        let unpackagedWarning: String? = bundleInstallState == .unpackaged
            ? permissionCopy.unpackagedBinaryWarning(bundlePath: appPath)
            : nil
        let relocatedWarning: String? = bundleInstallState == .relocatedAppBundle
            ? permissionCopy.relocatedAppBundleWarning(bundlePath: appPath)
            : nil
        let dualInstallWarning = permissionCopy.dualInstallWarning(
            runningPath: appPath,
            applicationsExists: appsExists,
            buildBundleExists: buildPresent
        )
        let duplicateWarning = permissionCopy.duplicateProcessWarning(siblingPaths: siblings)
        let staleLegacyWarning = permissionCopy.staleLegacyBundleWarning(runningBundleIDs: runningIDs)

        var identityLines = [
            loc.s("onboarding.identity.bundleID", identity.bundleIdentifier),
            loc.s("onboarding.identity.path", appPath),
            loc.s("onboarding.identity.cdHash", hashText),
            permissionCopy.livePreflightSummary(snapshot: snapshot)
        ]
        if let unpackagedWarning {
            identityLines.append(unpackagedWarning)
        }
        if let relocatedWarning {
            identityLines.append(relocatedWarning)
        }
        if let dualInstallWarning {
            identityLines.append(dualInstallWarning)
        }
        if let duplicateWarning {
            identityLines.append(duplicateWarning)
        }
        if let staleLegacyWarning {
            identityLines.append(staleLegacyWarning)
        }
        if !snapshot.isFullyCapable {
            identityLines.append(
                permissionCopy.settingsToggleMismatchGuidance(
                    executablePath: identity.executablePath,
                    cdHash: cdHash
                )
            )
            identityLines.append(permissionCopy.staleLegacyBundleIdGuidance)
        }
        viewModel.identityText = identityLines.joined(separator: "\n")

        let hasInstallAnomaly = unpackagedWarning != nil
            || relocatedWarning != nil
            || bundleInstallState == .relocatedAppBundle
            || dualInstallWarning != nil
            || duplicateWarning != nil
            || staleLegacyWarning != nil
        viewModel.isAnomalyBannerVisible = hasInstallAnomaly
        viewModel.anomalyText = hasInstallAnomaly ? loc.s("onboarding.anomaly.notice") : ""

        let isDone = (step == .done)
        viewModel.isSandboxVisible = isDone
        if !isDone {
            hasPreparedDoneSandbox = false
            lastSandboxLiveListeningActive = nil
        }
        viewModel.isSecondaryVisible = true
        viewModel.isSecondaryEnabled = true
        viewModel.isUtilityVisible = false
        viewModel.isUtilityEnabled = true
        viewModel.cancelTitle = loc.s("onboarding.skip")
        viewModel.backTitle = loc.s("onboarding.back")
        viewModel.isPrimaryEnabled = true
        // Welcome is the first step; `.done` refines visibility below once live listening is known.
        viewModel.isBackVisible = (step != .welcome)
        viewModel.isLimitedModeBannerVisible = false
        viewModel.limitedModeText = ""
        viewModel.isLimitedModeActionVisible = false
        viewModel.isLimitedModeActionEnabled = true
        viewModel.limitedModeActionTitle = loc.s("onboarding.openHomeLimitedMode")
        limitedModeActionButtonProxy.action = #selector(openHomeLimitedModeAction)

        switch step {
        case .welcome:
            DevTypeLog.permission.debug("[Permission] onboarding step=welcome")
            viewModel.titleText = loc.s("onboarding.welcome.title")
            viewModel.bodyText = loc.s("onboarding.welcome.body")
            switch bundleInstallState {
            case .installedAtPreferredPath:
                if siblings.isEmpty {
                    viewModel.statusText = loc.s("onboarding.welcome.ok")
                    viewModel.statusColor = DevTypeTheme.greenStatus
                } else {
                    viewModel.statusText = loc.s("onboarding.welcome.siblings")
                    viewModel.statusColor = DevTypeTheme.statusOrange
                }
                viewModel.isSecondaryVisible = false
            case .relocatedAppBundle:
                viewModel.statusText = loc.s("onboarding.welcome.relocated")
                viewModel.statusColor = DevTypeTheme.statusOrange
                viewModel.secondaryTitle = isRelocatingBundle
                    ? loc.s("onboarding.welcome.movingToApplications")
                    : loc.s("onboarding.welcome.moveToApplications")
                viewModel.isSecondaryVisible = isMoveToApplicationsOffered(bundleInstallState)
                viewModel.isSecondaryEnabled = !isRelocatingBundle
                if showRevealInFinderOnWelcome {
                    viewModel.utilityTitle = loc.s("permission.dragCompanion.revealInFinder")
                    viewModel.isUtilityVisible = true
                    viewModel.isUtilityEnabled = !isRelocatingBundle
                }
            case .unpackaged:
                viewModel.statusText = loc.s("onboarding.welcome.unpackaged")
                viewModel.statusColor = DevTypeTheme.redBright
                viewModel.isSecondaryVisible = false
            }
            lastStatusSummaryForVoiceOver = viewModel.statusText
            viewModel.primaryTitle = loc.s("onboarding.continue")
            viewModel.isPrimaryEnabled = !isRelocatingBundle

        case .inputMonitoring:
            DevTypeLog.permission.debug("[Permission] onboarding step=inputMonitoring")
            viewModel.titleText = loc.s("onboarding.im.title")
            viewModel.bodyText = loc.s("onboarding.im.body")
            if snapshot.canListenTap {
                viewModel.statusText = loc.s("onboarding.im.granted")
            } else {
                viewModel.statusText = loc.s("onboarding.im.missing")
            }
            viewModel.statusColor = snapshot.canListenTap ? DevTypeTheme.greenStatus : DevTypeTheme.redBright
            lastStatusSummaryForVoiceOver = viewModel.statusText
            viewModel.primaryTitle = snapshot.canListenTap
                ? loc.s("onboarding.continue")
                : loc.s("onboarding.request")
            viewModel.isPrimaryEnabled = !requestInFlight
            viewModel.secondaryTitle = loc.s("onboarding.openSettings")
            viewModel.isSecondaryVisible = true
            if isInputMonitoringBypassOfferAvailable(snapshot: snapshot) {
                viewModel.limitedModeText = loc.s("onboarding.im.blocked")
                viewModel.limitedModeActionTitle = loc.s("onboarding.continueWithoutListen")
                limitedModeActionButtonProxy.action = #selector(continueWithoutInputMonitoringAction)
                viewModel.isLimitedModeBannerVisible = true
                viewModel.isLimitedModeActionVisible = true
                viewModel.isLimitedModeActionEnabled = true
            }
            if !snapshot.canListenTap {
                viewModel.utilityTitle = loc.s("onboarding.relaunch")
                viewModel.isUtilityVisible = true
            }

        case .accessibilityAndPost:
            DevTypeLog.permission.debug("[Permission] onboarding step=accessibilityAndPost")
            viewModel.titleText = loc.s("onboarding.ax.title")
            viewModel.bodyText = loc.s("onboarding.ax.body")
            var bits: [String] = []
            bits.append(snapshot.canUseAX ? loc.s("onboarding.ax.ok") : loc.s("onboarding.ax.missing"))
            bits.append(snapshot.canPostEvents ? loc.s("onboarding.post.ok") : loc.s("onboarding.post.optional"))
            var statusLines: [String] = []
            if skippedInputMonitoringAutomatically && snapshot.canListenTap {
                statusLines.append(loc.s("onboarding.im.skipped"))
            }
            statusLines.append(bits.joined(separator: " · "))
            if !snapshot.canUseAX && autoAdvancePausedStep != .accessibilityAndPost {
                statusLines.append(loc.s("onboarding.ax.autoAdvance"))
            }
            viewModel.statusText = statusLines.joined(separator: "\n")
            viewModel.statusColor = snapshot.canUseAX
                ? DevTypeTheme.greenStatus : DevTypeTheme.redBright
            lastStatusSummaryForVoiceOver = viewModel.statusText
            if !snapshot.canUseAX {
                viewModel.primaryTitle = loc.s("onboarding.requestAccessibility")
            } else if !snapshot.canPostEvents {
                viewModel.primaryTitle = loc.s("onboarding.continueAXOnly")
            } else {
                viewModel.primaryTitle = loc.s("onboarding.continue")
            }
            viewModel.isPrimaryEnabled = !requestInFlight
            viewModel.secondaryTitle = snapshot.canUseAX && !snapshot.canPostEvents
                ? loc.s("onboarding.requestPostEvents")
                : loc.s("onboarding.openAccessibility")
            viewModel.isSecondaryEnabled = !requestInFlight
            viewModel.isSecondaryVisible = true
            if isLimitedModeOfferAvailable(snapshot: snapshot) {
                viewModel.limitedModeText = loc.s("onboarding.ax.limitedModeNote")
                viewModel.isLimitedModeBannerVisible = true
                viewModel.isLimitedModeActionVisible = true
                viewModel.isLimitedModeActionEnabled = true
            }
            if !snapshot.canUseAX || !snapshot.canPostEvents {
                viewModel.utilityTitle = loc.s("onboarding.relaunch")
                viewModel.isUtilityVisible = true
            }

        case .done:
            DevTypeLog.permission.debug("[Permission] onboarding step=done")
            viewModel.titleText = loc.s("onboarding.done.title")
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: false)
            let tap = isTapRunningProvider()
            let canFinish = ProcessIdentity.canFinishOnboarding(
                canListenTap: snapshot.canListenTap,
                tapRunning: tap,
                canUseAX: snapshot.canUseAX,
                cdHash: cdHash,
                cdHashLoadFinished: cdHashLoadFinished
            )
            let liveListeningActive = snapshot.canListenTap && tap
            let sandboxLiveActive = liveListeningActive && snapshot.canUseAX
            let listenTapIncomplete = !liveListeningActive
            // Keep Back visible on `.done` whenever required/recommended permissions or live
            // listening are incomplete so users always have a secondary escape hatch.
            viewModel.isBackVisible = !(snapshot.canUseAX && liveListeningActive)
            if !snapshot.canUseAX {
                viewModel.bodyText = loc.s("onboarding.done.body.blocked")
            } else {
                viewModel.bodyText = loc.s("onboarding.done.body.ready")
            }
            prepareDoneSandboxIfNeeded(liveListeningActive: sandboxLiveActive)
            refreshSandboxState(
                snapshot: snapshot,
                liveListeningActive: sandboxLiveActive
            )
            let summaryLine: String
            if snapshot.isFullyCapable && !listenTapIncomplete {
                summaryLine = loc.s("onboarding.done.summary.allReady")
            } else if snapshot.canUseAX && !listenTapIncomplete {
                summaryLine = loc.s("onboarding.done.summary.readyOptional")
            } else if snapshot.canUseAX {
                summaryLine = loc.s("onboarding.done.summary.textOnly")
            } else {
                summaryLine = loc.s("onboarding.done.summary.missingRequired")
            }
            var doneLines = [summaryLine]
            if !canFinish {
                if !snapshot.canUseAX {
                    doneLines.append(loc.s("onboarding.done.blockedAX"))
                }
            } else {
                if listenTapIncomplete {
                    doneLines.append(loc.s("onboarding.done.incomplete"))
                }
                if !snapshot.canPostEvents {
                    doneLines.append(loc.s("onboarding.done.axOnly"))
                }
            }
            viewModel.statusText = doneLines.joined(separator: "\n")
            viewModel.statusColor = canFinish
                ? (snapshot.isFullyCapable && !listenTapIncomplete
                    ? DevTypeTheme.greenStatus : DevTypeTheme.statusOrange)
                : DevTypeTheme.redBright
            lastStatusSummaryForVoiceOver = viewModel.statusText
            viewModel.primaryTitle = loc.s("onboarding.finish")
            viewModel.isPrimaryEnabled = canFinish
            viewModel.secondaryTitle = loc.s("onboarding.testExpansion")
            // Single Test Expansion owner on Step 4: hide Test Expansion whenever Accessibility is
            // missing, and hide the footer button whenever the sandbox card already shows it.
            viewModel.isSecondaryVisible = snapshot.canUseAX && !viewModel.isSandboxTestExpansionVisible
            // Limited Mode lives inside its banner (as on Step 3) so it never takes the footer
            // utility slot away from Relaunch / Request Post Events.
            if isLimitedModeOfferAvailable(snapshot: snapshot) {
                viewModel.limitedModeText = loc.s("onboarding.ax.limitedModeNote")
                viewModel.isLimitedModeBannerVisible = true
                viewModel.isLimitedModeActionVisible = true
                viewModel.isLimitedModeActionEnabled = true
            }
            if snapshot.canListenTap && tap && snapshot.canUseAX && !snapshot.canPostEvents {
                viewModel.utilityTitle = loc.s("onboarding.requestPostEvents")
                viewModel.isUtilityEnabled = !requestInFlight
                viewModel.isUtilityVisible = true
            } else if !snapshot.canUseAX || listenTapIncomplete {
                viewModel.utilityTitle = loc.s("onboarding.relaunch")
                viewModel.isUtilityVisible = true
            } else {
                viewModel.isUtilityVisible = false
            }
        }

        if let transientHint {
            viewModel.statusText = viewModel.statusText.isEmpty
                ? transientHint.text
                : viewModel.statusText + "\n" + transientHint.text
            viewModel.statusColor = transientHint.color
            lastStatusSummaryForVoiceOver = lastStatusSummaryForVoiceOver.isEmpty
                ? transientHint.text
                : lastStatusSummaryForVoiceOver + ". " + transientHint.text
        }
        syncTestingProxies()
        announceStatusIfNeeded()
    }

    private func announceStatusIfNeeded() {
        let summary = lastStatusSummaryForVoiceOver.isEmpty
            ? viewModel.statusText
            : lastStatusSummaryForVoiceOver
        let announcement = "\(viewModel.titleText). \(summary)"
        guard announcement != lastAnnouncedStatus else { return }
        guard let window = view.window, window.isVisible else { return }
        lastAnnouncedStatus = announcement
        DevTypeAccessibility.announce(announcement, in: window)
    }

    private func setTransientHint(_ text: String, color: NSColor) {
        transientHint = (text, color)
        render()
    }

    @objc private func backAction() {
        guard let previous = Step(rawValue: step.rawValue - 1) else { return }
        DevTypeLog.permission.info(
            "[Permission] onboarding back \(String(describing: self.step), privacy: .public) → \(String(describing: previous), privacy: .public)"
        )
        pendingRequestSettle?.cancel()
        pendingRequestSettle = nil
        requestInFlight = false
        presentationCoordinator.dismissImmediately()
        transientHint = nil
        autoAdvancePausedStep = previous
        lastObservedSnapshot = permissionSnapshotProvider()
        step = previous
        render()
        viewModel.requestFocus(.primaryButton)
    }

    func handleActivatedApplication(bundleIdentifier: String) {
        presentationCoordinator.handleActivatedApplication(bundleIdentifier: bundleIdentifier)
    }

    /// Runs a TCC request and schedules exactly one settle pass.
    ///
    /// Single-flight matters here: each settle ends in
    /// `refresh(presentTapFailureAlert: true)`, so N stacked settles meant N modal Tap Failed
    /// alerts queued in front of the wizard from nothing worse than an impatient double-click.
    private func performRequest(
        kind: PermissionKind,
        logLabel: String,
        request: () -> Void,
        stillMissing: @escaping () -> Bool,
        stillMissingHint: @escaping () -> String
    ) {
        guard !requestInFlight else {
            DevTypeLog.permission.debug(
                "[Permission] onboarding request already in flight — ignoring \(logLabel, privacy: .public)"
            )
            return
        }
        DevTypeLog.permission.info("[Permission] onboarding Request \(logLabel, privacy: .public)")
        requestInFlight = true
        pendingRequestSettle?.cancel()
        transientHint = nil
        presentationCoordinator.beginRequest(for: kind)
        request()
        render()

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRequestSettle = nil
            self.requestInFlight = false
            if stillMissing() {
                DevTypeLog.permission.notice(
                    "[Permission] onboarding \(logLabel, privacy: .public) still denied \(self.requestSettleInterval, privacy: .public)s after request"
                )
                self.setTransientHint(stillMissingHint(), color: DevTypeTheme.statusOrange)
            } else {
                let snapshot = self.permissionSnapshotProvider()
                self.presentationCoordinator.handlePermissionSnapshot(snapshot)
                self.autoAdvanceIfGranted(using: snapshot)
                self.render()
            }
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
        }
        pendingRequestSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + requestSettleInterval, execute: work)
    }

    private func requestInputMonitoring() {
        performRequest(
            kind: .inputMonitoring,
            logLabel: "Input Monitoring",
            request: {
                didAttemptInputMonitoringRequest = true
                if let requestPermissionHandler {
                    requestPermissionHandler(.inputMonitoring)
                } else {
                    let result = PermissionRequester.shared.requestInputMonitoring()
                    PermissionCoordinator.shared.noteListenRequestResult(
                        preflightGranted: result.preflightGranted
                    )
                }
            },
            // Offer Open after settle if still denied — do not auto-open.
            stillMissing: { [weak self] in !(self?.permissionSnapshotProvider().canListenTap ?? false) },
            stillMissingHint: { [loc] in loc.s("onboarding.im.stillMissing") }
        )
    }

    private func requestAccessibility() {
        performRequest(
            kind: .accessibility,
            logLabel: "Accessibility",
            request: {
                didAttemptAccessibilityRequest = true
                if let requestPermissionHandler {
                    requestPermissionHandler(.accessibility)
                } else {
                    let result = PermissionRequester.shared.requestAccessibility()
                    PermissionCoordinator.shared.noteAccessibilityRequestResult(
                        preflightGranted: result.preflightGranted
                    )
                }
            },
            stillMissing: { [weak self] in !(self?.permissionSnapshotProvider().canUseAX ?? false) },
            stillMissingHint: { [loc] in loc.s("onboarding.ax.stillMissing") }
        )
    }

    private func requestPostEvents() {
        performRequest(
            kind: .postEvent,
            logLabel: "Post Events",
            request: {
                if let requestPermissionHandler {
                    requestPermissionHandler(.postEvent)
                } else {
                    _ = PermissionRequester.shared.requestPostEvent()
                }
            },
            stillMissing: { [weak self] in !(self?.permissionSnapshotProvider().canPostEvents ?? false) },
            stillMissingHint: { [loc] in loc.s("onboarding.post.stillMissing") }
        )
    }

    private func requestPermission(for kind: PermissionKind) {
        switch kind {
        case .accessibility:
            requestAccessibility()
        case .inputMonitoring:
            requestInputMonitoring()
        case .postEvent:
            requestPostEvents()
        case .microphone, .speechRecognition:
            break
        }
    }

    @objc private func primaryAction() {
        let snapshot = permissionSnapshotProvider()
        autoAdvancePausedStep = nil
        switch step {
        case .welcome:
            let next = Self.nextActionableStep(after: .welcome, snapshot: snapshot)
            skippedInputMonitoringAutomatically = (next == .accessibilityAndPost && snapshot.canListenTap)
            step = next
            lastObservedSnapshot = snapshot
        case .inputMonitoring:
            if snapshot.canListenTap {
                skippedInputMonitoringAutomatically = false
                step = Self.nextActionableStep(after: .inputMonitoring, snapshot: snapshot)
                lastObservedSnapshot = snapshot
            } else {
                requestInputMonitoring()
                return
            }
        case .accessibilityAndPost:
            if !snapshot.canUseAX {
                requestAccessibility()
                return
            }
            step = Self.nextActionableStep(after: .accessibilityAndPost, snapshot: snapshot)
            lastObservedSnapshot = snapshot
        case .done:
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
            let tap = isTapRunningProvider()
            let latest = permissionSnapshotProvider()
            let hash = cdHash ?? ProcessIdentity.shared.cachedCodeDirectoryHash
            guard ProcessIdentity.canFinishOnboarding(
                canListenTap: latest.canListenTap,
                tapRunning: tap,
                canUseAX: latest.canUseAX,
                cdHash: hash,
                cdHashLoadFinished: cdHashLoadFinished
            ) else {
                DevTypeLog.permission.notice(
                    "[Permission] onboarding Finish blocked — Accessibility missing"
                )
                let reason = !latest.canUseAX
                    ? loc.s("onboarding.done.finishBlockedAX")
                    : loc.s("onboarding.done.finishBlockedGeneric")
                setTransientHint(reason, color: DevTypeTheme.redBright)
                return
            }
            if hash == nil {
                DevTypeLog.identity.notice(
                    "[Identity] finishing onboarding without CDHash (background backfill will populate it)"
                )
            }
            DevTypeLog.permission.info(
                "[Permission] onboarding completed — persisting onboardingCompleted + CDHash/path"
            )
            ProcessIdentity.markOnboardingCompleted(
                cdHash: hash,
                path: ProcessIdentity.shared.bundlePath,
                posture: latest.canListenTap ? .completedFull : .completedAccessibilityOnly,
                defaults: defaults
            )
            onFinished(true)
            closeWindowProgrammatically()
            return
        }
        // Only reached on a successful step transition — the previous step's advice no longer
        // describes what is on screen.
        presentationCoordinator.dismissImmediately()
        transientHint = nil
        render()
        viewModel.requestFocus(
            step == .done && isSandboxLiveListeningActive ? .sandboxField : .primaryButton
        )
        PermissionCoordinator.shared.refresh()
    }

    @objc private func secondaryAction() {
        let snapshot = permissionSnapshotProvider()
        switch step {
        case .inputMonitoring:
            presentOpenSettings(for: .inputMonitoring)
            return
        case .accessibilityAndPost:
            if snapshot.canUseAX && !snapshot.canPostEvents {
                requestPostEvents()
                return
            }
            presentOpenSettings(for: .accessibility)
            return
        case .done:
            runTestExpansion()
            return
        case .welcome:
            if isMoveToApplicationsOffered(currentBundleInstallState()) {
                moveToApplicationsAndRelaunch()
                return
            }
        }
        render()
    }

    private func runTestExpansion() {
        if let runTestExpansionHandler {
            runTestExpansionHandler(view.window)
        } else {
            TestExpansionLab.run(
                from: view.window,
                checklistStore: checklistStore,
                inSetup: true
            )
        }
    }

    @objc private func sandboxTestExpansionTapped() {
        runTestExpansion()
    }

    private func openSettings(for kind: PermissionKind) {
        presentOpenSettings(for: kind)
    }

    private func recordPermissionReviewAttempt(for kind: PermissionKind) {
        switch kind {
        case .inputMonitoring:
            didAttemptInputMonitoringRequest = true
        case .accessibility:
            didAttemptAccessibilityRequest = true
        case .postEvent, .microphone, .speechRecognition:
            break
        }
    }

    /// The Input Monitoring bypass (banner + "Continue without Listening") is offered on Step 2
    /// once a Request or Open Settings attempt occurred while Keyboard Listening is still denied,
    /// and only while no request is settling.
    private func isInputMonitoringBypassOfferAvailable(snapshot: PermissionSnapshot) -> Bool {
        !snapshot.canListenTap
            && ProcessIdentity.canAdvanceFromInputMonitoring(
                canListenTap: false,
                didAttemptRequest: didAttemptInputMonitoringRequest
            )
            && !requestInFlight
    }

    @objc private func limitedModeBannerAction() {
        if step == .inputMonitoring {
            continueWithoutInputMonitoringAction()
        } else {
            openHomeLimitedModeAction()
        }
    }

    @objc private func continueWithoutInputMonitoringAction() {
        let snapshot = permissionSnapshotProvider()
        guard step == .inputMonitoring,
              isInputMonitoringBypassOfferAvailable(snapshot: snapshot) else {
            return
        }
        DevTypeLog.permission.notice(
            "[Permission] onboarding advancing past Input Monitoring without a grant (request already attempted)"
        )
        autoAdvancePausedStep = nil
        skippedInputMonitoringAutomatically = false
        step = Self.nextActionableStep(after: .inputMonitoring, snapshot: snapshot)
        lastObservedSnapshot = snapshot
        presentationCoordinator.dismissImmediately()
        transientHint = nil
        render()
        viewModel.requestFocus(
            step == .done && isSandboxLiveListeningActive ? .sandboxField : .primaryButton
        )
        PermissionCoordinator.shared.refresh()
    }

    /// The limited-mode deferral (banner + "Open Home (Limited Mode)") is offered on Step 3 only
    /// once an Accessibility request was attempted and Text Replacement is still denied, and only
    /// while no request is settling: a settling request can still auto-advance the wizard, so the
    /// offer would flash and vanish.
    private func isLimitedModeOfferAvailable(snapshot: PermissionSnapshot) -> Bool {
        !snapshot.canUseAX && didAttemptAccessibilityRequest && !requestInFlight
    }

    @objc private func dismissOnboarding() {
        deferOnboardingToHome(source: "skip")
    }

    @objc private func openHomeLimitedModeAction() {
        deferOnboardingToHome(source: "limitedModeButton")
    }

    private func deferOnboardingToHome(source: String) {
        DevTypeLog.permission.info(
            "[Permission] onboarding deferred to Home (source=\(source, privacy: .public))"
        )
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        onDeferred?()
        onFinished(false)
        closeWindowProgrammatically()
    }

    private func closeOnboardingToMenuBar() {
        DevTypeLog.permission.info(
            "[Permission] onboarding closed to menu bar (source=windowCloseSheet)"
        )
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        onFinished(false)
        closeWindowProgrammatically()
    }

    private func closeWindowProgrammatically() {
        allowProgrammaticWindowClose = true
        defer { allowProgrammaticWindowClose = false }
        view.window?.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if allowProgrammaticWindowClose
            || isTerminatingProvider()
            || ProcessIdentity.isOnboardingCompleted(defaults: defaults)
            || ProcessIdentity.isOnboardingDeferred(defaults: defaults) {
            return true
        }
        guard !isPresentingCloseSheet, sender.attachedSheet == nil else {
            return false
        }

        isPresentingCloseSheet = true
        let alert = makeCloseConfirmationAlert()
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            self.isPresentingCloseSheet = false
            self.handleCloseSheetResponse(response)
        }
        if let closeSheetPresenter {
            closeSheetPresenter(sender, alert, completion)
        } else {
            alert.beginSheetModal(for: sender, completionHandler: completion)
        }
        return false
    }

    private func makeCloseConfirmationAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = loc.s("onboarding.closeSheet.title")
        alert.informativeText = loc.s("onboarding.closeSheet.message")
        alert.addButton(withTitle: loc.s("onboarding.openHomeLimitedMode"))
        let continueButton = alert.addButton(withTitle: loc.s("onboarding.closeSheet.continue"))
        continueButton.keyEquivalent = "\u{1b}"
        let closeToMenuBarButton = alert.addButton(withTitle: loc.s("onboarding.closeSheet.closeToMenuBar"))
        closeToMenuBarButton.keyEquivalent = ""
        return alert
    }

    private func handleCloseSheetResponse(_ response: NSApplication.ModalResponse) {
        switch response {
        case .alertFirstButtonReturn:
            deferOnboardingToHome(source: "windowCloseSheet")
        case .alertThirdButtonReturn:
            closeOnboardingToMenuBar()
        default:
            // Continue Setup or Escape: dismiss the sheet and stay on the current step.
            break
        }
    }

    @objc private func utilityAction() {
        let snapshot = permissionSnapshotProvider()
        switch step {
        case .inputMonitoring:
            if !snapshot.canListenTap {
                relaunchApp()
            }
        case .accessibilityAndPost:
            if !snapshot.canUseAX || !snapshot.canPostEvents {
                relaunchApp()
            }
        case .done:
            let tap = isTapRunningProvider()
            if snapshot.canListenTap && tap && snapshot.canUseAX && !snapshot.canPostEvents {
                requestPostEvents()
                return
            }
            if !snapshot.canUseAX || !snapshot.canListenTap || !tap {
                relaunchApp()
            }
        case .welcome:
            if currentBundleInstallState() == .relocatedAppBundle && showRevealInFinderOnWelcome {
                revealInFinderHandler(bundleURLProvider())
            }
        }
    }

    // MARK: - Inline Live Expansion Sandbox

    private func installSandboxObservers() {
        checklistObserver = NotificationCenter.default.addObserver(
            forName: OnboardingChecklistStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.step == .done else { return }
            if self.checklistStore.isLiveExpansionCompleted {
                self.markSandboxVerified()
            }
        }
    }

    private func prepareDoneSandboxIfNeeded(liveListeningActive: Bool) {
        guard !hasPreparedDoneSandbox else { return }
        hasPreparedDoneSandbox = true
        reloadSandboxStarterChips()
        if checklistStore.isLiveExpansionCompleted {
            markSandboxVerified()
        }
        if liveListeningActive {
            viewModel.requestFocus(.sandboxField)
        }
    }

    private func reloadSandboxStarterChips() {
        sandboxStarterSnippets = StarterTriggers.select(from: store.loadSnippets(), limit: 4)
        sandboxChipProxies = sandboxStarterSnippets.map { snippet in
            StarterTriggerChipButton(
                snippet: snippet,
                target: self,
                action: #selector(sandboxChipProxyTapped(_:))
            )
        }
        if selectedSandboxTrigger == nil || !sandboxStarterSnippets.contains(where: { $0.triggerKeyword == selectedSandboxTrigger }) {
            selectedSandboxTrigger = sandboxStarterSnippets.first?.triggerKeyword
        }
        syncSandboxChipsState()
        updateSandboxPlaceholder()
    }

    private func syncSandboxChipsState() {
        viewModel.sandboxChips = sandboxStarterSnippets.map { snippet in
            OnboardingStarterChipState(
                id: snippet.id,
                triggerKeyword: snippet.triggerKeyword,
                isSelected: isSandboxLiveListeningActive && (snippet.triggerKeyword == selectedSandboxTrigger),
                isEnabled: isSandboxLiveListeningActive
            )
        }
        for chip in sandboxChipProxies {
            chip.isChipSelected = isSandboxLiveListeningActive
                && (chip.snippet.triggerKeyword == selectedSandboxTrigger)
            chip.isEnabled = isSandboxLiveListeningActive
        }
    }

    private func refreshSandboxState(
        snapshot: PermissionSnapshot,
        liveListeningActive: Bool
    ) {
        let becameActive = (lastSandboxLiveListeningActive == false) && liveListeningActive
        isSandboxLiveListeningActive = liveListeningActive
        lastSandboxLiveListeningActive = liveListeningActive

        viewModel.sandboxTitle = loc.s("onboarding.sandbox.title")
        viewModel.sandboxVerifiedText = loc.s("onboarding.sandbox.verified")
        viewModel.sandboxInactiveBadgeText = loc.s("onboarding.verify.state.notEnabled")
        viewModel.sandboxTestExpansionTitle = loc.s("onboarding.testExpansion")

        let recoveryTargetKind = PermissionActionBar.targetKind(for: snapshot)
        permissionActionBarProxy.configure(
            for: recoveryTargetKind,
            isRequestInFlight: requestInFlight,
            localization: loc
        )
        viewModel.sandboxRecoveryTargetKind = recoveryTargetKind
        viewModel.isSandboxRequestPermissionVisible = (recoveryTargetKind != nil)
        viewModel.isSandboxRequestPermissionEnabled = !requestInFlight
        viewModel.sandboxRequestPermissionTitle = permissionActionBarProxy.requestButton.title
        viewModel.isSandboxOpenSettingsVisible = (recoveryTargetKind != nil)
        viewModel.sandboxOpenSettingsTitle = permissionActionBarProxy.openSettingsButton.title

        viewModel.isSandboxEnabled = liveListeningActive
        viewModel.isSandboxVerified = didVerifySandboxExpansion
        syncSandboxChipsState()

        let showSandboxTestExpansion = snapshot.canUseAX && !liveListeningActive
        viewModel.isSandboxInactiveBadgeVisible = !liveListeningActive && !didVerifySandboxExpansion
        viewModel.isSandboxTestExpansionVisible = showSandboxTestExpansion
        viewModel.isSandboxActionsVisible = (recoveryTargetKind != nil) || showSandboxTestExpansion

        if liveListeningActive {
            viewModel.sandboxHint = sandboxStarterSnippets.isEmpty
                ? loc.s("onboarding.sandbox.empty")
                : loc.s("onboarding.sandbox.hint")
            viewModel.sandboxHintColor = DevTypeTheme.textSecondary
            updateSandboxPlaceholder()
            if becameActive {
                viewModel.requestFocus(.sandboxField)
            }
        } else {
            viewModel.sandboxHint = snapshot.canUseAX
                ? loc.s("onboarding.sandbox.inactiveHint")
                : loc.s("onboarding.sandbox.blockedAXHint")
            viewModel.sandboxHintColor = DevTypeTheme.statusOrange
            viewModel.sandboxPlaceholder = loc.s("onboarding.sandbox.inactivePlaceholder")
            viewModel.requestFocus(.primaryButton)
        }
    }

    private func updateSandboxPlaceholder() {
        if let selected = selectedSandboxTrigger {
            viewModel.sandboxPlaceholder = loc.s("onboarding.sandbox.placeholder.single", selected)
        } else if let first = sandboxStarterSnippets.first?.triggerKeyword {
            viewModel.sandboxPlaceholder = loc.s("onboarding.sandbox.placeholder.single", first)
        } else {
            viewModel.sandboxPlaceholder = loc.s("onboarding.sandbox.placeholder")
        }
        sandboxFieldProxy.placeholderString = viewModel.sandboxPlaceholder
    }

    @objc private func sandboxChipProxyTapped(_ sender: StarterTriggerChipButton) {
        selectSandboxChip(trigger: sender.snippet.triggerKeyword)
    }

    private func selectSandboxChip(trigger: String) {
        guard isSandboxLiveListeningActive else { return }
        guard let snippet = sandboxStarterSnippets.first(where: { $0.triggerKeyword == trigger }) else {
            return
        }
        selectedSandboxTrigger = trigger
        syncSandboxChipsState()
        updateSandboxPlaceholder()
        viewModel.requestFocus(.sandboxField)

        let snippets = store.loadSnippets()
        let resolved = MacroRenderer.expand(
            content: snippet.replacementText,
            lookup: NestedSnippetResolver(snippets: snippets).lookup
        )
        guard resolved.failure == nil, !resolved.needsFillIn else {
            return
        }
        let expected = resolved.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expected.isEmpty else {
            return
        }
        let plan = InjectionPlanner().plan(
            snapshot: permissionSnapshotProvider(),
            isTerminal: false,
            needsCursorHID: InjectionPlanner.needsCursorHID(
                cursorOffset: resolved.cursorOffset,
                totalUTF16Length: resolved.text.utf16.count
            ),
            isMultiLine: resolved.text.contains(where: \.isNewline)
        )
        if case .refuse = plan {
            return
        }

        sandboxFieldProxy.stringValue = ""
        viewModel.sandboxInputText = ""
        viewModel.requestFocus(.sandboxField)

        let handleOutcome: (PermissionCoordinator.InjectOutcome) -> Void = { [weak self] outcome in
            guard let self, self.step == .done else { return }
            if !self.sandboxFieldProxy.stringValue.isEmpty,
               self.sandboxFieldProxy.stringValue != self.viewModel.sandboxInputText {
                self.viewModel.sandboxInputText = self.sandboxFieldProxy.stringValue
            }
            guard outcome.isConfirmedSuccess else { return }
            let current = self.sandboxFieldProxy.stringValue.isEmpty
                ? self.viewModel.sandboxInputText
                : self.sandboxFieldProxy.stringValue
            if current.contains(expected) {
                self.checklistStore.markLiveExpansionCompleted(inSetup: true)
                self.markSandboxVerified()
            }
        }

        if let sandboxChipExpansionHandler {
            sandboxChipExpansionHandler(snippet, resolved, plan, sandboxFieldProxy, handleOutcome)
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.step == .done, self.isSandboxLiveListeningActive else { return }
            self.viewModel.requestFocus(.sandboxField)
            TextInjectionPipeline.shared.inject(
                snippet: snippet,
                triggerLength: 0,
                swallowed: .notSwallowed,
                clipboardOverride: nil,
                lastEventCharacterCount: 0,
                plan: plan,
                preResolvedText: resolved.text,
                preResolvedCursorOffset: resolved.cursorOffset,
                preResolvedLiteralRanges: resolved.literalRanges,
                trailingKeys: resolved.trailingKeys,
                completion: { outcome in
                    DispatchQueue.main.async {
                        handleOutcome(outcome)
                    }
                }
            )
        }
    }

    private func checkSandboxFieldForExpansion() {
        guard step == .done, !didVerifySandboxExpansion else { return }
        let current = viewModel.sandboxInputText
        guard !current.isEmpty else { return }
        let lookup = NestedSnippetResolver(snippets: store.loadSnippets()).lookup
        for snippet in sandboxStarterSnippets {
            let expanded = MacroRenderer.expand(
                content: snippet.replacementText,
                lookup: lookup
            ).text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !expanded.isEmpty, current.contains(expanded) {
                checklistStore.markLiveExpansionCompleted(inSetup: true)
                markSandboxVerified()
                return
            }
        }
    }

    private func markSandboxVerified() {
        guard !didVerifySandboxExpansion else { return }
        didVerifySandboxExpansion = true
        viewModel.isSandboxVerified = true
        viewModel.isSandboxInactiveBadgeVisible = false
        syncTestingProxies()
        DevTypeAccessibility.announce(loc.s("onboarding.sandbox.verified"), in: view.window)
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        guard control === sandboxFieldProxy, !textView.hasMarkedText() else {
            return false
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if didVerifySandboxExpansion, viewModel.isPrimaryEnabled {
                primaryButtonProxy.performClick(nil)
            }
            return true
        }
        return false
    }

    private func openSettingsHint(
        for kind: PermissionKind,
        didOpen: Bool,
        snapshot: PermissionSnapshot,
        step: Step
    ) -> String {
        guard didOpen else {
            return permissionCopy.settingsOpenFailureMessage(for: kind)
        }
        var text = permissionCopy.openSettingsWithoutRequestHint(
            for: kind,
            bundleID: ProcessIdentity.shared.bundleIdentifier
        )
        if kind == .inputMonitoring, !snapshot.canUseAX, step != .done {
            text += "\n" + loc.s("onboarding.hint.imThenAX")
        } else if kind == .accessibility || kind == .postEvent {
            text += "\n" + loc.s("onboarding.hint.postNoList")
        }
        return text
    }

    private func presentOpenSettings(for kind: PermissionKind) {
        DevTypeLog.permission.info(
            "[Permission] onboarding Open Settings kind=\(DevTypeLog.kindName(kind), privacy: .public)"
        )
        if let openSettingsHandler {
            // Injected opener (tests): treat the hand-off as an opened pane.
            recordPermissionReviewAttempt(for: kind)
            render()
            openSettingsHandler(kind)
            return
        }
        settingsDeepLinker.open(for: kind) { [weak self] result in
            guard let self else { return }
            if !result.didOpen {
                DevTypeLog.permission.error(
                    "[Permission] onboarding Open Settings failed kind=\(DevTypeLog.kindName(kind), privacy: .public)"
                )
            } else {
                // Only a pane the user could actually reach counts as an attempt: a failed open
                // must not unlock the step-2 bypass or Limited Mode.
                self.recordPermissionReviewAttempt(for: kind)
                self.presentationCoordinator.openSettingsSucceeded(
                    for: kind,
                    anchorScreen: self.view.window?.screen
                )
            }
            let hint = self.openSettingsHint(
                for: kind,
                didOpen: result.didOpen,
                snapshot: self.permissionSnapshotProvider(),
                step: self.step
            )
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
            self.setTransientHint(hint, color: DevTypeTheme.statusOrange)
        }
    }

    private func relaunchApp() {
        DevTypeLog.app.info("[App] relaunch from onboarding")
        // A failed spawn must not become an unrequested quit — say so and stay in the wizard.
        let didRelaunch = relaunchHandler?() ?? AppRelauncher.relaunch()
        guard didRelaunch else {
            setTransientHint(loc.s("onboarding.relaunchFailed"), color: DevTypeTheme.redBright)
            return
        }
    }

    private func isMoveToApplicationsOffered(_ installState: BundleInstallState) -> Bool {
        AppBundleRelocator.offersMove(installState: installState, bundlePath: bundleURLProvider().path)
    }

    private func moveToApplicationsAndRelaunch() {
        guard !isRelocatingBundle else { return }
        let sourceURL = bundleURLProvider()
        switch bundleRelocator.plan(forSourceURL: sourceURL) {
        case let .failure(error):
            showRevealInFinderOnWelcome = true
            setTransientHint(relocationErrorMessage(for: error), color: DevTypeTheme.redBright)
        case let .success(plan):
            if plan.destinationExists {
                presentReplaceDestinationAlert(for: plan)
            } else {
                executeBundleRelocation(plan: plan, replaceExisting: false)
            }
        }
    }

    private func presentReplaceDestinationAlert(for plan: AppBundleRelocator.Plan) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = loc.s("onboarding.welcome.replaceAlert.title")
        alert.informativeText = loc.s(
            "onboarding.welcome.replaceAlert.message",
            plan.destinationURL.path
        )
        alert.addButton(withTitle: loc.s("onboarding.welcome.replaceAlert.confirm"))
        let cancelButton = alert.addButton(withTitle: loc.s("onboarding.welcome.replaceAlert.cancel"))
        cancelButton.keyEquivalent = "\u{1b}"

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                self.executeBundleRelocation(plan: plan, replaceExisting: true)
            } else {
                self.showRevealInFinderOnWelcome = true
                self.setTransientHint(
                    self.loc.s("onboarding.welcome.relocateCancelled"),
                    color: DevTypeTheme.statusOrange
                )
            }
        }

        if let replaceConfirmationPresenter {
            replaceConfirmationPresenter(view.window, alert, handleResponse)
        } else if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    private func executeBundleRelocation(
        plan: AppBundleRelocator.Plan,
        replaceExisting: Bool
    ) {
        isRelocatingBundle = true
        transientHint = nil
        render()

        relocateExecutor(plan, replaceExisting) { [weak self] result in
            guard let self else { return }
            self.isRelocatingBundle = false
            switch result {
            case let .success(destinationURL):
                DevTypeLog.app.info(
                    "[App] onboarding relocated bundle — launching \(DevTypeLog.publicPathMetadata(destinationURL.path), privacy: .public)"
                )
                let didRelaunch = self.relaunchURLHandler?(destinationURL)
                    ?? AppRelauncher.relaunch(bundleURL: destinationURL)
                if !didRelaunch {
                    self.showRevealInFinderOnWelcome = true
                    self.setTransientHint(
                        self.loc.s("onboarding.welcome.relocateRelaunchFailed", destinationURL.path),
                        color: DevTypeTheme.redBright
                    )
                }
            case let .failure(error):
                self.showRevealInFinderOnWelcome = true
                self.setTransientHint(
                    self.relocationErrorMessage(for: error),
                    color: DevTypeTheme.redBright
                )
            }
        }
    }

    private func relocationErrorMessage(for error: AppBundleRelocator.RelocationError) -> String {
        switch error {
        case let .destinationRunning(path):
            return loc.s("onboarding.welcome.relocateFailed.runningDestination", path)
        case .noWritableApplicationsDirectory:
            return loc.s("onboarding.welcome.relocateFailed.noWritableDestination")
        case let .invalidSourceBundle(path):
            return loc.s("onboarding.welcome.relocateFailed.generic", path)
        case let .alreadyInstalledAtPreferredPath(path):
            return loc.s("onboarding.welcome.relocateFailed.generic", path)
        case let .destinationExistsRequiresConfirmation(destinationURL):
            return loc.s("onboarding.welcome.relocateFailed.generic", destinationURL.path)
        case let .fileOperationFailed(_, reason):
            return loc.s("onboarding.welcome.relocateFailed.generic", reason)
        case let .destinationVerificationFailed(path):
            return loc.s("onboarding.welcome.relocateFailed.generic", path)
        case let .developmentBundle(path):
            return loc.s("onboarding.welcome.relocateFailed.generic", path)
        }
    }

    // MARK: - Testing hooks

    var currentStepForTesting: Step { step }
    var isAutoAdvancePausedForTesting: Bool { autoAdvancePausedStep == step }
    var cancelButtonForTesting: NSButton { cancelButtonProxy }
    var utilityButtonForTesting: NSButton? { utilityButtonProxy }
    var dragCompanionForTesting: PermissionDragCompanionController { presentationCoordinator.dragCompanion }
    var presentationCoordinatorForTesting: PermissionRequestPresentationCoordinator { presentationCoordinator }
    var secondaryButtonForTesting: NSButton? { secondaryButtonProxy }
    var primaryButtonForTesting: NSButton? { primaryButtonProxy }
    var backButtonForTesting: NSButton? { backButtonProxy }
    var troubleshootingTextForTesting: String { viewModel.identityText }
    var isTroubleshootingExpandedForTesting: Bool { viewModel.isTroubleshootingExpanded }
    var sandboxFieldForTesting: NSTextField { sandboxFieldProxy }
    var sandboxHintLabelForTesting: NSTextField { sandboxHintLabelProxy }
    var sandboxChipsForTesting: [StarterTriggerChipButton] { sandboxChipProxies }
    var sandboxTestExpansionButtonForTesting: NSButton { sandboxTestExpansionButtonProxy }
    var sandboxOpenSettingsButtonForTesting: NSButton { permissionActionBarProxy.openSettingsButton }
    var sandboxRequestPermissionButtonForTesting: NSButton { permissionActionBarProxy.requestButton }
    var permissionActionBarForTesting: PermissionActionBar { permissionActionBarProxy }
    var sandboxActionsStackForTesting: NSStackView { sandboxActionsStackProxy }
    var sandboxVerifiedBadgeForTesting: NSView { sandboxVerifiedBadgeProxy }
    var sandboxInactiveBadgeForTesting: NSView { sandboxInactiveBadgeProxy }
    var statusLabelTextForTesting: String { viewModel.statusText }
    var statusLabelColorForTesting: NSColor? { viewModel.statusColor }
    var anomalyBannerForTesting: NSView { anomalyBannerProxy }
    var isRelocatingBundleForTesting: Bool { isRelocatingBundle }
    var requestInFlightForTesting: Bool { requestInFlight }
    var limitedModeBannerForTesting: NSView { limitedModeBannerProxy }
    var limitedModeActionButtonForTesting: NSButton { limitedModeActionButtonProxy }
    var limitedModeTextForTesting: String { viewModel.limitedModeText }
    var didAttemptInputMonitoringRequestForTesting: Bool { didAttemptInputMonitoringRequest }
    var didAttemptAccessibilityRequestForTesting: Bool { didAttemptAccessibilityRequest }
    var isObservingSystemSettingsActivationForTesting: Bool {
        presentationCoordinator.isObservingSystemSettingsActivation
    }

    func openSettingsHintForTesting(
        for kind: PermissionKind,
        didOpen: Bool = true,
        snapshot: PermissionSnapshot,
        step: Step
    ) -> String {
        openSettingsHint(for: kind, didOpen: didOpen, snapshot: snapshot, step: step)
    }
    var isLiveRefreshRunningForTesting: Bool { liveRefresh?.isRunning == true }

    func triggerPrimaryActionForTesting() {
        primaryAction()
    }

    func triggerSecondaryActionForTesting() {
        secondaryAction()
    }

    func triggerUtilityActionForTesting() {
        utilityAction()
    }

    func triggerBackActionForTesting() {
        backAction()
    }

    func triggerCancelActionForTesting() {
        dismissOnboarding()
    }

    func toggleTroubleshootingForTesting() {
        toggleTroubleshootingDetails()
    }

    func triggerSandboxTestExpansionForTesting() {
        sandboxTestExpansionTapped()
    }

    func triggerSandboxOpenSettingsForTesting() {
        openSettings(for: viewModel.sandboxRecoveryTargetKind ?? .inputMonitoring)
    }

    func setStepForTesting(_ newStep: Step) {
        presentationCoordinator.dismissImmediately()
        step = newStep
        autoAdvancePausedStep = nil
        lastObservedSnapshot = permissionSnapshotProvider()
        transientHint = nil
        render()
    }

    func renderForTesting() {
        render()
    }

    @discardableResult
    func handleLiveRefreshTickForTesting() -> Bool {
        lastLiveRefreshDidAutoAdvance = false
        guard liveRefresh?.tick(requireVisible: false) == true else {
            return false
        }
        return lastLiveRefreshDidAutoAdvance
    }

    func setDidAttemptAccessibilityRequestForTesting(_ attempted: Bool) {
        didAttemptAccessibilityRequest = attempted
        render()
    }

    func setRequestInFlightForTesting(_ inFlight: Bool) {
        requestInFlight = inFlight
        render()
    }
}
