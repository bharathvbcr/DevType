import AppKit
import ExpanderEngine

/// Plain-language capabilities shown on the single-screen onboarding checklist.
enum OnboardingCapability: CaseIterable, Equatable {
    case keyboardListening
    case textReplacement
    case terminalCursor

    var permissionKind: PermissionKind {
        switch self {
        case .keyboardListening: return .inputMonitoring
        case .textReplacement: return .accessibility
        case .terminalCursor: return .postEvent
        }
    }

    var isOptional: Bool {
        self == .terminalCursor
    }

    var symbolName: String {
        switch self {
        case .keyboardListening: return "keyboard"
        case .textReplacement: return "accessibility"
        case .terminalCursor: return "terminal"
        }
    }

    var titleKey: String {
        switch self {
        case .keyboardListening: return "onboarding.cap.keyboard.title"
        case .textReplacement: return "onboarding.cap.textReplacement.title"
        case .terminalCursor: return "onboarding.cap.terminalCursor.title"
        }
    }

    var descriptionKey: String {
        switch self {
        case .keyboardListening: return "onboarding.cap.keyboard.description"
        case .textReplacement: return "onboarding.cap.textReplacement.description"
        case .terminalCursor: return "onboarding.cap.terminalCursor.description"
        }
    }

    func isGranted(in snapshot: PermissionSnapshot) -> Bool {
        switch self {
        case .keyboardListening: return snapshot.canListenTap
        case .textReplacement: return snapshot.canUseAX
        case .terminalCursor: return snapshot.canPostEvents
        }
    }
}

/// Pure presentation model for the single-screen onboarding checklist.
struct OnboardingChecklistState: Equatable {
    let snapshot: PermissionSnapshot
    let tapRunning: Bool
    let cdHash: String?
    let cdHashLoadFinished: Bool
    let requestInFlight: Bool
    let didAttemptPermissionRequest: Bool
    let didReturnFromSettings: Bool
    let recommendsRelaunch: Bool

    var canFinish: Bool {
        ProcessIdentity.canFinishOnboarding(
            canListenTap: snapshot.canListenTap,
            tapRunning: tapRunning,
            canUseAX: snapshot.canUseAX,
            cdHash: cdHash,
            cdHashLoadFinished: cdHashLoadFinished
        )
    }

    /// Surface the inline relaunch banner only after a user attempts a permission request or
    /// returns from System Settings with a capability still missing.
    var shouldShowRelaunchBanner: Bool {
        guard !snapshot.isFullyCapable else { return false }
        return didAttemptPermissionRequest || didReturnFromSettings || recommendsRelaunch
    }

    func buttonPresentation(for capability: OnboardingCapability) -> PermissionRequestButtonPresentation {
        PermissionRequestButtonPresentation.resolve(
            isGranted: capability.isGranted(in: snapshot),
            requestInFlight: requestInFlight
        )
    }

    /// Computes per-row VoiceOver announcements for capabilities whose grant state changed.
    static func rowAnnouncements(
        previous: PermissionSnapshot?,
        current: PermissionSnapshot,
        loc: LocalizationManager
    ) -> [String] {
        guard let previous else { return [] }
        var announcements: [String] = []
        for capability in OnboardingCapability.allCases {
            let wasGranted = capability.isGranted(in: previous)
            let isGranted = capability.isGranted(in: current)
            guard wasGranted != isGranted else { continue }
            let statusKey: String
            if isGranted {
                statusKey = "onboarding.ax.statusGranted"
            } else if capability.isOptional {
                statusKey = "onboarding.ax.statusOptional"
            } else {
                statusKey = "onboarding.ax.statusNotEnabled"
            }
            announcements.append(
                loc.s("onboarding.ax.rowStatus", loc.s(capability.titleKey), loc.s(statusKey))
            )
        }
        return announcements
    }
}

/// First-run single-screen permission checklist with an optional modal diagnostics sheet.
final class PermissionOnboardingController: NSViewController {
    /// Longest setup waits for `codesign` before it stops gating Finish on the hash.
    ///
    /// `BoundedProcess` already caps each `codesign` invocation, so this is the second line of
    /// defence: whatever goes wrong upstream — saturated global queue, a completion that never
    /// fires — the user must not end up staring at a permanently disabled Finish button with no
    /// way to complete setup.
    static let cdHashWatchdogInterval: TimeInterval = 15.0

    /// Cadence for re-rendering while the window is open. Grants can land without the app ever
    /// deactivating (a TCC prompt answered in place, `tccutil`, another window flipping a
    /// toggle), and `applicationDidBecomeActive` never fires for those.
    static let liveRefreshInterval: TimeInterval = 1.5

    /// Settle before re-reading TCC after a Request — the daemon updates asynchronously.
    static let requestSettleInterval: TimeInterval = 1.0

