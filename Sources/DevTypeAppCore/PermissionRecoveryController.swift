import AppKit
import ExpanderEngine

/// Canonical Recovery window geometry shared by presentation and rendered regression tests.
/// `contentMinSize` keeps both tabs usable while still allowing the status pane to scroll.
enum PermissionRecoveryWindowLayout {
    static let defaultContentSize = NSSize(width: 640, height: 720)
    static let minimumContentSize = NSSize(width: 560, height: 520)

    static func apply(to window: NSWindow) {
        window.contentMinSize = minimumContentSize
        window.setContentSize(defaultContentSize)
    }
}

/// Visual state for each Recovery request button. The single-flight settle is user-visible: a
/// click that the controller will reject must never leave another request button looking active.
struct PermissionRequestButtonPresentation: Equatable {
    let isGranted: Bool
    let isEnabled: Bool

    static func resolve(isGranted: Bool, requestInFlight: Bool) -> Self {
        Self(isGranted: isGranted, isEnabled: !isGranted && !requestInFlight)
    }
}

/// Menu ⌘⇧P recovery window. Two tabs: **Status** owns everything that fixes a
/// missing capability, **Diagnostics** owns the evidence you paste into an issue.
/// Both render from a single capability probe per refresh.
final class PermissionRecoveryController: NSViewController {
    struct EngineState: Equatable {
        let isEnabled: Bool
        let isSecureInputActive: Bool
        let hasAttemptedTapStart: Bool

        static func live() -> Self {
            Self(
                isEnabled: EventTapEngine.shared.isEnabled,
                isSecureInputActive: EventTapEngine.shared.isSecureInputActive,
                hasAttemptedTapStart: EventTapEngine.shared.hasAttemptedTapStart
            )
        }
    }

    private struct RenderSignature: Equatable {
        let snapshot: PermissionSnapshot
        let tapRunning: Bool
        let display: EngineDisplayStatus
        let recommendsRelaunch: Bool
        let guidancePresentation: PermissionRecoveryGuidancePolicy.GuidancePresentation
        let lastInjectOutcome: PermissionCoordinator.InjectOutcome?
        let bundleID: String
        let appPath: String
        let cdHash: String?
        let designatedRequirement: String?
        let siblingPaths: [String]
        let warningBits: [String]
        let identityChanged: Bool
        let accessibilityReset: Bool
        let requestInFlight: Bool
        let language: AppLanguage
    }

    private enum Tab: Int {
        case status = 0
        case diagnostics = 1
    }

    private let permissionSnapshotProvider: () -> PermissionSnapshot
    private let voiceStatusProvider: () -> VoicePermissionStatus
    private let bundlePathProvider: () -> String
    /// Other running DevType copies, which the guidance asks the user to quit.
    private let siblingPathsProvider: () -> [String]
    private let requestHandler: ((PermissionKind) -> Void)?
    private let relaunchHandler: (() -> Bool)?
    private let resetFlow: PermissionResetFlow
    private let requestSettleInterval: TimeInterval
    private let onStatusChanged: () -> Void
    private let refreshCoordinatorStatus: (_ presentTapFailureAlert: Bool) -> PermissionCoordinator.Status
    private let latestCoordinatorStatusProvider: () -> PermissionCoordinator.Status?
    private let engineStateProvider: () -> EngineState
    private let resumeHandler: () -> Void
    private let noteStillDeniedAfterSettings: (Set<PermissionKind>) -> Void

    private let duplicateWarningLabel = AutoWrappingLabel()
    private let summaryLabel = AutoWrappingLabel()
    private let guidanceLabel = AutoWrappingLabel()
    private let settingsFallbackLabel = AutoWrappingLabel()
    private let extendedGuidanceLabel = AutoWrappingLabel()
    private var extendedGuidanceToggle: ThemedDisclosureButton?
    private var relaunchButton: CapsuleButton?
    private var resumeButton: CapsuleButton?
    private var actionBar: AdaptiveButtonBar?
    private let resetButton = CapsuleButton(title: "", symbol: "arrow.counterclockwise", style: .secondary)
    private var resetBar: AdaptiveButtonBar?
    private var resetKinds: Set<PermissionKind> = []
    private var resetRequiresDisclosure = false

    private let accessibilityStatusLabel = NSTextField(labelWithString: "")
    private let inputMonitoringStatusLabel = NSTextField(labelWithString: "")
    private let postEventStatusLabel = NSTextField(labelWithString: "")

    private var accessibilityRequestButton: CapsuleButton?
    private var inputMonitoringRequestButton: CapsuleButton?
    private var postEventRequestButton: CapsuleButton?
    private var accessibilityRow: PermissionRowView?
    private var inputMonitoringRow: PermissionRowView?
    private var postEventRow: PermissionRowView?
    private let voiceSection: VoicePermissionsSectionView

    private var statusPane = NSStackView()
    private var statusScrollView: NSScrollView?
    private var tabControl: NSSegmentedControl?
    private let diagnostics = PermissionDiagnosticsController()
    /// Menu-bar "Diagnostics…" asks for the evidence tab before the view exists.
    private var pendingTab: Tab?

    private var cdHash: String?
    private var lastLoggedAccessibilityReset: Bool?
    private var lastLoggedIdentityChanged: Bool?
    private var lastRenderedSignature: RenderSignature?
    private var settingsFallbackTargetKind: PermissionKind?
    /// Permissions whose System Settings list this window opened since DevType was last active.
    private var openedSettingsKinds: Set<PermissionKind> = []
    /// What VoiceOver was last told, while a change waits for DevType to be in front again.
    private var unannouncedBaseline: PermissionSnapshot?
    private var renderCount = 0
    private var lastDiagnosticsEvidence: PermissionDiagnosticsController.Evidence?

    /// Cadence for live polling while the Recovery window is visible.
    static let liveRefreshInterval: TimeInterval = PermissionLiveRefreshController.defaultInterval

    /// How long after a Request before TCC is re-checked. Matches
    /// `PermissionOnboardingController.requestSettleInterval`.
    static let requestSettleInterval: TimeInterval = 1.0

    /// Single-flight state is owned by `presentationCoordinator` so focus-aware deferral and
    /// reactivation resolution stay shared across Onboarding and Recovery.
    private var requestInFlight: Bool {
        presentationCoordinator.isRequestInFlight
    }

    // Permission-facing labels are localized through LocalizationManager so recovery guidance
    // remains consistent with the selected app language.
    private let loc = LocalizationManager.shared
    private var permissionCopy: PermissionCopy.Localized {
        PermissionCopy.localized(using: loc)
    }

    private let presentationCoordinator: PermissionRequestPresentationCoordinator
    private let announcementCoordinator: VoiceOverAnnouncementCoordinator
    let focusManager = WindowFocusManager()
    private var liveRefresh: PermissionLiveRefreshController?

