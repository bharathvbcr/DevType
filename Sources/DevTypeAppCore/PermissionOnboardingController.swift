import AppKit
import ExpanderEngine

/// First-run guided wizard: Welcome → Input Monitoring → Accessibility+Post → Done, where Welcome
/// is only part of the flow for relocated or unpackaged bundles and running sibling copies.
final class PermissionOnboardingController: NSViewController, NSTextFieldDelegate, NSWindowDelegate {
    enum Step: Int, CaseIterable {
        case welcome
        case inputMonitoring
        case accessibilityAndPost
        case done
    }

    /// Returns `true` when the Welcome step should be shown before permission requests:
    /// whenever the bundle is relocated or unpackaged, or sibling copies are running.
    static func shouldIncludeWelcomeStep(
        bundleInstallState: BundleInstallState,
        hasSiblings: Bool
    ) -> Bool {
        bundleInstallState != .installedAtPreferredPath || hasSiblings
    }

    /// Returns the ordered steps active for the current installation state:
    /// 3 steps on clean `/Applications` installs with no siblings, 4 steps otherwise.
    static func activeSteps(
        bundleInstallState: BundleInstallState,
        hasSiblings: Bool
    ) -> [Step] {
        if shouldIncludeWelcomeStep(bundleInstallState: bundleInstallState, hasSiblings: hasSiblings) {
            return Step.allCases
        }
        return [.inputMonitoring, .accessibilityAndPost, .done]
    }