    private struct CapabilityRowWidgets {
        let capability: OnboardingCapability
        let card: GlassCardView
        let titleLabel: NSTextField
        let descriptionLabel: NSTextField
        let optionalBadge: PillBadgeView?
        let openSettingsButton: NSButton
        let enableButton: CapsuleButton
        let grantedBadge: PillBadgeView
    }

    private let onFinished: () -> Void
    private let loc = LocalizationManager.shared
    private var permissionCopy: PermissionCopy.Localized {
        PermissionCopy.localized(using: loc)
    }

    // Header
    private let headerTitleLabel = DevTypeTheme.makeLabel("", font: DevTypeTheme.font(18, .bold), color: DevTypeTheme.textPrimary)
    private let headerSubtitleLabel = DevTypeTheme.makeLabel("", font: DevTypeTheme.font(12, .regular), color: DevTypeTheme.textSecondary, wrapping: true)

    // Checklist rows
    private var capabilityRows: [CapabilityRowWidgets] = []

    // Inline amber relaunch banner
    private var relaunchBannerCard: GlassCardView?
    private let relaunchPromptLabel = DevTypeTheme.makeLabel("", font: DevTypeTheme.font(12, .medium), color: DevTypeTheme.textPrimary, wrapping: true)
    private var relaunchButton: CapsuleButton?

    // Plain-language transient feedback (hidden when empty)
    private let transientHintLabel = DevTypeTheme.makeLabel("", font: DevTypeTheme.font(11.5, .medium), color: DevTypeTheme.statusOrange, wrapping: true)

    // Quiet diagnostics link
    private let diagnosticsButton = NSButton(title: "", target: nil, action: nil)

    // Footer buttons — Escape is bound exclusively to `skipButton`.
    private let skipButton = NSButton(title: "", target: nil, action: nil)
    private var tryItNowButton: CapsuleButton?
    private var finishButton: CapsuleButton?

    // Live state
    private var cdHash: String?
    private var cdHashLoadFinished = false
    private var cdHashWatchdog: DispatchWorkItem?
    private var pendingRequestSettle: DispatchWorkItem?
    private var requestInFlight = false
    private var didAttemptPermissionRequest = false
    private var didOpenSettings = false
    private var didDeactivateWhileVisible = false
    private var didReturnFromSettings = false

    private var liveRefreshTimer: Timer?
    private var lastRenderedSignature: String?
    private var lastAnnouncedSnapshot: PermissionSnapshot?
    private var transientHint: (text: String, color: NSColor)?
    private var resignActiveObserver: NSObjectProtocol?

    private weak var activeDiagnosticsSheet: OnboardingDiagnosticsSheetController?