    init(
        permissionSnapshotProvider: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
        voiceStatusProvider: @escaping () -> VoicePermissionStatus = { .live() },
        voiceRequestHandler: @escaping VoicePermissionsSectionView.RequestHandler
            = VoicePermissionsSectionView.liveRequest,
        bundlePathProvider: @escaping () -> String = { ProcessIdentity.shared.bundlePath },
        siblingPathsProvider: @escaping () -> [String] = { ProcessIdentity.shared.siblingPaths() },
        requestHandler: ((PermissionKind) -> Void)? = nil,
        dragCompanion: PermissionDragCompanionController? = nil,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        isApplicationActiveProvider: @escaping () -> Bool = { NSApplication.shared.isActive },
        requestSettleInterval: TimeInterval = PermissionRecoveryController.requestSettleInterval,
        onStatusChanged: @escaping () -> Void = {},
        refreshCoordinatorStatus: @escaping (_ presentTapFailureAlert: Bool) -> PermissionCoordinator.Status = {
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: $0)
        },
        latestCoordinatorStatusProvider: @escaping () -> PermissionCoordinator.Status? = {
            PermissionCoordinator.shared.latestStatus
        },
        engineStateProvider: @escaping () -> EngineState = {
            EngineState.live()
        },
        resumeHandler: @escaping () -> Void = { EventTapEngine.shared.isEnabled = true },
        noteStillDeniedAfterSettings: @escaping (Set<PermissionKind>) -> Void = {
            PermissionCoordinator.shared.noteStillDeniedAfterSettings($0)
        },
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        relaunchHandler: (() -> Bool)? = nil,
        resetHandler: PermissionResetFlow.Handler? = PermissionResetFlow.liveHandler(),
        stopEventTap: @escaping () -> Void = { EventTapEngine.shared.stop() }
    ) {
        self.permissionSnapshotProvider = permissionSnapshotProvider
        self.voiceStatusProvider = voiceStatusProvider
        self.voiceSection = VoicePermissionsSectionView(
            statusProvider: voiceStatusProvider,
            requestHandler: voiceRequestHandler,
            // Voice is optional, so the strong button belongs to what text expansion needs.
            emphasizesRequests: false
        )
        self.bundlePathProvider = bundlePathProvider
        self.siblingPathsProvider = siblingPathsProvider
        self.requestHandler = requestHandler
        self.relaunchHandler = relaunchHandler
        self.resetFlow = PermissionResetFlow(
            handler: resetHandler,
            stopEventTap: stopEventTap,
            relaunch: { relaunchHandler?() ?? AppRelauncher.relaunch() }
        )
        // The default helper reads the same snapshot seam as this window, not live TCC.
        let resolvedCompanion = dragCompanion ?? PermissionDragCompanionController(probe: permissionSnapshotProvider)
        self.presentationCoordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: resolvedCompanion,
            workspaceNotificationCenter: workspaceNotificationCenter,
            isApplicationActiveProvider: isApplicationActiveProvider,
            requestSettleInterval: requestSettleInterval
        )
        self.announcementCoordinator = announcementCoordinator
        self.requestSettleInterval = requestSettleInterval
        self.onStatusChanged = onStatusChanged
        self.refreshCoordinatorStatus = refreshCoordinatorStatus
        self.latestCoordinatorStatusProvider = latestCoordinatorStatusProvider
        self.engineStateProvider = engineStateProvider
        self.resumeHandler = resumeHandler
        self.noteStillDeniedAfterSettings = noteStillDeniedAfterSettings
        super.init(nibName: nil, bundle: nil)
        presentationCoordinator.anchorScreenProvider = { [weak self] in
            self?.view.window?.screen
        }
        presentationCoordinator.onPermissionGranted = { [weak self] _, _ in
            self?.handleDragCompanionPermissionGranted()
        }
        resetFlow.onRunningChanged = { [weak self] in self?.updateResetButton() }
        resetFlow.onFailure = { [weak self] message in self?.showResetFailure(message) }
        liveRefresh = PermissionLiveRefreshController(
            interval: Self.liveRefreshInterval,
            isVisible: { [weak self] in
                self?.view.window?.isVisible == true
            },
            signatureProvider: { [weak self] in
                self?.currentRenderSignature() ?? ""
            },
            onSignatureChanged: { [weak self] in
                self?.handleLiveRefreshSignatureChange()
            }
        )
    }

    deinit {
        liveRefresh?.stop()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Layout

    override func loadView() {
        let mainView = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })

        // Header + tab switcher stay pinned at the top; only the Status pane
        // scrolls. The Diagnostics pane owns the rest of the window so its log
        // view grows with the window instead of sitting in a fixed-height box.
        let headerView = DevTypeTheme.makeBrandHeader(
            title: loc.s("recovery.title"),
            subtitle: loc.s("recovery.subtitle"),
            logoSize: 40
        )

        let tabs = DevTypeTheme.makeSegmentedControl(
            labels: [loc.s("recovery.tab.status"), loc.s("recovery.tab.diagnostics")],
            trackingMode: .selectOne,
            target: self,
            action: #selector(tabChanged)
        )
        tabs.translatesAutoresizingMaskIntoConstraints = false
        tabs.selectedSegment = Tab.status.rawValue
        tabs.segmentDistribution = .fillEqually
        tabs.setAccessibilityLabel(loc.s("recovery.title"))
        tabControl = tabs

        let paneContainer = NSView()
        paneContainer.translatesAutoresizingMaskIntoConstraints = false

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        statusScrollView = scrollView

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = document

        buildStatusPane()
        document.addSubview(statusPane)

        addChild(diagnostics)
        let diagnosticsPane = diagnostics.view
        diagnosticsPane.translatesAutoresizingMaskIntoConstraints = false
        diagnosticsPane.isHidden = true

        mainView.addSubview(headerView)
        mainView.addSubview(tabs)
        mainView.addSubview(paneContainer)
        paneContainer.addSubview(scrollView)
        paneContainer.addSubview(diagnosticsPane)

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: mainView.topAnchor, constant: 46),
            headerView.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 22),
            headerView.trailingAnchor.constraint(lessThanOrEqualTo: mainView.trailingAnchor, constant: -22),

            tabs.topAnchor.constraint(equalTo: headerView.bottomAnchor, constant: 14),
            tabs.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 22),
            tabs.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -22),

            paneContainer.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 14),
            paneContainer.leadingAnchor.constraint(equalTo: mainView.leadingAnchor),
            paneContainer.trailingAnchor.constraint(equalTo: mainView.trailingAnchor),
            paneContainer.bottomAnchor.constraint(equalTo: mainView.bottomAnchor),

            scrollView.topAnchor.constraint(equalTo: paneContainer.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: paneContainer.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: paneContainer.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: paneContainer.bottomAnchor),

            statusPane.topAnchor.constraint(equalTo: document.topAnchor, constant: 2),
            statusPane.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 22),
            statusPane.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -22),
            statusPane.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor, constant: -22),

            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            diagnosticsPane.topAnchor.constraint(equalTo: paneContainer.topAnchor),
            diagnosticsPane.leadingAnchor.constraint(equalTo: paneContainer.leadingAnchor, constant: 22),
            diagnosticsPane.trailingAnchor.constraint(equalTo: paneContainer.trailingAnchor, constant: -22),
            diagnosticsPane.bottomAnchor.constraint(equalTo: paneContainer.bottomAnchor, constant: -16)
        ])
        if let pendingTab {
            self.pendingTab = nil
            tabs.selectedSegment = pendingTab.rawValue
            applyTab(pendingTab)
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
            preferredInitialFirstResponder: { [weak self] in self?.tabControl }
        )
    }

    /// Status tab: what is wrong, followed by every control that can fix it.
    private func buildStatusPane() {
        let pane = NSStackView()
        pane.orientation = .vertical
        pane.alignment = .leading
        pane.spacing = 14
        pane.translatesAutoresizingMaskIntoConstraints = false
        statusPane = pane

        // MARK: Status card

        summaryLabel.dtBindFont(style: .footnote, weight: .bold)
        guidanceLabel.dtBindFont(style: .caption2)
        guidanceLabel.textColor = DevTypeTheme.textSecondary
        duplicateWarningLabel.dtBindFont(style: .caption2, weight: .semibold)
        duplicateWarningLabel.textColor = DevTypeTheme.statusOrange
        duplicateWarningLabel.isHidden = true
        settingsFallbackLabel.dtBindFont(style: .caption2)
        settingsFallbackLabel.textColor = DevTypeTheme.statusOrange
        settingsFallbackLabel.isHidden = true
        for label in [
            summaryLabel, guidanceLabel,
            duplicateWarningLabel, settingsFallbackLabel
        ] {
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }

        let statusCard = makeCard()
        let statusStack = NSStackView(views: [
            summaryLabel, guidanceLabel, duplicateWarningLabel
        ])
        statusStack.orientation = .vertical
        statusStack.spacing = 6
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        statusCard.contentView.addSubview(statusStack)
        statusStack.fillWidth()
        NSLayoutConstraint.activate([
            statusStack.topAnchor.constraint(equalTo: statusCard.contentView.topAnchor, constant: 14),
            statusStack.leadingAnchor.constraint(equalTo: statusCard.contentView.leadingAnchor, constant: 16),
            statusStack.trailingAnchor.constraint(equalTo: statusCard.contentView.trailingAnchor, constant: -16),
            statusStack.bottomAnchor.constraint(equalTo: statusCard.contentView.bottomAnchor, constant: -14)
        ])

        // MARK: Capability cards

        var accessRequest: CapsuleButton?
        let accessCard = createPermissionRow(
            symbol: "accessibility",
            title: loc.s("recovery.cap.accessibility"),
            description: permissionCopy.unlockDescription(for: .accessibility),
            statusLabel: accessibilityStatusLabel,
            openTitle: permissionCopy.openSettingsButtonTitle(for: .accessibility),
            openAction: #selector(openAccessibilitySettings),
            requestAction: #selector(requestAccessibility),
            requestButtonOut: &accessRequest,
            rowOut: &accessibilityRow
        )
        accessibilityRequestButton = accessRequest

        var inputRequest: CapsuleButton?
        let inputCard = createPermissionRow(
            symbol: "keyboard",
            title: loc.s("recovery.cap.inputMonitoring"),
            description: permissionCopy.unlockDescription(for: .inputMonitoring),
            statusLabel: inputMonitoringStatusLabel,
            openTitle: permissionCopy.openSettingsButtonTitle(for: .inputMonitoring),
            openAction: #selector(openInputMonitoringSettings),
            requestAction: #selector(requestInputMonitoring),
            requestButtonOut: &inputRequest,
            rowOut: &inputMonitoringRow
        )
        inputMonitoringRequestButton = inputRequest

        var postRequest: CapsuleButton?
        let postCard = createPermissionRow(
            symbol: "cursorarrow.rays",
            title: loc.s("recovery.cap.postEvents"),
            description: permissionCopy.unlockDescription(for: .postEvent),
            statusLabel: postEventStatusLabel,
            openTitle: permissionCopy.openSettingsButtonTitle(for: .postEvent),
            openAction: #selector(openPostEventSettings),
            requestAction: #selector(requestPostEvent),
            requestButtonOut: &postRequest,
            rowOut: &postEventRow
        )
        postEventRequestButton = postRequest

        // MARK: Voice permissions

        voiceSection.onOpenSettings = { [weak self] kind in self?.openVoiceSettings(for: kind) }
        voiceSection.onRequestFinished = { [weak self] message in
            self?.announcementCoordinator.announceImmediate(message, priority: .high)
        }
        voiceSection.onStatusChanged = { [weak self] message in
            self?.announcementCoordinator.announceImmediate(message, priority: .high)
        }
        let voiceCard = makeCard()
        voiceCard.contentView.addSubview(voiceSection)
        NSLayoutConstraint.activate([
            voiceSection.topAnchor.constraint(equalTo: voiceCard.contentView.topAnchor, constant: 12),
            voiceSection.leadingAnchor.constraint(equalTo: voiceCard.contentView.leadingAnchor, constant: 14),
            voiceSection.trailingAnchor.constraint(equalTo: voiceCard.contentView.trailingAnchor, constant: -14),
            voiceSection.bottomAnchor.constraint(equalTo: voiceCard.contentView.bottomAnchor, constant: -12)
        ])

        // MARK: Action row

        let resumeBtn = CapsuleButton(
            title: loc.s("home.action.resume"),
            symbol: "play.fill",
            style: .primary,
            target: self,
            action: #selector(resumeExpansion)
        )
        resumeBtn.isHidden = true
        resumeButton = resumeBtn
        let relaunchBtn = CapsuleButton(
            title: loc.s("recovery.relaunch"),
            symbol: "arrow.clockwise",
            style: .secondary,
            target: self,
            action: #selector(relaunchApp)
        )
        relaunchButton = relaunchBtn
        let refreshBtn = CapsuleButton(
            title: loc.s("recovery.recheck"),
            symbol: "arrow.triangle.2.circlepath",
            style: .secondary,
            target: self,
            action: #selector(refreshPermissions as () -> Void)
        )
        let testExpandBtn = CapsuleButton(
            title: loc.s("recovery.testExpansion"),
            symbol: "bolt.fill",
            style: .secondary,
            target: self,
            action: #selector(runTestExpansion)
        )
        let actionRow = AdaptiveButtonBar(
            buttons: [resumeBtn, relaunchBtn, refreshBtn, testExpandBtn],
            horizontalSpacing: 10,
            rowSpacing: 8
        )
        actionBar = actionRow

        // MARK: Long-tail troubleshooting, collapsed by default

        let toggle = ThemedDisclosureButton(
            collapsedTitle: { [weak self] in
                (self?.loc ?? LocalizationManager.shared).s("recovery.more")
            },
            expandedTitle: { [weak self] in
                (self?.loc ?? LocalizationManager.shared).s("recovery.less")
            },
            collapsedSymbol: "chevron.right",
            expandedSymbol: "chevron.down",
            style: .secondary,
            targetView: extendedGuidanceLabel,
            isExpanded: false
        )
        toggle.translatesAutoresizingMaskIntoConstraints = false
        toggle.isHidden = true
        extendedGuidanceToggle = toggle
        extendedGuidanceLabel.dtBindFont(style: .caption2)
        extendedGuidanceLabel.textColor = DevTypeTheme.textSecondary
        extendedGuidanceLabel.isHidden = true
        toggle.onExpandedChanged = { [weak self] _ in self?.updateResetButton() }

        resetButton.target = self
        resetButton.action = #selector(resetPermissionsTapped)
        let resetRow = AdaptiveButtonBar(buttons: [resetButton])
        resetBar = resetRow
        updateResetButton()

        pane.addArrangedSubview(statusCard)
        pane.addArrangedSubview(settingsFallbackLabel)
        // Next to the guidance that names these buttons. Below the cards they start out of view.
        pane.addArrangedSubview(actionRow)
        pane.addArrangedSubview(accessCard)
        pane.addArrangedSubview(inputCard)
        pane.addArrangedSubview(postCard)
        pane.addArrangedSubview(voiceCard)
        pane.addArrangedSubview(toggle)
        pane.addArrangedSubview(extendedGuidanceLabel)
        pane.addArrangedSubview(resetRow)

        for card in [statusCard, accessCard, inputCard, postCard, voiceCard] {
            card.trailingAnchor.constraint(equalTo: pane.trailingAnchor).isActive = true
        }
        settingsFallbackLabel.trailingAnchor.constraint(equalTo: pane.trailingAnchor).isActive = true
        actionRow.trailingAnchor.constraint(equalTo: pane.trailingAnchor).isActive = true
        extendedGuidanceLabel.trailingAnchor.constraint(equalTo: pane.trailingAnchor).isActive = true
        resetRow.trailingAnchor.constraint(equalTo: pane.trailingAnchor).isActive = true
    }

    private func makeCard() -> GlassCardView { DevTypeTheme.makeGlassCard() }

    override func viewDidLoad() {
        super.viewDidLoad()
        ProcessIdentity.shared.refreshCDHashAsync { [weak self] hash in
            self?.cdHash = hash
            self?.refreshPermissions(presentTapFailureAlert: false)
        }
        // Spotlight-backed dual-install detection resolves off-main; re-render when it lands.
        ProcessIdentity.shared.refreshDevelopmentBundlePresenceAsync { [weak self] _ in
            self?.refreshPermissions(presentTapFailureAlert: false)
        }
        refreshPermissions(presentTapFailureAlert: false)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if let window = view.window {
            attachFocusManager(to: window)
        }
        WindowOrdering.makeKeyAndOrderFront(view.window, context: "PermissionRecovery")
        refreshPermissions(presentTapFailureAlert: false)
        liveRefresh?.start()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        liveRefresh?.stop()
        presentationCoordinator.dismissImmediately()
        SettingsDeepLinker.shared.cancelPendingOpen()
    }

    /// Called from AppDelegate when returning from System Settings.
    func refreshFromAppActivation() {
        DevTypeLog.permission.info("[Permission] UI Recovery refresh from app activation")
        let snapshot = permissionSnapshotProvider()
        let isNewEvidence = noteSettingsVisit(snapshot: snapshot)
        defer { announceHeldTransition() }
        if presentationCoordinator.handleApplicationDidBecomeActive(snapshot: snapshot) {
            return
        }
        let status = (isNewEvidence ? nil : latestCoordinatorStatusProvider()) ?? refreshCoordinatorStatus(false)
        applyCoordinatorStatus(status)
    }

    /// Coming back from the Settings list of a permission that still reads as denied is what tells
    /// an old record apart from a request the user has not answered yet.
    private func noteSettingsVisit(snapshot: PermissionSnapshot) -> Bool {
        var visited = openedSettingsKinds
        openedSettingsKinds = []
        switch presentationCoordinator.state {
        case .presentingCompanion(let kind), .suspended(let kind):
            visited.insert(kind)
        case .idle, .awaitingSettings, .confirmingGrant:
            break
        }
        let stillDenied = visited
            .intersection([.accessibility, .inputMonitoring])
            .filter { !Self.isCapabilityGranted($0, in: snapshot) }
        guard !stillDenied.isEmpty else { return false }
        noteStillDeniedAfterSettings(stillDenied)
        return true
    }

    /// A live tick only has to notice TCC changes the coordinator cannot see on its own, and a pause
    /// from the menu or a shortcut, which leaves the tap and so the coordinator's status alone; tap
    /// lifecycle, relaunch advice and inject outcomes already reach this window through
    /// `applyCoordinatorStatus` (#259's status routing).
    private func handleLiveRefreshSignatureChange() {
        DevTypeLog.permission.debug("[Permission] UI Recovery live refresh — state changed")
        refreshPermissions(presentTapFailureAlert: false)
    }

    private func currentRenderSignature(snapshot: PermissionSnapshot? = nil) -> String {
        let resolvedSnapshot = snapshot ?? permissionSnapshotProvider()
        return [
            String(resolvedSnapshot.canListenTap),
            String(resolvedSnapshot.canUseAX),
            String(resolvedSnapshot.canPostEvents),
            String(engineStateProvider().isEnabled),
            voiceStatusProvider().signature,
            cdHash ?? "",
            String(ProcessIdentity.shared.cachedDevelopmentBundlePresent),
            String(requestInFlight)
        ].joined(separator: "|")
    }

    /// Refresh the dynamic permission diagnosis without replacing the controller or losing an
    /// in-flight request. The visible status, identity warnings, tab labels, and window chrome
    /// change immediately.
    func refreshLocalization() {
        guard isViewLoaded else { return }
        if let window = view.window {
            DevTypeTheme.styleWindow(window, title: loc.s("window.recovery"))
        }
        tabControl?.setLabel(loc.s("recovery.tab.status"), forSegment: Tab.status.rawValue)
        tabControl?.setLabel(loc.s("recovery.tab.diagnostics"), forSegment: Tab.diagnostics.rawValue)
        extendedGuidanceToggle?.refreshPresentation()
        actionBar?.invalidateLayout()
        presentationCoordinator.refreshLocalization()
        lastRenderedSignature = nil
        refreshPermissions(presentTapFailureAlert: false)
    }

    @objc private func tabChanged(_ sender: NSSegmentedControl) {
        applyTab(Tab(rawValue: sender.selectedSegment) ?? .status)
    }

    private func applyTab(_ tab: Tab) {
        let showDiagnostics = tab == .diagnostics
        statusScrollView?.isHidden = showDiagnostics
        diagnostics.view.isHidden = !showDiagnostics
        if showDiagnostics {
            DevTypeLog.permission.info("[Permission] UI Recovery → Diagnostics tab")
            diagnostics.didBecomeVisible()
        }
    }

    /// Deep link for the menu-bar "Diagnostics…" item: open straight on the
    /// evidence tab, regardless of which tab was showing last.
    func showDiagnostics() {
        guard isViewLoaded else {
            pendingTab = .diagnostics
            return
        }
        tabControl?.selectedSegment = Tab.diagnostics.rawValue
        applyTab(.diagnostics)
    }

    private func createPermissionRow(
        symbol: String,
        title: String,
        description: String,
        statusLabel: NSTextField,
        openTitle: String,
        openAction: Selector,
        requestAction: Selector,
        requestButtonOut: inout CapsuleButton?,
        rowOut: inout PermissionRowView?
    ) -> NSView {
        let openButton = CapsuleButton(
            title: openTitle,
            symbol: "gearshape",
            style: .secondary,
            target: self,
            action: openAction
        )
        let requestButton = CapsuleButton(
            title: loc.s("recovery.request"),
            symbol: "hand.raised",
            style: .primary,
            target: self,
            action: requestAction
        )
        requestButtonOut = requestButton

        let row = PermissionRowView(
            symbol: symbol,
            title: title,
            description: description,
            statusLabel: statusLabel,
            buttons: [openButton, requestButton]
        )
        let container = makeCard()
        container.setAccessibilityLabel(title)
        container.contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: container.contentView.topAnchor, constant: 12),
            row.leadingAnchor.constraint(equalTo: container.contentView.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: container.contentView.trailingAnchor, constant: -14),
            row.bottomAnchor.constraint(equalTo: container.contentView.bottomAnchor, constant: -12)
        ])
        rowOut = row
        return container
    }

    // MARK: - Capability refresh

    @objc private func refreshPermissions() {
        refreshPermissions(presentTapFailureAlert: true)
    }

    private func refreshPermissions(presentTapFailureAlert: Bool) {
        DevTypeLog.permission.info("[Permission] UI Recovery re-check capabilities")
        let status = refreshCoordinatorStatus(presentTapFailureAlert)
        applyCoordinatorStatus(status)
        onStatusChanged()
    }

    private func handleDragCompanionPermissionGranted() {
        DevTypeLog.permission.info(
            "[Permission] UI Recovery refreshing after drag companion detected grant"
        )
        refreshPermissions(presentTapFailureAlert: false)
    }

    /// Renders Recovery directly from a `PermissionCoordinator.Status` update without running
    /// any extra `PermissionProbe().snapshot()` calls. Unchanged updates are no-ops.
    func applyCoordinatorStatus(_ status: PermissionCoordinator.Status) {
        guard isViewLoaded else { return }

        let snapshot = status.snapshot
        // Every exit (including the unchanged-render early return) records what was seen, so the
        // next live tick only fires when TCC state actually moved.
        defer { liveRefresh?.recordSignature(currentRenderSignature(snapshot: snapshot)) }
        clearSettingsFallbackIfResolved(for: snapshot)
        voiceSection.refresh()
        presentationCoordinator.handlePermissionSnapshot(snapshot)

        let identity = ProcessIdentity.shared
        let bundleID = identity.bundleIdentifier
        let appPath = bundlePathProvider()
        let bundleInstallState = ProcessIdentity.classifyBundleInstallState(bundlePath: appPath)
        let resolvedCDHash = cdHash ?? identity.cachedCodeDirectoryHash
        let designatedRequirement = identity.cachedDesignatedRequirementString

        let siblings = siblingPathsProvider()
        let appsExists = FileManager.default.fileExists(atPath: ProcessIdentity.preferredInstalledAppPath)
        // Include on-disk `.build/DevType.app` even when that copy is not running. Read from the
        // async cache — resolving it inline would spawn `mdfind` on the main thread on every
        // re-check, and this window re-checks on activation, on every Request, and on every
        // post-request settle.
        let buildPresent = identity.cachedDevelopmentBundlePresent
        let runningIDs = NSWorkspace.shared.runningApplications.map(\.bundleIdentifier)
        var warningBits: [String] = []
        switch bundleInstallState {
        case .unpackaged:
            if let unpackaged = permissionCopy.unpackagedBinaryWarning(bundlePath: appPath) {
                warningBits.append(unpackaged)
            }
        case .relocatedAppBundle:
            if let relocated = permissionCopy.relocatedAppBundleWarning(bundlePath: appPath) {
                warningBits.append(relocated)
            }
        case .installedAtPreferredPath:
            break
        }
        if let dual = permissionCopy.dualInstallWarning(
            runningPath: appPath,
            applicationsExists: appsExists,
            buildBundleExists: buildPresent
        ) {
            warningBits.append(dual)
        }
        if let dup = permissionCopy.duplicateProcessWarning(siblingPaths: siblings) {
            warningBits.append(dup)
        }
        if let stale = permissionCopy.staleLegacyBundleWarning(runningBundleIDs: runningIDs) {
            warningBits.append(stale)
        }

        let tapRunning = status.tapRunning
        let engineState = engineStateProvider()
        let display = EngineDisplayStatus.resolve(
            snapshot: snapshot,
            isTapRunning: tapRunning,
            isEnabled: engineState.isEnabled,
            isSecureInputActive: engineState.isSecureInputActive,
            hasAttemptedTapStart: engineState.hasAttemptedTapStart
        )
        let recommendsRelaunch = status.recommendsRelaunchForAX
        let identityChanged = ProcessIdentity.shouldReOnboardForIdentityChange(
            currentCDHash: cdHash,
            currentPath: appPath
        )
        let grantedHash = UserDefaults.standard.string(
            forKey: ProcessIdentity.accessibilityGrantedCDHashDefaultsKey
        )
        let accessibilityReset = ProcessIdentity.accessibilityAppearsReset(
            grantedCDHash: grantedHash,
            currentCDHash: resolvedCDHash,
            isCurrentlyGranted: snapshot.canUseAX
        )
        let engineLabel = EngineDisplayPresentation.statusName(
            for: display,
            urgentInject: false,
            loc: loc
        )
        let guidancePresentation = PermissionRecoveryGuidancePolicy.resolve(
            snapshot: snapshot,
            status: status,
            secureInputLabel: display == .secure ? engineLabel : nil,
            isEngineEnabled: engineState.isEnabled,
            appPath: appPath,
            executablePath: identity.executablePath,
            cdHash: resolvedCDHash,
            identityChanged: identityChanged,
            accessibilityReset: accessibilityReset,
            siblingPaths: siblings,
            onboardingPosture: ProcessIdentity.onboardingPosture(),
            refusalKindResolver: Self.refusalKind(for:),
            loc: loc
        )

        let signature = RenderSignature(
            snapshot: snapshot,
            tapRunning: tapRunning,
            display: display,
            recommendsRelaunch: recommendsRelaunch,
            guidancePresentation: guidancePresentation,
            lastInjectOutcome: status.lastInjectOutcome,
            bundleID: bundleID,
            appPath: appPath,
            cdHash: resolvedCDHash,
            designatedRequirement: designatedRequirement,
            siblingPaths: siblings,
            warningBits: warningBits,
            identityChanged: identityChanged,
            accessibilityReset: accessibilityReset,
            requestInFlight: requestInFlight,
            language: loc.language
        )
        guard signature != lastRenderedSignature else { return }
        let previousSnapshot = lastRenderedSignature?.snapshot
        lastRenderedSignature = signature
        renderCount += 1

        if warningBits.isEmpty {
            duplicateWarningLabel.stringValue = ""
            duplicateWarningLabel.isHidden = true
        } else {
            duplicateWarningLabel.stringValue = warningBits.joined(separator: "\n")
            duplicateWarningLabel.isHidden = false
        }

        ProcessIdentity.rememberAccessibilityGranted(
            snapshot.canUseAX,
            cdHash: resolvedCDHash
        )

        updateStatusLabel(accessibilityStatusLabel, isGranted: snapshot.canUseAX)
        updateStatusLabel(inputMonitoringStatusLabel, isGranted: snapshot.canListenTap)
        updateStatusLabel(postEventStatusLabel, isGranted: snapshot.canPostEvents)
        // One strong button at a time: while Relaunch is the recommended step, Request steps back.
        let requestStyle: CapsuleButton.Style = guidancePresentation.relaunchEmphasis == .primary
            ? .secondary
            : .primary
        styleRequestButton(
            accessibilityRequestButton, in: accessibilityRow, isGranted: snapshot.canUseAX, style: requestStyle
        )
        styleRequestButton(
            inputMonitoringRequestButton, in: inputMonitoringRow, isGranted: snapshot.canListenTap, style: requestStyle
        )
        styleRequestButton(
            postEventRequestButton, in: postEventRow, isGranted: snapshot.canPostEvents, style: requestStyle
        )

        if let relaunchButton {
            relaunchButton.title = guidancePresentation.relaunchTitle
            relaunchButton.buttonStyle = guidancePresentation.relaunchEmphasis == .primary
                ? .primary
                : .secondary
            relaunchButton.setSymbol("arrow.clockwise")
        }
        resumeButton?.title = loc.s("home.action.resume")
        resumeButton?.isHidden = guidancePresentation.state != .paused
        actionBar?.invalidateLayout()

        updateSummaryAndGuidance(
            presentation: guidancePresentation,
            appPath: appPath,
            identityChanged: identityChanged,
            accessibilityReset: accessibilityReset,
            grantedHash: grantedHash
        )
        if let previousSnapshot, previousSnapshot != snapshot {
            announceCapabilityTransition(from: previousSnapshot, to: snapshot)
        }
        // The policy calls any idle tap a failed one. Before the first start attempt, clearing two
        // working grants would be wrong.
        resetKinds = guidancePresentation.state == .tapCreateFailed && display != .tapFailed
            ? []
            : guidancePresentation.resetKinds
        resetRequiresDisclosure = guidancePresentation.resetRequiresDisclosure
        updateResetButton()

        let evidence = PermissionDiagnosticsController.Evidence(
            bundleID: bundleID,
            appPath: appPath,
            cdHash: resolvedCDHash,
            designatedRequirement: designatedRequirement,
            siblingPaths: siblings,
            injectHealth: injectHealthSummary(
                snapshot: snapshot,
                tapRunning: tapRunning,
                isEngineEnabled: engineState.isEnabled,
                lastInjectOutcome: status.lastInjectOutcome
            )
        )
        lastDiagnosticsEvidence = evidence
        diagnostics.apply(evidence)

        // After successful re-grant for a new binary identity, update stored onboarding
        // CDHash/path so Recovery does not reopen forever on every launch.
        // CDHash must be non-nil before writing — if it is still loading, defer the update
        // via a ProcessIdentity callback so the stored hash is always consistent with the
        // path even when the Recovery window closes before the async codesign read finishes.
        if identityChanged, snapshot.canListenTap, tapRunning, snapshot.canUseAX {
            if let resolvedCDHash {
                ProcessIdentity.updateOnboardingIdentity(cdHash: resolvedCDHash, path: appPath)
                DevTypeLog.identity.info(
                    "[Identity] Recovery re-grant succeeded — stored onboarding identity updated"
                )
            } else {
                // CDHash still loading: schedule a self-contained update via ProcessIdentity
                // so the write happens even if this view controller is deallocated first.
                let pathSnapshot = appPath
                DevTypeLog.identity.info(
                    "[Identity] Recovery re-grant succeeded — CDHash pending; scheduling deferred identity update \(DevTypeLog.publicPathMetadata(pathSnapshot), privacy: .public)"
                )
                ProcessIdentity.shared.refreshCDHashAsync { deferredHash in
                    ProcessIdentity.updateOnboardingIdentity(cdHash: deferredHash, path: pathSnapshot)
                    DevTypeLog.identity.info(
                        "[Identity] Deferred identity update completed cdHash=\(deferredHash ?? "nil", privacy: .public) \(DevTypeLog.publicPathMetadata(pathSnapshot), privacy: .public)"
                    )
                }
            }
        }
    }

    private static func isCapabilityGranted(_ kind: PermissionKind, in snapshot: PermissionSnapshot) -> Bool {
        switch kind {
        case .accessibility:
            return snapshot.canUseAX
        case .inputMonitoring:
            return snapshot.canListenTap
        case .postEvent:
            return snapshot.canPostEvents
        case .microphone, .speechRecognition:
            return false
        }
    }

    private func clearSettingsFallbackIfResolved(for snapshot: PermissionSnapshot) {
        guard !settingsFallbackLabel.isHidden || !settingsFallbackLabel.stringValue.isEmpty else {
            settingsFallbackTargetKind = nil
            return
        }
        let targetGranted = settingsFallbackTargetKind.map {
            Self.isCapabilityGranted($0, in: snapshot)
        } ?? false
        if targetGranted || snapshot.isFullyCapable {
            settingsFallbackLabel.stringValue = ""
            settingsFallbackLabel.isHidden = true
            settingsFallbackTargetKind = nil
        }
    }

    private func updateSummaryAndGuidance(
        presentation: PermissionRecoveryGuidancePolicy.GuidancePresentation,
        appPath: String,
        identityChanged: Bool,
        accessibilityReset: Bool,
        grantedHash: String?
    ) {
        if accessibilityReset != lastLoggedAccessibilityReset {
            if accessibilityReset {
                DevTypeLog.identity.notice(
                    "[Identity] Accessibility appears reset grantedCDHash=\(grantedHash ?? "nil", privacy: .public) currentCDHash=\(self.cdHash ?? ProcessIdentity.shared.cachedCodeDirectoryHash ?? "nil", privacy: .public)"
                )
            }
            lastLoggedAccessibilityReset = accessibilityReset
        }
        if identityChanged != lastLoggedIdentityChanged {
            if identityChanged {
                DevTypeLog.identity.notice(
                    "[Identity] onboarding binary identity mismatch \(DevTypeLog.publicPathMetadata(appPath), privacy: .public) cdHash=\(self.cdHash ?? "nil", privacy: .public)"
                )
            }
            lastLoggedIdentityChanged = identityChanged
        }

        summaryLabel.stringValue = presentation.summaryText
        summaryLabel.textColor = Self.color(for: presentation.summaryTone)
        guidanceLabel.stringValue = presentation.guidanceText
        guidanceLabel.textColor = Self.color(for: presentation.guidanceTone)
        updateExtendedGuidance(presentation.troubleshootingBlocks)
    }

    private static func color(for tone: PermissionRecoveryGuidancePolicy.Tone) -> NSColor {
        switch tone {
        case .positive:
            return DevTypeTheme.statusGreen
        case .warning:
            return DevTypeTheme.statusOrange
        case .accent:
            return DevTypeTheme.accentBright
        case .secondary:
            return DevTypeTheme.textSecondary
        }
    }

    private func updateExtendedGuidance(_ blocks: [String]) {
        let text = blocks.joined(separator: "\n\n")
        extendedGuidanceLabel.stringValue = text
        let hasContent = !text.isEmpty
        extendedGuidanceToggle?.isHidden = !hasContent
        if !hasContent {
            extendedGuidanceToggle?.isExpanded = false
        } else {
            extendedGuidanceToggle?.refreshPresentation()
        }
    }

    /// One-line inject/tap health for the Diagnostics tab.
    private func injectHealthSummary(
        snapshot: PermissionSnapshot,
        tapRunning: Bool,
        isEngineEnabled: Bool,
        lastInjectOutcome: PermissionCoordinator.InjectOutcome?
    ) -> String {
        var parts: [String] = []
        if !isEngineEnabled && !snapshot.blocksDefaultEventTap {
            parts.append(loc.s("recovery.summary.paused"))
        } else if !tapRunning && !snapshot.blocksDefaultEventTap {
            parts.append(loc.s("recovery.health.tapExpected"))
        }
        if snapshot.isDegradedInject {
            parts.append(permissionCopy.degradedInjectTooltip(snapshot: snapshot))
        }
        if snapshot.canListenTap && snapshot.canUseAX && snapshot.canPostEvents && tapRunning {
            parts.append(loc.s("recovery.health.full"))
        } else if snapshot.canListenTap && snapshot.canUseAX && !snapshot.canPostEvents {
            parts.append(loc.s("recovery.health.axOnly"))
        } else if snapshot.canListenTap && !snapshot.canUseAX {
            parts.append(loc.s("recovery.health.refused"))
        }
        var health = parts.isEmpty ? loc.s("recovery.health.idle") : parts.joined(separator: " ")
        if let outcome = lastInjectOutcome {
            switch outcome {
            case .succeeded:
                health += loc.s("recovery.health.last.succeeded")
            case .postedUnverified:
                health += loc.s("recovery.health.last.posted")
            case .refused(let reason):
                health += loc.s("recovery.health.last.refused", reason)
            case .degradedAXOnly:
                health += loc.s("recovery.health.last.degraded")
            case .failedSilent:
                health += loc.s("recovery.health.last.failed")
            }
        }
        if !snapshot.isFullyCapable {
            health += "\n" + permissionCopy.livePreflightSummary(snapshot: snapshot)
        }
        return health
    }

    /// The kind recorded alongside this refusal, or — if provenance is somehow missing — the kind
    /// re-derived from the sentence by the *same* canonical classifier. The fallback reuses
    /// `PermissionCoordinator.refusalKind` rather than introducing a second rule set, so there is
    /// still exactly one place that decides what a refusal means.
    private static func refusalKind(for reason: String) -> InjectRefusalKind {
        PermissionCoordinator.shared.lastRecordedInjectRefuseProvenance?.kind
            ?? PermissionCoordinator.refusalKind(reason, path: nil)
    }

    /// Honest Recovery copy: do not blame Accessibility when AX is already granted, and name the
    /// *fix* rather than the fault.
    ///
    /// The `reason` string stays English (it is an engine diagnostic, and is only ever displayed
    /// — never matched on any more); the guidance wrapped around it is localized.
    ///
    /// This used to substring-match the refusal sentence, which meant almost everything fell
    /// through to the generic "click into a normal text field (not a password field)" — advice
    /// that was wrong for an erase-precondition refusal (the user was already in a normal text
    /// field) and actively misleading for a Post Events refusal (a permission problem). The kind
    /// now comes from the pipeline's own branch identifier, so each refusal gets its own remedy.
    static func guidanceForInjectRefuse(
        kind: InjectRefusalKind,
        reason: String,
        canUseAX: Bool
    ) -> String {
        PermissionRecoveryGuidancePolicy.guidanceForInjectRefuse(
            kind: kind,
            reason: reason,
            canUseAX: canUseAX,
            loc: LocalizationManager.shared
        )
    }

    private func announceCapabilityTransition(
        from previous: PermissionSnapshot,
        to current: PermissionSnapshot
    ) {
        let previous = unannouncedBaseline ?? previous
        // VoiceOver reads another app until DevType is in front again, usually System Settings.
        guard presentationCoordinator.isApplicationActive else {
            unannouncedBaseline = previous
            return
        }
        unannouncedBaseline = nil
        var changes: [String] = []
        if previous.canUseAX != current.canUseAX {
            changes.append("\(loc.s("recovery.cap.accessibility")): \(accessibilityStatusLabel.stringValue)")
        }
        if previous.canListenTap != current.canListenTap {
            changes.append("\(loc.s("recovery.cap.inputMonitoring")): \(inputMonitoringStatusLabel.stringValue)")
        }
        if previous.canPostEvents != current.canPostEvents {
            changes.append("\(loc.s("recovery.cap.postEvents")): \(postEventStatusLabel.stringValue)")
        }
        guard !changes.isEmpty else { return }
        announcementCoordinator.announceImmediate(
            "\(changes.joined(separator: ", ")). \(summaryLabel.stringValue)",
            priority: .high
        )
    }

    private func announceHeldTransition() {
        guard let baseline = unannouncedBaseline, let current = lastRenderedSignature?.snapshot else { return }
        announceCapabilityTransition(from: baseline, to: current)
    }

    private func updateStatusLabel(_ label: NSTextField, isGranted: Bool) {
        // §5.2: the ✓ / ⚠️ glyph is the non-colour channel; the AX value below
        // makes the state audible.
        label.stringValue = isGranted
            ? loc.s("recovery.status.granted")
            : loc.s("recovery.status.missing")
        label.textColor = isGranted ? DevTypeTheme.statusGreen : DevTypeTheme.accentBright
        label.dtBindFont(style: .caption2, weight: .bold)
        label.setAccessibilityValue(label.stringValue)
    }

    private func styleRequestButton(
        _ button: CapsuleButton?,
        in row: PermissionRowView?,
        isGranted: Bool,
        style: CapsuleButton.Style
    ) {
        guard let button else { return }
        let presentation = PermissionRequestButtonPresentation.resolve(
            isGranted: isGranted,
            requestInFlight: requestInFlight
        )
        button.isEnabled = presentation.isEnabled
        if presentation.isGranted {
            button.title = loc.s("recovery.granted")
            button.buttonStyle = .secondary
            button.setSymbol("checkmark")
        } else {
            button.title = loc.s("recovery.request")
            button.buttonStyle = style
            button.setSymbol("hand.raised")
        }
        // The row's status already says "Granted"; a disabled button repeating it is noise.
        button.isHidden = presentation.isGranted
        row?.buttonsDidChange()
    }

    // MARK: - Settings / request actions

    private func presentOpenResult(
        _ result: SettingsDeepLinker.OpenResult,
        kind: PermissionKind,
        didRequest: Bool
    ) {
        let identity = ProcessIdentity.shared
        let siblings = siblingPathsProvider()

        if !result.didOpen {
            DevTypeLog.permission.error(
                "[Permission] UI Recovery Settings open failed kind=\(DevTypeLog.kindName(kind), privacy: .public)"
            )
            let failureMessage = permissionCopy.settingsOpenFailureMessage(for: kind)
            settingsFallbackTargetKind = kind
            settingsFallbackLabel.stringValue = failureMessage
                + "\n"
                + permissionCopy.notListedInSettingsGuidance(
                    for: kind,
                    bundleID: identity.bundleIdentifier,
                    appPath: identity.bundlePath,
                    siblingPaths: siblings,
                    binaryPath: identity.executablePath,
                    includesPaths: false
                )
            settingsFallbackLabel.isHidden = false
            announcementCoordinator.announceImmediate(failureMessage, priority: .high)
            return
        }

        DevTypeLog.permission.info(
            "[Permission] UI Recovery Settings URL accepted kind=\(DevTypeLog.kindName(kind), privacy: .public) afterRequest=\(didRequest, privacy: .public)"
        )
        settingsFallbackTargetKind = kind
        if didRequest {
            settingsFallbackLabel.stringValue = permissionCopy.notListedInSettingsGuidance(
                for: kind,
                bundleID: identity.bundleIdentifier,
                appPath: identity.bundlePath,
                siblingPaths: siblings,
                binaryPath: identity.executablePath,
                includesPaths: false
            )
        } else {
            settingsFallbackLabel.stringValue = permissionCopy.openSettingsWithoutRequestHint(
                for: kind,
                bundleID: identity.bundleIdentifier
            )
        }
        settingsFallbackLabel.isHidden = false
        openedSettingsKinds.insert(kind)
        presentationCoordinator.openSettingsSucceeded(for: kind, anchorScreen: view.window?.screen)
        refreshPermissions(presentTapFailureAlert: false)
    }

    private func openSettings(for kind: PermissionKind) {
        SettingsDeepLinker.shared.open(for: kind) { [weak self] result in
            self?.presentOpenResult(result, kind: kind, didRequest: false)
        }
    }

    /// Voice permissions need none of the "not listed?" guidance the other three do, so only a
    /// failure to open System Settings is worth reporting.
    private func openVoiceSettings(for kind: PermissionKind) {
        SettingsDeepLinker.shared.open(for: kind) { [weak self] result in
            guard !result.didOpen else { return }
            self?.presentOpenResult(result, kind: kind, didRequest: false)
        }
    }

    @objc private func openAccessibilitySettings() {
        openSettings(for: .accessibility)
    }

    @objc private func openInputMonitoringSettings() {
        openSettings(for: .inputMonitoring)
    }

    @objc private func openPostEventSettings() {
        openSettings(for: .postEvent)
    }

    func handleActivatedApplication(bundleIdentifier: String) {
        presentationCoordinator.handleActivatedApplication(bundleIdentifier: bundleIdentifier)
    }

    /// Shared shape for all three Request buttons: show the "not listed?" hint up
    /// front, fire the real request, and delegate single-flight, focus-aware settle
    /// tracking to `presentationCoordinator`.
    ///
    /// Single-flight mirrors `PermissionOnboardingController.performRequest`: a
    /// second click while one settle is pending is ignored instead of stacking
    /// another settle — each settle refresh can surface the modal Tap Failed
    /// alert, and overlapping settles stacked one per click.
    private func request(
        kind: PermissionKind,
        logLabel: String,
        perform: () -> Void,
        stillMissingHint: String
    ) {
        guard !presentationCoordinator.isRequestInFlight else {
            DevTypeLog.permission.debug(
                "[Permission] UI Recovery request already in flight — ignoring \(logLabel, privacy: .public)"
            )
            return
        }
        DevTypeLog.permission.info("[Permission] UI Recovery Request \(logLabel, privacy: .public)")
        presentationCoordinator.beginRequest(for: kind)
        // Do NOT auto-open Settings. Offer Open if still denied after settle.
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

        let identity = ProcessIdentity.shared
        settingsFallbackTargetKind = kind
        settingsFallbackLabel.stringValue = permissionCopy.notListedInSettingsGuidance(
            for: kind,
            bundleID: identity.bundleIdentifier,
            appPath: identity.bundlePath,
            siblingPaths: siblingPathsProvider(),
            binaryPath: identity.executablePath,
            includesPaths: false
        )
        settingsFallbackLabel.isHidden = false

        perform()
        refreshPermissions(presentTapFailureAlert: false)
    }

    private func handleRequestSettleOutcome(
        _ outcome: PermissionRequestPresentationCoordinator.SettleOutcome,
        logLabel: String,
        stillMissingHint: String
    ) {
        switch outcome {
        case .stillMissing(let kind, _):
            DevTypeLog.permission.notice(
                "[Permission] UI Recovery \(logLabel, privacy: .public) still denied \(self.requestSettleInterval, privacy: .public)s after request"
            )
            settingsFallbackTargetKind = kind
            settingsFallbackLabel.stringValue += "\n" + stillMissingHint
            settingsFallbackLabel.isHidden = false
            announcementCoordinator.announceImmediate(stillMissingHint, priority: .high)
        case .granted:
            break
        }
        refreshPermissions(presentTapFailureAlert: true)
    }

    private static var openSettingsThenRelaunchHint: String {
        LocalizationManager.shared.s("recovery.stillMissing")
    }

    @objc private func requestAccessibility() {
        request(
            kind: .accessibility,
            logLabel: "Accessibility",
            perform: {
                if let requestHandler {
                    requestHandler(.accessibility)
                } else {
                    let result = PermissionRequester.shared.requestAccessibility()
                    PermissionCoordinator.shared.noteAccessibilityRequestResult(
                        preflightGranted: result.preflightGranted
                    )
                }
            },
            stillMissingHint: Self.openSettingsThenRelaunchHint
        )
    }

    @objc private func requestInputMonitoring() {
        request(
            kind: .inputMonitoring,
            logLabel: "Input Monitoring",
            perform: {
                if let requestHandler {
                    requestHandler(.inputMonitoring)
                } else {
                    let result = PermissionRequester.shared.requestInputMonitoring()
                    PermissionCoordinator.shared.noteListenRequestResult(
                        preflightGranted: result.preflightGranted
                    )
                }
            },
            stillMissingHint: Self.openSettingsThenRelaunchHint
        )
    }

    @objc private func requestPostEvent() {
        request(
            kind: .postEvent,
            logLabel: "Post Events",
            perform: {
                if let requestHandler {
                    requestHandler(.postEvent)
                } else {
                    _ = PermissionRequester.shared.requestPostEvent()
                }
            },
            stillMissingHint: loc.s("recovery.stillMissingPost")
        )
    }

    @objc private func resumeExpansion() {
        resumeHandler()
        refreshPermissions(presentTapFailureAlert: true)
        // The button is gone now, so say what pressing it did.
        announcementCoordinator.announceImmediate(summaryLabel.stringValue, priority: .high)
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func relaunchApp() {
        DevTypeLog.app.info("[App] relaunch from Permission Recovery")
        // A failed spawn must not become an unrequested quit — say so and stay running.
        let didRelaunch = relaunchHandler?() ?? AppRelauncher.relaunch()
        guard didRelaunch else {
            let message = loc.s("recovery.relaunchFailed")
            guidanceLabel.stringValue = message
            guidanceLabel.textColor = DevTypeTheme.redBright
            announcementCoordinator.announceImmediate(message, priority: .high)
            return
        }
    }

    // MARK: - Reset permissions

    private func updateResetButton() {
        resetButton.title = loc.s("permission.reset.button")
        resetButton.toolTip = loc.s("permission.reset.help")
        resetButton.setAccessibilityHelp(loc.s("permission.reset.help"))
        resetButton.isEnabled = !resetFlow.isRunning
        let isBehindClosedDisclosure = resetRequiresDisclosure && extendedGuidanceToggle?.isExpanded != true
        let isHidden = !resetFlow.isAvailable || resetKinds.isEmpty || isBehindClosedDisclosure
        resetButton.isHidden = isHidden
        resetBar?.isHidden = isHidden
        resetBar?.invalidateLayout()
    }

    @objc private func resetPermissionsTapped() {
        resetFlow.start(kinds: resetKinds, window: view.window)
    }

    private func showResetFailure(_ message: String) {
        // Restarts the tap if its grants are still there, then leaves the reason on screen.
        refreshPermissions(presentTapFailureAlert: false)
        guidanceLabel.stringValue = message
        guidanceLabel.textColor = DevTypeTheme.redBright
        announcementCoordinator.announceImmediate(message, priority: .high)
    }

    /// In-app Test Expansion — real inject into a controlled NSTextView lab (not Notes).
    @objc private func runTestExpansion() {
        TestExpansionLab.run(from: view.window)
    }

    // MARK: - Testing Hooks

    var tabControlForTesting: NSSegmentedControl? { tabControl }
    var diagnosticsForTesting: PermissionDiagnosticsController { diagnostics }
    var focusManagerForTesting: WindowFocusManager { focusManager }
    var accessibilityStatusTextForTesting: String { accessibilityStatusLabel.stringValue }
    var inputMonitoringStatusTextForTesting: String { inputMonitoringStatusLabel.stringValue }
    var postEventStatusTextForTesting: String { postEventStatusLabel.stringValue }
    var accessibilityRequestButtonForTesting: CapsuleButton? { accessibilityRequestButton }
    var inputMonitoringRequestButtonForTesting: CapsuleButton? { inputMonitoringRequestButton }
    var postEventRequestButtonForTesting: CapsuleButton? { postEventRequestButton }
    var relaunchButtonForTesting: CapsuleButton? { relaunchButton }
    var resumeButtonForTesting: CapsuleButton? { resumeButton }
    var statusPaneForTesting: NSStackView { statusPane }
    var actionRowForTesting: AdaptiveButtonBar? { actionBar }
    var resetButtonForTesting: CapsuleButton { resetButton }
    var voiceSectionForTesting: VoicePermissionsSectionView { voiceSection }
    var summaryLabelForTesting: AutoWrappingLabel { summaryLabel }
    var guidanceLabelForTesting: AutoWrappingLabel { guidanceLabel }
    var extendedGuidanceLabelForTesting: AutoWrappingLabel { extendedGuidanceLabel }
    var summaryTextForTesting: String { summaryLabel.stringValue }
    var guidanceTextForTesting: String { guidanceLabel.stringValue }
    var guidanceTextColorForTesting: NSColor? { guidanceLabel.textColor }
    var extendedGuidanceToggleForTesting: CapsuleButton? { extendedGuidanceToggle }
    var extendedGuidanceTextForTesting: String { extendedGuidanceLabel.stringValue }
    var isExtendedGuidanceHiddenForTesting: Bool { extendedGuidanceLabel.isHidden }
    var isExtendedGuidanceToggleHiddenForTesting: Bool { extendedGuidanceToggle?.isHidden ?? true }
    var duplicateWarningTextForTesting: String { duplicateWarningLabel.stringValue }
    var isDuplicateWarningHiddenForTesting: Bool { duplicateWarningLabel.isHidden }
    var settingsFallbackLabelForTesting: NSTextField { settingsFallbackLabel }
    var dragCompanionForTesting: PermissionDragCompanionController { presentationCoordinator.dragCompanion }
    var presentationCoordinatorForTesting: PermissionRequestPresentationCoordinator { presentationCoordinator }
    var isObservingSystemSettingsActivationForTesting: Bool {
        presentationCoordinator.isObservingSystemSettingsActivation
    }

    var renderCountForTesting: Int { renderCount }
    var isLiveRefreshRunningForTesting: Bool { liveRefresh?.isRunning == true }
    var lastDiagnosticsEvidenceForTesting: PermissionDiagnosticsController.Evidence? { lastDiagnosticsEvidence }

    func showSettingsFallbackForTesting(kind: PermissionKind?, text: String) {
        settingsFallbackTargetKind = kind
        settingsFallbackLabel.stringValue = text
        settingsFallbackLabel.isHidden = false
    }

    func presentOpenResultForTesting(
        _ result: SettingsDeepLinker.OpenResult,
        kind: PermissionKind,
        didRequest: Bool = false
    ) {
        presentOpenResult(result, kind: kind, didRequest: didRequest)
    }

    func handleRequestSettleOutcomeForTesting(
        _ outcome: PermissionRequestPresentationCoordinator.SettleOutcome,
        logLabel: String = "Accessibility",
        stillMissingHint: String = LocalizationManager.shared.s("recovery.stillMissing")
    ) {
        handleRequestSettleOutcome(outcome, logLabel: logLabel, stillMissingHint: stillMissingHint)
    }

    var requestInFlightForTesting: Bool { presentationCoordinator.isRequestInFlight }

    func setRequestInFlightForTesting(_ inFlight: Bool) {
        presentationCoordinator.setRequestInFlightForTesting(inFlight)
    }

    func refreshPermissionsForTesting() {
        refreshPermissions()
    }

    @discardableResult
    func handleLiveRefreshTickForTesting(requireVisible: Bool = false) -> Bool {
        liveRefresh?.tick(requireVisible: requireVisible) ?? false
    }
}
