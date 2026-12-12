import AppKit
import ExpanderEngine

/// First-run guided wizard: Permissions Checklist → Ready & Try Expansion.
final class PermissionOnboardingController: NSViewController {
    enum Step: Int, CaseIterable {
        case permissions
        case done
    }

    static func initialStep(for snapshot: PermissionSnapshot) -> Step {
        (snapshot.canUseAX && snapshot.canListenTap) ? .done : .permissions
    }

    /// Longest the wizard waits for `codesign` before marking the troubleshooting hash readout unavailable.
    static let cdHashWatchdogInterval: TimeInterval = 15.0

    /// Cadence for re-rendering while the window is open. Grants can land without the app ever
    /// deactivating (a TCC prompt answered in place, `tccutil`, another window flipping a
    /// toggle), and `applicationDidBecomeActive` never fires for those.
    static let liveRefreshInterval: TimeInterval = 1.5

    /// Settle before re-reading TCC after a Request — the daemon updates asynchronously.
    static let requestSettleInterval: TimeInterval = 1.0

    private let onFinished: (Bool) -> Void
    private let store: SnippetStore
    private let checklistStore: OnboardingChecklistStore
    private let snapshotProvider: () -> PermissionSnapshot
    private var step: Step

    // Permission-facing labels are localized through LocalizationManager so the first-run
    // recovery flow does not fall back to English-only guidance.
    private let loc = LocalizationManager.shared
    private var permissionCopy: PermissionCopy.Localized {
        PermissionCopy.localized(using: loc)
    }

    private struct PermissionChecklistRow {
        let container: NSView
        let iconView: NSImageView
        let titleField: NSTextField
        let priorityBadge: PillBadgeView
        let grantedLabel: NSTextField
        let actionsStack: NSStackView
        let requestButton: CapsuleButton
        let openSettingsButton: CapsuleButton?

        func update(
            title: String,
            badgeText: String,
            badgeTint: NSColor,
            isGranted: Bool,
            grantedText: String,
            requestTitle: String,
            openSettingsTitle: String,
            requestInFlight: Bool,
            ungrantedSymbol: String,
            ungrantedTint: NSColor
        ) {
            let symbol = isGranted ? "checkmark.circle.fill" : ungrantedSymbol
            let tint = isGranted ? DevTypeTheme.greenStatus : ungrantedTint
            iconView.image = DevTypeTheme.tintedSymbol(
                symbol,
                size: 16,
                weight: .semibold,
                color: tint
            )
            titleField.stringValue = title
            priorityBadge.update(text: badgeText, tint: badgeTint)
            grantedLabel.stringValue = grantedText
            grantedLabel.isHidden = !isGranted
            actionsStack.isHidden = isGranted
            requestButton.title = requestTitle
            requestButton.isEnabled = !requestInFlight
            requestButton.setAccessibilityLabel("\(requestTitle) \(title)")
            if let openSettingsButton {
                openSettingsButton.title = openSettingsTitle
                openSettingsButton.setAccessibilityLabel("\(openSettingsTitle) \(title)")
            }
            let stateText = isGranted ? grantedText : badgeText
            container.dtApplyAccessibility(
                role: .group,
                label: "\(title), \(badgeText): \(stateText)"
            )
        }
    }