    init(onFinished: @escaping () -> Void) {
        self.onFinished = onFinished
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
        }
    }

    // MARK: - View Construction

    override func loadView() {
        let mainView = NSView()
        mainView.wantsLayer = true
        mainView.layer?.backgroundColor = DevTypeTheme.windowBackground.cgColor

        let header = makeHeaderView()
        mainView.addSubview(header)

        // Scrollable checklist body so longer Japanese/Korean translations stay legible within 620x640.
        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        mainView.addSubview(scrollView)

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = document

        let bodyStack = NSStackView()
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = 12
        bodyStack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(bodyStack)

        capabilityRows = OnboardingCapability.allCases.map { capability in
            let widgets = makeCapabilityRow(for: capability)
            bodyStack.addArrangedSubview(widgets.card)
            widgets.card.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true
            return widgets
        }

        let relaunchBanner = makeRelaunchBanner()
        relaunchBanner.isHidden = true
        relaunchBannerCard = relaunchBanner
        bodyStack.addArrangedSubview(relaunchBanner)
        relaunchBanner.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true

        transientHintLabel.translatesAutoresizingMaskIntoConstraints = false
        transientHintLabel.preferredMaxLayoutWidth = 540
        transientHintLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        transientHintLabel.isHidden = true
        bodyStack.addArrangedSubview(transientHintLabel)
        transientHintLabel.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true

        let diagnosticsRow = makeDiagnosticsLinkRow()
        bodyStack.addArrangedSubview(diagnosticsRow)
        diagnosticsRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true

        // Footer bar
        let footerDivider = DevTypeTheme.makeHairline()
        mainView.addSubview(footerDivider)

        // Escape (\u{1b}) is bound exclusively to "Skip for now" and never repurposed.
        skipButton.target = self
        skipButton.action = #selector(skipAction)
        skipButton.isBordered = false
        skipButton.font = DevTypeTheme.font(12.5, .medium)
        skipButton.contentTintColor = DevTypeTheme.textSecondary
        skipButton.keyEquivalent = "\u{1b}"
        skipButton.translatesAutoresizingMaskIntoConstraints = false
        skipButton.setContentHuggingPriority(.required, for: .horizontal)
        skipButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let tryIt = CapsuleButton(
            title: loc.s("onboarding.tryItNow"),
            style: .secondary,
            target: self,
            action: #selector(tryItNowAction)
        )
        tryItNowButton = tryIt

        let finish = CapsuleButton(
            title: loc.s("onboarding.finishSetup"),
            style: .primary,
            target: self,
            action: #selector(finishAction)
        )
        finish.keyEquivalent = "\r"
        finishButton = finish

        mainView.addSubview(skipButton)
        mainView.addSubview(tryIt)
        mainView.addSubview(finish)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: mainView.topAnchor, constant: 44),
            header.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 22),
            header.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -22),

            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 18),
            scrollView.leadingAnchor.constraint(equalTo: mainView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: mainView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -10),

            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            bodyStack.topAnchor.constraint(equalTo: document.topAnchor, constant: 2),
            bodyStack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 22),
            bodyStack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -22),
            bodyStack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -10),

            footerDivider.leadingAnchor.constraint(equalTo: mainView.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: mainView.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: finish.topAnchor, constant: -14),

            skipButton.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 22),
            skipButton.centerYAnchor.constraint(equalTo: finish.centerYAnchor),
            skipButton.trailingAnchor.constraint(lessThanOrEqualTo: tryIt.leadingAnchor, constant: -12),

            tryIt.trailingAnchor.constraint(equalTo: finish.leadingAnchor, constant: -10),
            tryIt.centerYAnchor.constraint(equalTo: finish.centerYAnchor),

            finish.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -22),
            finish.bottomAnchor.constraint(equalTo: mainView.bottomAnchor, constant: -16)
        ])

        self.view = mainView
        applyLocalizedCopy()
    }

    private func makeHeaderView() -> NSView {
        let container = NSStackView()
        container.orientation = .horizontal
        container.alignment = .centerY
        container.spacing = 14
        container.translatesAutoresizingMaskIntoConstraints = false

        let logoSize: CGFloat = 42
        let logoImageView = NSImageView()
        logoImageView.translatesAutoresizingMaskIntoConstraints = false
        logoImageView.imageScaling = .scaleProportionallyUpOrDown
        if let logo = DevTypeTheme.load3DLogoImage(size: NSSize(width: logoSize, height: logoSize)) {
            logoImageView.image = logo
        } else {
            logoImageView.image = DevTypeTheme.tintedSymbol("terminal", size: 20, weight: .semibold, color: .white)
        }
        logoImageView.wantsLayer = true
        logoImageView.layer?.backgroundColor = DevTypeTheme.accent.cgColor
        logoImageView.layer?.cornerRadius = logoSize * 0.24
        logoImageView.layer?.masksToBounds = true
        logoImageView.layer?.borderColor = DevTypeTheme.accentBright.withAlphaComponent(0.35).cgColor
        logoImageView.layer?.borderWidth = 1
        logoImageView.setAccessibilityElement(false)

        NSLayoutConstraint.activate([
            logoImageView.widthAnchor.constraint(equalToConstant: logoSize),
            logoImageView.heightAnchor.constraint(equalToConstant: logoSize)
        ])

        headerTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        headerSubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        headerSubtitleLabel.preferredMaxLayoutWidth = 500
        headerSubtitleLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        let textStack = NSStackView(views: [headerTitleLabel, headerSubtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.translatesAutoresizingMaskIntoConstraints = false

        container.addArrangedSubview(logoImageView)
        container.addArrangedSubview(textStack)
        return container
    }

    private func makeCapabilityRow(for capability: OnboardingCapability) -> CapabilityRowWidgets {
        let card = DevTypeTheme.makeGlassCard(tint: DevTypeTheme.accent, alpha: 0.04)

        let iconBadge = IconBadgeView(
            symbol: capability.symbolName,
            tint: DevTypeTheme.textPrimary,
            size: 36,
            pointSize: 15
        )

        let titleLabel = DevTypeTheme.makeLabel(
            loc.s(capability.titleKey),
            font: DevTypeTheme.font(13.5, .semibold),
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        var optionalBadge: PillBadgeView?
        let titleRow: NSView
        if capability.isOptional {
            let badge = PillBadgeView(
                text: loc.s("onboarding.optional"),
                tint: DevTypeTheme.textSecondary,
                showsDot: false,
                font: DevTypeTheme.font(10.5, .medium)
            )
            optionalBadge = badge
            let stack = NSStackView(views: [titleLabel, badge])
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = 8
            stack.translatesAutoresizingMaskIntoConstraints = false
            titleRow = stack
        } else {
            titleRow = titleLabel
        }

        let descriptionLabel = DevTypeTheme.makeLabel(
            loc.s(capability.descriptionKey),
            font: DevTypeTheme.font(12, .regular),
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        descriptionLabel.translatesAutoresizingMaskIntoConstraints = false
        descriptionLabel.preferredMaxLayoutWidth = 310
        descriptionLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        let textStack = NSStackView(views: [titleRow, descriptionLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.translatesAutoresizingMaskIntoConstraints = false

        let openSettingsButton = NSButton(
            title: loc.s("onboarding.openSettings"),
            target: self,
            action: openSettingsSelector(for: capability)
        )
        openSettingsButton.isBordered = false
        openSettingsButton.font = DevTypeTheme.font(11.5, .medium)
        openSettingsButton.contentTintColor = DevTypeTheme.textSecondary
        openSettingsButton.translatesAutoresizingMaskIntoConstraints = false
        openSettingsButton.setContentHuggingPriority(.required, for: .horizontal)
        openSettingsButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let enableButton = CapsuleButton(
            title: loc.s("onboarding.enable"),
            style: capability.isOptional ? .secondary : .primary,
            target: self,
            action: enableSelector(for: capability)
        )

        let grantedBadge = PillBadgeView(
            text: "✓ " + loc.s("onboarding.granted"),
            tint: DevTypeTheme.statusGreen,
            showsDot: false,
            font: DevTypeTheme.font(11.5, .semibold)
        )
        grantedBadge.isHidden = true

        let trailingStack = NSStackView(views: [openSettingsButton, enableButton, grantedBadge])
        trailingStack.orientation = .horizontal
        trailingStack.alignment = .centerY
        trailingStack.spacing = 10
        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        trailingStack.setContentHuggingPriority(.required, for: .horizontal)
        trailingStack.setContentCompressionResistancePriority(.required, for: .horizontal)

        let content = card.contentView
        content.addSubview(iconBadge)
        content.addSubview(textStack)
        content.addSubview(trailingStack)

        NSLayoutConstraint.activate([
            iconBadge.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            iconBadge.centerYAnchor.constraint(equalTo: content.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: iconBadge.trailingAnchor, constant: 14),
            textStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            textStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -14),

            trailingStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            trailingStack.centerYAnchor.constraint(equalTo: content.centerYAnchor),

            content.heightAnchor.constraint(greaterThanOrEqualToConstant: 68)
        ])

        return CapabilityRowWidgets(
            capability: capability,
            card: card,
            titleLabel: titleLabel,
            descriptionLabel: descriptionLabel,
            optionalBadge: optionalBadge,
            openSettingsButton: openSettingsButton,
            enableButton: enableButton,
            grantedBadge: grantedBadge
        )
    }

    private func makeRelaunchBanner() -> GlassCardView {
        let card = GlassCardView(
            cornerRadius: 12,
            tint: DevTypeTheme.statusOrange.withAlphaComponent(0.11)
        )
        card.translatesAutoresizingMaskIntoConstraints = false
        card.layer?.borderColor = DevTypeTheme.statusOrange.withAlphaComponent(0.32).cgColor

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = DevTypeTheme.tintedSymbol(
            "arrow.clockwise",
            size: 14,
            weight: .semibold,
            color: DevTypeTheme.statusOrange
        )
        iconView.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18)
        ])

        relaunchPromptLabel.translatesAutoresizingMaskIntoConstraints = false
        relaunchPromptLabel.preferredMaxLayoutWidth = 340
        relaunchPromptLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        let button = CapsuleButton(
            title: loc.s("onboarding.relaunch"),
            style: .secondary,
            target: self,
            action: #selector(relaunchAction)
        )
        relaunchButton = button

        let content = card.contentView
        content.addSubview(iconView)
        content.addSubview(relaunchPromptLabel)
        content.addSubview(button)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            iconView.centerYAnchor.constraint(equalTo: content.centerYAnchor),

            relaunchPromptLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            relaunchPromptLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            relaunchPromptLabel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            relaunchPromptLabel.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -12),

            button.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            button.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])

        return card
    }

    private func makeDiagnosticsLinkRow() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        diagnosticsButton.target = self
        diagnosticsButton.action = #selector(openDiagnosticsAction)
        diagnosticsButton.isBordered = false
        diagnosticsButton.font = DevTypeTheme.font(12, .medium)
        diagnosticsButton.contentTintColor = DevTypeTheme.textSecondary
        diagnosticsButton.image = DevTypeTheme.tintedSymbol(
            "info.circle",
            size: 13,
            weight: .medium,
            color: DevTypeTheme.textSecondary
        )
        diagnosticsButton.imagePosition = .imageLeading
        diagnosticsButton.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(diagnosticsButton)
        NSLayoutConstraint.activate([
            diagnosticsButton.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            diagnosticsButton.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            diagnosticsButton.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4),
            diagnosticsButton.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor),
            diagnosticsButton.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor)
        ])

        return container
    }

    // MARK: - Lifecycle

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
        // Dual-install detection shells out to Spotlight — resolve it off-main and refresh
        // diagnostics when it lands rather than blocking every render on it.
        ProcessIdentity.shared.refreshDevelopmentBundlePresenceAsync { [weak self] _ in
            self?.render()
        }
        render()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if resignActiveObserver == nil {
            resignActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.view.window?.isVisible == true else { return }
                self.didDeactivateWhileVisible = true
            }
        }
        PermissionCoordinator.shared.refresh(presentTapFailureAlert: false)
        render()
        startLiveRefresh()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        SettingsDeepLinker.shared.cancelPendingOpen()
        stopLiveRefresh()
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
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
            if self.currentRenderSignature() != self.lastRenderedSignature {
                DevTypeLog.permission.debug("[Permission] onboarding live refresh — state changed")
                self.transientHint = nil
                self.render()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        liveRefreshTimer = timer
    }

    private func stopLiveRefresh() {
        liveRefreshTimer?.invalidate()
        liveRefreshTimer = nil
    }

    private func currentRenderSignature() -> String {
        let snapshot = PermissionProbe().snapshot()
        return [
            String(snapshot.canListenTap),
            String(snapshot.canUseAX),
            String(snapshot.canPostEvents),
            String(EventTapEngine.shared.isTapRunning),
            String(cdHashLoadFinished),
            String(ProcessIdentity.shared.cachedDevelopmentBundlePresent),
            String(requestInFlight),
            String(didAttemptPermissionRequest),
            String(didReturnFromSettings),
            String(PermissionCoordinator.shared.recommendsRelaunch)
        ].joined(separator: "|")
    }

    /// Called from AppDelegate when returning from System Settings.
    func refreshFromAppActivation() {
        DevTypeLog.permission.info("[Permission] onboarding refresh from app activation")
        if didDeactivateWhileVisible || didOpenSettings {
            didReturnFromSettings = true
        }
        PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
        render()
    }

    /// Re-render in the selected app language without restarting setup or dropping request state.
    func refreshLocalization() {
        guard isViewLoaded else { return }
        if let window = view.window {
            DevTypeTheme.styleWindow(window, title: loc.s("window.setup"))
        }
        transientHint = nil
        applyLocalizedCopy()
        render()
    }

    private func applyLocalizedCopy() {
        headerTitleLabel.stringValue = loc.s("onboarding.title")
        headerSubtitleLabel.stringValue = loc.s("onboarding.subtitle")
        relaunchPromptLabel.stringValue = loc.s("onboarding.relaunchPrompt")
        relaunchButton?.title = loc.s("onboarding.relaunch")
        diagnosticsButton.title = loc.s("onboarding.viewDiagnostics")
        skipButton.title = loc.s("onboarding.skip")
        skipButton.setAccessibilityLabel(loc.s("onboarding.skip"))
        tryItNowButton?.title = loc.s("onboarding.tryItNow")
        finishButton?.title = loc.s("onboarding.finishSetup")

        for row in capabilityRows {
            let title = loc.s(row.capability.titleKey)
            row.titleLabel.stringValue = title
            row.descriptionLabel.stringValue = loc.s(row.capability.descriptionKey)
            row.optionalBadge?.update(text: loc.s("onboarding.optional"), tint: DevTypeTheme.textSecondary)
            row.openSettingsButton.title = loc.s("onboarding.openSettings")
            row.openSettingsButton.setAccessibilityLabel("\(loc.s("onboarding.openSettings")) — \(title)")
            row.enableButton.title = loc.s("onboarding.enable")
            row.enableButton.setAccessibilityLabel("\(loc.s("onboarding.enable")) — \(title)")
            row.grantedBadge.update(text: "✓ " + loc.s("onboarding.granted"), tint: DevTypeTheme.statusGreen)
        }
    }

    // MARK: - Rendering

    private func render() {
        assertMainThread()
        lastRenderedSignature = currentRenderSignature()

        let snapshot = PermissionProbe().snapshot()
        let tapRunning = EventTapEngine.shared.isTapRunning
        let state = OnboardingChecklistState(
            snapshot: snapshot,
            tapRunning: tapRunning,
            cdHash: cdHash ?? ProcessIdentity.shared.cachedCodeDirectoryHash,
            cdHashLoadFinished: cdHashLoadFinished,
            requestInFlight: requestInFlight,
            didAttemptPermissionRequest: didAttemptPermissionRequest,
            didReturnFromSettings: didReturnFromSettings,
            recommendsRelaunch: PermissionCoordinator.shared.recommendsRelaunch
        )

        for row in capabilityRows {
            let presentation = state.buttonPresentation(for: row.capability)
            row.grantedBadge.isHidden = !presentation.isGranted
            row.enableButton.isHidden = presentation.isGranted
            row.enableButton.isEnabled = presentation.isEnabled
            row.openSettingsButton.isHidden = presentation.isGranted
            row.optionalBadge?.isHidden = presentation.isGranted
        }

        relaunchBannerCard?.isHidden = !state.shouldShowRelaunchBanner
        finishButton?.isEnabled = state.canFinish

        if let transientHint {
            transientHintLabel.stringValue = transientHint.text
            transientHintLabel.textColor = transientHint.color
            transientHintLabel.isHidden = false
        } else {
            transientHintLabel.stringValue = ""
            transientHintLabel.isHidden = true
        }

        announceRowChangesIfNeeded(snapshot: snapshot)

        if let activeDiagnosticsSheet {
            activeDiagnosticsSheet.update(
                evidence: buildDiagnosticsEvidence(snapshot: snapshot, tapRunning: tapRunning),
                guidanceText: buildDiagnosticsGuidance(snapshot: snapshot)
            )
        }
    }

    /// VoiceOver announces live permission state changes per row without relying on step titles.
    private func announceRowChangesIfNeeded(snapshot: PermissionSnapshot) {
        guard let window = view.window, window.isVisible else { return }
        let announcements = OnboardingChecklistState.rowAnnouncements(
            previous: lastAnnouncedSnapshot,
            current: snapshot,
            loc: loc
        )
        lastAnnouncedSnapshot = snapshot
        guard !announcements.isEmpty else { return }
        NSAccessibility.post(
            element: window,
            notification: .announcementRequested,
            userInfo: [
                .announcement: announcements.joined(separator: ". "),
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }

    private func setTransientHint(_ text: String, color: NSColor) {
        transientHint = (text, color)
        render()
    }

    // MARK: - Actions

    private func enableSelector(for capability: OnboardingCapability) -> Selector {
        switch capability {
        case .keyboardListening: return #selector(enableKeyboardListeningAction)
        case .textReplacement: return #selector(enableTextReplacementAction)
        case .terminalCursor: return #selector(enableTerminalCursorAction)
        }
    }

    private func openSettingsSelector(for capability: OnboardingCapability) -> Selector {
        switch capability {
        case .keyboardListening: return #selector(openKeyboardListeningSettingsAction)
        case .textReplacement: return #selector(openTextReplacementSettingsAction)
        case .terminalCursor: return #selector(openTerminalCursorSettingsAction)
        }
    }

    @objc private func enableKeyboardListeningAction() {
        performRequest(
            logLabel: "Input Monitoring",
            request: {
                let result = PermissionRequester.shared.requestInputMonitoring()
                PermissionCoordinator.shared.noteListenRequestResult(
                    preflightGranted: result.preflightGranted
                )
            },
            stillMissing: { !PermissionProbe().snapshot().canListenTap }
        )
    }

    @objc private func enableTextReplacementAction() {
        performRequest(
            logLabel: "Accessibility",
            request: {
                let result = PermissionRequester.shared.requestAccessibility()
                PermissionCoordinator.shared.noteAccessibilityRequestResult(
                    preflightGranted: result.preflightGranted
                )
            },
            stillMissing: { !PermissionProbe().snapshot().canUseAX }
        )
    }

    @objc private func enableTerminalCursorAction() {
        performRequest(
            logLabel: "Post Events",
            request: {
                _ = PermissionRequester.shared.requestPostEvent()
            },
            stillMissing: { !PermissionProbe().snapshot().canPostEvents }
        )
    }

    @objc private func openKeyboardListeningSettingsAction() {
        presentOpenSettings(for: .inputMonitoring)
    }

    @objc private func openTextReplacementSettingsAction() {
        presentOpenSettings(for: .accessibility)
    }

    @objc private func openTerminalCursorSettingsAction() {
        presentOpenSettings(for: .postEvent)
    }

    /// Runs a single-flight TCC request and schedules exactly one settle pass.
    private func performRequest(
        logLabel: String,
        request: () -> Void,
        stillMissing: @escaping () -> Bool
    ) {
        guard !requestInFlight else {
            DevTypeLog.permission.debug(
                "[Permission] onboarding request already in flight — ignoring \(logLabel, privacy: .public)"
            )
            return
        }
        DevTypeLog.permission.info("[Permission] onboarding Request \(logLabel, privacy: .public)")
        didAttemptPermissionRequest = true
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
                self.setTransientHint(self.loc.s("onboarding.hint.stillMissing"), color: DevTypeTheme.statusOrange)
            } else {
                self.render()
            }
        }
        pendingRequestSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.requestSettleInterval, execute: work)
    }

    private func presentOpenSettings(for kind: PermissionKind) {
        DevTypeLog.permission.info(
            "[Permission] onboarding Open Settings kind=\(DevTypeLog.kindName(kind), privacy: .public)"
        )
        didOpenSettings = true
        SettingsDeepLinker.shared.open(for: kind) { [weak self] result in
            guard let self else { return }
            let hint: String
            if !result.didOpen {
                DevTypeLog.permission.error(
                    "[Permission] onboarding Open Settings failed kind=\(DevTypeLog.kindName(kind), privacy: .public)"
                )
                hint = self.permissionCopy.settingsOpenFailureMessage(for: kind)
            } else {
                hint = self.loc.s("onboarding.hint.settingsOpened")
            }
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
            self.setTransientHint(hint, color: DevTypeTheme.statusOrange)
        }
    }

    @objc private func relaunchAction() {
        DevTypeLog.app.info("[App] relaunch from onboarding")
        // A failed spawn must not become an unrequested quit — say so and stay in setup.
        guard AppRelauncher.relaunch() else {
            setTransientHint(loc.s("onboarding.relaunchFailed"), color: DevTypeTheme.redBright)
            return
        }
    }

    @objc private func openDiagnosticsAction() {
        guard let hostWindow = view.window else { return }
        guard hostWindow.attachedSheet == nil else { return }

        let snapshot = PermissionProbe().snapshot()
        let tapRunning = EventTapEngine.shared.isTapRunning
        let sheetController = OnboardingDiagnosticsSheetController(
            evidence: buildDiagnosticsEvidence(snapshot: snapshot, tapRunning: tapRunning),
            guidanceText: buildDiagnosticsGuidance(snapshot: snapshot)
        )
        activeDiagnosticsSheet = sheetController
        sheetController.present(from: hostWindow)
    }

    @objc private func tryItNowAction() {
        TestExpansionLab.run(from: view.window)
    }

    @objc private func finishAction() {
        PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
        let tap = EventTapEngine.shared.isTapRunning
        let latest = PermissionProbe().snapshot()
        let hash = cdHash ?? ProcessIdentity.shared.cachedCodeDirectoryHash
        guard ProcessIdentity.canFinishOnboarding(
            canListenTap: latest.canListenTap,
            tapRunning: tap,
            canUseAX: latest.canUseAX,
            cdHash: hash,
            cdHashLoadFinished: cdHashLoadFinished
        ) else {
            DevTypeLog.permission.notice(
                "[Permission] onboarding Finish blocked — Accessibility missing or CDHash still loading"
            )
            let reason = !latest.canUseAX
                ? loc.s("onboarding.hint.finishBlockedPermission")
                : loc.s("onboarding.hint.finishBlockedVerifying")
            setTransientHint(reason, color: DevTypeTheme.redBright)
            return
        }
        if hash == nil {
            DevTypeLog.identity.notice(
                "[Identity] finishing onboarding without CDHash (codesign unavailable)"
            )
        }
        DevTypeLog.permission.info(
            "[Permission] onboarding completed — persisting onboardingCompleted + CDHash/path"
        )
        ProcessIdentity.markOnboardingCompleted(
            cdHash: hash,
            path: ProcessIdentity.shared.bundlePath
        )
        onFinished()
        view.window?.close()
    }

    /// Exclusively bound to Escape (`\u{1b}`) and "Skip for now". Always dismisses cleanly.
    @objc private func skipAction() {
        DevTypeLog.permission.info("[Permission] onboarding skipped")
        // Allow skipping to recovery later; do not mark onboarding completed.
        onFinished()
        view.window?.close()
    }

    // MARK: - Technical Diagnostics Evidence (shown only inside the Diagnostics sheet)

    private func buildDiagnosticsEvidence(
        snapshot: PermissionSnapshot,
        tapRunning: Bool
    ) -> PermissionDiagnosticsController.Evidence {
        let identity = ProcessIdentity.shared
        var healthParts: [String] = [permissionCopy.livePreflightSummary(snapshot: snapshot)]
        if snapshot.canListenTap && snapshot.canUseAX && !tapRunning {
            healthParts.append(loc.s("recovery.health.tapExpected"))
        } else if snapshot.isFullyCapable {
            healthParts.append(loc.s("recovery.health.full"))
        } else if snapshot.canUseAX {
            healthParts.append(loc.s("recovery.health.axOnly"))
        } else {
            healthParts.append(loc.s("recovery.health.refused"))
        }

        return PermissionDiagnosticsController.Evidence(
            bundleID: identity.bundleIdentifier,
            appPath: identity.bundlePath,
            cdHash: cdHash ?? identity.cachedCodeDirectoryHash,
            designatedRequirement: identity.cachedDesignatedRequirementString,
            siblingPaths: identity.siblingPaths(),
            injectHealth: healthParts.joined(separator: " · ")
        )
    }

    private func buildDiagnosticsGuidance(snapshot: PermissionSnapshot) -> String {
        let identity = ProcessIdentity.shared
        let siblings = identity.siblingPaths()
        let appsExists = FileManager.default.fileExists(atPath: ProcessIdentity.preferredInstalledAppPath)
        let buildPresent = identity.cachedDevelopmentBundlePresent
        let runningIDs = NSWorkspace.shared.runningApplications.map(\.bundleIdentifier)

        var lines: [String] = []
        if let unpackaged = permissionCopy.unpackagedBinaryWarning(bundlePath: identity.bundlePath) {
            lines.append(unpackaged)
        }
        if let dual = permissionCopy.dualInstallWarning(
            runningPath: identity.bundlePath,
            applicationsExists: appsExists,
            buildBundleExists: buildPresent
        ) {
            lines.append(dual)
        }
        if let dup = permissionCopy.duplicateProcessWarning(siblingPaths: siblings) {
            lines.append(dup)
        }
        if let stale = permissionCopy.staleLegacyBundleWarning(runningBundleIDs: runningIDs) {
            lines.append(stale)
        }
        if !snapshot.isFullyCapable {
            lines.append(
                permissionCopy.settingsToggleMismatchGuidance(
                    executablePath: identity.executablePath,
                    cdHash: cdHash ?? identity.cachedCodeDirectoryHash
                )
            )
            lines.append(permissionCopy.staleLegacyBundleIdGuidance)
        }
        return lines.joined(separator: "\n\n")
    }
}

