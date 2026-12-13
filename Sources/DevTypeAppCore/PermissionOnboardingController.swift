import AppKit
import ExpanderEngine

/// Every actionable command emitted by the onboarding wizard's two-tier footer.
enum OnboardingFooterAction: Equatable {
    case advance
    case requestInputMonitoring
    case requestAccessibility
    case requestPostEvents
    case openSettings(PermissionKind)
    case relaunchApp
    case openHomeLimitedMode
    case testExpansion
    case finish
}

/// Pure visual and behavioral specification for a single footer button.
struct OnboardingFooterButtonModel: Equatable {
    let titleKey: String
    let action: OnboardingFooterAction
    let isEnabled: Bool
}

/// Pure, deterministic action state model for the onboarding wizard's two-tier footer.
///
/// Keeping title keys, enabled states, visibility, and dispatched actions in one pure value
/// eliminates slot collisions between recovery/deferral controls and guarantees that a button's
/// displayed label and click behavior can never diverge.
struct OnboardingStepActionModel: Equatable {
    let showsBack: Bool
    let primary: OnboardingFooterButtonModel
    let secondary: OnboardingFooterButtonModel?
    let relaunch: OnboardingFooterButtonModel?
    let limitedMode: OnboardingFooterButtonModel?
    let postEventsRecovery: OnboardingFooterButtonModel?

    /// Action rendered on the trailing side of the upper recovery row.
    var trailingRecovery: OnboardingFooterButtonModel? {
        limitedMode ?? postEventsRecovery
    }

    var showsLimitedModeBanner: Bool {
        limitedMode != nil
    }

    var showsRecoveryRow: Bool {
        relaunch != nil || trailingRecovery != nil
    }

    static func resolve(
        step: PermissionOnboardingController.Step,
        snapshot: PermissionSnapshot,
        isTapRunning: Bool,
        didAttemptInputMonitoringRequest: Bool,
        didAttemptAccessibilityRequest: Bool,
        requestInFlight: Bool,
        cdHashLoadFinished: Bool
    ) -> OnboardingStepActionModel {
        switch step {
        case .welcome:
            return OnboardingStepActionModel(
                showsBack: false,
                primary: OnboardingFooterButtonModel(
                    titleKey: "onboarding.continue",
                    action: .advance,
                    isEnabled: true
                ),
                secondary: nil,
                relaunch: nil,
                limitedMode: nil,
                postEventsRecovery: nil
            )

        case .inputMonitoring:
            let primary: OnboardingFooterButtonModel
            if snapshot.canListenTap {
                primary = OnboardingFooterButtonModel(
                    titleKey: "onboarding.continue",
                    action: .advance,
                    isEnabled: !requestInFlight
                )
            } else if ProcessIdentity.canAdvanceFromInputMonitoring(
                canListenTap: false,
                didAttemptRequest: didAttemptInputMonitoringRequest
            ) {
                primary = OnboardingFooterButtonModel(
                    titleKey: "onboarding.continueWithoutListen",
                    action: .advance,
                    isEnabled: !requestInFlight
                )
            } else {
                primary = OnboardingFooterButtonModel(
                    titleKey: "onboarding.request",
                    action: .requestInputMonitoring,
                    isEnabled: !requestInFlight
                )
            }

            let relaunch: OnboardingFooterButtonModel? = snapshot.canListenTap
                ? nil
                : OnboardingFooterButtonModel(
                    titleKey: "onboarding.relaunch",
                    action: .relaunchApp,
                    isEnabled: true
                )

            return OnboardingStepActionModel(
                showsBack: true,
                primary: primary,
                secondary: OnboardingFooterButtonModel(
                    titleKey: "onboarding.openSettings",
                    action: .openSettings(.inputMonitoring),
                    isEnabled: true
                ),
                relaunch: relaunch,
                limitedMode: nil,
                postEventsRecovery: nil
            )

        case .accessibilityAndPost:
            let primary: OnboardingFooterButtonModel
            if !snapshot.canUseAX {
                primary = OnboardingFooterButtonModel(
                    titleKey: "onboarding.requestAccessibility",
                    action: .requestAccessibility,
                    isEnabled: !requestInFlight
                )
            } else if !snapshot.canPostEvents {
                primary = OnboardingFooterButtonModel(
                    titleKey: "onboarding.continueAXOnly",
                    action: .advance,
                    isEnabled: !requestInFlight
                )
            } else {
                primary = OnboardingFooterButtonModel(
                    titleKey: "onboarding.continue",
                    action: .advance,
                    isEnabled: !requestInFlight
                )
            }

            let secondary: OnboardingFooterButtonModel
            if snapshot.canUseAX && !snapshot.canPostEvents {
                secondary = OnboardingFooterButtonModel(
                    titleKey: "onboarding.requestPostEvents",
                    action: .requestPostEvents,
                    isEnabled: !requestInFlight
                )
            } else {
                secondary = OnboardingFooterButtonModel(
                    titleKey: "onboarding.openAccessibility",
                    action: .openSettings(.accessibility),
                    isEnabled: !requestInFlight
                )
            }

            let relaunch: OnboardingFooterButtonModel? = (!snapshot.canUseAX || !snapshot.canPostEvents)
                ? OnboardingFooterButtonModel(
                    titleKey: "onboarding.relaunch",
                    action: .relaunchApp,
                    isEnabled: true
                )
                : nil

            // Offered on Step 3 only once an Accessibility request was attempted and Text
            // Replacement is still denied, and only while no request is settling.
            let isLimitedModeAvailable = !snapshot.canUseAX
                && didAttemptAccessibilityRequest
                && !requestInFlight
            let limitedMode: OnboardingFooterButtonModel? = isLimitedModeAvailable
                ? OnboardingFooterButtonModel(
                    titleKey: "onboarding.openHomeLimitedMode",
                    action: .openHomeLimitedMode,
                    isEnabled: true
                )
                : nil

            return OnboardingStepActionModel(
                showsBack: true,
                primary: primary,
                secondary: secondary,
                relaunch: relaunch,
                limitedMode: limitedMode,
                postEventsRecovery: nil
            )

        case .done:
            let canFinish = ProcessIdentity.canFinishOnboarding(
                canListenTap: snapshot.canListenTap,
                tapRunning: isTapRunning,
                canUseAX: snapshot.canUseAX,
                cdHash: nil,
                cdHashLoadFinished: cdHashLoadFinished
            )
            let liveListeningActive = snapshot.canListenTap && isTapRunning
            let relaunch: OnboardingFooterButtonModel?
            let postEventsRecovery: OnboardingFooterButtonModel?

            if !snapshot.canUseAX || !liveListeningActive {
                relaunch = OnboardingFooterButtonModel(
                    titleKey: "onboarding.relaunch",
                    action: .relaunchApp,
                    isEnabled: true
                )
                postEventsRecovery = nil
            } else if !snapshot.canPostEvents {
                relaunch = nil
                postEventsRecovery = OnboardingFooterButtonModel(
                    titleKey: "onboarding.requestPostEvents",
                    action: .requestPostEvents,
                    isEnabled: !requestInFlight
                )
            } else {
                relaunch = nil
                postEventsRecovery = nil
            }

            return OnboardingStepActionModel(
                showsBack: false,
                primary: OnboardingFooterButtonModel(
                    titleKey: "onboarding.finish",
                    action: .finish,
                    isEnabled: canFinish
                ),
                secondary: OnboardingFooterButtonModel(
                    titleKey: "onboarding.testExpansion",
                    action: .testExpansion,
                    isEnabled: true
                ),
                relaunch: relaunch,
                limitedMode: nil,
                postEventsRecovery: postEventsRecovery
            )
        }
    }
}