    /// Deterministic step router that skips already-granted permission steps.
    ///
    /// Passing `after: nil` resolves the initial step on presentation: a launch with both
    /// Accessibility and Input Monitoring already granted opens directly on `.done`, while
    /// missing grants start on `.welcome` when `includeWelcome` is true or jump directly to
    /// the first missing permission step on clean `/Applications` installs. With
    /// `skipInputMonitoring`, a user who chose to go on without it is not sent back there.
    static func nextActionableStep(
        after currentStep: Step?,
        snapshot: PermissionSnapshot,
        includeWelcome: Bool = true,
        skipInputMonitoring: Bool = false
    ) -> Step {
        let needsInputMonitoring = !snapshot.canListenTap && !skipInputMonitoring
        switch currentStep {
        case nil:
            if snapshot.canListenTap && snapshot.canUseAX {
                return .done
            }
            if includeWelcome {
                return .welcome
            }
            if needsInputMonitoring {
                return .inputMonitoring
            }
            return snapshot.canUseAX ? .done : .accessibilityAndPost
        case .welcome:
            if needsInputMonitoring {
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
    ///
    /// `BoundedProcess` already caps each `codesign` invocation, so this is the second line of
    /// defence: whatever goes wrong upstream — saturated global queue, a completion that never
    /// fires — the user must not end up staring at a permanently disabled Finish button with no
    /// way to complete setup.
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
    private let voiceStatusProvider: () -> VoicePermissionStatus
    private let isTapRunningProvider: () -> Bool
    private let isEngineEnabledProvider: () -> Bool
    private let resumeEngineHandler: () -> Void
    private let runTestExpansionHandler: ((NSWindow?) -> Void)?
    private let sandboxChipExpansionHandler: SandboxChipExpansionHandler?
    private let openSettingsHandler: ((PermissionKind) -> Void)?
    private let settingsDeepLinker: SettingsDeepLinker
    private let relaunchHandler: (() -> Bool)?
    private let requestPermissionHandler: ((PermissionKind) -> Void)?
    private let bundleURLProvider: () -> URL
    private let bundleInstallStateProvider: (() -> BundleInstallState)?
    private let siblingPathsProvider: () -> [String]
    private let relocationCoordinator: AppBundleRelocationCoordinator
    private let revealInFinderHandler: (URL) -> Void
    private let requestSettleInterval: TimeInterval
    private let refreshCoordinator: (_ presentTapFailureAlert: Bool) -> Void
    private let accessibilityAnnouncementPoster: (NSWindow, String) -> Void
    private let isTerminatingProvider: () -> Bool
    private let isVoiceOverEnabledProvider: () -> Bool
    private let voiceShortcutProvider: () -> DevTypeShortcut?
    private let openPreferencesHandler: ((PreferencesTab) -> Void)?
    private let resetFlow: PermissionResetFlow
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

    // Permission-facing labels are localized through LocalizationManager so the first-run
    // recovery flow does not fall back to English-only guidance.
    private let loc = LocalizationManager.shared
    private var permissionCopy: PermissionCopy.Localized {
        PermissionCopy.localized(using: loc)
    }

    private let titleLabel = NSTextField(labelWithString: "")
    private let bodyLabel = AutoWrappingLabel()
    // Theme-reactive surfaces (ThemedSurfaceView) so Light/Dark and display-option
    // changes repaint them, matching the rest of the wizard chrome.
    private let statusLabel = AutoWrappingLabel()
    private let limitedModeBanner = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackgroundStrong },
        border: { DevTypeTheme.statusOrange.withAlphaComponent(0.32) },
        borderWidth: 1,
        cornerRadius: 10,
        observesDisplayOptions: true
    )
    private let limitedModeIcon = NSImageView()
    private let limitedModeLabel = AutoWrappingLabel()
    private let limitedModeActionButton = CapsuleButton(title: "", style: .secondary)
    private let anomalyBanner = ThemedSurfaceView(
        background: { DevTypeTheme.statusOrange.withAlphaComponent(0.12) },
        border: { DevTypeTheme.statusOrange.withAlphaComponent(0.35) },
        borderWidth: 1,
        cornerRadius: 10,
        observesDisplayOptions: true
    )
    private let anomalyLabel = AutoWrappingLabel()
    private let anomalyMoveButton = CapsuleButton(title: "", style: .secondary)
    private let anomalyRevealButton = CapsuleButton(title: "", style: .secondary)
    private let anomalyActionBar: AdaptiveButtonBar
    private let troubleshootingDisclosureButton = ThemedDisclosureButton(
        title: { LocalizationManager.shared.s("onboarding.troubleshooting.title") },
        collapsedSymbol: "chevron.right",
        expandedSymbol: "chevron.down",
        style: .secondary,
        isExpanded: false
    )
    private let identityBlock = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackgroundStrong },
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: 10,
        observesDisplayOptions: true
    )
    private let identityLabel = AutoWrappingLabel()

    private let sandboxContainer = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackground },
        border: { DevTypeTheme.accent.withAlphaComponent(0.32) },
        borderWidth: 1,
        cornerRadius: 10,
        observesDisplayOptions: true
    )
    /// Optional Microphone and Speech Recognition rows on the Done step.
    private let voiceContainer = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackground },
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: 10,
        observesDisplayOptions: true
    )
    private let voiceSection: VoicePermissionsSectionView
    private let voiceShortcutLabel = AutoWrappingLabel()
    private let setUpVoiceButton = CapsuleButton(title: "", style: .secondary)
    private let loginItemContainer = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackground },
        border: { DevTypeTheme.accent.withAlphaComponent(0.32) },
        borderWidth: 1,
        cornerRadius: 10,
        observesDisplayOptions: true
    )
    private let loginItemRow: SetupLoginItemRowView
    private let textSizeRow = SetupTextSizeRowView()
    /// The way to the same options on every step without the text size row.
    private let accessibilityOptionsButton = DevTypeTheme.makeButton(
        title: LocalizationManager.shared.s("onboarding.accessibility.options"),
        target: nil,
        action: nil
    )
    private var preferencesCloseObserver: NSObjectProtocol?
    private let resetButton = CapsuleButton(title: "", symbol: "arrow.counterclockwise", style: .secondary)
    /// The same action inside Troubleshooting details, for when nothing yet points to an old entry.
    private let troubleshootingResetButton = CapsuleButton(
        title: "",
        symbol: "arrow.counterclockwise",
        style: .secondary
    )
    /// Permissions that were still denied after macOS answered a request. macOS seldom asks twice,
    /// so from then on System Settings is the action that works.
    private var stillDeniedAfterRequest: Set<PermissionKind> = []
    /// Permissions whose System Settings page the user went to and has not come back from yet.
    private var visitedSettingsKinds: Set<PermissionKind> = []
    /// Permissions that stayed denied after a visit to System Settings or a relaunch. The first
    /// request always reads as denied until the switch is on, so on its own it is not a sign that
    /// an old saved entry is in the way.
    private var staleRecordEvidence: Set<PermissionKind>
    private let sandboxTitleLabel = NSTextField(labelWithString: "")
    private let sandboxHintLabel = AutoWrappingLabel()
    private let sandboxChipsRow = AdaptiveFlowRow(views: [], horizontalSpacing: 6, rowSpacing: 6)
    private let sandboxField = NSTextField()
    private let sandboxInactiveBadge = PillBadgeView(text: "", tint: DevTypeTheme.statusOrange)
    private let sandboxVerifiedBadge = NSStackView()
    private var sandboxCheckIcon: NSImageView?
    private let sandboxVerifiedLabel = NSTextField(labelWithString: "")
    private let permissionActionBar: PermissionActionBar
    private let sandboxResumeButton = CapsuleButton(title: "", symbol: "play.fill", style: .primary)
    private let sandboxPostEventsButton = CapsuleButton(title: "", style: .secondary)
    private let sandboxTestExpansionButton = CapsuleButton(title: "", style: .secondary)
    private var sandboxStarterSnippets: [SnippetModel] = []
    private struct SandboxChipFeedback {
        let message: String
        let showsRecovery: Bool
    }

    /// What the Done step has to say. The title, body, status, try-it box and buttons all follow
    /// this, so that they cannot disagree.
    private enum DoneState {
        case accessibilityMissing
        case inputMonitoringOff
        /// Both permissions are on and the user paused expansion.
        case paused
        /// Both permissions are on and expansion is enabled, yet DevType is not listening.
        case listenerStopped
        case ready

        init(snapshot: PermissionSnapshot, isTapRunning: Bool, isEngineEnabled: Bool) {
            if !snapshot.canUseAX {
                self = .accessibilityMissing
            } else if !snapshot.canListenTap {
                self = .inputMonitoringOff
            } else if isTapRunning {
                self = .ready
            } else {
                self = isEngineEnabled ? .listenerStopped : .paused
            }
        }
    }

    /// Controls that appear inside the card, where VoiceOver does not notice them.
    private enum OfferedControl {
        case bypass
        case limitedMode
        case reset
    }

    private var selectedSandboxTrigger: String?
    private var hasPreparedDoneSandbox = false
    private var didVerifySandboxExpansion = false
    private var isSandboxLiveListeningActive = false
    private var lastSandboxLiveListeningActive: Bool?
    private var lastSandboxPermissionSnapshot: PermissionSnapshot?
    private var sandboxChipFeedback: SandboxChipFeedback?
    private var checklistObserver: NSObjectProtocol?
    private var sandboxTextObserver: NSObjectProtocol?
    private var primaryButton: CapsuleButton?
    private var secondaryButton: CapsuleButton?
    private var utilityButton: CapsuleButton?
    private let cancelButton = DevTypeTheme.makeButton(
        title: LocalizationManager.shared.s("onboarding.skip"),
        target: nil,
        action: nil
    )
    private var backButton: CapsuleButton?
    private var scrollView: NSScrollView?
    /// The step the page was last scrolled to the top for, so a refresh never moves it.
    private var lastScrolledStep: Step?
    private var footerButtonBar: AdaptiveButtonBar?
    private var stepPill: PillBadgeView?
    private var stepProgressBar: AccessibleStepProgressBar?

    private var cdHash: String?
    private var cdHashLoadFinished = false
    private var cdHashWatchdog: DispatchWorkItem?

    /// Single-flight state is owned by `presentationCoordinator` so focus-aware deferral and
    /// reactivation resolution stay shared across Onboarding and Recovery.
    private var requestInFlight: Bool {
        presentationCoordinator.isRequestInFlight
    }

    /// Set once the user has actually asked macOS for Input Monitoring. Lets that step advance
    /// even when the grant never materialises — see `canAdvanceFromInputMonitoring`.
    private var didAttemptInputMonitoringRequest = false

    /// Set once the user has asked macOS for Accessibility on Step 3. When Accessibility remains
    /// denied, reveals the limited-mode deferral callout and `Open Home (Limited Mode)` action.
    private var didAttemptAccessibilityRequest = false

    /// Live re-render while visible, plus the state fingerprint that decides whether a tick is
    /// worth acting on. Re-rendering unconditionally would wipe the transient "still missing…"
    /// hints a moment after they appear.
    private var liveRefresh: PermissionLiveRefreshController?
    private var lastLiveRefreshDidAutoAdvance = false

    /// Advice that outlives a single `render()`.
    ///
    /// Every hint site set `statusLabel.stringValue` and then called `render()`, which
    /// unconditionally reassigns that label from the step branch — so "Still missing Input
    /// Monitoring…" and the whole Open Settings guidance block were written and erased in the same
    /// turn of the run loop and never reached the screen. Holding the hint here lets `render()`
    /// re-apply it, and lets a real state change clear it.
    private var transientHint: (text: String, color: NSColor)?
    private var lastStatusSummaryForVoiceOver = ""
    private var lastAnnouncedStatus: String?
    private var lastAnnouncedStep: Step?
    private var announcedControls: Set<OfferedControl> = []
    private var didAnnounceAccessibilityOptions = false
    private let presentationCoordinator: PermissionRequestPresentationCoordinator
    let focusManager = WindowFocusManager()

    init(
        store: SnippetStore = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        defaults: UserDefaults = .standard,
        permissionSnapshotProvider: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
        voiceStatusProvider: @escaping () -> VoicePermissionStatus = { .live() },
        voiceRequestHandler: @escaping VoicePermissionsSectionView.RequestHandler
            = VoicePermissionsSectionView.liveRequest,
        isTapRunningProvider: @escaping () -> Bool = { EventTapEngine.shared.isTapRunning },
        isEngineEnabledProvider: @escaping () -> Bool = { EventTapEngine.shared.isEnabled },
        resumeEngineHandler: @escaping () -> Void = {
            EventTapEngine.shared.isEnabled = true
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
            NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        },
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
        isApplicationActiveProvider: @escaping () -> Bool = { NSApplication.shared.isActive },
        requestSettleInterval: TimeInterval = PermissionOnboardingController.requestSettleInterval,
        refreshCoordinator: @escaping (_ presentTapFailureAlert: Bool) -> Void = {
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: $0)
        },
        accessibilityAnnouncementPoster: @escaping (NSWindow, String) -> Void = { window, announcement in
            NSAccessibility.post(
                element: window,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: announcement,
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue
                ]
            )
        },
        isTerminatingProvider: @escaping () -> Bool = { (NSApp.delegate as? AppDelegate)?.isTerminating ?? false },
        closeSheetPresenter: ((NSWindow, NSAlert, @escaping (NSApplication.ModalResponse) -> Void) -> Void)? = nil,
        isVoiceOverEnabledProvider: @escaping () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled },
        voiceShortcutProvider: @escaping () -> DevTypeShortcut? = { HotkeyPreferences.voiceShortcut },
        loginItem: LoginItemControlling = LoginItemController.shared,
        openPreferencesHandler: ((PreferencesTab) -> Void)? = nil,
        resetHandler: PermissionResetFlow.Handler? = PermissionResetFlow.liveHandler(),
        stopEventTap: @escaping () -> Void = { EventTapEngine.shared.stop() },
        onDeferred: (() -> Void)? = nil,
        onFinished: @escaping (Bool) -> Void
    ) {
        self.store = store
        self.checklistStore = checklistStore
        self.permissionSnapshotProvider = permissionSnapshotProvider
        self.voiceStatusProvider = voiceStatusProvider
        self.voiceSection = VoicePermissionsSectionView(
            statusProvider: voiceStatusProvider,
            requestHandler: voiceRequestHandler,
            emphasizesRequests: false,
            isAppActive: isApplicationActiveProvider
        )
        self.anomalyActionBar = AdaptiveButtonBar(buttons: [anomalyMoveButton, anomalyRevealButton])
        self.permissionActionBar = PermissionActionBar(
            extraButtons: [sandboxResumeButton, sandboxPostEventsButton, sandboxTestExpansionButton]
        )
        self.isTapRunningProvider = isTapRunningProvider
        self.isEngineEnabledProvider = isEngineEnabledProvider
        self.resumeEngineHandler = resumeEngineHandler
        self.runTestExpansionHandler = runTestExpansionHandler
        self.sandboxChipExpansionHandler = sandboxChipExpansionHandler
        self.openSettingsHandler = openSettingsHandler
        self.settingsDeepLinker = settingsDeepLinker
        self.relaunchHandler = relaunchHandler
        self.requestPermissionHandler = requestPermissionHandler
        self.bundleURLProvider = bundleURLProvider
        self.bundleInstallStateProvider = bundleInstallStateProvider
        self.siblingPathsProvider = siblingPathsProvider
        let sharedRelocationCoordinator = AppBundleRelocationCoordinator(
            bundleRelocator: bundleRelocator,
            relocateExecutor: relocateExecutor,
            relaunchURLHandler: relaunchURLHandler,
            replaceConfirmationPresenter: replaceConfirmationPresenter
        )
        self.relocationCoordinator = sharedRelocationCoordinator
        self.revealInFinderHandler = revealInFinderHandler
        self.requestSettleInterval = requestSettleInterval
        self.refreshCoordinator = refreshCoordinator
        self.accessibilityAnnouncementPoster = accessibilityAnnouncementPoster
        self.isTerminatingProvider = isTerminatingProvider
        self.closeSheetPresenter = closeSheetPresenter
        self.isVoiceOverEnabledProvider = isVoiceOverEnabledProvider
        self.voiceShortcutProvider = voiceShortcutProvider
        self.loginItemRow = SetupLoginItemRowView(controller: loginItem)
        self.openPreferencesHandler = openPreferencesHandler
        self.resetFlow = PermissionResetFlow(
            handler: resetHandler,
            stopEventTap: stopEventTap,
            relaunch: { relaunchHandler?() ?? AppRelauncher.relaunch() }
        )
        // The default helper reads the same snapshot seam as the wizard, not live TCC.
        let resolvedCompanion = dragCompanion ?? PermissionDragCompanionController(
            probe: permissionSnapshotProvider,
            bundleURLProvider: bundleURLProvider,
            revealInFinder: revealInFinderHandler,
            relocationCoordinator: sharedRelocationCoordinator
        )
        self.presentationCoordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: resolvedCompanion,
            workspaceNotificationCenter: workspaceNotificationCenter,
            isApplicationActiveProvider: isApplicationActiveProvider,
            requestSettleInterval: requestSettleInterval
        )
        let initialSnapshot = permissionSnapshotProvider()
        let initialInstallState = bundleInstallStateProvider?()
            ?? ProcessIdentity.classifyBundleInstallState(bundlePath: bundleURLProvider().path)
        let includeWelcome = Self.shouldIncludeWelcomeStep(
            bundleInstallState: initialInstallState,
            hasSiblings: !siblingPathsProvider().isEmpty
        )
        let initialStep = Self.nextActionableStep(
            after: nil,
            snapshot: initialSnapshot,
            includeWelcome: includeWelcome,
            skipInputMonitoring: ProcessIdentity.continuedWithoutInputMonitoring(defaults: defaults)
        )
        self.staleRecordEvidence = ProcessIdentity.consumeRelaunchedToApply(defaults: defaults)
            .intersection(PermissionRecoveryGuidancePolicy.deniedCoreKinds(in: initialSnapshot))
        self.lastObservedSnapshot = initialSnapshot
        self.step = initialStep
        self.skippedInputMonitoringAutomatically = !includeWelcome
            && initialStep == .accessibilityAndPost
            && initialSnapshot.canListenTap
        self.defaults = defaults
        self.onDeferred = onDeferred
        self.onFinished = onFinished
        super.init(nibName: nil, bundle: nil)
        presentationCoordinator.anchorScreenProvider = { [weak self] in
            self?.view.window?.screen
        }
        presentationCoordinator.onPermissionGranted = { [weak self] kind, snapshot in
            self?.handleDragCompanionPermissionGranted(kind: kind, snapshot: snapshot)
        }
        resetFlow.onRunningChanged = { [weak self] in self?.render() }
        resetFlow.onFailure = { [weak self] message in
            guard let self else { return }
            self.refreshCoordinator(false)
            self.setTransientHint(message, color: DevTypeTheme.redBright)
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
        if let sandboxTextObserver {
            NotificationCenter.default.removeObserver(sandboxTextObserver)
        }
        if let preferencesCloseObserver {
            NotificationCenter.default.removeObserver(preferencesCloseObserver)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let mainView = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })

        // MARK: Header + step indicator

        let header = DevTypeTheme.makeBrandHeader(
            title: loc.s("onboarding.title"),
            subtitle: loc.s("onboarding.subtitle"),
            logoSize: 38
        )
        mainView.addSubview(header)

        let pill = PillBadgeView(
            text: loc.s("onboarding.step", 1, Step.allCases.count),
            tint: DevTypeTheme.accent
        )
        stepPill = pill
        mainView.addSubview(pill)

        let progressBar = AccessibleStepProgressBar(maxSteps: Step.allCases.count)
        stepProgressBar = progressBar
        mainView.addSubview(progressBar)

        // MARK: Content card (scrollable — step text varies in length)

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        mainView.addSubview(scrollView)
        self.scrollView = scrollView

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = document

        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.06))
        card.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(card)
        let content = card.contentView

        titleLabel.dtBindFont(style: .title, weight: .bold)
        titleLabel.textColor = DevTypeTheme.textPrimary
        bodyLabel.dtBindFont(style: .footnote)
        bodyLabel.textColor = DevTypeTheme.textSecondary
        statusLabel.dtBindFont(style: .caption, weight: .semibold)
        statusLabel.textColor = DevTypeTheme.textSecondary

        // Recessed deferral/bypass strip — shown on Step 2 after an Input Monitoring attempt when
        // it is still denied, and on Step 3/4 after an Accessibility attempt when that is.
        limitedModeBanner.translatesAutoresizingMaskIntoConstraints = false
        limitedModeBanner.isHidden = true

        limitedModeIcon.image = DevTypeTheme.tintedSymbol(
            "info.circle",
            size: 15,
            weight: .medium,
            color: DevTypeTheme.statusOrange
        )
        limitedModeIcon.imageScaling = .scaleProportionallyDown
        limitedModeIcon.translatesAutoresizingMaskIntoConstraints = false
        limitedModeIcon.dtSetAccessibilityElement(false)

        limitedModeLabel.dtBindFont(style: .caption)
        limitedModeLabel.textColor = DevTypeTheme.textSecondary
        limitedModeLabel.translatesAutoresizingMaskIntoConstraints = false

        limitedModeActionButton.title = loc.s("onboarding.openHomeLimitedMode")
        limitedModeActionButton.target = self
        limitedModeActionButton.action = #selector(openHomeLimitedModeAction)
        limitedModeActionButton.controlSize = .small
        limitedModeActionButton.keyEquivalent = ""
        limitedModeActionButton.isHidden = true

        // Label and action share a vertical stack that detaches the hidden button, so the banner
        // sizes to the label alone whenever the action is not offered.
        let limitedModeContentStack = NSStackView(views: [limitedModeLabel, limitedModeActionButton])
        limitedModeContentStack.orientation = .vertical
        limitedModeContentStack.alignment = .leading
        limitedModeContentStack.spacing = 8
        limitedModeContentStack.detachesHiddenViews = true
        limitedModeContentStack.translatesAutoresizingMaskIntoConstraints = false

        limitedModeBanner.addSubview(limitedModeIcon)
        limitedModeBanner.addSubview(limitedModeContentStack)
        NSLayoutConstraint.activate([
            limitedModeIcon.topAnchor.constraint(equalTo: limitedModeBanner.topAnchor, constant: 10),
            limitedModeIcon.leadingAnchor.constraint(equalTo: limitedModeBanner.leadingAnchor, constant: 12),
            limitedModeIcon.widthAnchor.constraint(equalToConstant: 16),
            limitedModeIcon.heightAnchor.constraint(equalToConstant: 16),

            limitedModeContentStack.topAnchor.constraint(equalTo: limitedModeBanner.topAnchor, constant: 9),
            limitedModeContentStack.leadingAnchor.constraint(equalTo: limitedModeIcon.trailingAnchor, constant: 8),
            limitedModeContentStack.trailingAnchor.constraint(equalTo: limitedModeBanner.trailingAnchor, constant: -12),
            limitedModeContentStack.bottomAnchor.constraint(equalTo: limitedModeBanner.bottomAnchor, constant: -10),

            limitedModeLabel.widthAnchor.constraint(equalTo: limitedModeContentStack.widthAnchor),
            limitedModeActionButton.trailingAnchor.constraint(lessThanOrEqualTo: limitedModeContentStack.trailingAnchor)
        ])

        // Inline install-health banner — shown above Step 1 when an actual install anomaly is
        // detected (relocated app bundle, unpackaged binary, duplicate running copy, dual install,
        // or stale legacy process), with direct Move to Applications / Reveal in Finder actions.
        anomalyBanner.translatesAutoresizingMaskIntoConstraints = false
        anomalyBanner.isHidden = true

        anomalyLabel.dtBindFont(style: .caption, weight: .medium)
        anomalyLabel.textColor = DevTypeTheme.statusOrange
        anomalyLabel.translatesAutoresizingMaskIntoConstraints = false

        anomalyMoveButton.target = self
        anomalyMoveButton.action = #selector(moveToApplicationsAction)
        anomalyMoveButton.controlSize = .small
        anomalyMoveButton.keyEquivalent = ""
        anomalyMoveButton.isHidden = true

        anomalyRevealButton.target = self
        anomalyRevealButton.action = #selector(revealInFinderAction)
        anomalyRevealButton.controlSize = .small
        anomalyRevealButton.keyEquivalent = ""
        anomalyRevealButton.isHidden = true

        anomalyActionBar.isHidden = true

        let anomalyContentStack = NSStackView(views: [anomalyLabel, anomalyActionBar])
        anomalyContentStack.orientation = .vertical
        anomalyContentStack.alignment = .leading
        anomalyContentStack.spacing = 8
        anomalyContentStack.detachesHiddenViews = true
        anomalyContentStack.translatesAutoresizingMaskIntoConstraints = false

        anomalyBanner.addSubview(anomalyContentStack)
        NSLayoutConstraint.activate([
            anomalyContentStack.topAnchor.constraint(equalTo: anomalyBanner.topAnchor, constant: 9),
            anomalyContentStack.leadingAnchor.constraint(equalTo: anomalyBanner.leadingAnchor, constant: 12),
            anomalyContentStack.trailingAnchor.constraint(equalTo: anomalyBanner.trailingAnchor, constant: -12),
            anomalyContentStack.bottomAnchor.constraint(equalTo: anomalyBanner.bottomAnchor, constant: -9),

            anomalyLabel.widthAnchor.constraint(equalTo: anomalyContentStack.widthAnchor),
            anomalyActionBar.widthAnchor.constraint(equalTo: anomalyContentStack.widthAnchor)
        ])

        // Hairline separator + collapsed "Troubleshooting details" disclosure row.
        let troubleshootingSeparator = DevTypeTheme.makeHairline()

        troubleshootingDisclosureButton.targetView = identityBlock
        troubleshootingDisclosureButton.translatesAutoresizingMaskIntoConstraints = false

        // Technical identity & diagnostic readout inside a recessed inset block, collapsed by default.
        identityBlock.translatesAutoresizingMaskIntoConstraints = false
        identityBlock.isHidden = true

        identityLabel.dtBindFont(style: .micro, family: .monospaced)
        identityLabel.textColor = DevTypeTheme.accentBright
        identityLabel.translatesAutoresizingMaskIntoConstraints = false
        troubleshootingResetButton.target = self
        troubleshootingResetButton.action = #selector(resetFromTroubleshootingAction)
        troubleshootingResetButton.controlSize = .small
        troubleshootingResetButton.isHidden = true

        let identityStack = NSStackView(views: [identityLabel, troubleshootingResetButton])
        identityStack.orientation = .vertical
        identityStack.spacing = 10
        identityStack.detachesHiddenViews = true
        identityStack.translatesAutoresizingMaskIntoConstraints = false
        identityStack.fillWidth(except: [troubleshootingResetButton])
        identityBlock.addSubview(identityStack)

        NSLayoutConstraint.activate([
            identityStack.topAnchor.constraint(equalTo: identityBlock.topAnchor, constant: 10),
            identityStack.leadingAnchor.constraint(equalTo: identityBlock.leadingAnchor, constant: 12),
            identityStack.trailingAnchor.constraint(equalTo: identityBlock.trailingAnchor, constant: -12),
            identityStack.bottomAnchor.constraint(equalTo: identityBlock.bottomAnchor, constant: -10)
        ])

        for label in [titleLabel, bodyLabel, statusLabel, limitedModeLabel, anomalyLabel, identityLabel] {
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }

        // Compact inline live expansion sandbox shown on the Done step.
        setupSandboxContainer()
        setupVoiceContainer()
        setupLoginItemContainer()
        setupAccessibilityOptions()
        resetButton.target = self
        resetButton.action = #selector(resetPermissionsAction)
        resetButton.controlSize = .small
        resetButton.isHidden = true

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        bodyLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        let contentStack = NSStackView(views: [
            anomalyBanner,
            titleLabel,
            bodyLabel,
            sandboxContainer,
            statusLabel,
            resetButton,
            limitedModeBanner,
            textSizeRow,
            loginItemContainer,
            accessibilityOptionsButton,
            voiceContainer,
            troubleshootingSeparator,
            troubleshootingDisclosureButton,
            identityBlock
        ])
        contentStack.orientation = .vertical
        contentStack.spacing = 12
        contentStack.detachesHiddenViews = true
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.fillWidth(
            except: [troubleshootingDisclosureButton, resetButton, accessibilityOptionsButton]
        )
        content.addSubview(contentStack)

        updateTroubleshootingDisclosure()

        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            contentStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            contentStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            card.heightAnchor.constraint(equalTo: contentStack.heightAnchor, constant: 36),

            card.topAnchor.constraint(equalTo: document.topAnchor),
            card.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -20),
            card.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor)
        ])

        // MARK: Buttons

        let primary = CapsuleButton(
            title: loc.s("onboarding.continue"),
            style: .primary,
            target: self,
            action: #selector(primaryAction)
        )
        primaryButton = primary
        let secondary = CapsuleButton(
            title: loc.s("onboarding.openSettings"),
            style: .secondary,
            target: self,
            action: #selector(secondaryAction)
        )
        secondaryButton = secondary
        let utility = CapsuleButton(
            title: loc.s("onboarding.relaunch"),
            style: .secondary,
            target: self,
            action: #selector(utilityAction)
        )
        utilityButton = utility

        let back = CapsuleButton(
            title: loc.s("onboarding.back"),
            style: .secondary,
            target: self,
            action: #selector(backAction)
        )
        backButton = back

        // Return activates the step's main action; Escape is bound exclusively to cancelButton
        // ("Skip for now") on every step and never triggers relaunch or System Settings. Where
        // Finish leaves nothing to skip that button is hidden, and `mainView` handles Escape.
        primary.keyEquivalent = "\r"
        secondary.keyEquivalent = ""
        utility.keyEquivalent = ""
        back.keyEquivalent = ""
        cancelButton.keyEquivalent = "\u{1b}"

        cancelButton.target = self
        cancelButton.action = #selector(dismissOnboarding)
        cancelButton.isBordered = false
        cancelButton.dtBindFont(style: .caption)
        cancelButton.contentTintColor = DevTypeTheme.textTertiary
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        let buttonBar = AdaptiveButtonBar(
            leadingButtons: [back, cancelButton],
            trailingButtons: [utility, secondary, primary],
            horizontalSpacing: 8,
            groupSpacing: 12,
            rowSpacing: 8
        )
        footerButtonBar = buttonBar

        mainView.addSubview(buttonBar)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: mainView.topAnchor, constant: 44),
            header.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 22),
            header.trailingAnchor.constraint(lessThanOrEqualTo: pill.leadingAnchor, constant: -10),

            pill.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -22),
            pill.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            progressBar.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            progressBar.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 22),
            progressBar.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -22),

            scrollView.topAnchor.constraint(equalTo: progressBar.bottomAnchor, constant: 14),
            scrollView.leadingAnchor.constraint(equalTo: mainView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: mainView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: buttonBar.topAnchor, constant: -12),

            buttonBar.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 22),
            buttonBar.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -22),
            buttonBar.bottomAnchor.constraint(equalTo: mainView.bottomAnchor, constant: -16)
        ])

        mainView.onPerformKeyEquivalent = { [weak self] event in
            self?.handleEscape(event) ?? false
        }
        mainView.onDidMoveToWindow = { [weak self] window in
            guard let self else { return }
            if let window {
                self.attachFocusManager(to: window)
            } else {
                self.focusManager.detach()
            }
        }
        self.view = mainView
    }

    private func attachFocusManager(to window: NSWindow) {
        focusManager.attach(
            to: window,
            rootView: view,
            preferredInitialFirstResponder: { [weak self] in self?.primaryButton }
        )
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
        // Dual-install detection shells out to Spotlight — resolve it off-main and re-render
        // when it lands rather than blocking every render on it.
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
        presentationCoordinator.dismissImmediately()
        autoAdvancePausedStep = nil
        transientHint = nil
        didAttemptInputMonitoringRequest = false
        didAttemptAccessibilityRequest = false
        didAnnounceAccessibilityOptions = false
        lastAnnouncedStatus = nil
        lastAnnouncedStep = nil
        announcedControls = []
        lastScrolledStep = nil
        stillDeniedAfterRequest = []
        visitedSettingsKinds = []
        staleRecordEvidence = []
        loginItemRow.invalidate()
        showRevealInFinderOnWelcome = false
        let snapshot = permissionSnapshotProvider()
        let includeWelcome = Self.shouldIncludeWelcomeStep(
            bundleInstallState: currentBundleInstallState(),
            hasSiblings: !siblingPathsProvider().isEmpty
        )
        let initialStep = Self.nextActionableStep(
            after: nil,
            snapshot: snapshot,
            includeWelcome: includeWelcome,
            skipInputMonitoring: continuesWithoutInputMonitoring
        )
        lastObservedSnapshot = snapshot
        step = initialStep
        skippedInputMonitoringAutomatically = !includeWelcome
            && initialStep == .accessibilityAndPost
            && snapshot.canListenTap
        if isViewLoaded {
            render()
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if let window = view.window {
            attachFocusManager(to: window)
        }
        // Return should fire Continue the moment the window opens.
        view.window?.makeFirstResponder(primaryButton)
        PermissionCoordinator.shared.refresh(presentTapFailureAlert: false)
        render()
        startLiveRefresh()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        presentationCoordinator.dismissImmediately()
        settingsDeepLinker.cancelPendingOpen()
        stopLiveRefresh()
        cdHashWatchdog?.cancel()
        cdHashWatchdog = nil
    }

    /// Stops gating Finish on a hash that is never going to arrive. Setup can complete without
    /// one — `markOnboardingCompleted` simply stores no hash, and the next launch backfills it.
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
        // The hint described the state we just left; keeping it would contradict the
        // freshly rendered status line.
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
        let next = nextStep(after: step, snapshot: snapshot)
        guard next != step else { return false }
        DevTypeLog.permission.info(
            "[Permission] onboarding auto-advance \(String(describing: self.step), privacy: .public) → \(String(describing: next), privacy: .public)"
        )
        presentationCoordinator.cancelPendingSettle()
        presentationCoordinator.handlePermissionSnapshot(snapshot)
        transientHint = nil
        if step == .inputMonitoring && next == .accessibilityAndPost {
            skippedInputMonitoringAutomatically = false
        }
        step = next
        return true
    }

    private func currentBundleInstallState() -> BundleInstallState {
        bundleInstallStateProvider?()
            ?? ProcessIdentity.classifyBundleInstallState(bundlePath: bundleURLProvider().path)
    }

    /// The user chose to go on without Input Monitoring, in this launch or an earlier one.
    private var continuesWithoutInputMonitoring: Bool {
        ProcessIdentity.continuedWithoutInputMonitoring(defaults: defaults)
    }

    private func nextStep(after step: Step, snapshot: PermissionSnapshot) -> Step {
        Self.nextActionableStep(
            after: step,
            snapshot: snapshot,
            skipInputMonitoring: continuesWithoutInputMonitoring
        )
    }

    /// Fingerprint of everything `render()` branches on.
    private func currentRenderSignature(snapshot: PermissionSnapshot? = nil) -> String {
        let resolved = snapshot ?? permissionSnapshotProvider()
        return [
            String(step.rawValue),
            String(resolved.canListenTap),
            String(resolved.canUseAX),
            String(resolved.canPostEvents),
            voiceStatusProvider().signature,
            String(isTapRunningProvider()),
            String(isEngineEnabledProvider()),
            siblingPathsProvider().joined(separator: ","),
            String(cdHashLoadFinished),
            String(ProcessIdentity.shared.cachedDevelopmentBundlePresent),
            String(requestInFlight),
            String(didAttemptInputMonitoringRequest),
            String(didAttemptAccessibilityRequest),
            String(isRelocatingBundle),
            String(resetFlow.isRunning),
            String(showRevealInFinderOnWelcome)
        ].joined(separator: "|")
    }

    /// Called from AppDelegate when returning from System Settings.
    func refreshFromAppActivation() {
        DevTypeLog.permission.info("[Permission] onboarding refresh from app activation")
        // The user may be back from approving the login item in System Settings.
        loginItemRow.invalidate()
        let snapshot = permissionSnapshotProvider()
        noteReturnFromSettings(snapshot: snapshot)
        if presentationCoordinator.handleApplicationDidBecomeActive(snapshot: snapshot) {
            return
        }
        refreshCoordinator(!presentationCoordinator.isRequestInFlight)
        autoAdvanceIfGranted(using: snapshot)
        render()
    }

    /// Re-render in the selected app language without restarting setup or dropping request state.
    func refreshLocalization() {
        guard isViewLoaded else { return }
        if let window = view.window {
            DevTypeTheme.styleWindow(window, title: loc.s("window.setup"))
        }
        presentationCoordinator.refreshLocalization()
        transientHint = nil
        render()
    }

    private var currentActiveSteps: [Step] {
        let steps = Self.activeSteps(
            bundleInstallState: currentBundleInstallState(),
            hasSiblings: !siblingPathsProvider().isEmpty
        )
        if step == .welcome && !steps.contains(.welcome) {
            return Step.allCases
        }
        return steps
    }

    private var stepText: String {
        let activeSteps = currentActiveSteps
        return loc.s("onboarding.step", (activeSteps.firstIndex(of: step) ?? 0) + 1, activeSteps.count)
    }

    private func updateStepIndicator() {
        let activeSteps = currentActiveSteps
        let currentIndex = activeSteps.firstIndex(of: step) ?? 0
        stepPill?.update(text: stepText, tint: DevTypeTheme.accent)
        stepProgressBar?.update(activeStepCount: activeSteps.count, currentStepIndex: currentIndex)
    }

    private func updateTroubleshootingDisclosure() {
        troubleshootingDisclosureButton.refreshPresentation()
    }

    private func render() {
        assertMainThread()
        let snapshot = permissionSnapshotProvider()
        presentationCoordinator.handlePermissionSnapshot(snapshot)
        forgetGrantedPermissions(snapshot: snapshot)
        liveRefresh?.recordSignature(currentRenderSignature(snapshot: snapshot))
        updateStepIndicator()
        updateTroubleshootingDisclosure()

        let identity = ProcessIdentity.shared
        let appPath = bundleURLProvider().path
        let bundleInstallState = currentBundleInstallState()
        let siblings = siblingPathsProvider()
        let appsExists = FileManager.default.fileExists(atPath: ProcessIdentity.preferredInstalledAppPath)
        // Include on-disk `.build/DevType.app` even when that copy is not running. Read from the
        // async cache — resolving it here would spawn `mdfind` on the main thread on every render.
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
        // Quitting the other copy is the user's to do, so say where it is.
        let siblingNotice = siblings.first.map {
            loc.s("onboarding.welcome.siblingsAt", ($0 as NSString).abbreviatingWithTildeInPath)
        }
        let duplicateWarning = permissionCopy.duplicateProcessWarning(siblingPaths: siblings)
        let staleLegacyWarning = permissionCopy.staleLegacyBundleWarning(runningBundleIDs: runningIDs)

        // Technical identity and mismatch diagnostics live exclusively inside the collapsible
        // "Troubleshooting details" block so first-run users on clean installs never see raw
        // Bundle IDs, paths, CDHashes, or live preflight output by default.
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
        identityLabel.stringValue = identityLines.joined(separator: "\n")

        // Surface inline install-health status and remediation buttons when an install anomaly exists.
        let hasInstallAnomaly = unpackagedWarning != nil
            || relocatedWarning != nil
            || bundleInstallState == .relocatedAppBundle
            || dualInstallWarning != nil
            || duplicateWarning != nil
            || !siblings.isEmpty
            || staleLegacyWarning != nil
        anomalyBanner.isHidden = !hasInstallAnomaly
        anomalyMoveButton.isHidden = true
        anomalyRevealButton.isHidden = true
        if hasInstallAnomaly && step == .welcome {
            // Welcome already states the install state in its status line and owns the Move /
            // Reveal actions (secondary / utility buttons), so the banner keeps the concise notice
            // without a second set of remediation controls.
            anomalyLabel.stringValue = loc.s("onboarding.anomaly.notice")
            anomalyLabel.textColor = DevTypeTheme.statusOrange
        } else if hasInstallAnomaly {
            switch bundleInstallState {
            case .relocatedAppBundle:
                anomalyLabel.stringValue = loc.s("onboarding.welcome.relocated")
                anomalyLabel.textColor = DevTypeTheme.statusOrange
                anomalyMoveButton.title = isRelocatingBundle
                    ? loc.s("onboarding.welcome.movingToApplications")
                    : loc.s("onboarding.welcome.moveToApplications")
                anomalyMoveButton.isHidden = !isMoveToApplicationsOffered(bundleInstallState)
                anomalyMoveButton.isEnabled = !isRelocatingBundle
                anomalyRevealButton.title = loc.s("permission.dragCompanion.revealInFinder")
                anomalyRevealButton.isHidden = false
                anomalyRevealButton.isEnabled = !isRelocatingBundle
            case .unpackaged:
                anomalyLabel.stringValue = loc.s("onboarding.welcome.unpackaged")
                anomalyLabel.textColor = DevTypeTheme.redBright
                anomalyRevealButton.title = loc.s("permission.dragCompanion.revealInFinder")
                anomalyRevealButton.isHidden = false
                anomalyRevealButton.isEnabled = !isRelocatingBundle
            case .installedAtPreferredPath:
                if let siblingNotice {
                    anomalyLabel.stringValue = siblingNotice
                    anomalyLabel.textColor = DevTypeTheme.statusOrange
                    anomalyRevealButton.title = loc.s("onboarding.showOtherCopy")
                    anomalyRevealButton.isHidden = false
                    anomalyRevealButton.isEnabled = !isRelocatingBundle
                } else {
                    anomalyLabel.stringValue = loc.s("onboarding.anomaly.notice")
                    anomalyLabel.textColor = DevTypeTheme.statusOrange
                }
            }
        }
        anomalyActionBar.isHidden = anomalyMoveButton.isHidden && anomalyRevealButton.isHidden
        anomalyActionBar.invalidateLayout()

        guard let primaryButton, let secondaryButton, let utilityButton else { return }
        let isDone = (step == .done)
        sandboxContainer.isHidden = !isDone
        voiceContainer.isHidden = !isDone
        loginItemContainer.isHidden = !isDone
        // Before anything has to be read, whichever step that is. The other steps link to the same
        // options, so exactly one of the two is on screen.
        let activeSteps = currentActiveSteps
        textSizeRow.isHidden = isDone || step != activeSteps.first
        accessibilityOptionsButton.isHidden = !textSizeRow.isHidden
        accessibilityOptionsButton.title = loc.s("onboarding.accessibility.options")
        if isDone {
            voiceSection.refresh()
            renderVoiceSetup(canFinish: snapshot.canUseAX)
            loginItemRow.refresh(isInstalled: bundleInstallState == .installedAtPreferredPath)
        } else {
            loginItemRow.invalidate()
        }
        if !textSizeRow.isHidden {
            textSizeRow.refresh()
        }
        renderResetButton(snapshot: snapshot)
        if !isDone {
            hasPreparedDoneSandbox = false
            lastSandboxLiveListeningActive = nil
            lastSandboxPermissionSnapshot = nil
            sandboxChipFeedback = nil
        }
        secondaryButton.isHidden = false
        secondaryButton.isEnabled = !isRelocatingBundle
        utilityButton.isHidden = true
        utilityButton.isEnabled = !isRelocatingBundle
        utilityButton.keyEquivalent = ""
        cancelButton.isHidden = false
        cancelButton.title = loc.s("onboarding.skip")
        cancelButton.keyEquivalent = "\u{1b}"
        backButton?.title = loc.s("onboarding.back")
        primaryButton.isEnabled = !isRelocatingBundle
        // Hide Back on the first active step; `.done` refines visibility below once live listening is known.
        backButton?.isHidden = (step == activeSteps.first)
        limitedModeBanner.isHidden = true
        limitedModeActionButton.isHidden = true
        limitedModeActionButton.title = loc.s("onboarding.openHomeLimitedMode")
        limitedModeActionButton.action = #selector(openHomeLimitedModeAction)
        limitedModeActionButton.keyEquivalent = ""
        statusLabel.isHidden = false

        switch step {
        case .welcome:
            DevTypeLog.permission.debug("[Permission] onboarding step=welcome")
            titleLabel.stringValue = loc.s("onboarding.welcome.title")
            bodyLabel.stringValue = loc.s("onboarding.welcome.body")
            switch bundleInstallState {
            case .installedAtPreferredPath:
                if let siblingNotice {
                    statusLabel.stringValue = siblingNotice
                    statusLabel.textColor = DevTypeTheme.statusOrange
                    utilityButton.title = loc.s("onboarding.showOtherCopy")
                    utilityButton.isHidden = false
                } else {
                    statusLabel.stringValue = loc.s("onboarding.welcome.ok")
                    statusLabel.textColor = DevTypeTheme.greenStatus
                }
                secondaryButton.isHidden = true
            case .relocatedAppBundle:
                statusLabel.stringValue = loc.s("onboarding.welcome.relocated")
                statusLabel.textColor = DevTypeTheme.statusOrange
                secondaryButton.title = isRelocatingBundle
                    ? loc.s("onboarding.welcome.movingToApplications")
                    : loc.s("onboarding.welcome.moveToApplications")
                secondaryButton.isHidden = !isMoveToApplicationsOffered(bundleInstallState)
                secondaryButton.isEnabled = !isRelocatingBundle
                if showRevealInFinderOnWelcome {
                    utilityButton.title = loc.s("permission.dragCompanion.revealInFinder")
                    utilityButton.isHidden = false
                    utilityButton.isEnabled = !isRelocatingBundle
                }
            case .unpackaged:
                statusLabel.stringValue = loc.s("onboarding.welcome.unpackaged")
                statusLabel.textColor = DevTypeTheme.redBright
                secondaryButton.isHidden = true
            }
            lastStatusSummaryForVoiceOver = statusLabel.stringValue
            primaryButton.title = loc.s("onboarding.continue")
            primaryButton.isEnabled = !isRelocatingBundle

        case .inputMonitoring:
            DevTypeLog.permission.debug("[Permission] onboarding step=inputMonitoring")
            titleLabel.stringValue = loc.s("onboarding.im.title")
            bodyLabel.stringValue = loc.s("onboarding.im.body")
            if snapshot.canListenTap {
                statusLabel.stringValue = loc.s("onboarding.im.granted")
            } else {
                statusLabel.stringValue = loc.s("onboarding.im.missing")
            }
            statusLabel.textColor = snapshot.canListenTap ? DevTypeTheme.greenStatus : DevTypeTheme.redBright
            lastStatusSummaryForVoiceOver = statusLabel.stringValue
            let prefersSettings = prefersSettingsForInputMonitoring(snapshot: snapshot)
            if snapshot.canListenTap {
                primaryButton.title = loc.s("onboarding.continue")
            } else {
                primaryButton.title = loc.s(prefersSettings ? "onboarding.openSettings" : "onboarding.request")
            }
            secondaryButton.title = loc.s(prefersSettings ? "onboarding.request" : "onboarding.openSettings")
            secondaryButton.isHidden = false
            let requestButton = prefersSettings ? secondaryButton : primaryButton
            requestButton.isEnabled = !requestInFlight && !isRelocatingBundle
            if isInputMonitoringBypassOfferAvailable(snapshot: snapshot) {
                limitedModeLabel.stringValue = loc.s("onboarding.im.blocked")
                limitedModeActionButton.title = loc.s("onboarding.continueWithoutListen")
                limitedModeActionButton.action = #selector(continueWithoutInputMonitoringAction)
                limitedModeBanner.isHidden = false
                limitedModeActionButton.isHidden = false
                limitedModeActionButton.isEnabled = !isRelocatingBundle
            }
            if !snapshot.canListenTap {
                utilityButton.title = loc.s("onboarding.relaunch")
                utilityButton.isHidden = false
                utilityButton.isEnabled = !isRelocatingBundle
            }

        case .accessibilityAndPost:
            DevTypeLog.permission.debug("[Permission] onboarding step=accessibilityAndPost")
            titleLabel.stringValue = loc.s("onboarding.ax.title")
            bodyLabel.stringValue = loc.s("onboarding.ax.body")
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
            statusLabel.stringValue = statusLines.joined(separator: "\n")
            statusLabel.textColor = snapshot.canUseAX
                ? DevTypeTheme.greenStatus : DevTypeTheme.redBright
            lastStatusSummaryForVoiceOver = statusLabel.stringValue
            if !snapshot.canUseAX {
                primaryButton.title = loc.s("onboarding.requestAccessibility")
            } else if !snapshot.canPostEvents {
                // Allow advance without Post (basic mode).
                primaryButton.title = loc.s("onboarding.continueAXOnly")
            } else {
                primaryButton.title = loc.s("onboarding.continue")
            }
            primaryButton.isEnabled = !requestInFlight
            secondaryButton.title = snapshot.canUseAX && !snapshot.canPostEvents
                ? loc.s("onboarding.requestPostEvents")
                : loc.s("onboarding.openAccessibility")
            secondaryButton.isEnabled = !requestInFlight
            secondaryButton.isHidden = false
            if isLimitedModeOfferAvailable(snapshot: snapshot) {
                limitedModeLabel.stringValue = loc.s("onboarding.ax.limitedModeNote")
                limitedModeBanner.isHidden = false
                limitedModeActionButton.isHidden = false
                limitedModeActionButton.isEnabled = true
            }
            if !snapshot.canUseAX || !snapshot.canPostEvents {
                utilityButton.title = loc.s("onboarding.relaunch")
                utilityButton.isHidden = false
            }

        case .done:
            DevTypeLog.permission.debug("[Permission] onboarding step=done")
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: false)
            let tap = isTapRunningProvider()
            let canFinish = ProcessIdentity.canFinishOnboarding(
                canListenTap: snapshot.canListenTap,
                tapRunning: tap,
                canUseAX: snapshot.canUseAX,
                cdHash: cdHash,
                cdHashLoadFinished: cdHashLoadFinished
            )
            let doneState = DoneState(
                snapshot: snapshot,
                isTapRunning: tap,
                isEngineEnabled: isEngineEnabledProvider()
            )
            // Keep Back visible on `.done` whenever required/recommended permissions or live
            // listening are incomplete so users always have a secondary escape hatch.
            backButton?.isHidden = doneState == .ready
            // Skip beside an enabled Finish would record a complete setup as put off.
            cancelButton.isHidden = canFinish
            var doneLines: [String]
            switch doneState {
            case .accessibilityMissing:
                titleLabel.stringValue = loc.s("onboarding.done.title.blocked")
                bodyLabel.stringValue = loc.s("onboarding.done.body.blocked")
                doneLines = [
                    loc.s("onboarding.done.summary.missingRequired"),
                    loc.s("onboarding.done.blockedAX")
                ]
            case .inputMonitoringOff:
                titleLabel.stringValue = loc.s("onboarding.done.title.partial")
                bodyLabel.stringValue = loc.s("onboarding.done.body.partial")
                doneLines = [loc.s("onboarding.done.summary.textOnly"), loc.s("onboarding.done.incomplete")]
            case .paused:
                titleLabel.stringValue = loc.s("onboarding.done.title.partial")
                bodyLabel.stringValue = loc.s("onboarding.done.body.paused")
                doneLines = [loc.s("onboarding.done.summary.paused")]
            case .listenerStopped:
                titleLabel.stringValue = loc.s("onboarding.done.title.partial")
                bodyLabel.stringValue = loc.s("onboarding.done.body.stopped")
                doneLines = [loc.s("onboarding.done.summary.stopped")]
            case .ready:
                titleLabel.stringValue = loc.s("onboarding.done.title")
                bodyLabel.stringValue = loc.s("onboarding.done.body.ready")
                doneLines = [
                    loc.s(snapshot.canPostEvents
                        ? "onboarding.done.summary.allReady"
                        : "onboarding.done.summary.readyOptional")
                ]
            }
            if snapshot.canUseAX, !snapshot.canPostEvents {
                doneLines.append(loc.s("onboarding.done.axOnly"))
            }
            prepareDoneSandboxIfNeeded(liveListeningActive: doneState == .ready)
            refreshSandboxState(snapshot: snapshot, state: doneState)
            statusLabel.stringValue = doneLines.joined(separator: "\n")
            switch doneState {
            case .accessibilityMissing:
                statusLabel.textColor = DevTypeTheme.redBright
            case .ready where snapshot.canPostEvents:
                statusLabel.textColor = DevTypeTheme.greenStatus
            default:
                statusLabel.textColor = DevTypeTheme.statusOrange
            }
            lastStatusSummaryForVoiceOver = statusLabel.stringValue
            primaryButton.title = loc.s("onboarding.finish")
            primaryButton.isEnabled = canFinish
            secondaryButton.title = loc.s("onboarding.testExpansion")
            // Single Test Expansion owner on Step 4: hide Test Expansion whenever Accessibility is
            // missing, and hide the footer button whenever the sandbox card already shows it.
            secondaryButton.isHidden = !snapshot.canUseAX || !sandboxTestExpansionButton.isHidden
            // Limited Mode lives inside its banner (as on Step 3) so it never takes the footer
            // utility slot away from Relaunch / Request Post Events.
            if isLimitedModeOfferAvailable(snapshot: snapshot) {
                limitedModeLabel.stringValue = loc.s("onboarding.ax.limitedModeNote")
                limitedModeBanner.isHidden = false
                limitedModeActionButton.isHidden = false
                limitedModeActionButton.isEnabled = true
            }
            switch doneState {
            case .ready:
                utilityButton.title = loc.s("onboarding.requestPostEvents")
                utilityButton.isEnabled = !requestInFlight
                utilityButton.isHidden = snapshot.canPostEvents
            case .paused:
                // The pause is saved, so a relaunch would come back paused.
                utilityButton.isHidden = true
            case .accessibilityMissing, .inputMonitoringOff, .listenerStopped:
                utilityButton.title = loc.s("onboarding.relaunch")
                utilityButton.isHidden = false
            }
        }

        // Re-applied after the step branch, which owns `statusLabel` outright.
        if let transientHint {
            statusLabel.isHidden = false
            statusLabel.stringValue = statusLabel.stringValue.isEmpty
                ? transientHint.text
                : statusLabel.stringValue + "\n" + transientHint.text
            statusLabel.textColor = transientHint.color
            lastStatusSummaryForVoiceOver = lastStatusSummaryForVoiceOver.isEmpty
                ? transientHint.text
                : lastStatusSummaryForVoiceOver + ". " + transientHint.text
        }
        footerButtonBar?.invalidateLayout()
        scrollToTopIfStepChanged()
        announceStatusIfNeeded()
    }

    /// All steps share one scroll view, so a new step would open where the last one was left.
    private func scrollToTopIfStepChanged() {
        guard step != lastScrolledStep, let scrollView, view.window != nil else { return }
        lastScrolledStep = step
        view.layoutSubtreeIfNeeded()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// The extra controls now on the page, with what VoiceOver should say about each.
    private func offeredControls() -> [(control: OfferedControl, text: String)] {
        var controls: [(control: OfferedControl, text: String)] = []
        if !limitedModeBanner.isHidden {
            controls.append((
                step == .inputMonitoring ? .bypass : .limitedMode,
                "\(limitedModeLabel.stringValue) \(limitedModeActionButton.title)."
            ))
        }
        if !resetButton.isHidden {
            controls.append((.reset, loc.s("onboarding.reset.available", resetButton.title)))
        }
        return controls
    }

    /// VoiceOver gets nothing from a label whose text is swapped in place, so a new step is
    /// announced in full, and after that the status whenever it changes. Controls that turn up in
    /// the card are named once each. They stay out of the comparison: a banner that hides during a
    /// second request is not news.
    private func announceStatusIfNeeded() {
        let summary = lastStatusSummaryForVoiceOver.isEmpty
            ? statusLabel.stringValue
            : lastStatusSummaryForVoiceOver
        let isNewStep = step != lastAnnouncedStep
        let newControls = offeredControls().filter { isNewStep || !announcedControls.contains($0.control) }
        guard isNewStep || summary != lastAnnouncedStatus || !newControls.isEmpty else { return }
        guard let window = view.window,
              window.isVisible,
              presentationCoordinator.isApplicationActive else {
            return
        }
        // Do not consume the announcement while the controller is still being laid out, hidden,
        // or backgrounded behind a macOS permission dialog or System Settings. `viewDidAppear`
        // and `refreshFromAppActivation` render again; retaining the pending value lets VoiceOver
        // hear the updated state once DevType is active again.
        var parts: [String] = []
        if isNewStep {
            announcedControls = []
            parts.append("\(stepText). \(titleLabel.stringValue). \(bodyLabel.stringValue)")
        }
        if isNewStep || summary != lastAnnouncedStatus {
            parts.append(summary)
        }
        parts += newControls.map { $0.text }
        lastAnnouncedStep = step
        lastAnnouncedStatus = summary
        announcedControls.formUnion(newControls.map { $0.control })
        if !didAnnounceAccessibilityOptions, isVoiceOverEnabledProvider() {
            didAnnounceAccessibilityOptions = true
            parts.append(loc.s("onboarding.accessibility.voiceOverHint"))
        }
        accessibilityAnnouncementPoster(window, parts.joined(separator: " "))
    }

    /// Shows advice that survives the next `render()`.
    private func setTransientHint(_ text: String, color: NSColor) {
        transientHint = (text, color)
        render()
        // The advice sits near the top of the card, and the button that led here may be far below.
        guard isViewLoaded, view.window != nil else { return }
        view.layoutSubtreeIfNeeded()
        statusLabel.scrollToVisible(statusLabel.bounds)
    }

    @objc private func backAction() {
        let activeSteps = currentActiveSteps
        guard let currentIndex = activeSteps.firstIndex(of: step),
              currentIndex > 0 else { return }
        let previous = activeSteps[currentIndex - 1]
        DevTypeLog.permission.info(
            "[Permission] onboarding back \(String(describing: self.step), privacy: .public) → \(String(describing: previous), privacy: .public)"
        )
        presentationCoordinator.dismissImmediately()
        transientHint = nil
        autoAdvancePausedStep = previous
        lastObservedSnapshot = permissionSnapshotProvider()
        step = previous
        render()
    }

    func handleActivatedApplication(bundleIdentifier: String) {
        presentationCoordinator.handleActivatedApplication(bundleIdentifier: bundleIdentifier)
    }

    /// Runs a TCC request and delegates single-flight, focus-aware settle tracking to
    /// `presentationCoordinator`.
    ///
    /// Single-flight matters here: each settle ends in
    /// `refresh(presentTapFailureAlert: true)`, so N stacked settles meant N modal Tap Failed
    /// alerts queued in front of the wizard from nothing worse than an impatient double-click.
    private func performRequest(
        kind: PermissionKind,
        logLabel: String,
        request: () -> Void,
        stillMissingHint: @escaping () -> String
    ) {
        guard !presentationCoordinator.isRequestInFlight, !isRelocatingBundle else {
            DevTypeLog.permission.debug(
                "[Permission] onboarding request blocked (inFlight=\(self.requestInFlight), relocating=\(self.isRelocatingBundle)) — ignoring \(logLabel, privacy: .public)"
            )
            return
        }
        DevTypeLog.permission.info("[Permission] onboarding Request \(logLabel, privacy: .public)")
        transientHint = nil
        presentationCoordinator.beginRequest(for: kind)
        presentationCoordinator.scheduleRequestSettle(
            for: kind,
            snapshotProvider: permissionSnapshotProvider
        ) { [weak self] outcome in
            self?.handleRequestSettleOutcome(
                outcome,
                logLabel: logLabel,
                stillMissingHint: stillMissingHint
            )
        }
        request()
        render()
    }

    private func handleRequestSettleOutcome(
        _ outcome: PermissionRequestPresentationCoordinator.SettleOutcome,
        logLabel: String,
        stillMissingHint: () -> String
    ) {
        switch outcome {
        case .stillMissing(let kind, _):
            stillDeniedAfterRequest.insert(kind)
            DevTypeLog.permission.notice(
                "[Permission] onboarding \(logLabel, privacy: .public) still denied \(self.requestSettleInterval, privacy: .public)s after request"
            )
            setTransientHint(stillMissingHint(), color: DevTypeTheme.statusOrange)
        case .granted(_, let snapshot):
            autoAdvanceIfGranted(using: snapshot)
            render()
        }
        refreshCoordinator(true)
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
            stillMissingHint: { [loc] in loc.s("onboarding.ax.stillMissing") }
        )
    }

    /// Post Events is the one optional capability and has no Settings list of its own, so the
    /// only remedy is re-Requesting — which makes it the easiest button to hammer.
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
        guard !isRelocatingBundle else { return }
        let snapshot = permissionSnapshotProvider()
        autoAdvancePausedStep = nil
        switch step {
        case .welcome:
            let next = nextStep(after: .welcome, snapshot: snapshot)
            skippedInputMonitoringAutomatically = (next == .accessibilityAndPost && snapshot.canListenTap)
            step = next
            lastObservedSnapshot = snapshot
        case .inputMonitoring:
            if snapshot.canListenTap {
                skippedInputMonitoringAutomatically = false
                step = Self.nextActionableStep(after: .inputMonitoring, snapshot: snapshot)
                lastObservedSnapshot = snapshot
            } else {
                if prefersSettingsForInputMonitoring(snapshot: snapshot) {
                    presentOpenSettings(for: .inputMonitoring)
                } else {
                    requestInputMonitoring()
                }
                return
            }
        case .accessibilityAndPost:
            if !snapshot.canUseAX {
                requestAccessibility()
                return
            }
            // AX granted — advance even without Post (degraded AX-only).
            step = Self.nextActionableStep(after: .accessibilityAndPost, snapshot: snapshot)
            lastObservedSnapshot = snapshot
        case .done:
            finishSetup()
            return
        }
        // Only reached on a successful step transition — the previous step's advice no longer
        // describes what is on screen.
        presentationCoordinator.dismissImmediately()
        transientHint = nil
        render()
        PermissionCoordinator.shared.refresh()
    }

    /// Records Setup as complete and closes the window, or explains on screen why it cannot yet.
    @discardableResult
    private func finishSetup() -> Bool {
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
            return false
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
        return true
    }

    @objc private func secondaryAction() {
        guard !isRelocatingBundle else { return }
        let snapshot = permissionSnapshotProvider()
        switch step {
        case .inputMonitoring:
            if prefersSettingsForInputMonitoring(snapshot: snapshot) {
                requestInputMonitoring()
            } else {
                presentOpenSettings(for: .inputMonitoring)
            }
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

    /// In-app Test Expansion: real inject into a controlled NSTextView lab.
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

    /// macOS shows this prompt only once, so after a request that stayed denied Open Settings
    /// becomes the main button and Request the second one. Titles and actions both ask here.
    private func prefersSettingsForInputMonitoring(snapshot: PermissionSnapshot) -> Bool {
        !snapshot.canListenTap && stillDeniedAfterRequest.contains(.inputMonitoring)
    }

    /// The Input Monitoring bypass (banner + "Continue without Input Monitoring") is offered on
    /// Step 2 once a Request or Open Settings attempt left it denied, or at once to a user who
    /// already chose it, and only while no request is settling.
    private func isInputMonitoringBypassOfferAvailable(snapshot: PermissionSnapshot) -> Bool {
        !snapshot.canListenTap
            && ProcessIdentity.canAdvanceFromInputMonitoring(
                canListenTap: false,
                didAttemptRequest: didAttemptInputMonitoringRequest || continuesWithoutInputMonitoring
            )
            && !requestInFlight
    }

    @objc private func continueWithoutInputMonitoringAction() {
        guard !isRelocatingBundle else { return }
        let snapshot = permissionSnapshotProvider()
        guard step == .inputMonitoring,
              isInputMonitoringBypassOfferAvailable(snapshot: snapshot) else {
            return
        }
        DevTypeLog.permission.notice(
            "[Permission] onboarding advancing past Input Monitoring without a grant (request already attempted)"
        )
        ProcessIdentity.setContinuedWithoutInputMonitoring(true, defaults: defaults)
        autoAdvancePausedStep = nil
        skippedInputMonitoringAutomatically = false
        step = Self.nextActionableStep(after: .inputMonitoring, snapshot: snapshot)
        lastObservedSnapshot = snapshot
        presentationCoordinator.dismissImmediately()
        transientHint = nil
        render()
        PermissionCoordinator.shared.refresh()
    }

    /// The limited-mode deferral (banner + "Open Home (Limited Mode)") is offered on Step 3 only
    /// once an Accessibility request was attempted and stayed denied, and only
    /// while no request is settling: a settling request can still auto-advance the wizard, so the
    /// offer would flash and vanish.
    private func isLimitedModeOfferAvailable(snapshot: PermissionSnapshot) -> Bool {
        !snapshot.canUseAX && didAttemptAccessibilityRequest && !requestInFlight
    }

    /// Escape, where the button that normally owns it is hidden. The try-it box clears itself
    /// first, in `control(_:textView:doCommandBy:)`.
    private func handleEscape(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.charactersIgnoringModifiers == "\u{1b}",
              event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]),
              cancelButton.isHidden,
              cancelButton.isEnabled else { return false }
        if let editor = sandboxField.currentEditor(), !editor.string.isEmpty { return false }
        dismissOnboarding()
        return true
    }

    @objc private func dismissOnboarding() {
        // Nothing is left to put off, so do not record a complete setup as incomplete.
        if step == .done, permissionSnapshotProvider().canUseAX, finishSetup() { return }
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
        // Explicit deferral never reports formal wizard completion (`canFinishOnboarding`).
        onFinished(false)
        closeWindowProgrammatically()
    }

    private func closeOnboardingToMenuBar() {
        DevTypeLog.permission.info(
            "[Permission] onboarding closed to menu bar (source=windowCloseSheet)"
        )
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        // `onDeferred` opens Preferences on the Home tab after close and must not run for menu bar dismissal.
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
        guard !isRelocatingBundle else { return }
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
            switch currentDoneState(snapshot: snapshot) {
            case .ready:
                if !snapshot.canPostEvents {
                    requestPostEvents()
                }
            case .paused:
                break
            case .accessibilityMissing, .inputMonitoringOff, .listenerStopped:
                relaunchApp()
            }
        case .welcome:
            switch currentBundleInstallState() {
            case .relocatedAppBundle where showRevealInFinderOnWelcome:
                revealInFinderAction()
            case .installedAtPreferredPath where !siblingPathsProvider().isEmpty:
                revealInFinderAction()
            default:
                break
            }
        }
    }

    @objc private func moveToApplicationsAction() {
        if isMoveToApplicationsOffered(currentBundleInstallState()) {
            moveToApplicationsAndRelaunch()
        }
    }

    @objc private func revealInFinderAction() {
        guard !isRelocatingBundle else { return }
        // This copy is where it belongs, so the one to look at is the other one.
        if currentBundleInstallState() == .installedAtPreferredPath, let other = siblingPathsProvider().first {
            revealInFinderHandler(URL(fileURLWithPath: other))
            return
        }
        revealInFinderHandler(bundleURLProvider())
    }

    // MARK: - Inline Live Expansion Sandbox

    private func setupVoiceContainer() {
        voiceContainer.translatesAutoresizingMaskIntoConstraints = false
        voiceContainer.isHidden = true
        voiceSection.onOpenSettings = { [weak self] kind in self?.openVoiceSettings(for: kind) }
        voiceSection.onRequestFinished = { [weak self] message in
            guard let self, let window = self.view.window else { return }
            self.accessibilityAnnouncementPoster(window, message)
        }
        voiceSection.onStatusChanged = { [weak self] message in
            guard let self, let window = self.view.window else { return }
            self.accessibilityAnnouncementPoster(window, message)
        }
        voiceShortcutLabel.dtBindFont(style: .caption2)
        voiceShortcutLabel.textColor = DevTypeTheme.textSecondary
        voiceShortcutLabel.translatesAutoresizingMaskIntoConstraints = false
        setUpVoiceButton.target = self
        setUpVoiceButton.action = #selector(setUpVoiceAction)
        setUpVoiceButton.controlSize = .small
        voiceContainer.addSubview(voiceSection)
        voiceContainer.addSubview(voiceShortcutLabel)
        voiceContainer.addSubview(setUpVoiceButton)
        NSLayoutConstraint.activate([
            voiceSection.topAnchor.constraint(equalTo: voiceContainer.topAnchor, constant: 10),
            voiceSection.leadingAnchor.constraint(equalTo: voiceContainer.leadingAnchor, constant: 12),
            voiceSection.trailingAnchor.constraint(equalTo: voiceContainer.trailingAnchor, constant: -12),

            voiceShortcutLabel.topAnchor.constraint(equalTo: voiceSection.bottomAnchor, constant: 14),
            voiceShortcutLabel.leadingAnchor.constraint(equalTo: voiceSection.leadingAnchor),
            voiceShortcutLabel.trailingAnchor.constraint(equalTo: voiceSection.trailingAnchor),

            setUpVoiceButton.topAnchor.constraint(equalTo: voiceShortcutLabel.bottomAnchor, constant: 8),
            setUpVoiceButton.leadingAnchor.constraint(equalTo: voiceSection.leadingAnchor),
            setUpVoiceButton.trailingAnchor.constraint(lessThanOrEqualTo: voiceSection.trailingAnchor),
            setUpVoiceButton.bottomAnchor.constraint(equalTo: voiceContainer.bottomAnchor, constant: -12)
        ])
    }

    private func renderVoiceSetup(canFinish: Bool) {
        voiceShortcutLabel.stringValue = voiceShortcutProvider()
            .map { loc.s("onboarding.voice.shortcut", $0.displayString) }
            ?? loc.s("onboarding.voice.noShortcut")
        // Either way this closes Setup, so the title says so.
        setUpVoiceButton.title = loc.s(canFinish ? "onboarding.voice.setUp" : "onboarding.voice.setUpLater")
        setUpVoiceButton.isEnabled = !isRelocatingBundle
    }

    /// Voice has more to choose than fits in Setup, so this ends Setup and continues in
    /// Preferences. Without Accessibility there is nothing to finish, and Setup is put off as
    /// Skip would.
    @objc private func setUpVoiceAction() {
        guard !isRelocatingBundle else { return }
        if permissionSnapshotProvider().canUseAX {
            guard finishSetup() else { return }
        } else {
            deferOnboardingToHome(source: "setUpVoice")
        }
        // Closing Setup queues opening Home, possibly one main-queue turn later. Two turns put
        // Voice after it.
        DispatchQueue.main.async { [openPreferencesHandler] in
            DispatchQueue.main.async {
                if let openPreferencesHandler {
                    openPreferencesHandler(.voice)
                } else {
                    (NSApp.delegate as? AppDelegate)?.openPreferences(nil, tab: .voice)
                }
            }
        }
    }

    private func setupLoginItemContainer() {
        loginItemContainer.translatesAutoresizingMaskIntoConstraints = false
        loginItemContainer.isHidden = true
        loginItemRow.onAnnounce = { [weak self] message in
            guard let self, let window = self.view.window else { return }
            self.accessibilityAnnouncementPoster(window, message)
        }
        loginItemContainer.addSubview(loginItemRow)
        NSLayoutConstraint.activate([
            loginItemRow.topAnchor.constraint(equalTo: loginItemContainer.topAnchor, constant: 10),
            loginItemRow.leadingAnchor.constraint(equalTo: loginItemContainer.leadingAnchor, constant: 12),
            loginItemRow.trailingAnchor.constraint(equalTo: loginItemContainer.trailingAnchor, constant: -12),
            loginItemRow.bottomAnchor.constraint(equalTo: loginItemContainer.bottomAnchor, constant: -12)
        ])
    }

    // MARK: - Accessibility options

    private func setupAccessibilityOptions() {
        textSizeRow.isHidden = true
        textSizeRow.onOpenOptions = { [weak self] in self?.openAccessibilityOptions() }
        accessibilityOptionsButton.target = self
        accessibilityOptionsButton.action = #selector(openAccessibilityOptions)
        accessibilityOptionsButton.isBordered = false
        accessibilityOptionsButton.dtBindFont(style: .caption)
        accessibilityOptionsButton.contentTintColor = DevTypeTheme.accentBright
        accessibilityOptionsButton.translatesAutoresizingMaskIntoConstraints = false
        accessibilityOptionsButton.isHidden = true
    }

    /// Opens Preferences beside Setup, which stays where it is and comes back to the front when
    /// Preferences closes.
    @objc private func openAccessibilityOptions() {
        if let openPreferencesHandler {
            openPreferencesHandler(.accessibility)
            return
        }
        (NSApp.delegate as? AppDelegate)?.openPreferences(nil, tab: .accessibility)
        guard preferencesCloseObserver == nil,
              let preferencesWindow = PreferencesWindowController.shared.visibleWindow else { return }
        preferencesCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: preferencesWindow,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                self?.returnToFrontAfterPreferences()
            }
        }
    }

    private func returnToFrontAfterPreferences() {
        if let preferencesCloseObserver {
            NotificationCenter.default.removeObserver(preferencesCloseObserver)
            self.preferencesCloseObserver = nil
        }
        guard let window = view.window, window.isVisible else { return }
        textSizeRow.refresh()
        WindowOrdering.makeKeyAndOrderFront(window, context: "Onboarding")
    }

    // MARK: - Reset permissions

    /// Coming back from System Settings with the permission still denied is the first real sign
    /// that an old saved entry may be in the way.
    private func noteReturnFromSettings(snapshot: PermissionSnapshot) {
        noteSettingsVisitFromPrompt()
        let stillDenied = visitedSettingsKinds
            .intersection(PermissionRecoveryGuidancePolicy.deniedCoreKinds(in: snapshot))
        staleRecordEvidence.formUnion(stillDenied)
        visitedSettingsKinds = []
        // Recovery recommends a relaunch on the same evidence, wherever the request was made.
        PermissionCoordinator.shared.noteStillDeniedAfterSettings(stillDenied)
    }

    /// The macOS prompt can lead to System Settings too, without the Open Settings button.
    private func noteSettingsVisitFromPrompt() {
        switch presentationCoordinator.state {
        case .presentingCompanion(let kind), .suspended(let kind):
            visitedSettingsKinds.insert(kind)
        case .idle, .awaitingSettings, .confirmingGrant:
            break
        }
    }

    /// Called while DevType quits. macOS can quit and reopen it from System Settings, and a
    /// permission that is still off after that is the same sign as one that stays off on return.
    func noteTermination() {
        noteSettingsVisitFromPrompt()
        // Setup's own Relaunch button has already recorded what it is meant to apply.
        guard !visitedSettingsKinds.isEmpty,
              defaults.object(forKey: ProcessIdentity.relaunchedToApplyDefaultsKey) == nil else { return }
        ProcessIdentity.markRelaunchedToApply(visitedSettingsKinds, defaults: defaults)
    }

    /// What was held against a permission ends once it is granted.
    private func forgetGrantedPermissions(snapshot: PermissionSnapshot) {
        let denied = PermissionRecoveryGuidancePolicy.deniedCoreKinds(in: snapshot)
        stillDeniedAfterRequest.formIntersection(denied)
        staleRecordEvidence.formIntersection(denied)
        if snapshot.canListenTap, continuesWithoutInputMonitoring {
            ProcessIdentity.setContinuedWithoutInputMonitoring(false, defaults: defaults)
        }
    }

    /// Permissions for which an old saved entry is a likely cause.
    private func likelyStaleKinds() -> Set<PermissionKind> {
        let identity = ProcessIdentity.shared
        let identityChanged = ProcessIdentity.shouldReOnboardForIdentityChange(
            defaults: defaults,
            currentCDHash: identity.cachedCodeDirectoryHash,
            currentPath: identity.bundlePath,
            currentDesignatedRequirement: identity.cachedDesignatedRequirementString
        )
        return identityChanged ? Set(PermissionKind.allCases) : staleRecordEvidence
    }

    /// The denied permissions this step is about.
    private func resettableKinds(snapshot: PermissionSnapshot) -> Set<PermissionKind> {
        let denied = PermissionRecoveryGuidancePolicy.deniedCoreKinds(in: snapshot)
        switch step {
        case .welcome: return []
        case .inputMonitoring: return denied.intersection([.inputMonitoring])
        case .accessibilityAndPost: return denied.intersection([.accessibility, .postEvent])
        case .done: return denied
        }
    }

    private func renderResetButton(snapshot: PermissionSnapshot) {
        for button in [resetButton, troubleshootingResetButton] {
            button.title = loc.s("permission.reset.button")
            button.toolTip = loc.s("permission.reset.help")
            button.setAccessibilityHelp(loc.s("permission.reset.help"))
            button.isEnabled = !resetFlow.isRunning && !isRelocatingBundle
        }
        let kinds = resettableKinds(snapshot: snapshot)
        let isOffered = resetFlow.isAvailable && !requestInFlight && !kinds.isEmpty
        let isLikelyNeeded = !kinds.isDisjoint(with: likelyStaleKinds())
        resetButton.isHidden = !isOffered || !isLikelyNeeded
        // Until then it stays with the technical details, so a new user is not steered to it.
        troubleshootingResetButton.isHidden = !isOffered || isLikelyNeeded
    }

    @objc private func resetPermissionsAction() {
        startReset(resettableKinds(snapshot: permissionSnapshotProvider()).intersection(likelyStaleKinds()))
    }

    @objc private func resetFromTroubleshootingAction() {
        startReset(resettableKinds(snapshot: permissionSnapshotProvider()))
    }

    private func startReset(_ kinds: Set<PermissionKind>) {
        guard !requestInFlight, !isRelocatingBundle else { return }
        resetFlow.start(kinds: kinds, window: view.window)
    }

    private func openVoiceSettings(for kind: PermissionKind) {
        if let openSettingsHandler {
            openSettingsHandler(kind)
            return
        }
        settingsDeepLinker.open(for: kind) { [weak self] result in
            guard let self, !result.didOpen else { return }
            self.setTransientHint(
                self.permissionCopy.settingsOpenFailureMessage(for: kind),
                color: DevTypeTheme.statusOrange
            )
        }
    }

    private func setupSandboxContainer() {
        sandboxContainer.translatesAutoresizingMaskIntoConstraints = false
        sandboxContainer.isHidden = true

        sandboxTitleLabel.dtBindFont(style: .callout, weight: .semibold)
        sandboxTitleLabel.textColor = DevTypeTheme.textPrimary
        sandboxTitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let checkImage = DevTypeTheme.tintedSymbol(
            "checkmark.circle.fill",
            size: 13,
            weight: .semibold,
            color: DevTypeTheme.statusGreen
        ) ?? NSImage()
        let checkIcon = NSImageView(image: checkImage)
        checkIcon.translatesAutoresizingMaskIntoConstraints = false
        checkIcon.dtSetAccessibilityElement(false)
        sandboxCheckIcon = checkIcon

        sandboxVerifiedLabel.dtBindFont(style: .caption, weight: .semibold)
        sandboxVerifiedLabel.textColor = DevTypeTheme.statusGreen
        sandboxVerifiedLabel.translatesAutoresizingMaskIntoConstraints = false

        sandboxVerifiedBadge.orientation = .horizontal
        sandboxVerifiedBadge.alignment = .centerY
        sandboxVerifiedBadge.spacing = 4
        sandboxVerifiedBadge.translatesAutoresizingMaskIntoConstraints = false
        sandboxVerifiedBadge.addArrangedSubview(checkIcon)
        sandboxVerifiedBadge.addArrangedSubview(sandboxVerifiedLabel)
        sandboxVerifiedBadge.isHidden = true

        sandboxInactiveBadge.isHidden = true

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [sandboxTitleLabel, headerSpacer, sandboxInactiveBadge, sandboxVerifiedBadge])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.detachesHiddenViews = true
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        sandboxHintLabel.dtBindFont(style: .caption2)
        sandboxHintLabel.textColor = DevTypeTheme.textSecondary
        sandboxHintLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        sandboxHintLabel.translatesAutoresizingMaskIntoConstraints = false

        sandboxField.dtBindFont(style: .callout, family: .monospaced)
        sandboxField.focusRingType = .exterior
        sandboxField.delegate = self
        sandboxField.translatesAutoresizingMaskIntoConstraints = false
        sandboxField.setAccessibilityLabel(loc.s("onboarding.sandbox.title"))
        sandboxField.setAccessibilityTitleUIElement(sandboxTitleLabel)

        permissionActionBar.onRequest = { [weak self] kind in
            self?.requestPermission(for: kind)
        }
        permissionActionBar.onOpenSettings = { [weak self] kind in
            self?.openSettings(for: kind)
        }

        sandboxTestExpansionButton.title = loc.s("onboarding.testExpansion")
        sandboxTestExpansionButton.target = self
        sandboxTestExpansionButton.action = #selector(sandboxTestExpansionTapped)
        sandboxTestExpansionButton.controlSize = .small
        sandboxTestExpansionButton.keyEquivalent = ""
        sandboxResumeButton.target = self
        sandboxResumeButton.action = #selector(sandboxResumeTapped)
        sandboxPostEventsButton.target = self
        sandboxPostEventsButton.action = #selector(sandboxPostEventsTapped)
        for button in [sandboxResumeButton, sandboxPostEventsButton] {
            button.controlSize = .small
            button.keyEquivalent = ""
        }

        let sandboxContentStack = NSStackView(views: [
            headerRow,
            sandboxHintLabel,
            sandboxChipsRow,
            sandboxField,
            permissionActionBar
        ])
        sandboxContentStack.orientation = .vertical
        sandboxContentStack.alignment = .leading
        sandboxContentStack.spacing = 8
        sandboxContentStack.setCustomSpacing(4, after: headerRow)
        sandboxContentStack.detachesHiddenViews = true
        sandboxContentStack.translatesAutoresizingMaskIntoConstraints = false

        sandboxContainer.addSubview(sandboxContentStack)

        NSLayoutConstraint.activate([
            checkIcon.widthAnchor.constraint(equalToConstant: 14),
            checkIcon.heightAnchor.constraint(equalToConstant: 14),

            sandboxContentStack.topAnchor.constraint(equalTo: sandboxContainer.topAnchor, constant: 10),
            sandboxContentStack.leadingAnchor.constraint(equalTo: sandboxContainer.leadingAnchor, constant: 12),
            sandboxContentStack.trailingAnchor.constraint(equalTo: sandboxContainer.trailingAnchor, constant: -12),
            sandboxContentStack.bottomAnchor.constraint(equalTo: sandboxContainer.bottomAnchor, constant: -10),

            headerRow.widthAnchor.constraint(equalTo: sandboxContentStack.widthAnchor),
            sandboxHintLabel.widthAnchor.constraint(equalTo: sandboxContentStack.widthAnchor),
            sandboxField.widthAnchor.constraint(equalTo: sandboxContentStack.widthAnchor),
            sandboxChipsRow.widthAnchor.constraint(equalTo: sandboxContentStack.widthAnchor),
            permissionActionBar.widthAnchor.constraint(equalTo: sandboxContentStack.widthAnchor)
        ])
    }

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

        sandboxTextObserver = NotificationCenter.default.addObserver(
            forName: NSControl.textDidChangeNotification,
            object: sandboxField,
            queue: .main
        ) { [weak self] _ in
            self?.handleSandboxFieldTextDidChange()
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
            focusSandboxFieldIfActive()
        }
    }

    private func focusSandboxFieldIfActive() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.step == .done, self.isSandboxLiveListeningActive else { return }
            self.view.window?.makeFirstResponder(self.sandboxField)
        }
    }

    private func reloadSandboxStarterChips() {
        sandboxStarterSnippets = StarterTriggers.select(from: store.loadSnippets(), limit: 4)
        sandboxChipsRow.arrangedViews.forEach { sandboxChipsRow.removeArrangedView($0) }
        if selectedSandboxTrigger == nil || !sandboxStarterSnippets.contains(where: { $0.triggerKeyword == selectedSandboxTrigger }) {
            selectedSandboxTrigger = sandboxStarterSnippets.first?.triggerKeyword
        }

        for (index, snippet) in sandboxStarterSnippets.enumerated() {
            let chip = StarterTriggerChipButton(
                snippet: snippet,
                target: self,
                action: #selector(sandboxChipTapped(_:))
            )
            // These can be the user's own triggers, of any length.
            chip.maximumWidth = 220
            chip.isEnabled = isSandboxLiveListeningActive
            chip.isChipSelected = isSandboxLiveListeningActive && (snippet.triggerKeyword == selectedSandboxTrigger)
            sandboxChipsRow.insertArrangedView(chip, at: index)
        }
        sandboxChipsRow.isHidden = sandboxStarterSnippets.isEmpty
        updateSandboxPlaceholder()
        focusManager.syncObservers()
    }

    private func currentDoneState(snapshot: PermissionSnapshot) -> DoneState {
        DoneState(
            snapshot: snapshot,
            isTapRunning: isTapRunningProvider(),
            isEngineEnabled: isEngineEnabledProvider()
        )
    }

    private func refreshSandboxState(snapshot: PermissionSnapshot, state: DoneState) {
        let liveListeningActive = state == .ready
        let becameActive = (lastSandboxLiveListeningActive == false) && liveListeningActive
        let permissionStateChanged = (lastSandboxPermissionSnapshot != nil && lastSandboxPermissionSnapshot != snapshot)
            || (lastSandboxLiveListeningActive != nil && lastSandboxLiveListeningActive != liveListeningActive)
        if permissionStateChanged || !liveListeningActive {
            sandboxChipFeedback = nil
        }
        isSandboxLiveListeningActive = liveListeningActive
        lastSandboxLiveListeningActive = liveListeningActive
        lastSandboxPermissionSnapshot = snapshot

        sandboxTitleLabel.stringValue = loc.s("onboarding.sandbox.title")
        sandboxField.setAccessibilityLabel(loc.s("onboarding.sandbox.title"))
        sandboxVerifiedLabel.stringValue = loc.s("onboarding.sandbox.verified")
        sandboxInactiveBadge.update(
            text: Self.sandboxBadgeText(for: state, using: loc),
            tint: DevTypeTheme.statusOrange
        )
        configureSandboxActions(snapshot: snapshot, state: state)

        sandboxField.isEnabled = liveListeningActive
        for case let chip as StarterTriggerChipButton in sandboxChipsRow.arrangedViews {
            chip.isEnabled = liveListeningActive
            chip.isChipSelected = liveListeningActive && (chip.snippet.triggerKeyword == selectedSandboxTrigger)
        }

        if didVerifySandboxExpansion {
            sandboxContainer.borderColorProvider = { DevTypeTheme.statusGreen.withAlphaComponent(0.55) }
        } else if liveListeningActive {
            sandboxContainer.borderColorProvider = { DevTypeTheme.accent.withAlphaComponent(0.32) }
        } else {
            sandboxContainer.borderColorProvider = { DevTypeTheme.statusOrange.withAlphaComponent(0.45) }
        }

        sandboxInactiveBadge.isHidden = liveListeningActive || didVerifySandboxExpansion

        if liveListeningActive {
            if let feedback = sandboxChipFeedback {
                sandboxHintLabel.stringValue = feedback.message
                sandboxHintLabel.textColor = DevTypeTheme.statusOrange
            } else {
                sandboxHintLabel.stringValue = sandboxStarterSnippets.isEmpty
                    ? loc.s("onboarding.sandbox.empty")
                    : loc.s("onboarding.sandbox.hint")
                sandboxHintLabel.textColor = DevTypeTheme.textSecondary
            }
            updateSandboxPlaceholder()
            if becameActive {
                focusSandboxFieldIfActive()
            }
        } else {
            let hintKey: String
            let placeholderKey: String
            switch state {
            case .paused:
                hintKey = "onboarding.sandbox.pausedHint"
                placeholderKey = "onboarding.sandbox.pausedPlaceholder"
            case .listenerStopped:
                hintKey = "onboarding.sandbox.stoppedHint"
                placeholderKey = "onboarding.sandbox.stoppedPlaceholder"
            case .accessibilityMissing:
                hintKey = "onboarding.sandbox.blockedAXHint"
                placeholderKey = "onboarding.sandbox.inactivePlaceholder"
            case .inputMonitoringOff, .ready:
                hintKey = "onboarding.sandbox.inactiveHint"
                placeholderKey = "onboarding.sandbox.inactivePlaceholder"
            }
            sandboxHintLabel.stringValue = loc.s(hintKey)
            sandboxHintLabel.textColor = DevTypeTheme.statusOrange
            sandboxField.placeholderString = loc.s(placeholderKey)
            if let editor = sandboxField.currentEditor(), view.window?.firstResponder === editor {
                view.window?.makeFirstResponder(primaryButton)
            }
        }
    }

    private static func sandboxBadgeText(for state: DoneState, using loc: LocalizationManager) -> String {
        switch state {
        case .paused: return loc.s("onboarding.sandbox.paused")
        case .listenerStopped: return loc.s("onboarding.sandbox.stopped")
        case .accessibilityMissing, .inputMonitoringOff, .ready:
            return loc.s("onboarding.verify.state.notEnabled")
        }
    }

    /// Everything that can be done about the try-it box, on one wrapping line.
    private func configureSandboxActions(snapshot: PermissionSnapshot, state: DoneState) {
        sandboxTestExpansionButton.title = loc.s("onboarding.testExpansion")
        sandboxTestExpansionButton.isHidden = !snapshot.canUseAX || state == .ready
        sandboxResumeButton.title = loc.s("onboarding.sandbox.resume")
        sandboxResumeButton.isHidden = state != .paused
        // Once DevType is listening, the footer has room for this one.
        sandboxPostEventsButton.title = loc.s("onboarding.requestPostEvents")
        sandboxPostEventsButton.isHidden = !snapshot.canUseAX || snapshot.canPostEvents || state == .ready
        sandboxPostEventsButton.isEnabled = !requestInFlight
        permissionActionBar.configure(
            for: PermissionActionBar.targetKind(for: snapshot)
                ?? (sandboxChipFeedback?.showsRecovery == true ? .accessibility : nil),
            isRequestInFlight: requestInFlight,
            localization: loc
        )
    }

    @objc private func sandboxResumeTapped() {
        DevTypeLog.permission.info("[Permission] onboarding resume paused expansion")
        transientHint = nil
        resumeEngineHandler()
        render()
    }

    @objc private func sandboxPostEventsTapped() {
        guard !isRelocatingBundle else { return }
        requestPostEvents()
    }

    private func updateSandboxPlaceholder() {
        if let selected = selectedSandboxTrigger {
            sandboxField.placeholderString = loc.s("onboarding.sandbox.placeholder.single", selected)
        } else if let first = sandboxStarterSnippets.first?.triggerKeyword {
            sandboxField.placeholderString = loc.s("onboarding.sandbox.placeholder.single", first)
        } else {
            sandboxField.placeholderString = loc.s("onboarding.sandbox.placeholder")
        }
    }

    private func showSandboxChipFeedback(
        _ message: String,
        snapshot: PermissionSnapshot,
        showsRecovery: Bool = false
    ) {
        sandboxChipFeedback = SandboxChipFeedback(message: message, showsRecovery: showsRecovery)
        sandboxHintLabel.stringValue = message
        sandboxHintLabel.textColor = DevTypeTheme.statusOrange
        configureSandboxActions(snapshot: snapshot, state: currentDoneState(snapshot: snapshot))
        DevTypeAccessibility.announce(message)
    }

    private func clearSandboxChipFeedbackIfNeeded() {
        guard sandboxChipFeedback != nil else { return }
        sandboxChipFeedback = nil
        guard step == .done else { return }
        let snapshot = permissionSnapshotProvider()
        refreshSandboxState(snapshot: snapshot, state: currentDoneState(snapshot: snapshot))
    }

    private func handleSandboxFieldTextDidChange() {
        clearSandboxChipFeedbackIfNeeded()
        checkSandboxFieldForExpansion()
    }

    @objc private func sandboxChipTapped(_ sender: StarterTriggerChipButton) {
        guard isSandboxLiveListeningActive else { return }
        selectedSandboxTrigger = sender.snippet.triggerKeyword
        for case let chip as StarterTriggerChipButton in sandboxChipsRow.arrangedViews {
            chip.isChipSelected = (chip.snippet.triggerKeyword == selectedSandboxTrigger)
        }
        updateSandboxPlaceholder()
        view.window?.makeFirstResponder(sandboxField)

        let snapshot = permissionSnapshotProvider()
        let snippets = store.loadSnippets()
        let resolved = MacroRenderer.expand(
            content: sender.snippet.replacementText,
            lookup: NestedSnippetResolver(snippets: snippets).lookup
        )
        if resolved.failure != nil {
            showSandboxChipFeedback(loc.s("onboarding.sandbox.chip.macroFailed"), snapshot: snapshot)
            return
        }
        if resolved.needsFillIn {
            showSandboxChipFeedback(loc.s("onboarding.sandbox.chip.fillIn"), snapshot: snapshot)
            return
        }
        let expected = resolved.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expected.isEmpty else {
            showSandboxChipFeedback(loc.s("onboarding.sandbox.chip.empty"), snapshot: snapshot)
            return
        }
        let plan = InjectionPlanner().plan(
            snapshot: snapshot,
            isTerminal: false,
            needsCursorHID: InjectionPlanner.needsCursorHID(
                cursorOffset: resolved.cursorOffset,
                totalUTF16Length: resolved.text.utf16.count
            ),
            isMultiLine: resolved.text.contains(where: \.isNewline)
        )
        if case .refuse = plan {
            showSandboxChipFeedback(
                loc.s("onboarding.sandbox.chip.refused"),
                snapshot: snapshot,
                showsRecovery: true
            )
            return
        }

        clearSandboxChipFeedbackIfNeeded()
        let previousText = sandboxField.stringValue
        sandboxField.stringValue = ""
        view.window?.makeFirstResponder(sandboxField)

        let handleOutcome: (PermissionCoordinator.InjectOutcome) -> Void = { [weak self] outcome in
            guard let self, self.step == .done else { return }
            guard outcome.isConfirmedSuccess else {
                if self.sandboxField.stringValue.isEmpty, !previousText.isEmpty {
                    self.sandboxField.stringValue = previousText
                }
                let latestSnapshot = self.permissionSnapshotProvider()
                switch outcome {
                case .refused:
                    self.showSandboxChipFeedback(
                        self.loc.s("onboarding.sandbox.chip.refused"),
                        snapshot: latestSnapshot,
                        showsRecovery: true
                    )
                case .postedUnverified:
                    self.showSandboxChipFeedback(
                        self.loc.s("onboarding.sandbox.chip.unverified"),
                        snapshot: latestSnapshot
                    )
                case .failedSilent:
                    self.showSandboxChipFeedback(
                        self.loc.s("onboarding.sandbox.chip.missingText"),
                        snapshot: latestSnapshot
                    )
                case .succeeded, .degradedAXOnly:
                    break
                }
                return
            }
            let current = self.sandboxField.stringValue
            if current.contains(expected) {
                self.clearSandboxChipFeedbackIfNeeded()
                self.checklistStore.markLiveExpansionCompleted(inSetup: true)
                self.markSandboxVerified()
            } else {
                if current.isEmpty, !previousText.isEmpty {
                    self.sandboxField.stringValue = previousText
                }
                self.showSandboxChipFeedback(
                    self.loc.s("onboarding.sandbox.chip.missingText"),
                    snapshot: self.permissionSnapshotProvider()
                )
            }
        }

        if let sandboxChipExpansionHandler {
            sandboxChipExpansionHandler(sender.snippet, resolved, plan, sandboxField, handleOutcome)
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.step == .done, self.isSandboxLiveListeningActive else { return }
            self.view.window?.makeFirstResponder(self.sandboxField)
            TextInjectionPipeline.shared.inject(
                snippet: sender.snippet,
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
        let current = sandboxField.stringValue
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
        clearSandboxChipFeedbackIfNeeded()
        guard !didVerifySandboxExpansion else { return }
        didVerifySandboxExpansion = true
        sandboxInactiveBadge.isHidden = true
        sandboxVerifiedBadge.isHidden = false
        sandboxContainer.borderColorProvider = { DevTypeTheme.statusGreen.withAlphaComponent(0.55) }
        DevTypeAccessibility.announce(loc.s("onboarding.sandbox.verified"))
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        guard control === sandboxField, !textView.hasMarkedText() else {
            return false
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let isSandboxEmpty = sandboxField.stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
            if primaryButton?.isEnabled == true, didVerifySandboxExpansion || isSandboxEmpty {
                primaryButton?.performClick(nil)
            }
            return true
        }
        // The first Escape empties the box; the next one belongs to the window.
        if commandSelector == #selector(NSResponder.cancelOperation(_:)),
           !textView.string.isEmpty || !sandboxField.stringValue.isEmpty {
            textView.string = ""
            sandboxField.stringValue = ""
            handleSandboxFieldTextDidChange()
            return true
        }
        return false
    }

    /// Advice for the trip to System Settings, naming the button to come back to as this page
    /// titles it.
    private func openSettingsHint(
        for kind: PermissionKind,
        didOpen: Bool,
        snapshot: PermissionSnapshot,
        step: Step
    ) -> String {
        guard didOpen else {
            return permissionCopy.settingsOpenFailureMessage(for: kind)
        }
        switch kind {
        case .accessibility:
            return loc.s("onboarding.hint.accessibility", loc.s("onboarding.requestAccessibility"))
        case .inputMonitoring:
            return loc.s(
                "onboarding.hint.inputMonitoring",
                loc.s(step == .done ? "onboarding.requestInputMonitoring" : "onboarding.request")
            )
        case .postEvent:
            return loc.s("onboarding.hint.postEvents", loc.s("onboarding.requestPostEvents"))
        case .microphone, .speechRecognition:
            return permissionCopy.openSettingsWithoutRequestHint(
                for: kind,
                bundleID: ProcessIdentity.shared.bundleIdentifier
            )
        }
    }

    private func presentOpenSettings(for kind: PermissionKind) {
        DevTypeLog.permission.info(
            "[Permission] onboarding Open Settings kind=\(DevTypeLog.kindName(kind), privacy: .public)"
        )
        if let openSettingsHandler {
            // Injected opener (tests): treat the hand-off as an opened pane.
            recordPermissionReviewAttempt(for: kind)
            visitedSettingsKinds.insert(kind)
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
                self.visitedSettingsKinds.insert(kind)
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
            // Via `setTransientHint`, not `statusLabel` directly: the `render()` that follows
            // reassigns that label from the step branch and would erase this guidance outright.
            self.setTransientHint(hint, color: DevTypeTheme.statusOrange)
        }
    }

    private func relaunchApp() {
        DevTypeLog.app.info("[App] relaunch from onboarding")
        let denied = PermissionRecoveryGuidancePolicy.deniedCoreKinds(in: permissionSnapshotProvider())
        ProcessIdentity.markRelaunchedToApply(
            denied.intersection(stillDeniedAfterRequest.union(visitedSettingsKinds).union(staleRecordEvidence)),
            defaults: defaults
        )
        // A failed spawn must not become an unrequested quit — say so and stay in the wizard.
        let didRelaunch = relaunchHandler?() ?? AppRelauncher.relaunch()
        guard didRelaunch else {
            ProcessIdentity.markRelaunchedToApply([], defaults: defaults)
            setTransientHint(loc.s("onboarding.relaunchFailed"), color: DevTypeTheme.redBright)
            return
        }
    }

    private func isMoveToApplicationsOffered(_ installState: BundleInstallState) -> Bool {
        AppBundleRelocationCoordinator.offersMove(
            installState: installState,
            bundlePath: bundleURLProvider().path
        )
    }

    private func moveToApplicationsAndRelaunch() {
        guard !isRelocatingBundle else { return }
        relocationCoordinator.moveToApplicationsAndRelaunch(
            sourceURL: bundleURLProvider(),
            hostWindow: view.window,
            onRelocatingChanged: { [weak self] relocating in
                guard let self else { return }
                self.isRelocatingBundle = relocating
                if relocating {
                    self.transientHint = nil
                }
                self.render()
            },
            onOutcome: { [weak self] outcome in
                guard let self else { return }
                switch outcome {
                case .relaunched:
                    break
                case .cancelled(let message):
                    self.showRevealInFinderOnWelcome = true
                    self.setTransientHint(message, color: DevTypeTheme.statusOrange)
                case .relaunchFailed(_, let message), .failed(let message):
                    self.showRevealInFinderOnWelcome = true
                    self.setTransientHint(message, color: DevTypeTheme.redBright)
                }
            }
        )
    }

    // MARK: - Testing hooks

    var currentStepForTesting: Step { step }
    var stepIndicatorTextForTesting: String {
        stepPill?.subviews.compactMap { $0 as? NSTextField }.first?.stringValue ?? ""
    }

    var visibleProgressSegmentCountForTesting: Int {
        stepProgressBar?.visibleSegmentCount ?? 0
    }

    var stepProgressBarForTesting: AccessibleStepProgressBar? { stepProgressBar }
    var limitedModeIconForTesting: NSImageView { limitedModeIcon }
    var voiceSectionForTesting: VoicePermissionsSectionView { voiceSection }
    var isVoiceSectionHiddenForTesting: Bool { voiceContainer.isHidden }
    var voiceShortcutTextForTesting: String { voiceShortcutLabel.stringValue }
    var setUpVoiceButtonForTesting: NSButton { setUpVoiceButton }
    var loginItemRowForTesting: SetupLoginItemRowView { loginItemRow }
    var textSizeRowForTesting: SetupTextSizeRowView { textSizeRow }
    var accessibilityOptionsButtonForTesting: NSButton { accessibilityOptionsButton }
    var resetButtonForTesting: NSButton { resetButton }
    var troubleshootingResetButtonForTesting: NSButton { troubleshootingResetButton }
    var scrollViewForTesting: NSScrollView? { scrollView }
    var titleTextForTesting: String { titleLabel.stringValue }
    var sandboxCheckIconForTesting: NSImageView? { sandboxCheckIcon }
    var bodyLabelForTesting: AutoWrappingLabel { bodyLabel }
    var statusLabelForTesting: AutoWrappingLabel { statusLabel }
    var limitedModeLabelForTesting: AutoWrappingLabel { limitedModeLabel }
    var anomalyLabelForTesting: AutoWrappingLabel { anomalyLabel }
    var identityLabelForTesting: AutoWrappingLabel { identityLabel }
    var isAutoAdvancePausedForTesting: Bool { autoAdvancePausedStep == step }
    var cancelButtonForTesting: NSButton { cancelButton }
    var utilityButtonForTesting: NSButton? { utilityButton }
    var dragCompanionForTesting: PermissionDragCompanionController { presentationCoordinator.dragCompanion }
    var presentationCoordinatorForTesting: PermissionRequestPresentationCoordinator { presentationCoordinator }
    var focusManagerForTesting: WindowFocusManager { focusManager }
    var secondaryButtonForTesting: NSButton? { secondaryButton }
    var titleLabelForTesting: NSView { titleLabel }
    var primaryButtonForTesting: NSButton? { primaryButton }
    var backButtonForTesting: NSButton? { backButton }
    var footerButtonBarForTesting: AdaptiveButtonBar? { footerButtonBar }
    var sandboxTitleLabelForTesting: NSTextField { sandboxTitleLabel }
    var troubleshootingToggleButtonForTesting: NSButton { troubleshootingDisclosureButton }
    var troubleshootingBlockForTesting: NSView { identityBlock }
    var troubleshootingTextForTesting: String { identityLabel.stringValue }
    var isTroubleshootingExpandedForTesting: Bool { troubleshootingDisclosureButton.isExpanded }
    var sandboxFieldForTesting: NSTextField { sandboxField }
    var sandboxHintLabelForTesting: NSTextField { sandboxHintLabel }
    var sandboxChipsForTesting: [StarterTriggerChipButton] {
        sandboxChipsRow.arrangedViews.compactMap { $0 as? StarterTriggerChipButton }
    }

    var sandboxChipsRowForTesting: AdaptiveFlowRow { sandboxChipsRow }
    var sandboxResumeButtonForTesting: NSButton { sandboxResumeButton }
    var sandboxPostEventsButtonForTesting: NSButton { sandboxPostEventsButton }

    var sandboxTestExpansionButtonForTesting: NSButton { sandboxTestExpansionButton }
    var sandboxOpenSettingsButtonForTesting: NSButton { permissionActionBar.openSettingsButton }
    var sandboxRequestPermissionButtonForTesting: NSButton { permissionActionBar.requestButton }
    var permissionActionBarForTesting: PermissionActionBar { permissionActionBar }
    var sandboxActionsStackForTesting: NSView { permissionActionBar }
    var sandboxVerifiedBadgeForTesting: NSView { sandboxVerifiedBadge }
    var sandboxInactiveBadgeForTesting: NSView { sandboxInactiveBadge }
    var statusLabelTextForTesting: String { statusLabel.stringValue }
    var statusLabelColorForTesting: NSColor? { statusLabel.textColor }
    var anomalyBannerForTesting: NSView { anomalyBanner }
    var anomalyLabelTextForTesting: String { anomalyLabel.stringValue }
    var anomalyLabelColorForTesting: NSColor? { anomalyLabel.textColor }
    var anomalyMoveButtonForTesting: NSButton { anomalyMoveButton }
    var anomalyRevealButtonForTesting: NSButton { anomalyRevealButton }
    var isRelocatingBundleForTesting: Bool { isRelocatingBundle }
    var requestInFlightForTesting: Bool { requestInFlight }
    var limitedModeBannerForTesting: NSView { limitedModeBanner }
    var limitedModeActionButtonForTesting: NSButton { limitedModeActionButton }
    var limitedModeTextForTesting: String { limitedModeLabel.stringValue }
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
        presentationCoordinator.setRequestInFlightForTesting(inFlight)
        render()
    }
}