/// Modal sheet backed by `PermissionDiagnosticsController` plus onboarding identity/mismatch guidance.
private final class OnboardingDiagnosticsSheetController: NSViewController {
    private let diagnostics = PermissionDiagnosticsController()
    private let loc = LocalizationManager.shared
    private let guidanceTextView = NSTextView()
    private var guidanceCard: GlassCardView?
    private var initialEvidence: PermissionDiagnosticsController.Evidence
    private var initialGuidanceText: String

    init(
        evidence: PermissionDiagnosticsController.Evidence,
        guidanceText: String
    ) {
        self.initialEvidence = evidence
        self.initialGuidanceText = guidanceText
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present(from hostWindow: NSWindow) {
        let sheetWindow = NSWindow(contentViewController: self)
        let title = loc.s("onboarding.diagnostics.title")
        sheetWindow.title = title
        sheetWindow.styleMask = [.titled, .closable, .resizable]
        sheetWindow.setContentSize(NSSize(width: 600, height: 600))
        sheetWindow.minSize = NSSize(width: 520, height: 480)
        DevTypeTheme.styleWindow(sheetWindow, title: title)
        hostWindow.beginSheet(sheetWindow, completionHandler: nil)
    }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = DevTypeTheme.windowBackground.cgColor

        let header = DevTypeTheme.makeLabel(
            loc.s("onboarding.diagnostics.title"),
            font: DevTypeTheme.font(16, .bold),
            color: DevTypeTheme.textPrimary
        )
        header.translatesAutoresizingMaskIntoConstraints = false

        let doneButton = CapsuleButton(
            title: loc.s("common.done"),
            style: .primary,
            target: self,
            action: #selector(closeTapped)
        )
        doneButton.keyEquivalent = "\u{1b}"

        let card = makeGuidanceCard()
        guidanceCard = card

        addChild(diagnostics)
        let diagnosticsView = diagnostics.view
        diagnosticsView.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView(views: [card, diagnosticsView])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 12
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(header)
        root.addSubview(doneButton)
        root.addSubview(contentStack)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            header.trailingAnchor.constraint(lessThanOrEqualTo: doneButton.leadingAnchor, constant: -12),

            doneButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            doneButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            contentStack.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            contentStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            contentStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            contentStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),