/// First-run guided wizard: Welcome → Input Monitoring → Accessibility+Post → Done.
final class PermissionOnboardingController: NSViewController {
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

    private let onDeferred: (() -> Void)?
    private let onFinished: (Bool) -> Void
    private let store: SnippetStore
    private let checklistStore: OnboardingChecklistStore
    private let permissionSnapshotProvider: () -> PermissionSnapshot
    private let isTapRunningProvider: () -> Bool
    private let runTestExpansionHandler: ((NSWindow?) -> Void)?
    private let openSettingsHandler: ((PermissionKind) -> Void)?
    private let relaunchHandler: (() -> Bool)?
    private let defaults: UserDefaults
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
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    // Theme-reactive surfaces (ThemedSurfaceView) so Light/Dark and display-option
    // changes repaint them, matching the rest of the wizard chrome.
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let limitedModeBanner = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackgroundStrong },
        border: { DevTypeTheme.statusOrange.withAlphaComponent(0.32) },
        borderWidth: 1,
        cornerRadius: 10,
        observesDisplayOptions: true
    )
    private let limitedModeLabel = NSTextField(wrappingLabelWithString: "")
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
    private let sandboxInactiveBadge = PillBadgeView(text: "", tint: DevTypeTheme.statusOrange)
    private let sandboxVerifiedBadge = NSStackView()
    private let sandboxVerifiedLabel = NSTextField(labelWithString: "")
    private let sandboxActionsStack = NSStackView()
    private let sandboxTestExpansionButton = CapsuleButton(title: "", style: .secondary)
    private let sandboxOpenSettingsButton = CapsuleButton(title: "", style: .secondary)
    private var sandboxStarterSnippets: [SnippetModel] = []
    private var selectedSandboxTrigger: String?
    private var hasPreparedDoneSandbox = false
    private var didVerifySandboxExpansion = false
    private var isSandboxLiveListeningActive = false
    private var lastSandboxLiveListeningActive: Bool?
    private var checklistObserver: NSObjectProtocol?
    private var sandboxTextObserver: NSObjectProtocol?
    private var primaryButton: CapsuleButton?
    private var secondaryButton: CapsuleButton?
    private var relaunchButton: CapsuleButton?
    private var limitedModeButton: CapsuleButton?
    private var recoveryRowContainer: ThemedSurfaceView?
    private var currentActionModel: OnboardingStepActionModel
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

    /// Set once the user has actually asked macOS for Input Monitoring. Lets that step advance
    /// even when the grant never materialises — see `canAdvanceFromInputMonitoring`.
    private var didAttemptInputMonitoringRequest = false

    /// Set once the user has asked macOS for Accessibility on Step 3. When Accessibility remains
    /// denied, reveals the limited-mode deferral callout and `Open Home (Limited Mode)` action.
    private var didAttemptAccessibilityRequest = false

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
    private let dragCompanion = PermissionDragCompanionController()

    init(
        store: SnippetStore = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        defaults: UserDefaults = .standard,
        permissionSnapshotProvider: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
        isTapRunningProvider: @escaping () -> Bool = { EventTapEngine.shared.isTapRunning },
        runTestExpansionHandler: ((NSWindow?) -> Void)? = nil,
        openSettingsHandler: ((PermissionKind) -> Void)? = nil,
        relaunchHandler: (() -> Bool)? = nil,
        onDeferred: (() -> Void)? = nil,
        onFinished: @escaping (Bool) -> Void
    ) {
        self.store = store
        self.checklistStore = checklistStore
        self.permissionSnapshotProvider = permissionSnapshotProvider
        self.isTapRunningProvider = isTapRunningProvider
        self.runTestExpansionHandler = runTestExpansionHandler
        self.openSettingsHandler = openSettingsHandler
        self.relaunchHandler = relaunchHandler
        let initialSnapshot = permissionSnapshotProvider()
        let initialStep = Self.nextActionableStep(after: nil, snapshot: initialSnapshot)
        self.lastObservedSnapshot = initialSnapshot
        self.step = initialStep
        self.currentActionModel = OnboardingStepActionModel.resolve(
            step: initialStep,
            snapshot: initialSnapshot,
            isTapRunning: false,
            didAttemptInputMonitoringRequest: false,
            didAttemptAccessibilityRequest: false,
            requestInFlight: false,
            cdHashLoadFinished: false
        )
        self.defaults = defaults
        self.onDeferred = onDeferred
        self.onFinished = onFinished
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
            text: loc.s("onboarding.step", 1, Step.allCases.count),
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

        titleLabel.dtBindFont(style: .title, weight: .bold)
        titleLabel.textColor = DevTypeTheme.textPrimary
        bodyLabel.dtBindFont(style: .footnote)
        bodyLabel.textColor = DevTypeTheme.textSecondary
        bodyLabel.preferredMaxLayoutWidth = 500
        statusLabel.dtBindFont(style: .caption, weight: .semibold)
        statusLabel.textColor = DevTypeTheme.textSecondary
        statusLabel.preferredMaxLayoutWidth = 500

        // Recessed limited-mode deferral strip — shown on Step 3 after an Accessibility request
        // attempt when Text Replacement is still denied.
        limitedModeBanner.translatesAutoresizingMaskIntoConstraints = false
        limitedModeBanner.isHidden = true

        let limitedModeIcon = NSImageView()
        limitedModeIcon.image = DevTypeTheme.tintedSymbol(
            "info.circle",
            size: 15,
            weight: .medium,
            color: DevTypeTheme.statusOrange
        )
        limitedModeIcon.imageScaling = .scaleProportionallyDown
        limitedModeIcon.translatesAutoresizingMaskIntoConstraints = false

        limitedModeLabel.dtBindFont(style: .caption)
        limitedModeLabel.textColor = DevTypeTheme.textSecondary
        limitedModeLabel.preferredMaxLayoutWidth = 450
        limitedModeLabel.translatesAutoresizingMaskIntoConstraints = false

        limitedModeBanner.addSubview(limitedModeIcon)
        limitedModeBanner.addSubview(limitedModeLabel)
        NSLayoutConstraint.activate([
            limitedModeIcon.topAnchor.constraint(equalTo: limitedModeBanner.topAnchor, constant: 10),
            limitedModeIcon.leadingAnchor.constraint(equalTo: limitedModeBanner.leadingAnchor, constant: 12),
            limitedModeIcon.widthAnchor.constraint(equalToConstant: 16),
            limitedModeIcon.heightAnchor.constraint(equalToConstant: 16),

            limitedModeLabel.topAnchor.constraint(equalTo: limitedModeBanner.topAnchor, constant: 9),
            limitedModeLabel.leadingAnchor.constraint(equalTo: limitedModeIcon.trailingAnchor, constant: 8),
            limitedModeLabel.trailingAnchor.constraint(equalTo: limitedModeBanner.trailingAnchor, constant: -12),
            limitedModeLabel.bottomAnchor.constraint(equalTo: limitedModeBanner.bottomAnchor, constant: -9)
        ])

        // Calm inline anomaly banner — only shown when an actual install anomaly is detected
        // (unpackaged binary, duplicate running copy, dual install, or stale legacy process).
        anomalyBanner.translatesAutoresizingMaskIntoConstraints = false
        anomalyBanner.isHidden = true

        anomalyLabel.dtBindFont(style: .caption, weight: .medium)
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
        troubleshootingDisclosureButton.dtBindFont(style: .footnote, weight: .medium)
        troubleshootingDisclosureButton.contentTintColor = DevTypeTheme.textSecondary
        troubleshootingDisclosureButton.translatesAutoresizingMaskIntoConstraints = false
        troubleshootingDisclosureButton.setAccessibilityRole(.button)

        // Technical identity & diagnostic readout inside a recessed inset block, collapsed by default.
        identityBlock.translatesAutoresizingMaskIntoConstraints = false
        identityBlock.isHidden = true

        identityLabel.dtBindFont(style: .micro, family: .monospaced)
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

        for label in [titleLabel, bodyLabel, statusLabel, limitedModeLabel, anomalyLabel, identityLabel] {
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
            sandboxContainer,
            statusLabel,
            limitedModeBanner,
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
            card.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -12),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor)
        ])

        // MARK: Two-tier pinned footer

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
        let relaunch = CapsuleButton(
            title: loc.s("onboarding.relaunch"),
            symbol: "arrow.clockwise",
            style: .secondary,
            target: self,
            action: #selector(relaunchAction)
        )
        relaunchButton = relaunch
        let limitedMode = CapsuleButton(
            title: loc.s("onboarding.openHomeLimitedMode"),
            style: .secondary,
            target: self,
            action: #selector(limitedModeAction)
        )
        limitedModeButton = limitedMode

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
        relaunch.keyEquivalent = ""
        limitedMode.keyEquivalent = ""
        back.keyEquivalent = ""
        cancelButton.keyEquivalent = "\u{1b}"

        cancelButton.target = self
        cancelButton.action = #selector(dismissOnboarding)
        cancelButton.isBordered = false
        cancelButton.dtBindFont(style: .caption)
        cancelButton.contentTintColor = DevTypeTheme.textTertiary
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        let footerContainer = ThemedSurfaceView(
            background: { DevTypeTheme.windowBackground },
            observesDisplayOptions: true
        )
        footerContainer.translatesAutoresizingMaskIntoConstraints = false
        mainView.addSubview(footerContainer)

        let footerTopHairline = DevTypeTheme.makeHairline()

        // Upper recovery row — holds Relaunch DevType (leading) and Open Home (Limited Mode)
        // or optional Post Events recovery (trailing). Hidden completely when inactive so the
        // scroll view reclaims vertical space.
        let recoveryRow = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            observesDisplayOptions: true
        )
        recoveryRow.translatesAutoresizingMaskIntoConstraints = false
        recoveryRowContainer = recoveryRow

        let recoverySpacer = NSView()
        recoverySpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        recoverySpacer.translatesAutoresizingMaskIntoConstraints = false

        let recoveryStack = NSStackView(views: [relaunch, recoverySpacer, limitedMode])
        recoveryStack.orientation = .horizontal
        recoveryStack.alignment = .centerY
        recoveryStack.spacing = 8
        recoveryStack.detachesHiddenViews = true
        recoveryStack.translatesAutoresizingMaskIntoConstraints = false
        recoveryRow.addSubview(recoveryStack)

        let recoveryBottomHairline = DevTypeTheme.makeHairline()
        recoveryRow.addSubview(recoveryBottomHairline)

        // Lower primary row — keeps Back, Skip for now, secondary action, and primary action
        // in stable positions across every step.
        let primaryRow = NSView()
        primaryRow.translatesAutoresizingMaskIntoConstraints = false

        let leftStack = NSStackView(views: [back, cancelButton])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 10
        leftStack.detachesHiddenViews = true
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [secondary, primary])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 8
        rightStack.detachesHiddenViews = true
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        primaryRow.addSubview(leftStack)
        primaryRow.addSubview(rightStack)

        let footerStack = NSStackView(views: [footerTopHairline, recoveryRow, primaryRow])
        footerStack.orientation = .vertical
        footerStack.alignment = .width
        footerStack.spacing = 0
        footerStack.detachesHiddenViews = true
        footerStack.translatesAutoresizingMaskIntoConstraints = false
        footerContainer.addSubview(footerStack)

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
            scrollView.bottomAnchor.constraint(equalTo: footerContainer.topAnchor),

            footerContainer.leadingAnchor.constraint(equalTo: mainView.leadingAnchor),
            footerContainer.trailingAnchor.constraint(equalTo: mainView.trailingAnchor),
            footerContainer.bottomAnchor.constraint(equalTo: mainView.bottomAnchor),

            footerStack.topAnchor.constraint(equalTo: footerContainer.topAnchor),
            footerStack.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor),
            footerStack.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor),
            footerStack.bottomAnchor.constraint(equalTo: footerContainer.bottomAnchor),

            recoveryStack.topAnchor.constraint(equalTo: recoveryRow.topAnchor, constant: 8),
            recoveryStack.leadingAnchor.constraint(equalTo: recoveryRow.leadingAnchor, constant: 22),
            recoveryStack.trailingAnchor.constraint(equalTo: recoveryRow.trailingAnchor, constant: -22),
            recoveryStack.bottomAnchor.constraint(equalTo: recoveryBottomHairline.topAnchor, constant: -8),

            recoveryBottomHairline.leadingAnchor.constraint(equalTo: recoveryRow.leadingAnchor),
            recoveryBottomHairline.trailingAnchor.constraint(equalTo: recoveryRow.trailingAnchor),
            recoveryBottomHairline.bottomAnchor.constraint(equalTo: recoveryRow.bottomAnchor),

            leftStack.leadingAnchor.constraint(equalTo: primaryRow.leadingAnchor, constant: 22),
            leftStack.centerYAnchor.constraint(equalTo: rightStack.centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -12),

            rightStack.topAnchor.constraint(equalTo: primaryRow.topAnchor, constant: 10),
            rightStack.trailingAnchor.constraint(equalTo: primaryRow.trailingAnchor, constant: -22),
            rightStack.bottomAnchor.constraint(equalTo: primaryRow.bottomAnchor, constant: -16)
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
        // Return should fire Continue the moment the window opens.
        view.window?.makeFirstResponder(primaryButton)
        PermissionCoordinator.shared.refresh(presentTapFailureAlert: false)
        render()
        startLiveRefresh()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        dragCompanion.dismiss()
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

    @discardableResult
    private func handleLiveRefreshTick() -> Bool {
        let snapshot = permissionSnapshotProvider()
        // Only when something actually moved — an unconditional render would erase the
        // transient hints ("Still missing Input Monitoring…") a second after they appear.
        guard currentRenderSignature(snapshot: snapshot) != lastRenderedSignature else {
            return false
        }
        DevTypeLog.permission.debug("[Permission] onboarding live refresh — state changed")
        // The hint described the state we just left; keeping it would contradict the
        // freshly rendered status line.
        transientHint = nil
        let didAutoAdvance = autoAdvanceIfGranted(using: snapshot)
        render()
        return didAutoAdvance
    }

    private func stopLiveRefresh() {
        liveRefreshTimer?.invalidate()
        liveRefreshTimer = nil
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
        transientHint = nil
        if step == .inputMonitoring && next == .accessibilityAndPost {
            skippedInputMonitoringAutomatically = false
        }
        step = next
        return true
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
            String(didAttemptAccessibilityRequest)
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
        dragCompanion.refreshLocalization()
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
        let snapshot = permissionSnapshotProvider()
        lastRenderedSignature = currentRenderSignature(snapshot: snapshot)
        updateStepIndicator()
        updateTroubleshootingDisclosure()

        let identity = ProcessIdentity.shared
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

        guard let primaryButton,
              let secondaryButton,
              let relaunchButton,
              let limitedModeButton
        else { return }

        if step == .done {
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: false)
        }
        let tapRunning = isTapRunningProvider()
        let actionModel = OnboardingStepActionModel.resolve(
            step: step,
            snapshot: snapshot,
            isTapRunning: tapRunning,
            didAttemptInputMonitoringRequest: didAttemptInputMonitoringRequest,
            didAttemptAccessibilityRequest: didAttemptAccessibilityRequest,
            requestInFlight: requestInFlight,
            cdHashLoadFinished: cdHashLoadFinished
        )
        currentActionModel = actionModel

        let isDone = (step == .done)
        sandboxContainer.isHidden = !isDone
        if !isDone {
            hasPreparedDoneSandbox = false
            lastSandboxLiveListeningActive = nil
        }

        // Apply footer state from the single pure action model.
        cancelButton.isHidden = false
        cancelButton.title = loc.s("onboarding.skip")
        cancelButton.keyEquivalent = "\u{1b}"
        backButton?.title = loc.s("onboarding.back")
        backButton?.keyEquivalent = ""
        backButton?.isHidden = !actionModel.showsBack

        primaryButton.title = loc.s(actionModel.primary.titleKey)
        primaryButton.isEnabled = actionModel.primary.isEnabled
        primaryButton.keyEquivalent = "\r"

        if let secondary = actionModel.secondary {
            secondaryButton.title = loc.s(secondary.titleKey)
            secondaryButton.isEnabled = secondary.isEnabled
            secondaryButton.isHidden = false
        } else {
            secondaryButton.isHidden = true
        }
        secondaryButton.keyEquivalent = ""

        if let relaunch = actionModel.relaunch {
            relaunchButton.title = loc.s(relaunch.titleKey)
            relaunchButton.isEnabled = relaunch.isEnabled
            relaunchButton.isHidden = false
        } else {
            relaunchButton.isHidden = true
        }
        relaunchButton.keyEquivalent = ""

        if let trailing = actionModel.trailingRecovery {
            limitedModeButton.title = loc.s(trailing.titleKey)
            limitedModeButton.isEnabled = trailing.isEnabled
            limitedModeButton.isHidden = false
        } else {
            limitedModeButton.isHidden = true
        }
        limitedModeButton.keyEquivalent = ""

        recoveryRowContainer?.isHidden = !actionModel.showsRecoveryRow

        limitedModeBanner.isHidden = !actionModel.showsLimitedModeBanner
        if actionModel.showsLimitedModeBanner {
            limitedModeLabel.stringValue = loc.s("onboarding.ax.limitedModeNote")
        }
        statusLabel.isHidden = false

        switch step {
        case .welcome:
            DevTypeLog.permission.debug("[Permission] onboarding step=welcome")
            titleLabel.stringValue = loc.s("onboarding.welcome.title")
            bodyLabel.stringValue = loc.s("onboarding.welcome.body")
            if identity.isPackaged && siblings.isEmpty {
                statusLabel.stringValue = loc.s("onboarding.welcome.ok")
                statusLabel.textColor = DevTypeTheme.greenStatus
            } else if !identity.isPackaged {
                statusLabel.stringValue = loc.s("onboarding.welcome.unpackaged")
                statusLabel.textColor = DevTypeTheme.redBright
            } else {
                statusLabel.stringValue = loc.s("onboarding.welcome.siblings")
                statusLabel.textColor = DevTypeTheme.statusOrange
            }
            lastStatusSummaryForVoiceOver = statusLabel.stringValue

        case .inputMonitoring:
            DevTypeLog.permission.debug("[Permission] onboarding step=inputMonitoring")
            titleLabel.stringValue = loc.s("onboarding.im.title")
            bodyLabel.stringValue = loc.s("onboarding.im.body")
            if snapshot.canListenTap {
                statusLabel.stringValue = loc.s("onboarding.im.granted")
            } else if didAttemptInputMonitoringRequest {
                // Requested and refused — say that continuing is allowed and what it costs.
                statusLabel.stringValue = loc.s("onboarding.im.missing")
                    + "\n" + loc.s("onboarding.im.blocked")
            } else {
                statusLabel.stringValue = loc.s("onboarding.im.missing")
            }
            statusLabel.textColor = snapshot.canListenTap ? DevTypeTheme.greenStatus : DevTypeTheme.redBright
            lastStatusSummaryForVoiceOver = statusLabel.stringValue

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

        case .done:
            DevTypeLog.permission.debug("[Permission] onboarding step=done")
            titleLabel.stringValue = loc.s("onboarding.done.title")
            let canFinish = actionModel.primary.isEnabled
            let liveListeningActive = snapshot.canListenTap && tapRunning
            let listenTapIncomplete = !liveListeningActive
            if !snapshot.canUseAX {
                bodyLabel.stringValue = loc.s("onboarding.done.body.blocked")
            } else {
                bodyLabel.stringValue = loc.s("onboarding.done.body.ready")
            }
            prepareDoneSandboxIfNeeded(liveListeningActive: liveListeningActive)
            refreshSandboxState(
                liveListeningActive: liveListeningActive,
                canOpenInputMonitoringSettings: !snapshot.canListenTap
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
            statusLabel.stringValue = doneLines.joined(separator: "\n")
            statusLabel.textColor = canFinish
                ? (snapshot.isFullyCapable && !listenTapIncomplete
                    ? DevTypeTheme.greenStatus : DevTypeTheme.statusOrange)
                : DevTypeTheme.redBright
            lastStatusSummaryForVoiceOver = statusLabel.stringValue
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
        pendingRequestSettle?.cancel()
        pendingRequestSettle = nil
        requestInFlight = false
        transientHint = nil
        autoAdvancePausedStep = previous
        lastObservedSnapshot = permissionSnapshotProvider()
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
            if stillMissing() {
                DevTypeLog.permission.notice(
                    "[Permission] onboarding \(logLabel, privacy: .public) still denied \(Self.requestSettleInterval, privacy: .public)s after request"
                )
                self.setTransientHint(stillMissingHint(), color: DevTypeTheme.statusOrange)
            } else {
                self.autoAdvanceIfGranted(using: self.permissionSnapshotProvider())
                self.render()
            }
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
        }
        pendingRequestSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.requestSettleInterval, execute: work)
    }

    /// Post Events is the one optional capability and has no Settings list of its own, so the
    /// only remedy is re-Requesting — which makes it the easiest button to hammer.
    private func requestPostEvents() {
        performRequest(
            logLabel: "Post Events",
            request: { _ = PermissionRequester.shared.requestPostEvent() },
            stillMissing: { [weak self] in !(self?.permissionSnapshotProvider().canPostEvents ?? false) },
            stillMissingHint: { [loc] in loc.s("onboarding.post.stillMissing") }
        )
    }

    @objc private func primaryAction() {
        perform(currentActionModel.primary.action)
    }

    @objc private func secondaryAction() {
        guard let action = currentActionModel.secondary?.action else { return }
        perform(action)
    }

    @objc private func relaunchAction() {
        guard let action = currentActionModel.relaunch?.action else { return }
        perform(action)
    }

    @objc private func limitedModeAction() {
        guard let action = currentActionModel.trailingRecovery?.action else { return }
        perform(action)
    }

    /// Single action dispatcher for all footer buttons so displayed titles and behaviors stay
    /// bound to the same `OnboardingStepActionModel`.
    private func perform(_ action: OnboardingFooterAction) {
        switch action {
        case .advance:
            let snapshot = permissionSnapshotProvider()
            autoAdvancePausedStep = nil
            switch step {
            case .welcome:
                let next = Self.nextActionableStep(after: .welcome, snapshot: snapshot)
                skippedInputMonitoringAutomatically = (next == .accessibilityAndPost && snapshot.canListenTap)
                step = next
                lastObservedSnapshot = snapshot
            case .inputMonitoring:
                if !snapshot.canListenTap {
                    // Requested once and still denied — continue to Accessibility rather than dead-end.
                    // Done surfaces the missing Listen and the menu stays honest about it.
                    DevTypeLog.permission.notice(
                        "[Permission] onboarding advancing past Input Monitoring without a grant (request already attempted)"
                    )
                }
                skippedInputMonitoringAutomatically = false
                step = Self.nextActionableStep(after: .inputMonitoring, snapshot: snapshot)
                lastObservedSnapshot = snapshot
            case .accessibilityAndPost:
                // AX granted — advance even without Post (degraded AX-only).
                step = Self.nextActionableStep(after: .accessibilityAndPost, snapshot: snapshot)
                lastObservedSnapshot = snapshot
            case .done:
                return
            }
            // Only reached on a successful step transition — the previous step's advice no longer
            // describes what is on screen.
            transientHint = nil
            render()
            PermissionCoordinator.shared.refresh()

        case .requestInputMonitoring:
            autoAdvancePausedStep = nil
            didAttemptInputMonitoringRequest = true
            performRequest(
                logLabel: "Input Monitoring",
                request: {
                    let result = PermissionRequester.shared.requestInputMonitoring()
                    PermissionCoordinator.shared.noteListenRequestResult(
                        preflightGranted: result.preflightGranted
                    )
                },
                // Offer Open after settle if still denied — do not auto-open.
                stillMissing: { [weak self] in !(self?.permissionSnapshotProvider().canListenTap ?? false) },
                stillMissingHint: { [loc] in loc.s("onboarding.im.stillMissing") }
            )

        case .requestAccessibility:
            autoAdvancePausedStep = nil
            didAttemptAccessibilityRequest = true
            performRequest(
                logLabel: "Accessibility",
                request: {
                    let result = PermissionRequester.shared.requestAccessibility()
                    PermissionCoordinator.shared.noteAccessibilityRequestResult(
                        preflightGranted: result.preflightGranted
                    )
                },
                stillMissing: { [weak self] in !(self?.permissionSnapshotProvider().canUseAX ?? false) },
                stillMissingHint: { [loc] in loc.s("onboarding.ax.stillMissing") }
            )

        case .requestPostEvents:
            requestPostEvents()

        case .openSettings(let kind):
            if let openSettingsHandler {
                openSettingsHandler(kind)
            } else {
                presentOpenSettings(for: kind)
            }

        case .relaunchApp:
            relaunchApp()

        case .openHomeLimitedMode:
            deferOnboardingToHome(source: "limitedModeButton")

        case .testExpansion:
            runTestExpansion()

        case .finish:
            autoAdvancePausedStep = nil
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
                path: ProcessIdentity.shared.bundlePath
            )
            onFinished(true)
            view.window?.close()
        }
    }

    /// In-app Test Expansion: real inject into a controlled NSTextView lab.
    private func runTestExpansion() {
        if let runTestExpansionHandler {
            runTestExpansionHandler(view.window)
        } else {
            TestExpansionLab.run(from: view.window)
        }
    }

    @objc private func sandboxTestExpansionTapped() {
        runTestExpansion()
    }

    @objc private func sandboxOpenSettingsTapped() {
        if let openSettingsHandler {
            openSettingsHandler(.inputMonitoring)
        } else {
            presentOpenSettings(for: .inputMonitoring)
        }
    }

    @objc private func dismissOnboarding() {
        deferOnboardingToHome(source: "skip")
    }

    private func deferOnboardingToHome(source: String) {
        DevTypeLog.permission.info(
            "[Permission] onboarding deferred to Home (source=\(source, privacy: .public))"
        )
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        onDeferred?()
        // Explicit deferral never reports formal wizard completion (`canFinishOnboarding`).
        onFinished(false)
        view.window?.close()
    }

    // MARK: - Inline Live Expansion Sandbox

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
        sandboxHintLabel.preferredMaxLayoutWidth = 476
        sandboxHintLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        sandboxHintLabel.translatesAutoresizingMaskIntoConstraints = false

        sandboxChipsStack.orientation = .horizontal
        sandboxChipsStack.alignment = .centerY
        sandboxChipsStack.spacing = 6
        sandboxChipsStack.translatesAutoresizingMaskIntoConstraints = false

        sandboxField.dtBindFont(style: .callout, family: .monospaced)
        sandboxField.focusRingType = .exterior
        sandboxField.translatesAutoresizingMaskIntoConstraints = false

        sandboxTestExpansionButton.title = loc.s("onboarding.testExpansion")
        sandboxTestExpansionButton.target = self
        sandboxTestExpansionButton.action = #selector(sandboxTestExpansionTapped)
        sandboxTestExpansionButton.controlSize = .small
        sandboxTestExpansionButton.keyEquivalent = ""

        sandboxOpenSettingsButton.title = loc.s("onboarding.openSettings")
        sandboxOpenSettingsButton.target = self
        sandboxOpenSettingsButton.action = #selector(sandboxOpenSettingsTapped)
        sandboxOpenSettingsButton.controlSize = .small
        sandboxOpenSettingsButton.keyEquivalent = ""

        sandboxActionsStack.orientation = .horizontal
        sandboxActionsStack.alignment = .centerY
        sandboxActionsStack.spacing = 8
        sandboxActionsStack.detachesHiddenViews = true
        sandboxActionsStack.translatesAutoresizingMaskIntoConstraints = false
        sandboxActionsStack.addArrangedSubview(sandboxTestExpansionButton)
        sandboxActionsStack.addArrangedSubview(sandboxOpenSettingsButton)
        sandboxActionsStack.isHidden = true

        let sandboxContentStack = NSStackView(views: [
            headerRow,
            sandboxHintLabel,
            sandboxChipsStack,
            sandboxField,
            sandboxActionsStack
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
            sandboxChipsStack.trailingAnchor.constraint(lessThanOrEqualTo: sandboxContentStack.trailingAnchor),
            sandboxActionsStack.trailingAnchor.constraint(lessThanOrEqualTo: sandboxContentStack.trailingAnchor)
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
            chip.isEnabled = isSandboxLiveListeningActive
            chip.isChipSelected = isSandboxLiveListeningActive && (snippet.triggerKeyword == selectedSandboxTrigger)
            sandboxChipsStack.addArrangedSubview(chip)
        }
        sandboxChipsStack.isHidden = sandboxStarterSnippets.isEmpty
        updateSandboxPlaceholder()
    }

    private func refreshSandboxState(
        liveListeningActive: Bool,
        canOpenInputMonitoringSettings: Bool
    ) {
        let becameActive = (lastSandboxLiveListeningActive == false) && liveListeningActive
        isSandboxLiveListeningActive = liveListeningActive
        lastSandboxLiveListeningActive = liveListeningActive

        sandboxTitleLabel.stringValue = loc.s("onboarding.sandbox.title")
        sandboxVerifiedLabel.stringValue = loc.s("onboarding.sandbox.verified")
        sandboxInactiveBadge.update(
            text: loc.s("onboarding.verify.state.notEnabled"),
            tint: DevTypeTheme.statusOrange
        )
        sandboxTestExpansionButton.title = loc.s("onboarding.testExpansion")
        sandboxOpenSettingsButton.title = loc.s("onboarding.openSettings")

        sandboxField.isEnabled = liveListeningActive
        for case let chip as StarterTriggerChipButton in sandboxChipsStack.arrangedSubviews {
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
        sandboxActionsStack.isHidden = liveListeningActive
        sandboxOpenSettingsButton.isHidden = liveListeningActive || !canOpenInputMonitoringSettings

        if liveListeningActive {
            sandboxHintLabel.stringValue = sandboxStarterSnippets.isEmpty
                ? loc.s("onboarding.sandbox.empty")
                : loc.s("onboarding.sandbox.hint")
            sandboxHintLabel.textColor = DevTypeTheme.textSecondary
            updateSandboxPlaceholder()
            if becameActive {
                focusSandboxFieldIfActive()
            }
        } else {
            sandboxHintLabel.stringValue = loc.s("onboarding.sandbox.inactiveHint")
            sandboxHintLabel.textColor = DevTypeTheme.statusOrange
            sandboxField.placeholderString = loc.s("onboarding.sandbox.inactivePlaceholder")
            if let editor = sandboxField.currentEditor(), view.window?.firstResponder === editor {
                view.window?.makeFirstResponder(primaryButton)
            }
        }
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
        guard isSandboxLiveListeningActive else { return }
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
        sandboxInactiveBadge.isHidden = true
        sandboxVerifiedBadge.isHidden = false
        sandboxContainer.borderColorProvider = { DevTypeTheme.statusGreen.withAlphaComponent(0.55) }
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
                let snapshot = self.permissionSnapshotProvider()
                if kind == .inputMonitoring, !snapshot.canUseAX {
                    text += "\n" + self.loc.s("onboarding.hint.imThenAX")
                } else if kind == .accessibility || kind == .postEvent {
                    text += "\n" + self.loc.s("onboarding.hint.postNoList")
                }
                hint = text
                self.dragCompanion.show(for: kind)
            }
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
            // Via `setTransientHint`, not `statusLabel` directly: the `render()` that follows
            // reassigns that label from the step branch and would erase this guidance outright.
            self.setTransientHint(hint, color: DevTypeTheme.statusOrange)
        }
    }

    private func relaunchApp() {
        DevTypeLog.app.info("[App] relaunch from onboarding")
        let relaunched: Bool
        if let relaunchHandler {
            relaunched = relaunchHandler()
        } else {
            relaunched = AppRelauncher.relaunch()
        }
        // A failed spawn must not become an unrequested quit — say so and stay in the wizard.
        guard relaunched else {
            setTransientHint(loc.s("onboarding.relaunchFailed"), color: DevTypeTheme.redBright)
            return
        }
    }

    // MARK: - Testing hooks

    var currentStepForTesting: Step { step }
    var isAutoAdvancePausedForTesting: Bool { autoAdvancePausedStep == step }
    var cancelButtonForTesting: NSButton { cancelButton }
    var relaunchButtonForTesting: NSButton? { relaunchButton }
    var limitedModeButtonForTesting: NSButton? { limitedModeButton }
    var recoveryRowForTesting: NSView? { recoveryRowContainer }
    var currentActionModelForTesting: OnboardingStepActionModel { currentActionModel }
    var secondaryButtonForTesting: NSButton? { secondaryButton }
    var primaryButtonForTesting: NSButton? { primaryButton }
    var backButtonForTesting: NSButton? { backButton }
    var troubleshootingToggleButtonForTesting: NSButton { troubleshootingDisclosureButton }
    var troubleshootingBlockForTesting: NSView { identityBlock }
    var troubleshootingTextForTesting: String { identityLabel.stringValue }
    var isTroubleshootingExpandedForTesting: Bool { isTroubleshootingExpanded }
    var sandboxFieldForTesting: NSTextField { sandboxField }
    var sandboxHintLabelForTesting: NSTextField { sandboxHintLabel }
    var sandboxChipsForTesting: [StarterTriggerChipButton] {
        sandboxChipsStack.arrangedSubviews.compactMap { $0 as? StarterTriggerChipButton }
    }

    var sandboxTestExpansionButtonForTesting: NSButton { sandboxTestExpansionButton }
    var sandboxOpenSettingsButtonForTesting: NSButton { sandboxOpenSettingsButton }
    var sandboxActionsStackForTesting: NSStackView { sandboxActionsStack }
    var limitedModeBannerForTesting: NSView { limitedModeBanner }
    var limitedModeTextForTesting: String { limitedModeLabel.stringValue }
    var didAttemptAccessibilityRequestForTesting: Bool { didAttemptAccessibilityRequest }

    func setStepForTesting(_ newStep: Step) {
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
        handleLiveRefreshTick()
    }

    func setDidAttemptAccessibilityRequestForTesting(_ attempted: Bool) {
        didAttemptAccessibilityRequest = attempted
        render()
    }
}
