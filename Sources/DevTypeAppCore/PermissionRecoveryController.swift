import AppKit
import ExpanderEngine
import SwiftUI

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
/// Both render from a single capability probe per refresh via SwiftUI in `NSHostingController`.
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

    private let permissionSnapshotProvider: () -> PermissionSnapshot
    private let requestHandler: ((PermissionKind) -> Void)?
    private let workspaceNotificationCenter: NotificationCenter
    private let requestSettleInterval: TimeInterval
    private let onStatusChanged: () -> Void
    private let refreshCoordinatorStatus: (_ presentTapFailureAlert: Bool) -> PermissionCoordinator.Status
    private let latestCoordinatorStatusProvider: () -> PermissionCoordinator.Status?
    private let engineStateProvider: () -> EngineState

    let diagnostics = PermissionDiagnosticsController()
    let viewModel: PermissionRecoveryViewModel
    private(set) var hostingController: NSHostingController<DevTypeEnvironmentRoot<PermissionRecoveryView>>?

    /// Menu-bar "Diagnostics…" asks for the evidence tab before the view exists.
    private var pendingTab: PermissionRecoveryTab?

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
    private var systemSettingsActivationObserver: NSObjectProtocol?
    private var activeDragCompanionKind: PermissionKind?
    private var liveRefresh: PermissionLiveRefreshController?

    init(
        permissionSnapshotProvider: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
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
        self.requestHandler = requestHandler
        // The default helper reads the same snapshot seam as this window, not live TCC.
        self.dragCompanion = dragCompanion ?? PermissionDragCompanionController(probe: permissionSnapshotProvider)
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.requestSettleInterval = requestSettleInterval
        self.onStatusChanged = onStatusChanged
        self.refreshCoordinatorStatus = refreshCoordinatorStatus
        self.latestCoordinatorStatusProvider = latestCoordinatorStatusProvider
        self.engineStateProvider = engineStateProvider
        self.viewModel = PermissionRecoveryViewModel(diagnosticsViewModel: diagnostics.viewModel)
        super.init(nibName: nil, bundle: nil)
        wireViewModelCallbacks()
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

    private func wireViewModelCallbacks() {
        viewModel.onTabChanged = { [weak self] tab in
            self?.applyTab(tab)
        }
        viewModel.onOpenAccessibility = { [weak self] in
            self?.openAccessibilitySettings()
        }
        viewModel.onRequestAccessibility = { [weak self] in
            self?.requestAccessibility()
        }
        viewModel.onOpenInputMonitoring = { [weak self] in
            self?.openInputMonitoringSettings()
        }
        viewModel.onRequestInputMonitoring = { [weak self] in
            self?.requestInputMonitoring()
        }
        viewModel.onOpenPostEvent = { [weak self] in
            self?.openPostEventSettings()
        }
        viewModel.onRequestPostEvent = { [weak self] in
            self?.requestPostEvent()
        }
        viewModel.onRelaunch = { [weak self] in
            self?.relaunchApp()
        }
        viewModel.onRecheck = { [weak self] in
            self?.refreshPermissions()
        }
        viewModel.onTestExpansion = { [weak self] in
            self?.runTestExpansion()
        }
        viewModel.onToggleExtendedGuidance = { [weak self] in
            self?.toggleExtendedGuidance()
        }
    }

    // MARK: - Layout

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        addChild(diagnostics)

        let host = NSHostingController(
            rootView: DevTypeEnvironmentRoot {
                PermissionRecoveryView(viewModel: self.viewModel)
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

        if let pendingTab {
            self.pendingTab = nil
            viewModel.selectedTab = pendingTab
            applyTab(pendingTab)
        }
        self.view = root
    }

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
        WindowOrdering.makeKeyAndOrderFront(view.window, context: "PermissionRecovery")
        viewModel.requestInitialFocus()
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
        viewModel.localizationVersion &+= 1
        dragCompanion.refreshLocalization()
        lastRenderedSignature = nil
        refreshPermissions(presentTapFailureAlert: false)
        viewModel.requestInitialFocus()
    }

    private func applyTab(_ tab: PermissionRecoveryTab) {
        viewModel.selectedTab = tab
        if tab == .diagnostics {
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
        applyTab(.diagnostics)
    }

    @objc private func toggleExtendedGuidance() {
        let nowExpanded = !viewModel.isExtendedGuidanceExpanded
        viewModel.isExtendedGuidanceExpanded = nowExpanded
        let announcement = nowExpanded ? loc.s("recovery.less") : loc.s("recovery.more")
        DevTypeAccessibility.announce(announcement, in: view.window)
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
        let appPath = identity.bundlePath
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
        if let unpackaged = permissionCopy.unpackagedBinaryWarning(bundlePath: appPath) {
            warningBits.append(unpackaged)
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

        viewModel.duplicateWarningText = warningBits.joined(separator: "\n")
        viewModel.livePreflightText = permissionCopy.livePreflightSummary(snapshot: snapshot)
        viewModel.livePreflightColor = snapshot.isFullyCapable
            ? DevTypeTheme.statusGreen : DevTypeTheme.accentBright
        ProcessIdentity.rememberAccessibilityGranted(
            snapshot.canUseAX,
            cdHash: resolvedCDHash
        )

        updateCapabilityRow(
            &viewModel.accessibilityRow,
            kind: .accessibility,
            titleKey: "recovery.cap.accessibility",
            isGranted: snapshot.canUseAX
        )
        updateCapabilityRow(
            &viewModel.inputMonitoringRow,
            kind: .inputMonitoring,
            titleKey: "recovery.cap.inputMonitoring",
            isGranted: snapshot.canListenTap
        )
        updateCapabilityRow(
            &viewModel.postEventRow,
            kind: .postEvent,
            titleKey: "recovery.cap.postEvents",
            isGranted: snapshot.canPostEvents
        )

        viewModel.relaunchTitle = needsRelaunch
            ? loc.s("recovery.relaunchRecommended")
            : loc.s("recovery.relaunch")
        viewModel.relaunchIsPrimary = needsRelaunch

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
        if identityChanged, snapshot.canListenTap, tapRunning, snapshot.canUseAX {
            if let resolvedCDHash {
                ProcessIdentity.updateOnboardingIdentity(cdHash: resolvedCDHash, path: appPath)
                DevTypeLog.identity.info(
                    "[Identity] Recovery re-grant succeeded — stored onboarding identity updated"
                )
            } else {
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
        guard !viewModel.settingsFallbackText.isEmpty else {
            settingsFallbackTargetKind = nil
            return
        }
        let targetGranted = settingsFallbackTargetKind.map {
            Self.isCapabilityGranted($0, in: snapshot)
        } ?? false
        if targetGranted || snapshot.isFullyCapable {
            viewModel.settingsFallbackText = ""
            settingsFallbackTargetKind = nil
        }
    }

    private func updateCapabilityRow(
        _ row: inout PermissionCapabilityRowState,
        kind: PermissionKind,
        titleKey: String,
        isGranted: Bool
    ) {
        let presentation = PermissionRequestButtonPresentation.resolve(
            isGranted: isGranted,
            requestInFlight: requestInFlight
        )
        row.title = loc.s(titleKey)
        row.description = permissionCopy.unlockDescription(for: kind)
        row.openTitle = permissionCopy.openSettingsButtonTitle(for: kind)
        row.isGranted = isGranted
        row.statusText = isGranted
            ? loc.s("recovery.status.granted")
            : loc.s("recovery.status.missing")
        row.isRequestEnabled = presentation.isEnabled
        if presentation.isGranted {
            row.requestTitle = loc.s("recovery.granted")
            row.requestSymbol = "checkmark"
            row.requestIsPrimary = false
        } else {
            row.requestTitle = loc.s("recovery.request")
            row.requestSymbol = "hand.raised"
            row.requestIsPrimary = true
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

        let tapWord = tapRunning ? loc.s("recovery.tap.running") : loc.s("recovery.tap.notRunning")
        if snapshot.canListenTap && tapRunning && snapshot.isFullyCapable {
            viewModel.summaryText = loc.s("recovery.summary.allGood", engineLabel)
            viewModel.summaryColor = DevTypeTheme.statusGreen
            viewModel.guidanceText = loc.s("recovery.guidance.allGood", bundleID)
            viewModel.guidanceColor = DevTypeTheme.statusGreen
        } else if snapshot.canListenTap && tapRunning && snapshot.isDegradedInject {
            viewModel.summaryText = loc.s("recovery.summary.degraded", engineLabel)
            viewModel.summaryColor = DevTypeTheme.statusOrange
            viewModel.guidanceText = permissionCopy.degradedInjectTooltip(snapshot: snapshot)
            viewModel.guidanceColor = DevTypeTheme.statusOrange
        } else if snapshot.canListenTap && snapshot.canUseAX && !tapRunning {
            viewModel.summaryText = loc.s("recovery.summary.tapCreateFailed", engineLabel)
            viewModel.summaryColor = DevTypeTheme.statusOrange
            viewModel.guidanceText = permissionCopy.tapCreateFailedDespiteListenGuidance
            viewModel.guidanceColor = DevTypeTheme.statusOrange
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
            viewModel.summaryText = summary
            viewModel.summaryColor = DevTypeTheme.accentBright

            if identityChanged || accessibilityReset {
                viewModel.guidanceText = permissionCopy.binaryChangedGuidance(
                    appPath: appPath,
                    cdHash: cdHash
                )
                viewModel.guidanceColor = DevTypeTheme.statusOrange
            } else if snapshot.inputMonitoringBlocksEventTap || !snapshot.canUseAX || !snapshot.canPostEvents {
                viewModel.guidanceText = permissionCopy.settingsToggleMismatchGuidance(
                    executablePath: ProcessIdentity.shared.executablePath,
                    cdHash: cdHash
                )
                viewModel.guidanceColor = DevTypeTheme.statusOrange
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
                viewModel.guidanceText = loc.s("recovery.guidance.finishGranting")
                viewModel.guidanceColor = DevTypeTheme.textSecondary
            }
        }

        if !siblingPaths.isEmpty {
            viewModel.guidanceText += "\n" + loc.s(
                "recovery.guidance.siblings",
                ProcessIdentity.preferredInstalledAppPath
            )
            viewModel.guidanceColor = DevTypeTheme.statusOrange
        }

        // Failed inject outcomes bump urgency (not a quiet Active).
        if let outcome = lastInjectOutcome {
            switch outcome {
            case .succeeded, .degradedAXOnly:
                break
            case .postedUnverified:
                viewModel.guidanceText = loc.s("recovery.inject.postedUnverified")
            case .refused(let reason):
                viewModel.summaryColor = DevTypeTheme.accentBright
                if snapshot.canListenTap && tapRunning {
                    viewModel.summaryText = loc.s("recovery.inject.refusedSummary", engineLabel)
                    viewModel.guidanceText = Self.guidanceForInjectRefuse(
                        kind: Self.refusalKind(for: reason),
                        reason: reason,
                        canUseAX: snapshot.canUseAX
                    )
                    viewModel.guidanceColor = DevTypeTheme.statusOrange
                }
            case .failedSilent:
                viewModel.summaryText = loc.s(
                    "recovery.inject.failedSummary",
                    tapWord,
                    engineLabel
                )
                viewModel.summaryColor = DevTypeTheme.accentBright
                viewModel.guidanceText = loc.s("recovery.inject.failedGuidance")
                viewModel.guidanceColor = DevTypeTheme.statusOrange
            }
        }

        updateExtendedGuidance(extended)
    }

    private func updateExtendedGuidance(_ blocks: [String]) {
        let text = blocks.joined(separator: "\n\n")
        viewModel.extendedGuidanceText = text
        if text.isEmpty {
            viewModel.isExtendedGuidanceExpanded = false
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

    private static func refusalKind(for reason: String) -> InjectRefusalKind {
        PermissionCoordinator.shared.lastRecordedInjectRefuseProvenance?.kind
            ?? PermissionCoordinator.refusalKind(reason, path: nil)
    }

    static func guidanceForInjectRefuse(
        kind: InjectRefusalKind,
        reason: String,
        canUseAX: Bool
    ) -> String {
        let loc = LocalizationManager.shared
        guard canUseAX else { return loc.s("recovery.refuse.ax", reason) }
        return kind.guidanceTakesReason
            ? loc.s(kind.guidanceKey, reason)
            : loc.s(kind.guidanceKey)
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
            viewModel.settingsFallbackText = permissionCopy.settingsOpenFailureMessage(for: kind)
                + "\n"
                + permissionCopy.notListedInSettingsGuidance(
                    for: kind,
                    bundleID: identity.bundleIdentifier,
                    appPath: identity.bundlePath,
                    siblingPaths: siblings,
                    binaryPath: identity.executablePath
                )
            return
        }

        DevTypeLog.permission.info(
            "[Permission] UI Recovery Settings URL accepted kind=\(DevTypeLog.kindName(kind), privacy: .public) afterRequest=\(didRequest, privacy: .public)"
        )
        settingsFallbackTargetKind = kind
        if didRequest {
            viewModel.settingsFallbackText = permissionCopy.notListedInSettingsGuidance(
                for: kind,
                bundleID: identity.bundleIdentifier,
                appPath: identity.bundlePath,
                siblingPaths: siblings,
                binaryPath: identity.executablePath
            )
        } else {
            viewModel.settingsFallbackText = permissionCopy.openSettingsWithoutRequestHint(
                for: kind,
                bundleID: identity.bundleIdentifier
            )
        }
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
        viewModel.settingsFallbackText = permissionCopy.notListedInSettingsGuidance(
            for: kind,
            bundleID: identity.bundleIdentifier,
            appPath: identity.bundlePath,
            siblingPaths: identity.siblingPaths(),
            binaryPath: identity.executablePath
        )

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
                self.viewModel.settingsFallbackText += "\n" + stillMissingHint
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
        guard AppRelauncher.relaunch() else {
            viewModel.guidanceText = loc.s("recovery.relaunchFailed")
            viewModel.guidanceColor = DevTypeTheme.redBright
            return
        }
    }

    /// In-app Test Expansion — real inject into a controlled NSTextView lab (not Notes).
    @objc private func runTestExpansion() {
        TestExpansionLab.run(from: view.window)
    }

    // MARK: - Testing Hooks

    var accessibilityStatusTextForTesting: String { viewModel.accessibilityRow.statusText }
    var inputMonitoringStatusTextForTesting: String { viewModel.inputMonitoringRow.statusText }
    var postEventStatusTextForTesting: String { viewModel.postEventRow.statusText }
    var accessibilityRequestButtonForTesting: CapsuleButton? {
        makeRequestButtonProxy(for: viewModel.accessibilityRow, action: #selector(requestAccessibility))
    }
    var inputMonitoringRequestButtonForTesting: CapsuleButton? {
        makeRequestButtonProxy(for: viewModel.inputMonitoringRow, action: #selector(requestInputMonitoring))
    }
    var postEventRequestButtonForTesting: CapsuleButton? {
        makeRequestButtonProxy(for: viewModel.postEventRow, action: #selector(requestPostEvent))
    }
    var relaunchButtonForTesting: CapsuleButton? {
        CapsuleButton(
            title: viewModel.relaunchTitle,
            symbol: "arrow.clockwise",
            style: viewModel.relaunchIsPrimary ? .primary : .secondary,
            target: self,
            action: #selector(relaunchApp)
        )
    }
    var summaryTextForTesting: String { viewModel.summaryText }
    var guidanceTextForTesting: String { viewModel.guidanceText }
    var settingsFallbackLabelForTesting: NSTextField {
        let label = NSTextField(wrappingLabelWithString: viewModel.settingsFallbackText)
        label.isHidden = viewModel.settingsFallbackText.isEmpty
        return label
    }
    var dragCompanionForTesting: PermissionDragCompanionController { dragCompanion }
    var isObservingSystemSettingsActivationForTesting: Bool { systemSettingsActivationObserver != nil }
    var renderCountForTesting: Int { renderCount }
    var isLiveRefreshRunningForTesting: Bool { liveRefresh?.isRunning == true }
    var lastDiagnosticsEvidenceForTesting: PermissionDiagnosticsController.Evidence? { lastDiagnosticsEvidence }

    private func makeRequestButtonProxy(
        for row: PermissionCapabilityRowState,
        action: Selector
    ) -> CapsuleButton {
        let button = CapsuleButton(
            title: row.requestTitle,
            symbol: row.requestSymbol,
            style: row.requestIsPrimary ? .primary : .secondary,
            target: self,
            action: action
        )
        button.isEnabled = row.isRequestEnabled
        return button
    }

    func showSettingsFallbackForTesting(kind: PermissionKind?, text: String) {
        settingsFallbackTargetKind = kind
        viewModel.settingsFallbackText = text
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