            card.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            diagnosticsView.widthAnchor.constraint(equalTo: contentStack.widthAnchor)
        ])

        view = root
        update(evidence: initialEvidence, guidanceText: initialGuidanceText)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        diagnostics.didBecomeVisible()
    }

    func update(evidence: PermissionDiagnosticsController.Evidence, guidanceText: String) {
        initialEvidence = evidence
        initialGuidanceText = guidanceText
        guard isViewLoaded else { return }
        diagnostics.apply(evidence)
        let trimmed = guidanceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guidanceTextView.string = trimmed
        guidanceCard?.isHidden = trimmed.isEmpty
    }

    private func makeGuidanceCard() -> GlassCardView {
        let card = DevTypeTheme.makeGlassCard(tint: DevTypeTheme.statusOrange, alpha: 0.06)

        let title = DevTypeTheme.makeLabel(
            loc.s("onboarding.diagnostics.guidanceTitle"),
            font: DevTypeTheme.font(12.5, .semibold),
            color: DevTypeTheme.statusOrange
        )
        title.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        guidanceTextView.isEditable = false
        guidanceTextView.isSelectable = true
        guidanceTextView.drawsBackground = false
        guidanceTextView.font = DevTypeTheme.mono(10.5)
        guidanceTextView.textColor = DevTypeTheme.textSecondary
        guidanceTextView.isRichText = false
        guidanceTextView.importsGraphics = false
        guidanceTextView.isVerticallyResizable = true
        guidanceTextView.isHorizontallyResizable = false
        guidanceTextView.autoresizingMask = [.width]
        guidanceTextView.textContainer?.widthTracksTextView = true
        guidanceTextView.textContainer?.containerSize = NSSize(
            width: 520,
            height: CGFloat.greatestFiniteMagnitude
        )
        scroll.documentView = guidanceTextView

        let content = card.contentView
        content.addSubview(title)
        content.addSubview(scroll)

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            title.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),

            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            scroll.heightAnchor.constraint(equalToConstant: 96)
        ])

        return card
    }

    @objc private func closeTapped() {
        guard let sheetWindow = view.window else { return }
        if let parent = sheetWindow.sheetParent {
            parent.endSheet(sheetWindow)
        } else {
            sheetWindow.close()
        }
    }
}
