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
        let needsRelaunch: Bool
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
    private let bundlePathProvider: () -> String
    private let requestHandler: ((PermissionKind) -> Void)?
    private let workspaceNotificationCenter: NotificationCenter
    private let requestSettleInterval: TimeInterval
    private let onStatusChanged: () -> Void
    private let refreshCoordinatorStatus: (_ presentTapFailureAlert: Bool) -> PermissionCoordinator.Status
    private let latestCoordinatorStatusProvider: () -> PermissionCoordinator.Status?
    private let engineStateProvider: () -> EngineState

    private let livePreflightLabel = NSTextField(wrappingLabelWithString: "")
    private let duplicateWarningLabel = NSTextField(wrappingLabelWithString: "")
    private let summaryLabel = NSTextField(wrappingLabelWithString: "")
    private let guidanceLabel = NSTextField(wrappingLabelWithString: "")
    private let settingsFallbackLabel = NSTextField(wrappingLabelWithString: "")
    private let extendedGuidanceLabel = NSTextField(wrappingLabelWithString: "")
    private var extendedGuidanceToggle: CapsuleButton?
    private var relaunchButton: CapsuleButton?

    private let accessibilityStatusLabel = NSTextField(labelWithString: "")
    private let inputMonitoringStatusLabel = NSTextField(labelWithString: "")
    private let postEventStatusLabel = NSTextField(labelWithString: "")

    private var accessibilityRequestButton: CapsuleButton?
    private var inputMonitoringRequestButton: CapsuleButton?
    private var postEventRequestButton: CapsuleButton?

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
    private var renderCount = 0
    private var lastDiagnosticsEvidence: PermissionDiagnosticsController.Evidence?

    /// Cadence for live polling while the Recovery window is visible.
    static let liveRefreshInterval: TimeInterval = PermissionLiveRefreshController.defaultInterval

    /// How long after a Request before TCC is re-checked. Matches
    /// `PermissionOnboardingController.requestSettleInterval`.
    static let requestSettleInterval: TimeInterval = 1.0

    /// Single-flight for the post-Request settle — same contract as Onboarding's
    /// `performRequest` (see its doc comment): each settle ends in a refresh whose
    /// tap-failure branch can raise a modal alert, so N stacked settles meant N
    /// stacked alerts from nothing worse than an impatient double-click.
    private var pendingRequestSettle: DispatchWorkItem?
    private var requestInFlight = false
    /// Invalidates a settle that was already dequeued when the window disappears. Cancelling a
    /// DispatchWorkItem is best-effort; the generation check prevents a late callback from
    /// clearing a newer request or presenting stale recovery state.
    private var requestGeneration: UInt64 = 0

    // Permission-facing labels are localized through LocalizationManager so recovery guidance
    // remains consistent with the selected app language.
    private let loc = LocalizationManager.shared
    private var permissionCopy: PermissionCopy.Localized {
        PermissionCopy.localized(using: loc)
    }
    private let dragCompanion: PermissionDragCompanionController
    let focusManager = WindowFocusManager()
    private var systemSettingsActivationObserver: NSObjectProtocol?
    private var activeDragCompanionKind: PermissionKind?
    private var liveRefresh: PermissionLiveRefreshController?

    init(
        permissionSnapshotProvider: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
        bundlePathProvider: @escaping () -> String = { ProcessIdentity.shared.bundlePath },
        requestHandler: ((PermissionKind) -> Void)? = nil,
        dragCompanion: PermissionDragCompanionController? = nil,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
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
        }
    ) {
        self.permissionSnapshotProvider = permissionSnapshotProvider
        self.bundlePathProvider = bundlePathProvider
        self.requestHandler = requestHandler
        // The default helper reads the same snapshot seam as this window, not live TCC.
        self.dragCompanion = dragCompanion ?? PermissionDragCompanionController(probe: permissionSnapshotProvider)
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.requestSettleInterval = requestSettleInterval
        self.onStatusChanged = onStatusChanged
        self.refreshCoordinatorStatus = refreshCoordinatorStatus
        self.latestCoordinatorStatusProvider = latestCoordinatorStatusProvider
        self.engineStateProvider = engineStateProvider
        super.init(nibName: nil, bundle: nil)
        if self.dragCompanion.onPermissionGranted == nil {
            self.dragCompanion.onPermissionGranted = { [weak self] _, _ in
                self?.handleDragCompanionPermissionGranted()
            }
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
                self?.handleLiveRefreshSignatureChange()
            }
        )
    }

    deinit {
        liveRefresh?.stop()
        if let systemSettingsActivationObserver {
            workspaceNotificationCenter.removeObserver(systemSettingsActivationObserver)
        }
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

        let tabs = NSSegmentedControl(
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
        livePreflightLabel.dtBindFont(style: .caption2, weight: .semibold, family: .monospaced)
        livePreflightLabel.textColor = DevTypeTheme.accentBright
        livePreflightLabel.preferredMaxLayoutWidth = 540
        summaryLabel.dtBindFont(style: .footnote, weight: .bold)
        summaryLabel.preferredMaxLayoutWidth = 540
        guidanceLabel.dtBindFont(style: .caption2)
        guidanceLabel.preferredMaxLayoutWidth = 540
        guidanceLabel.textColor = DevTypeTheme.textSecondary
        duplicateWarningLabel.dtBindFont(style: .caption2, weight: .semibold)
        duplicateWarningLabel.textColor = DevTypeTheme.statusOrange
        // Identity/path warnings are the longest copy on this screen. Size their intrinsic
        // height against the narrowest supported rendered card, then let wider windows use the
        // same safe height; the status pane scrolls, so correctness wins over shaving one line.
        duplicateWarningLabel.preferredMaxLayoutWidth = 340
        duplicateWarningLabel.isHidden = true
        settingsFallbackLabel.dtBindFont(style: .caption2)
        settingsFallbackLabel.preferredMaxLayoutWidth = 340
        settingsFallbackLabel.textColor = DevTypeTheme.statusOrange
        settingsFallbackLabel.isHidden = true
        for label in [
            livePreflightLabel, summaryLabel, guidanceLabel,
            duplicateWarningLabel, settingsFallbackLabel
        ] {
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }

        let statusCard = makeCard()
        let statusStack = NSStackView(views: [
            summaryLabel, livePreflightLabel, guidanceLabel, duplicateWarningLabel
        ])
        statusStack.orientation = .vertical
        statusStack.alignment = .width
        statusStack.spacing = 6
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        statusCard.contentView.addSubview(statusStack)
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
            requestButtonOut: &accessRequest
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
            requestButtonOut: &inputRequest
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
            requestButtonOut: &postRequest
        )
        postEventRequestButton = postRequest

        // MARK: Action row
        let relaunchBtn = CapsuleButton(
            title: loc.s("recovery.relaunch"),
            symbol: "arrow.clockwise",
            style: .primary,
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
        let actionRow = NSStackView(views: [relaunchBtn, refreshBtn, testExpandBtn])
        actionRow.orientation = .horizontal
        actionRow.spacing = 10
        actionRow.distribution = .fillEqually
        actionRow.translatesAutoresizingMaskIntoConstraints = false

        // MARK: Long-tail troubleshooting, collapsed by default
        let toggle = CapsuleButton(
            title: loc.s("recovery.more"),
            symbol: "chevron.down",
            style: .secondary,
            target: self,
            action: #selector(toggleExtendedGuidance)
        )
        toggle.translatesAutoresizingMaskIntoConstraints = false
        toggle.isHidden = true
        extendedGuidanceToggle = toggle
        extendedGuidanceLabel.dtBindFont(style: .caption2)
        extendedGuidanceLabel.textColor = DevTypeTheme.textSecondary
        extendedGuidanceLabel.preferredMaxLayoutWidth = 560
        extendedGuidanceLabel.isHidden = true

        pane.addArrangedSubview(statusCard)
        pane.addArrangedSubview(settingsFallbackLabel)
        pane.addArrangedSubview(accessCard)
        pane.addArrangedSubview(inputCard)
        pane.addArrangedSubview(postCard)
        pane.addArrangedSubview(actionRow)
        pane.addArrangedSubview(toggle)
        pane.addArrangedSubview(extendedGuidanceLabel)

        for card in [statusCard, accessCard, inputCard, postCard] {
            card.trailingAnchor.constraint(equalTo: pane.trailingAnchor).isActive = true
        }
        actionRow.trailingAnchor.constraint(equalTo: pane.trailingAnchor).isActive = true
        extendedGuidanceLabel.trailingAnchor.constraint(equalTo: pane.trailingAnchor).isActive = true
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
        clearDragCompanionTracking()
        SettingsDeepLinker.shared.cancelPendingOpen()
        requestGeneration &+= 1
        pendingRequestSettle?.cancel()
        pendingRequestSettle = nil
        requestInFlight = false
    }

    /// Called from AppDelegate when returning from System Settings.
    func refreshFromAppActivation() {
        DevTypeLog.permission.info("[Permission] UI Recovery refresh from app activation")
        let status = latestCoordinatorStatusProvider() ?? refreshCoordinatorStatus(false)
        applyCoordinatorStatus(status)
    }

    /// A live tick only has to notice TCC changes the coordinator cannot see on its own; tap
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
        dragCompanion.refreshLocalization()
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

    @objc private func toggleExtendedGuidance() {
        let showing = !extendedGuidanceLabel.isHidden
        extendedGuidanceLabel.isHidden = showing
        extendedGuidanceToggle?.title = showing ? loc.s("recovery.more") : loc.s("recovery.less")
        extendedGuidanceToggle?.setSymbol(showing ? "chevron.down" : "chevron.up")
    }

    private func createPermissionRow(
        symbol: String,
        title: String,
        description: String,
        statusLabel: NSTextField,
        openTitle: String,
        openAction: Selector,
        requestAction: Selector,
        requestButtonOut: inout CapsuleButton?
    ) -> NSView {
        let container = makeCard()

        let badge = IconBadgeView(symbol: symbol, tint: DevTypeTheme.accent, size: 34, pointSize: 15)

        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        let titleField = DevTypeTheme.makeLabel(title, style: .body, weight: .bold, color: DevTypeTheme.textPrimary)
        let descField = NSTextField(wrappingLabelWithString: description)
        descField.dtBindFont(style: .caption2)
        descField.textColor = DevTypeTheme.textSecondary
        descField.lineBreakMode = .byWordWrapping
        descField.setContentCompressionResistancePriority(.required, for: .vertical)
        descField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        textStack.addArrangedSubview(titleField)
        textStack.addArrangedSubview(descField)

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

        let buttonStack = NSStackView(views: [openButton, requestButton])
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 8

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        // §5.1: the capability row is one meaningful unit — name it so VoiceOver
        // announces "Accessibility, granted" rather than three loose labels.
        container.setAccessibilityLabel(title)
        statusLabel.setAccessibilityLabel(title)
        openButton.setAccessibilityLabel("\(openTitle) — \(title)")
        requestButton.setAccessibilityLabel("\(loc.s("recovery.request")) — \(title)")

        // Keep the explanatory copy on a full-width row. The earlier single horizontal row
        // squeezed it between two buttons and a status badge, producing 70–96 pt text columns
        // and visibly clipping required permission guidance in the default 640 pt window.
        let summaryRow = NSStackView(views: [badge, textStack, statusLabel])
        summaryRow.translatesAutoresizingMaskIntoConstraints = false
        summaryRow.orientation = .horizontal
        summaryRow.alignment = .top
        summaryRow.spacing = 12
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        buttonStack.translatesAutoresizingMaskIntoConstraints = false
        container.contentView.addSubview(summaryRow)
        container.contentView.addSubview(buttonStack)

        NSLayoutConstraint.activate([
            summaryRow.topAnchor.constraint(equalTo: container.contentView.topAnchor, constant: 12),
            summaryRow.leadingAnchor.constraint(equalTo: container.contentView.leadingAnchor, constant: 14),
            summaryRow.trailingAnchor.constraint(equalTo: container.contentView.trailingAnchor, constant: -14),
            buttonStack.topAnchor.constraint(equalTo: summaryRow.bottomAnchor, constant: 10),
            buttonStack.trailingAnchor.constraint(equalTo: container.contentView.trailingAnchor, constant: -14),
            buttonStack.bottomAnchor.constraint(equalTo: container.contentView.bottomAnchor, constant: -12)
        ])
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
        if let activeKind = activeDragCompanionKind,
           PermissionDragCompanionController.isGranted(kind: activeKind, snapshot: snapshot) {
            clearDragCompanionTracking()
        }

        let identity = ProcessIdentity.shared
        let bundleID = identity.bundleIdentifier
        let appPath = bundlePathProvider()
        let bundleInstallState = ProcessIdentity.classifyBundleInstallState(bundlePath: appPath)
        let resolvedCDHash = cdHash ?? identity.cachedCodeDirectoryHash
        let designatedRequirement = identity.cachedDesignatedRequirementString

        let siblings = identity.siblingPaths()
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
        let needsRelaunch = !snapshot.isFullyCapable || recommendsRelaunch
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

        let signature = RenderSignature(
            snapshot: snapshot,
            tapRunning: tapRunning,
            display: display,
            recommendsRelaunch: recommendsRelaunch,
            needsRelaunch: needsRelaunch,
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
        lastRenderedSignature = signature
        renderCount += 1

        if warningBits.isEmpty {
            duplicateWarningLabel.stringValue = ""
            duplicateWarningLabel.isHidden = true
        } else {
            duplicateWarningLabel.stringValue = warningBits.joined(separator: "\n")
            duplicateWarningLabel.isHidden = false
        }

        livePreflightLabel.stringValue = permissionCopy.livePreflightSummary(snapshot: snapshot)
        livePreflightLabel.textColor = snapshot.isFullyCapable
            ? DevTypeTheme.statusGreen : DevTypeTheme.accentBright
        ProcessIdentity.rememberAccessibilityGranted(
            snapshot.canUseAX,
            cdHash: resolvedCDHash
        )

        updateStatusLabel(accessibilityStatusLabel, isGranted: snapshot.canUseAX)
        updateStatusLabel(inputMonitoringStatusLabel, isGranted: snapshot.canListenTap)
        updateStatusLabel(postEventStatusLabel, isGranted: snapshot.canPostEvents)
        styleRequestButton(accessibilityRequestButton, isGranted: snapshot.canUseAX)
        styleRequestButton(inputMonitoringRequestButton, isGranted: snapshot.canListenTap)
        styleRequestButton(postEventRequestButton, isGranted: snapshot.canPostEvents)

        if let relaunchButton {
            if needsRelaunch {
                relaunchButton.title = loc.s("recovery.relaunchRecommended")
                relaunchButton.buttonStyle = .primary
                relaunchButton.setSymbol("arrow.clockwise")
            } else {
                relaunchButton.title = loc.s("recovery.relaunch")
                relaunchButton.buttonStyle = .secondary
                relaunchButton.setSymbol("arrow.clockwise")
            }
        }

        updateSummaryAndGuidance(
            snapshot: snapshot,
            display: display,
            tapRunning: tapRunning,
            recommendsRelaunch: recommendsRelaunch,
            lastInjectOutcome: status.lastInjectOutcome,
            bundleID: bundleID,
            appPath: appPath,
            siblingPaths: siblings,
            identityChanged: identityChanged,
            accessibilityReset: accessibilityReset,
            grantedHash: grantedHash
        )

        let evidence = PermissionDiagnosticsController.Evidence(
            bundleID: bundleID,
            appPath: appPath,
            cdHash: resolvedCDHash,
            designatedRequirement: designatedRequirement,
            siblingPaths: siblings,
            injectHealth: injectHealthSummary(
                snapshot: snapshot,
                tapRunning: tapRunning,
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
        snapshot: PermissionSnapshot,
        display: EngineDisplayStatus,
        tapRunning: Bool,
        recommendsRelaunch: Bool,
        lastInjectOutcome: PermissionCoordinator.InjectOutcome?,
        bundleID: String,
        appPath: String,
        siblingPaths: [String],
        identityChanged: Bool,
        accessibilityReset: Bool,
        grantedHash: String?
    ) {
        let engineLabel = EngineDisplayPresentation.statusName(
            for: display,
            urgentInject: false,
            loc: loc
        )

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

        // Long-tail advice collects here and lands behind the disclosure, so the
        // card above stays one readable instruction instead of four paragraphs.
        var extended: [String] = []

        // §6.1: every one of these was an interpolated English literal.
        let tapWord = tapRunning ? loc.s("recovery.tap.running") : loc.s("recovery.tap.notRunning")
        if snapshot.canListenTap && tapRunning && snapshot.isFullyCapable {
            summaryLabel.stringValue = loc.s("recovery.summary.allGood", engineLabel)
            summaryLabel.textColor = DevTypeTheme.statusGreen
            guidanceLabel.stringValue = loc.s("recovery.guidance.allGood", bundleID)
            guidanceLabel.textColor = DevTypeTheme.statusGreen
        } else if snapshot.canListenTap && tapRunning && snapshot.isDegradedInject {
            summaryLabel.stringValue = loc.s("recovery.summary.degraded", engineLabel)
            summaryLabel.textColor = DevTypeTheme.statusOrange
            guidanceLabel.stringValue = permissionCopy.degradedInjectTooltip(snapshot: snapshot)
            guidanceLabel.textColor = DevTypeTheme.statusOrange
        } else if snapshot.canListenTap && snapshot.canUseAX && !tapRunning {
            // Distinct from "permissions denied": Listen+AX OK but tapCreate failed.
            summaryLabel.stringValue = loc.s("recovery.summary.tapCreateFailed", engineLabel)
            summaryLabel.textColor = DevTypeTheme.statusOrange
            guidanceLabel.stringValue = permissionCopy.tapCreateFailedDespiteListenGuidance
            guidanceLabel.textColor = DevTypeTheme.statusOrange
        } else {
            var summary = loc.s(
                "recovery.summary.missing",
                permissionCopy.missingCapabilitiesSummary(snapshot),
                tapWord,
                engineLabel
            )
            if snapshot.blocksDefaultEventTap {
                summary += loc.s("recovery.suffix.listenAXRequired")
            }
            if accessibilityReset {
                summary += loc.s("recovery.suffix.axReset")
            }
            if identityChanged {
                summary += loc.s("recovery.suffix.identityChanged")
            }
            summaryLabel.stringValue = summary
            summaryLabel.textColor = DevTypeTheme.accentBright

            if identityChanged || accessibilityReset {
                guidanceLabel.stringValue = permissionCopy.binaryChangedGuidance(
                    appPath: appPath,
                    cdHash: cdHash
                )
                guidanceLabel.textColor = DevTypeTheme.statusOrange
            } else if snapshot.inputMonitoringBlocksEventTap || !snapshot.canUseAX || !snapshot.canPostEvents {
                // Settings-on / preflight-off is the common stuck state after wrong-copy grants.
                guidanceLabel.stringValue = permissionCopy.settingsToggleMismatchGuidance(
                    executablePath: ProcessIdentity.shared.executablePath,
                    cdHash: cdHash
                )
                guidanceLabel.textColor = DevTypeTheme.statusOrange
                if recommendsRelaunch || !snapshot.isFullyCapable {
                    extended.append(
                        permissionCopy.relaunchAfterSettingsGuidance(
                            missingNames: permissionCopy.missingCapabilityNames(snapshot)
                        )
                    )
                }
                extended.append(permissionCopy.staleLegacyBundleIdGuidance)
                extended.append(permissionCopy.staleTCCRecordGuidance)
            } else {
                guidanceLabel.stringValue = loc.s("recovery.guidance.finishGranting")
                guidanceLabel.textColor = DevTypeTheme.textSecondary
            }
        }

        if !siblingPaths.isEmpty {
            guidanceLabel.stringValue += "\n" + loc.s(
                "recovery.guidance.siblings",
                ProcessIdentity.preferredInstalledAppPath
            )
            guidanceLabel.textColor = DevTypeTheme.statusOrange
        }

        // Failed inject outcomes bump urgency (not a quiet Active).
        if let outcome = lastInjectOutcome {
            switch outcome {
            case .succeeded, .degradedAXOnly:
                break
            case .postedUnverified:
                // Informational only — Cmd+V was sent, but AX can't confirm (normal for Chrome,
                // Electron, and apps that hide accessibility values). Do not override summary color.
                guidanceLabel.stringValue = loc.s("recovery.inject.postedUnverified")
            case .refused(let reason):
                summaryLabel.textColor = DevTypeTheme.accentBright
                if snapshot.canListenTap && tapRunning {
                    summaryLabel.stringValue = loc.s("recovery.inject.refusedSummary", engineLabel)
                    guidanceLabel.stringValue = Self.guidanceForInjectRefuse(
                        kind: Self.refusalKind(for: reason),
                        reason: reason,
                        canUseAX: snapshot.canUseAX
                    )
                    guidanceLabel.textColor = DevTypeTheme.statusOrange
                }
            case .failedSilent:
                summaryLabel.stringValue = loc.s(
                    "recovery.inject.failedSummary",
                    tapWord,
                    engineLabel
                )
                summaryLabel.textColor = DevTypeTheme.accentBright
                guidanceLabel.stringValue = loc.s("recovery.inject.failedGuidance")
                guidanceLabel.textColor = DevTypeTheme.statusOrange
            }
        }

        updateExtendedGuidance(extended)
    }

    private func updateExtendedGuidance(_ blocks: [String]) {
        let text = blocks.joined(separator: "\n\n")
        extendedGuidanceLabel.stringValue = text
        let hasContent = !text.isEmpty
        extendedGuidanceToggle?.isHidden = !hasContent
        if !hasContent {
            extendedGuidanceLabel.isHidden = true
            extendedGuidanceToggle?.title = loc.s("recovery.more")
            extendedGuidanceToggle?.setSymbol("chevron.down")
        }
    }

    /// One-line inject/tap health for the Diagnostics tab.
    private func injectHealthSummary(
        snapshot: PermissionSnapshot,
        tapRunning: Bool,
        lastInjectOutcome: PermissionCoordinator.InjectOutcome?
    ) -> String {
        var parts: [String] = []
        if !tapRunning && snapshot.canListenTap {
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
        let loc = LocalizationManager.shared
        // A missing Accessibility grant outranks whichever branch refused: nothing else can be
        // acted on until it is restored.
        guard canUseAX else { return loc.s("recovery.refuse.ax", reason) }
        return kind.guidanceTakesReason
            ? loc.s(kind.guidanceKey, reason)
            : loc.s(kind.guidanceKey)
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

    private func styleRequestButton(_ button: CapsuleButton?, isGranted: Bool) {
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
            button.buttonStyle = .primary
            button.setSymbol("hand.raised")
        }
    }

    // MARK: - Settings / request actions

    private func presentOpenResult(
        _ result: SettingsDeepLinker.OpenResult,
        kind: PermissionKind,
        didRequest: Bool
    ) {
        let identity = ProcessIdentity.shared
        let siblings = identity.siblingPaths()

        if !result.didOpen {
            DevTypeLog.permission.error(
                "[Permission] UI Recovery Settings open failed kind=\(DevTypeLog.kindName(kind), privacy: .public)"
            )
            settingsFallbackTargetKind = kind
            settingsFallbackLabel.stringValue = permissionCopy.settingsOpenFailureMessage(for: kind)
                + "\n"
                + permissionCopy.notListedInSettingsGuidance(
                    for: kind,
                    bundleID: identity.bundleIdentifier,
                    appPath: identity.bundlePath,
                    siblingPaths: siblings,
                    binaryPath: identity.executablePath
                )
            settingsFallbackTargetKind = kind
            settingsFallbackLabel.isHidden = false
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
                binaryPath: identity.executablePath
            )
        } else {
            settingsFallbackLabel.stringValue = permissionCopy.openSettingsWithoutRequestHint(
                for: kind,
                bundleID: identity.bundleIdentifier
            )
        }
        settingsFallbackTargetKind = kind
        settingsFallbackLabel.isHidden = false
        dragCompanion.show(for: kind, anchorScreen: view.window?.screen)
        refreshPermissions(presentTapFailureAlert: false)
    }

    private func openSettings(for kind: PermissionKind) {
        SettingsDeepLinker.shared.open(for: kind) { [weak self] result in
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

    private static func isDragCompanionEligibleKind(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .accessibility, .inputMonitoring:
            return true
        case .postEvent, .microphone, .speechRecognition:
            return false
        }
    }

    private func startObservingSystemSettingsActivation(for kind: PermissionKind) {
        stopObservingSystemSettingsActivation()
        guard Self.isDragCompanionEligibleKind(kind) else { return }
        activeDragCompanionKind = kind
        systemSettingsActivationObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            self?.handleWorkspaceApplicationActivation(notification)
        }
    }

    private func stopObservingSystemSettingsActivation() {
        if let systemSettingsActivationObserver {
            workspaceNotificationCenter.removeObserver(systemSettingsActivationObserver)
            self.systemSettingsActivationObserver = nil
        }
        activeDragCompanionKind = nil
    }

    private func clearDragCompanionTracking() {
        stopObservingSystemSettingsActivation()
        dragCompanion.dismiss()
    }

    private func handleWorkspaceApplicationActivation(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleIdentifier = app.bundleIdentifier else {
            return
        }
        handleActivatedApplication(bundleIdentifier: bundleIdentifier)
    }

    func handleActivatedApplication(bundleIdentifier: String) {
        guard SettingsDeepLinker.systemSettingsBundleIdentifiers.contains(bundleIdentifier),
              let kind = activeDragCompanionKind else {
            return
        }
        dragCompanion.show(for: kind, anchorScreen: view.window?.screen)
    }

    /// Shared shape for all three Request buttons: show the "not listed?" hint up
    /// front, fire the real request, then re-check exactly once once TCC has had
    /// time to settle.
    ///
    /// Single-flight mirrors `PermissionOnboardingController.performRequest`: a
    /// second click while one settle is pending is ignored instead of stacking
    /// another settle — each settle refresh can surface the modal Tap Failed
    /// alert, and overlapping settles stacked one per click.
    private func request(
        kind: PermissionKind,
        logLabel: String,
        perform: () -> Void,
        stillMissing: @escaping () -> Bool,
        stillMissingHint: String
    ) {
        guard !requestInFlight else {
            DevTypeLog.permission.debug(
                "[Permission] UI Recovery request already in flight — ignoring \(logLabel, privacy: .public)"
            )
            return
        }
        DevTypeLog.permission.info("[Permission] UI Recovery Request \(logLabel, privacy: .public)")
        requestInFlight = true
        requestGeneration &+= 1
        let generation = requestGeneration
        pendingRequestSettle?.cancel()
        startObservingSystemSettingsActivation(for: kind)

        let identity = ProcessIdentity.shared
        settingsFallbackTargetKind = kind
        settingsFallbackLabel.stringValue = permissionCopy.notListedInSettingsGuidance(
            for: kind,
            bundleID: identity.bundleIdentifier,
            appPath: identity.bundlePath,
            siblingPaths: identity.siblingPaths(),
            binaryPath: identity.executablePath
        )
        settingsFallbackTargetKind = kind
        settingsFallbackLabel.isHidden = false

        // Do NOT auto-open Settings. Offer Open if still denied after settle.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.requestGeneration == generation else { return }
            self.pendingRequestSettle = nil
            self.requestInFlight = false
            if stillMissing() {
                DevTypeLog.permission.notice(
                    "[Permission] UI Recovery \(logLabel, privacy: .public) still denied \(self.requestSettleInterval, privacy: .public)s after request"
                )
                self.settingsFallbackTargetKind = kind
                self.settingsFallbackLabel.stringValue += "\n" + stillMissingHint
                self.settingsFallbackLabel.isHidden = false
                if Self.isDragCompanionEligibleKind(kind) {
                    self.dragCompanion.show(for: kind, anchorScreen: self.view.window?.screen)
                }
            } else {
                self.clearDragCompanionTracking()
            }
            self.refreshPermissions()
        }
        pendingRequestSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + requestSettleInterval, execute: work)

        perform()
        refreshPermissions()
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
            stillMissing: { [weak self] in !(self?.permissionSnapshotProvider().canUseAX ?? false) },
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
            stillMissing: { [weak self] in !(self?.permissionSnapshotProvider().canListenTap ?? false) },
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
            stillMissing: { [weak self] in !(self?.permissionSnapshotProvider().canPostEvents ?? false) },
            stillMissingHint: loc.s("recovery.stillMissingPost")
        )
    }

    @objc private func relaunchApp() {
        DevTypeLog.app.info("[App] relaunch from Permission Recovery")
        // A failed spawn must not become an unrequested quit — say so and stay running.
        guard AppRelauncher.relaunch() else {
            guidanceLabel.stringValue = loc.s("recovery.relaunchFailed")
            guidanceLabel.textColor = DevTypeTheme.redBright
            return
        }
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
    var summaryTextForTesting: String { summaryLabel.stringValue }
    var guidanceTextForTesting: String { guidanceLabel.stringValue }
    var duplicateWarningTextForTesting: String { duplicateWarningLabel.stringValue }
    var isDuplicateWarningHiddenForTesting: Bool { duplicateWarningLabel.isHidden }
    var settingsFallbackLabelForTesting: NSTextField { settingsFallbackLabel }
    var dragCompanionForTesting: PermissionDragCompanionController { dragCompanion }
    var isObservingSystemSettingsActivationForTesting: Bool { systemSettingsActivationObserver != nil }
    var renderCountForTesting: Int { renderCount }
    var isLiveRefreshRunningForTesting: Bool { liveRefresh?.isRunning == true }
    var lastDiagnosticsEvidenceForTesting: PermissionDiagnosticsController.Evidence? { lastDiagnosticsEvidence }

    func showSettingsFallbackForTesting(kind: PermissionKind?, text: String) {
        settingsFallbackTargetKind = kind
        settingsFallbackLabel.stringValue = text
        settingsFallbackLabel.isHidden = false
    }

    func setRequestInFlightForTesting(_ inFlight: Bool) {
        requestInFlight = inFlight
    }

    func refreshPermissionsForTesting() {
        refreshPermissions()
    }

    @discardableResult
    func handleLiveRefreshTickForTesting(requireVisible: Bool = false) -> Bool {
        liveRefresh?.tick(requireVisible: requireVisible) ?? false
    }
}