    private let titleLabel = NSTextField(labelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    // Theme-reactive surfaces (ThemedSurfaceView) so Light/Dark and display-option
    // changes repaint them, matching the rest of the wizard chrome.
    private let permissionsChecklist = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackground },
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: 10,
        observesDisplayOptions: true
    )
    private var textReplacementRow: PermissionChecklistRow?
    private var keyboardListeningRow: PermissionChecklistRow?
    private var terminalSupportRow: PermissionChecklistRow?
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let anomalyBanner = ThemedSurfaceView(
        background: { DevTypeTheme.statusOrange.withAlphaComponent(0.12) },
        border: { DevTypeTheme.statusOrange.withAlphaComponent(0.35) },
        borderWidth: 1,
        cornerRadius: 10,
        observesDisplayOptions: true
    )
    private let anomalyLabel = NSTextField(wrappingLabelWithString: "")
    private let troubleshootingDisclosureButton = NSButton(
        title: LocalizationManager.shared.s("onboarding.troubleshooting.title"),
        target: nil,
        action: nil
    )
    private let identityBlock = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackgroundStrong },
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: 10,
        observesDisplayOptions: true
    )
    private let identityLabel = NSTextField(wrappingLabelWithString: "")
    private var isTroubleshootingExpanded = false

    private let sandboxContainer = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackground },
        border: { DevTypeTheme.accent.withAlphaComponent(0.32) },
        borderWidth: 1,
        cornerRadius: 10,
        observesDisplayOptions: true
    )
    private let sandboxTitleLabel = NSTextField(labelWithString: "")
    private let sandboxHintLabel = NSTextField(wrappingLabelWithString: "")
    private let sandboxChipsStack = NSStackView()
    private let sandboxField = NSTextField()
    private let sandboxVerifiedBadge = NSStackView()
    private let sandboxVerifiedLabel = NSTextField(labelWithString: "")
    private var sandboxStarterSnippets: [SnippetModel] = []
    private var selectedSandboxTrigger: String?
    private var hasPreparedDoneSandbox = false
    private var didVerifySandboxExpansion = false
    private var checklistObserver: NSObjectProtocol?
    private var sandboxTextObserver: NSObjectProtocol?
    private var primaryButton: CapsuleButton?
    private var secondaryButton: CapsuleButton?
    private var utilityButton: CapsuleButton?
    private let cancelButton = NSButton(
        title: LocalizationManager.shared.s("onboarding.skip"),
        target: nil,
        action: nil
    )
    private var backButton: CapsuleButton?
    private var stepPill: PillBadgeView?
    private var progressSegments: [ThemedSurfaceView] = []

    private var cdHash: String?
    private var cdHashLoadFinished = false
    private var cdHashWatchdog: DispatchWorkItem?

    /// Single-flight for the post-Request settle. Double-clicking Request used to stack one
    /// settle block per click, each calling `refresh(presentTapFailureAlert: true)` — which stacks
    /// one modal Tap Failed alert per click on top of the wizard.
    private var pendingRequestSettle: DispatchWorkItem?
    private var requestInFlight = false

    /// Suppresses auto-advance from Step 1 to Step 2 after the user explicitly clicks Back.
    private var didNavigateBackFromDone = false

    /// Live re-render while visible, plus the state fingerprint that decides whether a tick is
    /// worth acting on. Re-rendering unconditionally would wipe the transient "still missing…"
    /// hints a moment after they appear.
    private var liveRefreshTimer: Timer?
    private var lastRenderedSignature: String?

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

    init(
        store: SnippetStore = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        snapshotProvider: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
        onFinished: @escaping (Bool) -> Void
    ) {
        self.store = store
        self.checklistStore = checklistStore
        self.snapshotProvider = snapshotProvider
        self.onFinished = onFinished
        self.step = Self.initialStep(for: snapshotProvider())
        super.init(nibName: nil, bundle: nil)
    }

    deinit {
        if let checklistObserver {
            NotificationCenter.default.removeObserver(checklistObserver)
        }
        if let sandboxTextObserver {
            NotificationCenter.default.removeObserver(sandboxTextObserver)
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
            text: loc.s("onboarding.step", step.rawValue + 1, Step.allCases.count),
            tint: DevTypeTheme.accent
        )
        stepPill = pill
        mainView.addSubview(pill)

        progressSegments = (0..<Step.allCases.count).map { _ in
            let segment = ThemedSurfaceView(
                background: { DevTypeTheme.subtleControlFill },
                cornerRadius: 2
            )
            segment.translatesAutoresizingMaskIntoConstraints = false
            return segment
        }
        let progressStack = NSStackView(views: progressSegments)
        progressStack.orientation = .horizontal
        progressStack.spacing = 6
        progressStack.distribution = .fillEqually
        progressStack.translatesAutoresizingMaskIntoConstraints = false
        mainView.addSubview(progressStack)

        // MARK: Content card (scrollable — step text varies in length)
        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        mainView.addSubview(scrollView)

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = document

        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.06))
        card.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(card)
        let content = card.contentView

        titleLabel.font = DevTypeTheme.font(17, .bold)
        titleLabel.textColor = DevTypeTheme.textPrimary
        bodyLabel.font = DevTypeTheme.font(12)
        bodyLabel.textColor = DevTypeTheme.textSecondary
        bodyLabel.preferredMaxLayoutWidth = 500
        statusLabel.font = DevTypeTheme.font(11.5, .semibold)
        statusLabel.textColor = DevTypeTheme.textSecondary
        statusLabel.preferredMaxLayoutWidth = 500

        // Interactive 3-row permissions checklist shown on Step 1 (Permissions).
        permissionsChecklist.translatesAutoresizingMaskIntoConstraints = false
        permissionsChecklist.isHidden = true

        let textRow = makePermissionChecklistRow(
            requestAction: #selector(requestAccessibilityAction),
            openSettingsAction: #selector(openAccessibilitySettingsAction)
        )
        let listenRow = makePermissionChecklistRow(
            requestAction: #selector(requestInputMonitoringAction),
            openSettingsAction: #selector(openInputMonitoringSettingsAction)
        )
        let terminalRow = makePermissionChecklistRow(
            requestAction: #selector(requestPostEventsAction),
            openSettingsAction: nil
        )
        textReplacementRow = textRow
        keyboardListeningRow = listenRow
        terminalSupportRow = terminalRow

        let checklistRowsStack = NSStackView(views: [
            textRow.container,
            DevTypeTheme.makeHairline(),
            listenRow.container,
            DevTypeTheme.makeHairline(),
            terminalRow.container
        ])
        checklistRowsStack.orientation = .vertical
        checklistRowsStack.alignment = .width
        checklistRowsStack.spacing = 0
        checklistRowsStack.translatesAutoresizingMaskIntoConstraints = false
        permissionsChecklist.addSubview(checklistRowsStack)
        NSLayoutConstraint.activate([
            checklistRowsStack.topAnchor.constraint(equalTo: permissionsChecklist.topAnchor),
            checklistRowsStack.leadingAnchor.constraint(equalTo: permissionsChecklist.leadingAnchor),
            checklistRowsStack.trailingAnchor.constraint(equalTo: permissionsChecklist.trailingAnchor),
            checklistRowsStack.bottomAnchor.constraint(equalTo: permissionsChecklist.bottomAnchor)
        ])

        // Calm inline anomaly banner — only shown when an actual install anomaly is detected
        // (unpackaged binary, duplicate running copy, dual install, or stale legacy process).
        anomalyBanner.translatesAutoresizingMaskIntoConstraints = false
        anomalyBanner.isHidden = true

        anomalyLabel.font = DevTypeTheme.font(11.5, .medium)
        anomalyLabel.textColor = DevTypeTheme.statusOrange
        anomalyLabel.preferredMaxLayoutWidth = 476
        anomalyLabel.translatesAutoresizingMaskIntoConstraints = false
        anomalyBanner.addSubview(anomalyLabel)
        NSLayoutConstraint.activate([
            anomalyLabel.topAnchor.constraint(equalTo: anomalyBanner.topAnchor, constant: 9),
            anomalyLabel.leadingAnchor.constraint(equalTo: anomalyBanner.leadingAnchor, constant: 12),
            anomalyLabel.trailingAnchor.constraint(equalTo: anomalyBanner.trailingAnchor, constant: -12),
            anomalyLabel.bottomAnchor.constraint(equalTo: anomalyBanner.bottomAnchor, constant: -9)
        ])

        // Hairline separator + collapsed "Troubleshooting details" disclosure row.
        let troubleshootingSeparator = DevTypeTheme.makeHairline()

        troubleshootingDisclosureButton.target = self
        troubleshootingDisclosureButton.action = #selector(toggleTroubleshootingDetails)
        troubleshootingDisclosureButton.isBordered = false
        troubleshootingDisclosureButton.alignment = .left
        troubleshootingDisclosureButton.imagePosition = .imageLeading
        troubleshootingDisclosureButton.font = DevTypeTheme.font(12, .medium)
        troubleshootingDisclosureButton.contentTintColor = DevTypeTheme.textSecondary
        troubleshootingDisclosureButton.translatesAutoresizingMaskIntoConstraints = false
        troubleshootingDisclosureButton.setAccessibilityRole(.button)

        // Technical identity & diagnostic readout inside a recessed inset block, collapsed by default.
        identityBlock.translatesAutoresizingMaskIntoConstraints = false
        identityBlock.isHidden = true

        identityLabel.font = DevTypeTheme.mono(10.5)
        identityLabel.textColor = DevTypeTheme.accentBright
        identityLabel.preferredMaxLayoutWidth = 476
        identityLabel.translatesAutoresizingMaskIntoConstraints = false
        identityBlock.addSubview(identityLabel)

        NSLayoutConstraint.activate([
            identityLabel.topAnchor.constraint(equalTo: identityBlock.topAnchor, constant: 10),
            identityLabel.leadingAnchor.constraint(equalTo: identityBlock.leadingAnchor, constant: 12),
            identityLabel.trailingAnchor.constraint(equalTo: identityBlock.trailingAnchor, constant: -12),
            identityLabel.bottomAnchor.constraint(equalTo: identityBlock.bottomAnchor, constant: -10)
        ])

        for label in [titleLabel, bodyLabel, statusLabel, anomalyLabel, identityLabel] {
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }

        // Compact inline live expansion sandbox shown on the Done step.
        setupSandboxContainer()

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        bodyLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        let contentStack = NSStackView(views: [
            titleLabel,
            bodyLabel,
            permissionsChecklist,
            sandboxContainer,
            statusLabel,
            anomalyBanner,
            troubleshootingSeparator,
            troubleshootingDisclosureButton,
            identityBlock
        ])
        contentStack.orientation = .vertical
        contentStack.alignment = .width
        contentStack.spacing = 12
        contentStack.detachesHiddenViews = true
        contentStack.translatesAutoresizingMaskIntoConstraints = false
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
        // ("Skip for now") on every step and never triggers relaunch or System Settings.
        primary.keyEquivalent = "\r"
        secondary.keyEquivalent = ""
        utility.keyEquivalent = ""
        back.keyEquivalent = ""
        cancelButton.keyEquivalent = "\u{1b}"

        cancelButton.target = self
        cancelButton.action = #selector(dismissOnboarding)
        cancelButton.isBordered = false
        cancelButton.font = DevTypeTheme.font(11.5)
        cancelButton.contentTintColor = DevTypeTheme.textTertiary
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        let leftStack = NSStackView(views: [back, cancelButton])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 10
        leftStack.detachesHiddenViews = true
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [utility, secondary, primary])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 8
        rightStack.detachesHiddenViews = true
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        mainView.addSubview(leftStack)
        mainView.addSubview(rightStack)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: mainView.topAnchor, constant: 44),
            header.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 22),
            header.trailingAnchor.constraint(lessThanOrEqualTo: pill.leadingAnchor, constant: -10),

            pill.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -22),
            pill.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            progressStack.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            progressStack.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 22),
            progressStack.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -22),
            progressStack.heightAnchor.constraint(equalToConstant: 4),

            scrollView.topAnchor.constraint(equalTo: progressStack.bottomAnchor, constant: 14),
            scrollView.leadingAnchor.constraint(equalTo: mainView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: mainView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: rightStack.topAnchor, constant: -12),

            leftStack.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 22),
            leftStack.centerYAnchor.constraint(equalTo: rightStack.centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -12),

            rightStack.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -22),
            rightStack.bottomAnchor.constraint(equalTo: mainView.bottomAnchor, constant: -16)
        ])

        self.view = mainView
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

    override func viewDidAppear() {
        super.viewDidAppear()
        PermissionCoordinator.shared.refresh(presentTapFailureAlert: false)
        autoAdvanceIfReady(snapshot: snapshotProvider())
        render()
        if step == .done {
            view.window?.makeFirstResponder(sandboxField)
        } else {
            // Return should fire Continue the moment the window opens on Step 1.
            view.window?.makeFirstResponder(primaryButton)
        }
        startLiveRefresh()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        SettingsDeepLinker.shared.cancelPendingOpen()
        stopLiveRefresh()
        pendingRequestSettle?.cancel()
        pendingRequestSettle = nil
        requestInFlight = false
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
        stopLiveRefresh()
        let timer = Timer.scheduledTimer(
            withTimeInterval: Self.liveRefreshInterval,
            repeats: true
        ) { [weak self] _ in
            guard let self, self.view.window?.isVisible == true else { return }
            self.handleLiveRefreshTick()
        }
        // The wizard is modal-feeling but not modal; keep ticking during menu tracking / drags.
        RunLoop.main.add(timer, forMode: .common)
        liveRefreshTimer = timer
    }

    private func handleLiveRefreshTick() {
        // Only when something actually moved — an unconditional render would erase the
        // transient hints ("Still missing Input Monitoring…") a second after they appear.
        if currentRenderSignature() != lastRenderedSignature {
            DevTypeLog.permission.debug("[Permission] onboarding live refresh — state changed")
            // The hint described the state we just left; keeping it would contradict the
            // freshly rendered status line.
            transientHint = nil
            autoAdvanceIfReady(snapshot: snapshotProvider())
            render()
        }
    }

    @discardableResult
    private func autoAdvanceIfReady(snapshot: PermissionSnapshot) -> Bool {
        guard step == .permissions,
              !didNavigateBackFromDone,
              snapshot.canUseAX,
              snapshot.canListenTap else {
            return false
        }
        DevTypeLog.permission.info(
            "[Permission] onboarding auto-advancing permissions → done (Accessibility + Input Monitoring granted)"
        )
        step = .done
        transientHint = nil
        return true
    }

    private func stopLiveRefresh() {
        liveRefreshTimer?.invalidate()
        liveRefreshTimer = nil
    }

    /// Fingerprint of everything `render()` branches on.
    private func currentRenderSignature() -> String {
        let snapshot = snapshotProvider()
        return [
            String(step.rawValue),
            String(snapshot.canListenTap),
            String(snapshot.canUseAX),
            String(snapshot.canPostEvents),
            String(EventTapEngine.shared.isTapRunning),
            String(cdHashLoadFinished),
            String(ProcessIdentity.shared.cachedDevelopmentBundlePresent),
            String(requestInFlight)
        ].joined(separator: "|")
    }

    /// Called from AppDelegate when returning from System Settings.
    func refreshFromAppActivation() {
        DevTypeLog.permission.info("[Permission] onboarding refresh from app activation")
        PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
        autoAdvanceIfReady(snapshot: snapshotProvider())
        render()
    }

    /// Re-render in the selected app language without restarting setup or dropping request state.
    func refreshLocalization() {
        guard isViewLoaded else { return }
        if let window = view.window {
            DevTypeTheme.styleWindow(window, title: loc.s("window.setup"))
        }
        transientHint = nil
        render()
    }

    private func updateStepIndicator() {
        stepPill?.update(
            text: loc.s("onboarding.step", step.rawValue + 1, Step.allCases.count),
            tint: DevTypeTheme.accent
        )
        for (index, segment) in progressSegments.enumerated() {
            let isCompletedOrActive = index <= step.rawValue
            // §5.3: dynamic overlay — the white track vanished in Light Mode.
            segment.backgroundColorProvider = {
                isCompletedOrActive
                    ? DevTypeTheme.accent
                    : DevTypeTheme.contrastOverlay(0.14)
            }
        }
    }

    private func makePermissionChecklistRow(
        requestAction: Selector,
        openSettingsAction: Selector?
    ) -> PermissionChecklistRow {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown

        let titleField = NSTextField(labelWithString: "")
        titleField.font = DevTypeTheme.font(13, .semibold)
        titleField.textColor = DevTypeTheme.textPrimary
        titleField.lineBreakMode = .byTruncatingTail
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let priorityBadge = PillBadgeView(
            text: "",
            tint: DevTypeTheme.textSecondary,
            font: DevTypeTheme.font(10, .semibold)
        )

        let grantedLabel = NSTextField(labelWithString: "")
        grantedLabel.font = DevTypeTheme.font(12, .semibold)
        grantedLabel.textColor = DevTypeTheme.greenStatus
        grantedLabel.alignment = .right
        grantedLabel.translatesAutoresizingMaskIntoConstraints = false
        grantedLabel.setContentHuggingPriority(.required, for: .horizontal)
        grantedLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let requestButton = CapsuleButton(
            title: loc.s("onboarding.request"),
            style: .secondary,
            target: self,
            action: requestAction
        )
        requestButton.font = DevTypeTheme.font(11.5, .medium)
        requestButton.keyEquivalent = ""

        var actionViews: [NSView] = [requestButton]
        var openSettingsButton: CapsuleButton?
        if let openSettingsAction {
            let openButton = CapsuleButton(
                title: loc.s("onboarding.openSettings"),
                style: .secondary,
                target: self,
                action: openSettingsAction
            )
            openButton.font = DevTypeTheme.font(11.5, .medium)
            openButton.keyEquivalent = ""
            openSettingsButton = openButton
            actionViews.append(openButton)
        }

        let actionsStack = NSStackView(views: actionViews)
        actionsStack.orientation = .horizontal
        actionsStack.alignment = .centerY
        actionsStack.spacing = 6
        actionsStack.translatesAutoresizingMaskIntoConstraints = false
        actionsStack.setContentHuggingPriority(.required, for: .horizontal)
        actionsStack.setContentCompressionResistancePriority(.required, for: .horizontal)

        let trailingStack = NSStackView(views: [actionsStack, grantedLabel])
        trailingStack.orientation = .horizontal
        trailingStack.alignment = .centerY
        trailingStack.spacing = 6
        trailingStack.detachesHiddenViews = true
        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        trailingStack.setContentHuggingPriority(.required, for: .horizontal)
        trailingStack.setContentCompressionResistancePriority(.required, for: .horizontal)

        container.addSubview(iconView)
        container.addSubview(titleField)
        container.addSubview(priorityBadge)
        container.addSubview(trailingStack)

        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(greaterThanOrEqualToConstant: 46),

            iconView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),

            titleField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleField.centerYAnchor.constraint(equalTo: container.centerYAnchor),

            priorityBadge.leadingAnchor.constraint(equalTo: titleField.trailingAnchor, constant: 8),
            priorityBadge.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            priorityBadge.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -10),

            trailingStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            trailingStack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            trailingStack.topAnchor.constraint(greaterThanOrEqualTo: container.topAnchor, constant: 8),
            trailingStack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -8)
        ])

        return PermissionChecklistRow(
            container: container,
            iconView: iconView,
            titleField: titleField,
            priorityBadge: priorityBadge,
            grantedLabel: grantedLabel,
            actionsStack: actionsStack,
            requestButton: requestButton,
            openSettingsButton: openSettingsButton
        )
    }

    private func updateTroubleshootingDisclosure() {
        let symbolName = isTroubleshootingExpanded ? "chevron.down" : "chevron.right"
        let description = loc.s(
            isTroubleshootingExpanded ? "ax.symbol.disclosureOpen" : "ax.symbol.disclosureClosed"
        )
        troubleshootingDisclosureButton.title = loc.s("onboarding.troubleshooting.title")
        troubleshootingDisclosureButton.image = DevTypeTheme.tintedSymbol(
            symbolName,
            size: 11,
            weight: .semibold,
            color: DevTypeTheme.textSecondary,
            description: description
        )
        troubleshootingDisclosureButton.setAccessibilityLabel(loc.s("onboarding.troubleshooting.title"))
        troubleshootingDisclosureButton.setAccessibilityExpanded(isTroubleshootingExpanded)
        identityBlock.isHidden = !isTroubleshootingExpanded
    }

    @objc private func toggleTroubleshootingDetails() {
        isTroubleshootingExpanded.toggle()
        updateTroubleshootingDisclosure()
    }

    private func render() {
        assertMainThread()
        lastRenderedSignature = currentRenderSignature()
        updateStepIndicator()
        updateTroubleshootingDisclosure()

        let identity = ProcessIdentity.shared
        let snapshot = snapshotProvider()
        let siblings = identity.siblingPaths()
        let appsExists = FileManager.default.fileExists(atPath: ProcessIdentity.preferredInstalledAppPath)
        // Include on-disk `.build/DevType.app` even when that copy is not running. Read from the
        // async cache — resolving it here would spawn `mdfind` on the main thread on every render.
        let buildPresent = identity.cachedDevelopmentBundlePresent
        let runningIDs = NSWorkspace.shared.runningApplications.map(\.bundleIdentifier)
        let hashText = cdHashLoadFinished
            ? (cdHash ?? loc.s("onboarding.identity.unavailable"))
            : loc.s("onboarding.identity.loading")

        let unpackagedWarning = permissionCopy.unpackagedBinaryWarning(bundlePath: identity.bundlePath)
        let dualInstallWarning = permissionCopy.dualInstallWarning(
            runningPath: identity.bundlePath,
            applicationsExists: appsExists,
            buildBundleExists: buildPresent
        )
        let duplicateWarning = permissionCopy.duplicateProcessWarning(siblingPaths: siblings)
        let staleLegacyWarning = permissionCopy.staleLegacyBundleWarning(runningBundleIDs: runningIDs)

        // Technical identity and mismatch diagnostics live exclusively inside the collapsible
        // "Troubleshooting details" block so first-run users on clean installs never see raw
        // Bundle IDs, paths, CDHashes, or live preflight output by default.
        var identityLines = [
            loc.s("onboarding.identity.bundleID", identity.bundleIdentifier),
            loc.s("onboarding.identity.path", identity.bundlePath),
            loc.s("onboarding.identity.cdHash", hashText),
            permissionCopy.livePreflightSummary(snapshot: snapshot)
        ]
        if let unpackagedWarning {
            identityLines.append(unpackagedWarning)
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

        // Surface a concise inline notice only when an actual installation anomaly exists.
        let hasInstallAnomaly = unpackagedWarning != nil
            || dualInstallWarning != nil
            || duplicateWarning != nil
            || staleLegacyWarning != nil
        anomalyBanner.isHidden = !hasInstallAnomaly
        if hasInstallAnomaly {
            anomalyLabel.stringValue = loc.s("onboarding.anomaly.notice")
        }

        guard let primaryButton, let secondaryButton, let utilityButton else { return }
        let isDone = (step == .done)
        sandboxContainer.isHidden = !isDone
        if !isDone {
            hasPreparedDoneSandbox = false
        }
        secondaryButton.isHidden = false
        secondaryButton.isEnabled = true
        utilityButton.isHidden = true
        utilityButton.isEnabled = true
        utilityButton.keyEquivalent = ""
        cancelButton.isHidden = false
        cancelButton.title = loc.s("onboarding.skip")
        cancelButton.keyEquivalent = "\u{1b}"
        backButton?.title = loc.s("onboarding.back")
        primaryButton.isEnabled = true
        // Step 1 is the first step; Step 2 allows returning to Step 1 to adjust permissions.
        backButton?.isHidden = (step == .permissions)
        permissionsChecklist.isHidden = (step != .permissions)
        statusLabel.isHidden = false

        switch step {
        case .permissions:
            DevTypeLog.permission.debug("[Permission] onboarding step=permissions")
            titleLabel.stringValue = loc.s("onboarding.permissions.title")
            bodyLabel.stringValue = loc.s("onboarding.permissions.body")

            let grantedText = loc.s("onboarding.verify.state.granted")
            let requestTitle = loc.s("onboarding.request")
            let openSettingsTitle = loc.s("onboarding.openSettings")

            textReplacementRow?.update(
                title: loc.s("onboarding.verify.row.textReplacement"),
                badgeText: loc.s("onboarding.permissions.badge.required"),
                badgeTint: snapshot.canUseAX ? DevTypeTheme.textSecondary : DevTypeTheme.redBright,
                isGranted: snapshot.canUseAX,
                grantedText: grantedText,
                requestTitle: requestTitle,
                openSettingsTitle: openSettingsTitle,
                requestInFlight: requestInFlight,
                ungrantedSymbol: "exclamationmark.circle.fill",
                ungrantedTint: DevTypeTheme.redBright
            )
            keyboardListeningRow?.update(
                title: loc.s("onboarding.verify.row.keyboardListening"),
                badgeText: loc.s("onboarding.permissions.badge.recommended"),
                badgeTint: DevTypeTheme.statusOrange,
                isGranted: snapshot.canListenTap,
                grantedText: grantedText,
                requestTitle: requestTitle,
                openSettingsTitle: openSettingsTitle,
                requestInFlight: requestInFlight,
                ungrantedSymbol: "clock.fill",
                ungrantedTint: DevTypeTheme.statusOrange
            )
            terminalSupportRow?.update(
                title: loc.s("onboarding.verify.row.terminalSupport"),
                badgeText: loc.s("onboarding.permissions.badge.optional"),
                badgeTint: DevTypeTheme.textTertiary,
                isGranted: snapshot.canPostEvents,
                grantedText: grantedText,
                requestTitle: requestTitle,
                openSettingsTitle: openSettingsTitle,
                requestInFlight: requestInFlight,
                ungrantedSymbol: "circle",
                ungrantedTint: DevTypeTheme.textTertiary
            )

            if snapshot.isFullyCapable {
                statusLabel.stringValue = loc.s("onboarding.permissions.status.allReady")
                statusLabel.textColor = DevTypeTheme.greenStatus
            } else if snapshot.canUseAX {
                statusLabel.stringValue = loc.s("onboarding.permissions.status.axReady")
                statusLabel.textColor = DevTypeTheme.greenStatus
            } else {
                statusLabel.stringValue = loc.s("onboarding.permissions.status.axMissing")
                statusLabel.textColor = DevTypeTheme.textSecondary
            }

            let voiceOverLines = [
                snapshot.canUseAX
                    ? loc.s("onboarding.verify.ax.ok")
                    : loc.s("onboarding.verify.ax.missing"),
                snapshot.canListenTap
                    ? loc.s("onboarding.verify.listen.ok")
                    : loc.s("onboarding.verify.listen.missing"),
                snapshot.canPostEvents
                    ? loc.s("onboarding.verify.post.ok")
                    : loc.s("onboarding.verify.post.missing"),
                statusLabel.stringValue
            ]
            lastStatusSummaryForVoiceOver = voiceOverLines.joined(separator: ". ")

            primaryButton.title = loc.s("onboarding.continue")
            primaryButton.isEnabled = snapshot.canUseAX
            secondaryButton.title = loc.s("onboarding.relaunch")
            secondaryButton.isHidden = false
            utilityButton.isHidden = true

        case .done:
            DevTypeLog.permission.debug("[Permission] onboarding step=done")
            titleLabel.stringValue = loc.s("onboarding.done.title")
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: false)
            let tap = EventTapEngine.shared.isTapRunning
            let canFinish = ProcessIdentity.canFinishOnboarding(
                canListenTap: snapshot.canListenTap,
                tapRunning: tap,
                canUseAX: snapshot.canUseAX,
                cdHash: cdHash,
                cdHashLoadFinished: cdHashLoadFinished
            )
            let listenTapIncomplete = !snapshot.canListenTap || !tap
            if !snapshot.canUseAX {
                bodyLabel.stringValue = loc.s("onboarding.done.body.blocked")
            } else {
                bodyLabel.stringValue = loc.s("onboarding.done.body.ready")
            }
            prepareDoneSandboxIfNeeded()
            refreshSandboxLocalization()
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
            statusLabel.stringValue = doneLines.joined(separator: "\n")
            statusLabel.textColor = canFinish
                ? (snapshot.isFullyCapable && !listenTapIncomplete
                    ? DevTypeTheme.greenStatus : DevTypeTheme.statusOrange)
                : DevTypeTheme.redBright
            lastStatusSummaryForVoiceOver = statusLabel.stringValue
            primaryButton.title = loc.s("onboarding.finish")
            primaryButton.isEnabled = canFinish
            secondaryButton.title = loc.s("onboarding.testExpansion")
            secondaryButton.isHidden = false
            utilityButton.isHidden = true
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
        announceStatusIfNeeded()
    }

    /// VoiceOver gets nothing from a label whose text is swapped in place, so the step title and
    /// current status are announced explicitly whenever they change.
    private func announceStatusIfNeeded() {
        let summary = lastStatusSummaryForVoiceOver.isEmpty
            ? statusLabel.stringValue
            : lastStatusSummaryForVoiceOver
        let announcement = "\(titleLabel.stringValue). \(summary)"
        guard announcement != lastAnnouncedStatus else { return }
        guard let window = view.window, window.isVisible else { return }
        // Do not consume the announcement while the controller is still being laid out or is
        // hidden. `viewDidAppear` renders again; retaining the pending value lets VoiceOver hear
        // the first visible state instead of permanently losing it.
        lastAnnouncedStatus = announcement
        NSAccessibility.post(
            element: window,
            notification: .announcementRequested,
            userInfo: [
                .announcement: announcement,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }

    /// Shows advice that survives the next `render()`.
    private func setTransientHint(_ text: String, color: NSColor) {
        transientHint = (text, color)
        render()
    }

    @objc private func backAction() {
        guard let previous = Step(rawValue: step.rawValue - 1) else { return }
        DevTypeLog.permission.info(
            "[Permission] onboarding back \(String(describing: self.step), privacy: .public) → \(String(describing: previous), privacy: .public)"
        )
        if step == .done && previous == .permissions {
            didNavigateBackFromDone = true
        }
        pendingRequestSettle?.cancel()
        pendingRequestSettle = nil
        requestInFlight = false
        transientHint = nil
        step = previous
        render()
    }

    /// Runs a TCC request and schedules exactly one settle pass.
    ///
    /// Single-flight matters here: each settle ends in
    /// `refresh(presentTapFailureAlert: true)`, so N stacked settles meant N modal Tap Failed
    /// alerts queued in front of the wizard from nothing worse than an impatient double-click.
    private func performRequest(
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
        request()
        render()

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRequestSettle = nil
            self.requestInFlight = false
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
            if stillMissing() {
                DevTypeLog.permission.notice(
                    "[Permission] onboarding \(logLabel, privacy: .public) still denied \(Self.requestSettleInterval, privacy: .public)s after request"
                )
                self.setTransientHint(stillMissingHint(), color: DevTypeTheme.statusOrange)
            } else {
                self.autoAdvanceIfReady(snapshot: self.snapshotProvider())
                self.render()
            }
        }
        pendingRequestSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.requestSettleInterval, execute: work)
    }

    @objc private func requestAccessibilityAction() {
        performRequest(
            logLabel: "Accessibility",
            request: {
                let result = PermissionRequester.shared.requestAccessibility()
                PermissionCoordinator.shared.noteAccessibilityRequestResult(
                    preflightGranted: result.preflightGranted
                )
            },
            stillMissing: { [weak self] in
                !(self?.snapshotProvider().canUseAX ?? PermissionProbe().snapshot().canUseAX)
            },
            stillMissingHint: { [loc] in loc.s("onboarding.ax.stillMissing") }
        )
    }

    @objc private func openAccessibilitySettingsAction() {
        presentOpenSettings(for: .accessibility)
    }

    @objc private func requestInputMonitoringAction() {
        performRequest(
            logLabel: "Input Monitoring",
            request: {
                let result = PermissionRequester.shared.requestInputMonitoring()
                PermissionCoordinator.shared.noteListenRequestResult(
                    preflightGranted: result.preflightGranted
                )
            },
            stillMissing: { [weak self] in
                !(self?.snapshotProvider().canListenTap ?? PermissionProbe().snapshot().canListenTap)
            },
            stillMissingHint: { [loc] in loc.s("onboarding.im.stillMissing") }
        )
    }

    @objc private func openInputMonitoringSettingsAction() {
        presentOpenSettings(for: .inputMonitoring)
    }

    /// Post Events is the one optional capability and has no Settings list of its own, so the
    /// only remedy is re-Requesting — which makes it the easiest button to hammer.
    @objc private func requestPostEventsAction() {
        performRequest(
            logLabel: "Post Events",
            request: { _ = PermissionRequester.shared.requestPostEvent() },
            stillMissing: { [weak self] in
                !(self?.snapshotProvider().canPostEvents ?? PermissionProbe().snapshot().canPostEvents)
            },
            stillMissingHint: { [loc] in loc.s("onboarding.post.stillMissing") }
        )
    }

    @objc private func primaryAction() {
        switch step {
        case .permissions:
            let latest = snapshotProvider()
            guard latest.canUseAX else {
                DevTypeLog.permission.notice(
                    "[Permission] onboarding Continue blocked — Accessibility missing"
                )
                setTransientHint(
                    loc.s("onboarding.permissions.cannotContinue"),
                    color: DevTypeTheme.redBright
                )
                return
            }
            didNavigateBackFromDone = false
            step = .done
        case .done:
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
            let tap = EventTapEngine.shared.isTapRunning
            let latest = snapshotProvider()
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
                    "[Identity] finishing onboarding without CDHash (will backfill once codesign resolves)"
                )
            }
            DevTypeLog.permission.info(
                "[Permission] onboarding completed — persisting onboardingCompleted + CDHash/path"
            )
            ProcessIdentity.markOnboardingCompleted(
                cdHash: hash,
                path: ProcessIdentity.shared.bundlePath
            )
            onFinished(true)
            view.window?.close()
            return
        }
        // Only reached on a successful step transition — the previous step's advice no longer
        // describes what is on screen.
        transientHint = nil
        render()
        PermissionCoordinator.shared.refresh()
    }

    @objc private func secondaryAction() {
        switch step {
        case .permissions:
            relaunchApp()
        case .done:
            runTestExpansion()
        }
    }

    /// In-app Test Expansion: real inject into a controlled NSTextView lab.
    private func runTestExpansion() {
        TestExpansionLab.run(from: view.window)
    }

    @objc private func dismissOnboarding() {
        DevTypeLog.permission.info("[Permission] onboarding skipped")
        // Allow skipping to recovery later; do not mark onboarding completed.
        onFinished(false)
        view.window?.close()
    }

    @objc private func utilityAction() {}

    // MARK: - Inline Live Expansion Sandbox

    private func setupSandboxContainer() {
        sandboxContainer.translatesAutoresizingMaskIntoConstraints = false
        sandboxContainer.isHidden = true

        sandboxTitleLabel.font = DevTypeTheme.font(12.5, .semibold)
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

        sandboxVerifiedLabel.font = DevTypeTheme.font(11.5, .semibold)
        sandboxVerifiedLabel.textColor = DevTypeTheme.statusGreen
        sandboxVerifiedLabel.translatesAutoresizingMaskIntoConstraints = false

        sandboxVerifiedBadge.orientation = .horizontal
        sandboxVerifiedBadge.alignment = .centerY
        sandboxVerifiedBadge.spacing = 4
        sandboxVerifiedBadge.translatesAutoresizingMaskIntoConstraints = false
        sandboxVerifiedBadge.addArrangedSubview(checkIcon)
        sandboxVerifiedBadge.addArrangedSubview(sandboxVerifiedLabel)
        sandboxVerifiedBadge.isHidden = true

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [sandboxTitleLabel, headerSpacer, sandboxVerifiedBadge])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        sandboxHintLabel.font = DevTypeTheme.font(11)
        sandboxHintLabel.textColor = DevTypeTheme.textSecondary
        sandboxHintLabel.preferredMaxLayoutWidth = 476
        sandboxHintLabel.translatesAutoresizingMaskIntoConstraints = false

        sandboxChipsStack.orientation = .horizontal
        sandboxChipsStack.alignment = .centerY
        sandboxChipsStack.spacing = 6
        sandboxChipsStack.translatesAutoresizingMaskIntoConstraints = false

        sandboxField.font = DevTypeTheme.mono(12.5)
        sandboxField.focusRingType = .exterior
        sandboxField.translatesAutoresizingMaskIntoConstraints = false

        sandboxContainer.addSubview(headerRow)
        sandboxContainer.addSubview(sandboxHintLabel)
        sandboxContainer.addSubview(sandboxChipsStack)
        sandboxContainer.addSubview(sandboxField)

        NSLayoutConstraint.activate([
            checkIcon.widthAnchor.constraint(equalToConstant: 14),
            checkIcon.heightAnchor.constraint(equalToConstant: 14),

            headerRow.topAnchor.constraint(equalTo: sandboxContainer.topAnchor, constant: 10),
            headerRow.leadingAnchor.constraint(equalTo: sandboxContainer.leadingAnchor, constant: 12),
            headerRow.trailingAnchor.constraint(equalTo: sandboxContainer.trailingAnchor, constant: -12),

            sandboxHintLabel.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 4),
            sandboxHintLabel.leadingAnchor.constraint(equalTo: sandboxContainer.leadingAnchor, constant: 12),
            sandboxHintLabel.trailingAnchor.constraint(equalTo: sandboxContainer.trailingAnchor, constant: -12),

            sandboxChipsStack.topAnchor.constraint(equalTo: sandboxHintLabel.bottomAnchor, constant: 8),
            sandboxChipsStack.leadingAnchor.constraint(equalTo: sandboxContainer.leadingAnchor, constant: 12),
            sandboxChipsStack.trailingAnchor.constraint(lessThanOrEqualTo: sandboxContainer.trailingAnchor, constant: -12),

            sandboxField.topAnchor.constraint(equalTo: sandboxChipsStack.bottomAnchor, constant: 8),
            sandboxField.leadingAnchor.constraint(equalTo: sandboxContainer.leadingAnchor, constant: 12),
            sandboxField.trailingAnchor.constraint(equalTo: sandboxContainer.trailingAnchor, constant: -12),
            sandboxField.bottomAnchor.constraint(equalTo: sandboxContainer.bottomAnchor, constant: -10)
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
            self?.checkSandboxFieldForExpansion()
        }
    }

    private func prepareDoneSandboxIfNeeded() {
        guard !hasPreparedDoneSandbox else { return }
        hasPreparedDoneSandbox = true
        reloadSandboxStarterChips()
        if checklistStore.isLiveExpansionCompleted {
            markSandboxVerified()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.step == .done else { return }
            self.view.window?.makeFirstResponder(self.sandboxField)
        }
    }

    private func reloadSandboxStarterChips() {
        sandboxStarterSnippets = StarterTriggers.select(from: store.loadSnippets(), limit: 4)
        sandboxChipsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if selectedSandboxTrigger == nil || !sandboxStarterSnippets.contains(where: { $0.triggerKeyword == selectedSandboxTrigger }) {
            selectedSandboxTrigger = sandboxStarterSnippets.first?.triggerKeyword
        }

        for snippet in sandboxStarterSnippets {
            let chip = StarterTriggerChipButton(
                snippet: snippet,
                target: self,
                action: #selector(sandboxChipTapped(_:))
            )
            chip.isChipSelected = (snippet.triggerKeyword == selectedSandboxTrigger)
            sandboxChipsStack.addArrangedSubview(chip)
        }
        sandboxChipsStack.isHidden = sandboxStarterSnippets.isEmpty
        updateSandboxPlaceholder()
    }

    private func refreshSandboxLocalization() {
        sandboxTitleLabel.stringValue = loc.s("onboarding.sandbox.title")
        sandboxHintLabel.stringValue = sandboxStarterSnippets.isEmpty
            ? loc.s("onboarding.sandbox.empty")
            : loc.s("onboarding.sandbox.hint")
        sandboxVerifiedLabel.stringValue = loc.s("onboarding.sandbox.verified")
        updateSandboxPlaceholder()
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

    @objc private func sandboxChipTapped(_ sender: StarterTriggerChipButton) {
        selectedSandboxTrigger = sender.snippet.triggerKeyword
        for case let chip as StarterTriggerChipButton in sandboxChipsStack.arrangedSubviews {
            chip.isChipSelected = (chip.snippet.triggerKeyword == selectedSandboxTrigger)
        }
        updateSandboxPlaceholder()
        view.window?.makeFirstResponder(sandboxField)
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
        guard !didVerifySandboxExpansion else { return }
        didVerifySandboxExpansion = true
        sandboxVerifiedBadge.isHidden = false
        sandboxContainer.layer?.borderColor = DevTypeTheme.statusGreen.withAlphaComponent(0.55).cgColor
        DevTypeAccessibility.announce(loc.s("onboarding.sandbox.verified"))
    }

    private func presentOpenSettings(for kind: PermissionKind) {
        DevTypeLog.permission.info(
            "[Permission] onboarding Open Settings kind=\(DevTypeLog.kindName(kind), privacy: .public)"
        )
        SettingsDeepLinker.shared.open(for: kind) { [weak self] result in
            guard let self else { return }
            let hint: String
            if !result.didOpen {
                DevTypeLog.permission.error(
                    "[Permission] onboarding Open Settings failed kind=\(DevTypeLog.kindName(kind), privacy: .public)"
                )
                hint = self.permissionCopy.settingsOpenFailureMessage(for: kind)
            } else {
                var text = self.permissionCopy.openSettingsWithoutRequestHint(
                    for: kind,
                    bundleID: ProcessIdentity.shared.bundleIdentifier
                )
                let snapshot = self.snapshotProvider()
                if kind == .inputMonitoring, !snapshot.canUseAX {
                    text += "\n" + self.loc.s("onboarding.hint.imThenAX")
                } else if kind == .accessibility || kind == .postEvent {
                    text += "\n" + self.loc.s("onboarding.hint.postNoList")
                }
                hint = text
            }
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
            // Via `setTransientHint`, not `statusLabel` directly: the `render()` that follows
            // reassigns that label from the step branch and would erase this guidance outright.
            self.setTransientHint(hint, color: DevTypeTheme.statusOrange)
        }
    }

    private func relaunchApp() {
        DevTypeLog.app.info("[App] relaunch from onboarding")
        // A failed spawn must not become an unrequested quit — say so and stay in the wizard.
        guard AppRelauncher.relaunch() else {
            setTransientHint(loc.s("onboarding.relaunchFailed"), color: DevTypeTheme.redBright)
            return
        }
    }

    // MARK: - Testing hooks

    var currentStepForTesting: Step { step }
    var cancelButtonForTesting: NSButton { cancelButton }
    var utilityButtonForTesting: NSButton? { utilityButton }
    var secondaryButtonForTesting: NSButton? { secondaryButton }
    var primaryButtonForTesting: NSButton? { primaryButton }
    var backButtonForTesting: NSButton? { backButton }
    var textReplacementRequestButtonForTesting: NSButton? { textReplacementRow?.requestButton }
    var textReplacementOpenSettingsButtonForTesting: NSButton? { textReplacementRow?.openSettingsButton }
    var keyboardListeningRequestButtonForTesting: NSButton? { keyboardListeningRow?.requestButton }
    var keyboardListeningOpenSettingsButtonForTesting: NSButton? { keyboardListeningRow?.openSettingsButton }
    var terminalSupportRequestButtonForTesting: NSButton? { terminalSupportRow?.requestButton }
    var troubleshootingToggleButtonForTesting: NSButton { troubleshootingDisclosureButton }
    var troubleshootingBlockForTesting: NSView { identityBlock }
    var troubleshootingTextForTesting: String { identityLabel.stringValue }
    var isTroubleshootingExpandedForTesting: Bool { isTroubleshootingExpanded }

    func setStepForTesting(_ newStep: Step) {
        step = newStep
        transientHint = nil
        render()
    }

    func simulateLiveRefreshTickForTesting() {
        handleLiveRefreshTick()
    }
}
