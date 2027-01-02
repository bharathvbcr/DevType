import AppKit
import ExpanderEngine

/// §1: First-class Home / Getting Started surface.
///
/// Gives users an immediate landing dashboard after onboarding:
/// engine status & quick controls, new snippet / template affordances,
/// active hotkeys summary, recent & top-used snippets, live test field,
/// and health warnings.
final class HomeViewController: NSViewController {
    typealias StarterChipExpansionHandler = (
        _ snippet: SnippetModel,
        _ resolved: MacroExpansionResult,
        _ plan: InjectionPlan,
        _ targetField: NSTextField,
        _ completion: @escaping (PermissionCoordinator.InjectOutcome) -> Void
    ) -> Void

    private let loc = LocalizationManager.shared
    private let store: SnippetStore
    private let checklistStore: OnboardingChecklistStore
    private let defaults: UserDefaults
    private let engine: EventTapEngine
    private let resumeTap: () -> Void
    private let openSnippetManager: () -> Void
    private let openSnippetFilter: (SnippetFilterChip) -> Void
    private let openSnippet: (UUID) -> Void
    private let openSecretManager: () -> Void
    private let openSecretManagerForSetup: () -> Void
    private let readinessCoordinator: OnboardingReadinessCoordinator
    private let launchAISandbox: AISandboxSheet.SandboxTransformRunner?
    private let starterChipExpansionHandler: StarterChipExpansionHandler?
    private let permissionSnapshotProvider: () -> PermissionSnapshot
    private let isTapRunningProvider: (() -> Bool)?
    private let openOnboarding: () -> Void
    private let openPermissionRecovery: () -> Void
    private let openSearchPalette: () -> Void
    private let openAIPreferences: () -> Void
    private let openVoicePreferences: () -> Void
    private let voicePermissionStatusProvider: () -> VoicePermissionStatus
    private let voiceEngineProvider: () -> TranscriptionEngine
    private let notificationCenter: NotificationCenter
    private weak var hotkeyManager: HotkeyManager?

    // UI Elements
    private var setupIncompleteBanner: NSView?
    private var resumeSetupBtn: CapsuleButton?
    private var setupBannerRecoveryBtn: CapsuleButton?
    private var accessibilityOnlyBanner: NSView?
    private var accessibilityOnlyFixPermissionsBtn: CapsuleButton?
    private var insertionLimitedBanner: NSView?
    private var insertionLimitedFixPermissionsBtn: CapsuleButton?
    private var gettingStartedCard: NSView?
    private let checklistProgressPill = PillBadgeView(text: "", tint: DevTypeTheme.accent)
    private let checklistCompletionLabel = DevTypeTheme.makeLabel("", style: .caption, color: DevTypeTheme.textSecondary, wrapping: true)
    private var checklistCompletionRow: NSStackView?
    private var toggleChecklistStepsBtn: CapsuleButton?
    private let checklistRowsStack = NSStackView()
    private var voiceSetupRow: NSView?
    private var voiceSetupButton: CapsuleButton?
    private let voiceSetupDetailLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private var isChecklistExpandedAfterCompletion = false
    private let statusPill = PillBadgeView(text: "", tint: DevTypeTheme.statusGreen, showsDot: true)
    private let statusActionBtn = CapsuleButton(title: "", style: .secondary)
    private var scratchTitleLabel: NSTextField?
    private let scratchHintLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textSecondary, wrapping: true)
    private let starterChipsStack = NSStackView()
    private let scratchField = NSTextField()
    private let scratchRecoveryBtn = CapsuleButton(title: "", style: .secondary)
    /// Expansion is off because the user paused it, with nothing missing.
    private var isExpansionPaused = false
    private struct StarterChipFeedback {
        let message: String
        let showsRecovery: Bool
    }

    private var selectedStarterTrigger: String?
    private var isLiveExpansionReady = false
    private var starterChipFeedback: StarterChipFeedback?
    private var lastScratchPermissionSnapshot: PermissionSnapshot?
    private var lastScratchLiveListeningActive: Bool?
    private var currentTapRunning: Bool {
        isTapRunningProvider?() ?? engine.isTapRunning
    }

    private let topStack = NSStackView()
    private let recentStack = NSStackView()
    private lazy var warningBanner = HomeConflictBannerView(
        tooltip: loc.s("home.conflicts.tooltip"),
        resolveTitle: loc.s("stats.insight.conflicts.action"),
        target: self,
        primaryAction: #selector(warningBannerTapped),
        resolveAction: #selector(resolveConflictsTapped)
    )
    private let searchShortcutPill = PillBadgeView(
        text: HomeViewController.shortcutBadgeText(HotkeyPreferences.inlineSearchShortcut),
        tint: DevTypeTheme.accent
    )
    private let aiShortcutPill = PillBadgeView(
        text: HomeViewController.shortcutBadgeText(HotkeyPreferences.aiPaletteShortcut),
        tint: DevTypeTheme.accent
    )
    private var aiShortcutButton: HomeShortcutPillButton?
    private let voiceShortcutPill = PillBadgeView(
        text: HomeViewController.shortcutBadgeText(HotkeyPreferences.voiceShortcut),
        tint: DevTypeTheme.accent
    )

    private var statusObserver: NSObjectProtocol?
    private var liveStatusObserver: NSObjectProtocol?
    private var scratchTextObserver: NSObjectProtocol?
    private var readinessObserver: UUID?
    private var isRefreshingChecklist = false
    /// What the dynamic stacks show now. Refreshes run on every activation, and rebuilding an
    /// unchanged stack would take the keyboard focus off its rows.
    private var renderedChecklist: RenderedList<ChecklistRowModel>?
    private var renderedStarterChips: RenderedList<SnippetModel>?
    private var renderedSnippetLists: [ObjectIdentifier: RenderedList<SnippetRowModel>] = [:]
    /// The row to focus once a sheet on this window has closed.
    private var refocusAfterSheet: (row: NSUserInterfaceItemIdentifier, stack: NSStackView)?
    private var sheetEndObserver: NSObjectProtocol?
    private var liveStatusRefreshScheduled = false
    /// Counting seam for tests verifying live-status coalescing and hidden-view skipping.
    private(set) var refreshCount = 0
    /// Invoked after dynamic stacks (checklist rows, starter trigger chips, top/recent snippet
    /// rows) are rebuilt so a hosting `WindowFocusManager` can coalesce a key-view loop rebuild.
    var onViewHierarchyDidChange: (() -> Void)?

    init(
        store: SnippetStore = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        defaults: UserDefaults = .standard,
        hotkeyManager: HotkeyManager? = nil,
        engine: EventTapEngine = .shared,
        resumeTap: @escaping () -> Void = {
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
        },
        openSnippetManager: @escaping () -> Void = {
            (NSApp.delegate as? AppDelegate)?.openSnippetManager(nil)
        },
        openSnippetFilter: @escaping (SnippetFilterChip) -> Void = { filter in
            (NSApp.delegate as? AppDelegate)?.openSnippetManager(filteringBy: filter)
        },
        openSnippet: @escaping (UUID) -> Void = { snippetID in
            (NSApp.delegate as? AppDelegate)?.openSnippetManager(selecting: snippetID)
        },
        openSecretManager: (() -> Void)? = nil,
        openSecretManagerForSetup: (() -> Void)? = nil,
        readinessCoordinator: OnboardingReadinessCoordinator? = nil,
        aiAvailabilityProvider: @escaping () -> AIModelAvailability = {
            AITextTransformSupport.availability
        },
        aiEnabledProvider: @escaping () -> Bool = {
            AIPreferences.isEnabled
        },
        biometricAvailabilityProvider: @escaping () -> BiometricGate.Availability = {
            BiometricGate.shared.availability()
        },
        requireBiometryProvider: @escaping (BiometricGate.Availability) -> Bool = { availability in
            SecretPreferences.requireBiometry(availability: availability)
        },
        launchAISandbox: AISandboxSheet.SandboxTransformRunner? = nil,
        starterChipExpansionHandler: StarterChipExpansionHandler? = nil,
        permissionSnapshotProvider: @escaping () -> PermissionSnapshot = {
            PermissionProbe().snapshot()
        },
        isTapRunningProvider: (() -> Bool)? = nil,
        openOnboarding: @escaping () -> Void = {
            (NSApp.delegate as? AppDelegate)?.openOnboarding(nil)
        },
        openPermissionRecovery: @escaping () -> Void = {
            (NSApp.delegate as? AppDelegate)?.openPermissionRecovery(nil)
        },
        openSearchPalette: @escaping () -> Void = {
            (NSApp.delegate as? AppDelegate)?.openCopyPalette(nil)
        },
        openAIPreferences: @escaping () -> Void = {
            (NSApp.delegate as? AppDelegate)?.openPreferences(nil, tab: .ai)
        },
        notificationCenter: NotificationCenter = .default,
        openVoicePreferences: @escaping () -> Void = {
            (NSApp.delegate as? AppDelegate)?.openPreferences(nil, tab: .voice)
        },
        voicePermissionStatusProvider: @escaping () -> VoicePermissionStatus = {
            VoicePermissionStatus.live()
        },
        voiceEngineProvider: @escaping () -> TranscriptionEngine = {
            VoicePreferences.transcriptionEngine
        }
    ) {
        self.store = store
        self.checklistStore = checklistStore
        self.defaults = defaults
        self.hotkeyManager = hotkeyManager
        self.engine = engine
        self.resumeTap = resumeTap
        self.openSnippetManager = openSnippetManager
        self.openSnippetFilter = openSnippetFilter
        self.openSnippet = openSnippet
        self.openSecretManager = openSecretManager ?? {
            (NSApp.delegate as? AppDelegate)?.openSecretManager(highlightSetup: false)
        }
        self.openSecretManagerForSetup = openSecretManagerForSetup ?? openSecretManager ?? {
            (NSApp.delegate as? AppDelegate)?.openSecretManager(highlightSetup: true)
        }
        self.readinessCoordinator = readinessCoordinator ?? OnboardingReadinessCoordinator(
            checklistStore: checklistStore,
            store: store,
            biometricGate: nil,
            notificationCenter: notificationCenter,
            aiEnabledProvider: aiEnabledProvider,
            aiAvailabilityProvider: aiAvailabilityProvider,
            biometricAvailabilityProvider: biometricAvailabilityProvider,
            requireBiometryProvider: requireBiometryProvider,
            secretCountProvider: { store.loadSecrets().count }
        )
        self.launchAISandbox = launchAISandbox
        self.starterChipExpansionHandler = starterChipExpansionHandler
        self.permissionSnapshotProvider = permissionSnapshotProvider
        self.isTapRunningProvider = isTapRunningProvider
        self.openOnboarding = openOnboarding
        self.openPermissionRecovery = openPermissionRecovery
        self.openSearchPalette = openSearchPalette
        self.openAIPreferences = openAIPreferences
        self.openVoicePreferences = openVoicePreferences
        self.voicePermissionStatusProvider = voicePermissionStatusProvider
        self.voiceEngineProvider = voiceEngineProvider
        self.notificationCenter = notificationCenter
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let statusObserver { notificationCenter.removeObserver(statusObserver) }
        if let liveStatusObserver { notificationCenter.removeObserver(liveStatusObserver) }
        if let readinessObserver { readinessCoordinator.removeObserver(readinessObserver) }
        if let scratchTextObserver { NotificationCenter.default.removeObserver(scratchTextObserver) }
        if let sheetEndObserver { NotificationCenter.default.removeObserver(sheetEndObserver) }
    }

    func refreshHotkeyManager(_ manager: HotkeyManager?) {
        self.hotkeyManager = manager
        refresh()
    }

    override func loadView() {
        let scroll = NSScrollView()
        // Preferences embeds this scroll view in a constraint-managed pane host. Keep the
        // outer view in that same layout system instead of generating autoresizing-mask
        // constraints that compete with the host's edge constraints.
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let mainStack = NSStackView()
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 16
        mainStack.detachesHiddenViews = true
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(mainStack)

        // Setup Incomplete Banner Card (shown while onboarding is deferred and incomplete)
        let setupBanner = makeSetupIncompleteBanner()
        setupIncompleteBanner = setupBanner
        mainStack.addArrangedSubview(setupBanner)

        // Accessibility-Only Banner Card (shown when onboarding completed without Input Monitoring)
        let axOnlyBanner = makeAccessibilityOnlyBanner()
        accessibilityOnlyBanner = axOnlyBanner
        mainStack.addArrangedSubview(axOnlyBanner)

        // Insertion-Limited Banner Card (expansion works, but Post Events is missing)
        let limitedBanner = makeInsertionLimitedBanner()
        insertionLimitedBanner = limitedBanner
        mainStack.addArrangedSubview(limitedBanner)

        // 0. Getting Started Checklist Card (dismissible)
        let checklistCard = makeGettingStartedCard()
        gettingStartedCard = checklistCard
        mainStack.addArrangedSubview(checklistCard)

        // 1. Engine Status Card
        let statusCard = makeStatusCard()
        mainStack.addArrangedSubview(statusCard)

        // Warning banner (hidden by default)
        setupWarningBanner()
        mainStack.addArrangedSubview(warningBanner)

        // 2. Quick Actions Card
        let quickActionsCard = makeQuickActionsCard()
        mainStack.addArrangedSubview(quickActionsCard)

        // 3. Try Typing Scratchpad Card
        let scratchCard = makeScratchpadCard()
        mainStack.addArrangedSubview(scratchCard)

        // 4. Active Shortcuts Card
        let shortcutsCard = makeShortcutsCard()
        mainStack.addArrangedSubview(shortcutsCard)

        // 5. Recent & Top Snippets Dual Columns
        let snippetsDualCard = makeSnippetsDualCard()
        mainStack.addArrangedSubview(snippetsDualCard)

        scroll.documentView = root

        // Constraints
        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            mainStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            mainStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            mainStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            root.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),

            setupBanner.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            axOnlyBanner.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            limitedBanner.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            checklistCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            statusCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            warningBanner.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            quickActionsCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            scratchCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            shortcutsCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            snippetsDualCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor)
        ])

        view = scroll

        installObservers()
        refresh()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refresh()
    }

    private func installObservers() {
        statusObserver = notificationCenter.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
        liveStatusObserver = notificationCenter.addObserver(
            forName: .devTypeLiveStatusChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleLiveStatusRefresh()
        }
        readinessObserver = readinessCoordinator.addObserver { [weak self] snapshot in
            guard let self else { return }
            self.refreshChecklist(snapshot: snapshot)
            self.refreshShortcutPresentation(snapshot: snapshot)
        }
        scratchTextObserver = NotificationCenter.default.addObserver(
            forName: NSControl.textDidChangeNotification,
            object: scratchField,
            queue: .main
        ) { [weak self] _ in
            self?.clearStarterChipFeedbackIfNeeded()
        }
    }

    private func scheduleLiveStatusRefresh() {
        guard isViewLoaded,
              !view.isHiddenOrHasHiddenAncestor,
              view.window?.isVisible == true else {
            return
        }
        guard !liveStatusRefreshScheduled else { return }
        liveStatusRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.liveStatusRefreshScheduled = false
            guard self.isViewLoaded,
                  !self.view.isHiddenOrHasHiddenAncestor,
                  self.view.window?.isVisible == true else {
                return
            }
            self.refresh()
        }
    }

    // MARK: - Cards Construction

    private func makeSetupIncompleteBanner() -> NSView {
        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.14))
        card.identifier = NSUserInterfaceItemIdentifier("home.setupIncompleteBanner")
        card.translatesAutoresizingMaskIntoConstraints = false
        card.isHidden = true
        let content = card.contentView

        let iconBadge = ThemedSurfaceView(
            background: { DevTypeTheme.accent.withAlphaComponent(0.20) },
            border: { DevTypeTheme.accent.withAlphaComponent(0.38) },
            borderWidth: 1,
            cornerRadius: 10,
            observesDisplayOptions: true
        )
        iconBadge.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.dtSetAccessibilityElement(false)

        let icon = NSImageView(
            image: DevTypeTheme.tintedSymbol(
                "checkmark.shield.fill",
                size: 18,
                weight: .semibold,
                color: DevTypeTheme.accent
            ) ?? NSImage()
        )
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.dtSetAccessibilityElement(false)
        iconBadge.addSubview(icon)

        let title = DevTypeTheme.makeLabel(
            loc.s("home.setupIncomplete.title"),
            style: .body, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false

        let message = DevTypeTheme.makeLabel(
            loc.s("home.setupIncomplete.message"),
            style: .footnote,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        message.translatesAutoresizingMaskIntoConstraints = false

        let resumeBtn = CapsuleButton(
            title: loc.s("home.setupIncomplete.resume"),
            style: .primary,
            target: self,
            action: #selector(resumeSetupTapped)
        )
        resumeBtn.identifier = NSUserInterfaceItemIdentifier("home.setupIncomplete.resume")
        resumeSetupBtn = resumeBtn

        let recoveryBtn = CapsuleButton(
            title: loc.s("home.setupIncomplete.recovery"),
            style: .secondary,
            target: self,
            action: #selector(setupBannerRecoveryTapped)
        )
        recoveryBtn.identifier = NSUserInterfaceItemIdentifier("home.setupIncomplete.recovery")
        setupBannerRecoveryBtn = recoveryBtn

        let actionsRow = NSStackView(views: [resumeBtn, recoveryBtn])
        actionsRow.orientation = .horizontal
        actionsRow.alignment = .centerY
        actionsRow.spacing = 8
        actionsRow.translatesAutoresizingMaskIntoConstraints = false

        let textColumn = NSStackView(views: [title, message, actionsRow])
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 4
        textColumn.setCustomSpacing(10, after: message)
        textColumn.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(iconBadge)
        content.addSubview(textColumn)

        NSLayoutConstraint.activate([
            iconBadge.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            iconBadge.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            iconBadge.widthAnchor.constraint(equalToConstant: 36),
            iconBadge.heightAnchor.constraint(equalToConstant: 36),

            icon.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),

            textColumn.leadingAnchor.constraint(equalTo: iconBadge.trailingAnchor, constant: 12),
            textColumn.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            textColumn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            textColumn.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),

            message.widthAnchor.constraint(equalTo: textColumn.widthAnchor)
        ])

        card.setAccessibilityRole(.group)
        card.setAccessibilityLabel(loc.s("home.setupIncomplete.title"))
        return card
    }

    private func makeAccessibilityOnlyBanner() -> NSView {
        let (banner, button) = makePermissionNoticeBanner(
            identifier: "home.accessibilityOnlyBanner",
            symbol: "keyboard.badge.ellipsis",
            title: loc.s("home.axOnlyBanner.title"),
            message: loc.s("home.axOnlyBanner.message")
        )
        accessibilityOnlyFixPermissionsBtn = button
        return banner
    }

    private func makeInsertionLimitedBanner() -> NSView {
        let (banner, button) = makePermissionNoticeBanner(
            identifier: "home.insertionLimitedBanner",
            symbol: "cursorarrow.rays",
            title: loc.s("home.insertionLimited.title"),
            message: loc.s("home.insertionLimited.message")
        )
        insertionLimitedFixPermissionsBtn = button
        return banner
    }

    /// An orange card naming what a missing permission turns off, with one way to fix it.
    private func makePermissionNoticeBanner(
        identifier: String,
        symbol: String,
        title titleText: String,
        message messageText: String
    ) -> (banner: NSView, button: CapsuleButton) {
        let card = GlassCardView(tint: DevTypeTheme.statusOrange.withAlphaComponent(0.12))
        card.identifier = NSUserInterfaceItemIdentifier(identifier)
        card.translatesAutoresizingMaskIntoConstraints = false
        card.isHidden = true
        let content = card.contentView

        let iconBadge = ThemedSurfaceView(
            background: { DevTypeTheme.statusOrange.withAlphaComponent(0.18) },
            border: { DevTypeTheme.statusOrange.withAlphaComponent(0.36) },
            borderWidth: 1,
            cornerRadius: 10,
            observesDisplayOptions: true
        )
        iconBadge.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.dtSetAccessibilityElement(false)

        let icon = NSImageView(
            image: DevTypeTheme.tintedSymbol(
                symbol,
                size: 18,
                weight: .semibold,
                color: DevTypeTheme.statusOrange
            ) ?? NSImage()
        )
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.dtSetAccessibilityElement(false)
        iconBadge.addSubview(icon)

        let title = DevTypeTheme.makeLabel(
            titleText,
            style: .body, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false

        let message = DevTypeTheme.makeLabel(
            messageText,
            style: .footnote,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        message.translatesAutoresizingMaskIntoConstraints = false

        let fixBtn = CapsuleButton(
            title: loc.s("home.axOnlyBanner.action"),
            style: .primary,
            target: self,
            action: #selector(setupBannerRecoveryTapped)
        )
        fixBtn.identifier = NSUserInterfaceItemIdentifier("\(identifier).fixPermissions")

        let textColumn = NSStackView(views: [title, message, fixBtn])
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 4
        textColumn.setCustomSpacing(10, after: message)
        textColumn.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(iconBadge)
        content.addSubview(textColumn)

        NSLayoutConstraint.activate([
            iconBadge.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            iconBadge.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            iconBadge.widthAnchor.constraint(equalToConstant: 36),
            iconBadge.heightAnchor.constraint(equalToConstant: 36),

            icon.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),

            textColumn.leadingAnchor.constraint(equalTo: iconBadge.trailingAnchor, constant: 12),
            textColumn.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            textColumn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            textColumn.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),

            message.widthAnchor.constraint(equalTo: textColumn.widthAnchor)
        ])

        card.setAccessibilityRole(.group)
        card.setAccessibilityLabel(titleText)
        return (card, fixBtn)
    }

    private func makeGettingStartedCard() -> NSView {
        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.08))
        card.translatesAutoresizingMaskIntoConstraints = false
        let content = card.contentView

        let title = DevTypeTheme.makeLabel(
            loc.s("home.checklist.title"),
            style: .body, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )

        let dismissBtn = DevTypeTheme.makeButton(
            title: loc.s("home.checklist.dismiss"),
            target: self,
            action: #selector(dismissChecklistTapped),
            style: .caption,
            weight: .medium
        )
        dismissBtn.isBordered = false
        dismissBtn.contentTintColor = DevTypeTheme.textSecondary
        dismissBtn.translatesAutoresizingMaskIntoConstraints = false
        dismissBtn.setAccessibilityRole(.button)
        dismissBtn.setAccessibilityLabel(loc.s("home.checklist.dismiss"))

        let leftHeader = NSStackView(views: [title, checklistProgressPill])
        leftHeader.orientation = .horizontal
        leftHeader.alignment = .centerY
        leftHeader.spacing = 8

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [leftHeader, spacer, dismissBtn])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        checklistCompletionLabel.stringValue = loc.s("home.checklist.completed.summary")
        checklistCompletionLabel.translatesAutoresizingMaskIntoConstraints = false
        checklistCompletionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let toggleStepsBtn = CapsuleButton(
            title: loc.s("home.checklist.action.showSteps"),
            style: .secondary,
            target: self,
            action: #selector(toggleChecklistStepsTapped)
        )
        toggleStepsBtn.identifier = NSUserInterfaceItemIdentifier("home.checklist.toggleSteps")
        toggleStepsBtn.controlSize = .small
        toggleStepsBtn.setContentHuggingPriority(.required, for: .horizontal)
        toggleStepsBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
        toggleChecklistStepsBtn = toggleStepsBtn

        let completionSpacer = NSView()
        completionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let completionRow = NSStackView(views: [checklistCompletionLabel, completionSpacer, toggleStepsBtn])
        completionRow.orientation = .horizontal
        completionRow.alignment = .centerY
        completionRow.spacing = 8
        completionRow.translatesAutoresizingMaskIntoConstraints = false
        completionRow.isHidden = true
        checklistCompletionRow = completionRow

        checklistRowsStack.orientation = .vertical
        checklistRowsStack.alignment = .leading
        checklistRowsStack.spacing = 0
        checklistRowsStack.translatesAutoresizingMaskIntoConstraints = false

        let voiceRow = makeVoiceSetupRow()
        voiceSetupRow = voiceRow

        let checklistBodyStack = NSStackView(views: [completionRow, checklistRowsStack, voiceRow])
        checklistBodyStack.orientation = .vertical
        checklistBodyStack.alignment = .leading
        checklistBodyStack.spacing = 8
        checklistBodyStack.detachesHiddenViews = true
        checklistBodyStack.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(headerRow)
        content.addSubview(checklistBodyStack)

        NSLayoutConstraint.activate([
            headerRow.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            headerRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            headerRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),

            checklistBodyStack.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 8),
            checklistBodyStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            checklistBodyStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            checklistBodyStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),

            completionRow.widthAnchor.constraint(equalTo: checklistBodyStack.widthAnchor),
            checklistRowsStack.widthAnchor.constraint(equalTo: checklistBodyStack.widthAnchor),
            voiceRow.widthAnchor.constraint(equalTo: checklistBodyStack.widthAnchor)
        ])

        return card
    }

    /// Optional, so it sits under the steps instead of among them and never counts as progress.
    private func makeVoiceSetupRow() -> NSView {
        let title = DevTypeTheme.makeLabel(
            loc.s("home.voiceSetup.title"),
            style: .footnote,
            weight: .medium,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        title.translatesAutoresizingMaskIntoConstraints = false
        voiceSetupDetailLabel.translatesAutoresizingMaskIntoConstraints = false

        let button = CapsuleButton(
            title: loc.s("home.checklist.action.setUp"),
            style: .secondary,
            target: self,
            action: #selector(openVoicePreferencesTapped)
        )
        button.identifier = NSUserInterfaceItemIdentifier("home.voiceSetup.open")
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        voiceSetupButton = button

        let row = NSView()
        row.identifier = NSUserInterfaceItemIdentifier("home.voiceSetup")
        row.translatesAutoresizingMaskIntoConstraints = false
        row.isHidden = true
        row.addSubview(title)
        row.addSubview(voiceSetupDetailLabel)
        row.addSubview(button)
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: row.topAnchor, constant: 4),
            title.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            title.trailingAnchor.constraint(equalTo: button.leadingAnchor, constant: -12),
            voiceSetupDetailLabel.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            voiceSetupDetailLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            voiceSetupDetailLabel.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            voiceSetupDetailLabel.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -4),
            button.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            button.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            row.heightAnchor.constraint(greaterThanOrEqualTo: button.heightAnchor)
        ])
        return row
    }

    /// What voice dictation still needs, as a string key, or `nil` when nothing is missing.
    /// Speech Recognition counts only for an engine that cannot transcribe without it.
    static func voiceSetupNeedKey(status: VoicePermissionStatus, engine: TranscriptionEngine) -> String? {
        switch status.microphone {
        case .notDetermined: return "home.voiceSetup.needsMicrophone"
        case .denied: return "home.voiceSetup.microphoneOff"
        case .restricted: return "home.voiceSetup.managed"
        case .authorized: break
        }
        guard engine.usesAppleSpeechForFinalTranscript else { return nil }
        switch status.speechRecognition {
        case .notDetermined: return "home.voiceSetup.needsSpeech"
        case .denied: return "home.voiceSetup.speechOff"
        case .restricted: return "home.voiceSetup.managed"
        case .authorized: return nil
        }
    }

    private func refreshVoiceSetupRow() {
        let needKey = Self.voiceSetupNeedKey(
            status: voicePermissionStatusProvider(),
            engine: voiceEngineProvider()
        )
        voiceSetupRow?.isHidden = needKey == nil || checklistRowsStack.isHidden
        guard let needKey else { return }
        let detail = loc.s("home.voiceSetup.detail", loc.s(needKey))
        voiceSetupDetailLabel.stringValue = detail
        voiceSetupButton?.setAccessibilityLabel(
            "\(loc.s("home.checklist.action.setUp")), \(loc.s("home.voiceSetup.title"))"
        )
        voiceSetupButton?.setAccessibilityHelp(detail)
    }

    private func makeStatusCard() -> NSView {
        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.04))
        card.translatesAutoresizingMaskIntoConstraints = false
        let content = card.contentView

        let title = DevTypeTheme.makeLabel(
            loc.s("home.status.title"),
            style: .body, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )

        statusActionBtn.target = self
        statusActionBtn.action = #selector(statusActionTapped)

        let topRow = NSStackView(views: [title, statusPill])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 10
        topRow.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let actionRow = NSStackView(views: [topRow, spacer, statusActionBtn])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(actionRow)
        NSLayoutConstraint.activate([
            actionRow.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            actionRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            actionRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            actionRow.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12)
        ])

        return card
    }

    private func setupWarningBanner() {
        warningBanner.identifier = NSUserInterfaceItemIdentifier("home.warningBanner")
        warningBanner.translatesAutoresizingMaskIntoConstraints = false
        warningBanner.isHidden = true
    }

    private func makeQuickActionsCard() -> NSView {
        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.04))
        card.translatesAutoresizingMaskIntoConstraints = false
        let content = card.contentView

        let title = DevTypeTheme.makeLabel(
            loc.s("home.quickActions.title"),
            style: .body, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false

        let newBtn = CapsuleButton(
            title: loc.s("home.quickActions.newSnippet"),
            symbol: "plus",
            style: .primary,
            target: self,
            action: #selector(newSnippetTapped)
        )

        let openSnippetsBtn = CapsuleButton(
            title: loc.s("home.quickActions.openSnippets"),
            symbol: "square.stack.3d.up",
            style: .secondary,
            target: self,
            action: #selector(openSnippetsTapped)
        )
        openSnippetsBtn.identifier = NSUserInterfaceItemIdentifier("home.quickActions.openSnippets")

        let openVaultBtn = CapsuleButton(
            title: loc.s("home.quickActions.openVault"),
            symbol: "key.fill",
            style: .secondary,
            target: self,
            action: #selector(openSecretVaultTapped)
        )
        openVaultBtn.identifier = NSUserInterfaceItemIdentifier("home.quickActions.openVault")

        let tplBtn = CapsuleButton(
            title: loc.s("home.quickActions.templates"),
            symbol: "sparkles",
            style: .secondary,
            target: self,
            action: #selector(templatesTapped)
        )

        let impBtn = CapsuleButton(
            title: loc.s("home.quickActions.import"),
            symbol: "square.and.arrow.down",
            style: .secondary,
            target: self,
            action: #selector(importTapped(_:))
        )

        let primaryRow = NSStackView(views: [newBtn, openSnippetsBtn, openVaultBtn])
        primaryRow.orientation = .horizontal
        primaryRow.spacing = 8
        primaryRow.translatesAutoresizingMaskIntoConstraints = false

        let secondaryRow = NSStackView(views: [tplBtn, impBtn])
        secondaryRow.orientation = .horizontal
        secondaryRow.spacing = 8
        secondaryRow.translatesAutoresizingMaskIntoConstraints = false

        let actStack = NSStackView(views: [primaryRow, secondaryRow])
        actStack.orientation = .vertical
        actStack.alignment = .leading
        actStack.spacing = 8
        actStack.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(title)
        content.addSubview(actStack)

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),

            actStack.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
            actStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            actStack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -14),
            actStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12)
        ])

        return card
    }

    private func makeScratchpadCard() -> NSView {
        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.04))
        card.translatesAutoresizingMaskIntoConstraints = false
        let content = card.contentView

        let title = DevTypeTheme.makeLabel(
            loc.s("home.try.title"),
            style: .body, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false
        scratchTitleLabel = title

        scratchHintLabel.stringValue = loc.s("home.try.hint")
        scratchHintLabel.translatesAutoresizingMaskIntoConstraints = false

        starterChipsStack.orientation = .horizontal
        starterChipsStack.alignment = .centerY
        starterChipsStack.spacing = 6
        starterChipsStack.translatesAutoresizingMaskIntoConstraints = false

        scratchField.placeholderString = loc.s("home.try.placeholder")
        scratchField.dtBindFont(style: .body, family: .monospaced)
        scratchField.translatesAutoresizingMaskIntoConstraints = false
        scratchField.focusRingType = .exterior
        scratchField.setAccessibilityLabel(loc.s("home.try.title"))
        scratchField.setAccessibilityTitleUIElement(title)

        let clearBtn = CapsuleButton(
            title: loc.s("common.clear"),
            symbol: "xmark.circle",
            style: .secondary,
            target: self,
            action: #selector(clearScratchpad)
        )

        let tryAIBtn = CapsuleButton(
            title: loc.s("home.try.aiAction"),
            symbol: "sparkles",
            style: .secondary,
            target: self,
            action: #selector(tryAISandboxTapped)
        )
        tryAIBtn.identifier = NSUserInterfaceItemIdentifier("home.try.aiAction")

        let fieldRow = NSStackView(views: [scratchField, clearBtn, tryAIBtn])
        fieldRow.orientation = .horizontal
        fieldRow.spacing = 8
        fieldRow.translatesAutoresizingMaskIntoConstraints = false

        scratchRecoveryBtn.title = loc.s("home.try.action.enableListening")
        scratchRecoveryBtn.target = self
        scratchRecoveryBtn.action = #selector(scratchpadRecoveryTapped)
        scratchRecoveryBtn.controlSize = .small
        scratchRecoveryBtn.isHidden = true

        let bodyStack = NSStackView(views: [title, scratchHintLabel, starterChipsStack, fieldRow, scratchRecoveryBtn])
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = 8
        bodyStack.setCustomSpacing(2, after: title)
        bodyStack.detachesHiddenViews = true
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(bodyStack)

        NSLayoutConstraint.activate([
            bodyStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            bodyStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            bodyStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            bodyStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),

            scratchHintLabel.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            fieldRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            clearBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 70)
        ])

        return card
    }

    private func makeShortcutsCard() -> NSView {
        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.04))
        card.translatesAutoresizingMaskIntoConstraints = false
        let content = card.contentView

        let title = DevTypeTheme.makeLabel(
            loc.s("home.hotkeys.title"),
            style: .body, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false

        let searchLabel = DevTypeTheme.makeLabel(loc.s("home.hotkeys.search"), style: .footnote, color: DevTypeTheme.textSecondary)
        let searchStack = NSStackView(views: [searchShortcutPill, searchLabel])
        searchStack.orientation = .horizontal
        searchStack.spacing = 6

        let aiLabel = DevTypeTheme.makeLabel(loc.s("home.hotkeys.ai"), style: .footnote, color: DevTypeTheme.textSecondary)
        let aiPillButton = HomeShortcutPillButton(
            pill: aiShortcutPill,
            tooltip: loc.s("home.hotkeys.ai.tooltip"),
            target: self,
            action: #selector(tryAISandboxTapped)
        )
        aiPillButton.identifier = NSUserInterfaceItemIdentifier("home.hotkeys.ai.launcher")
        self.aiShortcutButton = aiPillButton
        let aiStack = NSStackView(views: [aiPillButton, aiLabel])
        aiStack.orientation = .horizontal
        aiStack.spacing = 6

        let voiceLabel = DevTypeTheme.makeLabel(loc.s("home.hotkeys.dictation"), style: .footnote, color: DevTypeTheme.textSecondary)
        let voiceStack = NSStackView(views: [voiceShortcutPill, voiceLabel])
        voiceStack.orientation = .horizontal
        voiceStack.spacing = 6

        let row = NSStackView(views: [searchStack, aiStack, voiceStack])
        row.orientation = .horizontal
        row.spacing = 18
        row.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(title)
        content.addSubview(row)

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),

            row.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -14),
            row.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12)
        ])

        return card
    }

    private func makeSnippetsDualCard() -> NSView {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let topCard = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.04))
        topCard.translatesAutoresizingMaskIntoConstraints = false
        let topContent = topCard.contentView

        let topTitle = DevTypeTheme.makeLabel(
            loc.s("home.top.title"),
            style: .body, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        topTitle.translatesAutoresizingMaskIntoConstraints = false
        topStack.orientation = .vertical
        topStack.alignment = .leading
        topStack.spacing = 4
        topStack.translatesAutoresizingMaskIntoConstraints = false

        topContent.addSubview(topTitle)
        topContent.addSubview(topStack)
        NSLayoutConstraint.activate([
            topTitle.topAnchor.constraint(equalTo: topContent.topAnchor, constant: 12),
            topTitle.leadingAnchor.constraint(equalTo: topContent.leadingAnchor, constant: 14),
            topStack.topAnchor.constraint(equalTo: topTitle.bottomAnchor, constant: 8),
            topStack.leadingAnchor.constraint(equalTo: topContent.leadingAnchor, constant: 14),
            topStack.trailingAnchor.constraint(equalTo: topContent.trailingAnchor, constant: -14),
            topStack.bottomAnchor.constraint(equalTo: topContent.bottomAnchor, constant: -12)
        ])

        let recentCard = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.04))
        recentCard.translatesAutoresizingMaskIntoConstraints = false
        let recentContent = recentCard.contentView

        let recentTitle = DevTypeTheme.makeLabel(
            loc.s("home.recent.title"),
            style: .body, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        recentTitle.translatesAutoresizingMaskIntoConstraints = false
        recentStack.orientation = .vertical
        recentStack.alignment = .leading
        recentStack.spacing = 4
        recentStack.translatesAutoresizingMaskIntoConstraints = false

        recentContent.addSubview(recentTitle)
        recentContent.addSubview(recentStack)
        NSLayoutConstraint.activate([
            recentTitle.topAnchor.constraint(equalTo: recentContent.topAnchor, constant: 12),
            recentTitle.leadingAnchor.constraint(equalTo: recentContent.leadingAnchor, constant: 14),
            recentStack.topAnchor.constraint(equalTo: recentTitle.bottomAnchor, constant: 8),
            recentStack.leadingAnchor.constraint(equalTo: recentContent.leadingAnchor, constant: 14),
            recentStack.trailingAnchor.constraint(equalTo: recentContent.trailingAnchor, constant: -14),
            recentStack.bottomAnchor.constraint(equalTo: recentContent.bottomAnchor, constant: -12)
        ])

        let hStack = NSStackView(views: [topCard, recentCard])
        hStack.orientation = .horizontal
        hStack.distribution = .fillEqually
        hStack.spacing = 12
        hStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(hStack)

        NSLayoutConstraint.activate([
            hStack.topAnchor.constraint(equalTo: root.topAnchor),
            hStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            hStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            hStack.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        return root
    }

    // MARK: - Actions

    @objc private func resumeSetupTapped() {
        openOnboarding()
    }

    @objc private func setupBannerRecoveryTapped() {
        openPermissionRecovery()
    }

    private func openPermissionSetupOrRecovery() {
        if ProcessIdentity.onboardingPosture(defaults: defaults) == .deferred {
            openOnboarding()
        } else {
            openPermissionRecovery()
        }
    }

    @objc private func statusActionTapped() {
        let snapshot = permissionSnapshotProvider()
        let tapRunning = currentTapRunning
        if !engine.isEnabled {
            engine.isEnabled = true
            if !tapRunning {
                if snapshot.blocksDefaultEventTap {
                    openPermissionSetupOrRecovery()
                } else {
                    resumeTap()
                }
            }
            if currentTapRunning {
                DevTypeAccessibility.announce(loc.s("home.status.active"))
            }
        } else if EngineDisplayStatus.resolve(
            snapshot: snapshot,
            isTapRunning: tapRunning,
            isEnabled: engine.isEnabled,
            isSecureInputActive: engine.isSecureInputActive,
            hasAttemptedTapStart: EventTapEngine.shared.hasAttemptedTapStart
        ).requiresAction {
            openPermissionSetupOrRecovery()
        } else {
            engine.isEnabled = false
            DevTypeAccessibility.announce(loc.s("home.status.paused"))
        }
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        refresh()
    }

    @objc private func clearScratchpad() {
        scratchField.stringValue = ""
        clearStarterChipFeedbackIfNeeded()
        if isLiveExpansionReady {
            view.window?.makeFirstResponder(scratchField)
        }
    }

    @objc private func dismissChecklistTapped() {
        isChecklistExpandedAfterCompletion = false
        checklistStore.dismiss()
        refreshChecklist(snapshot: readinessCoordinator.refresh())
        DevTypeAccessibility.announce(loc.s("home.checklist.dismiss"))
    }

    @objc private func toggleChecklistStepsTapped() {
        isChecklistExpandedAfterCompletion.toggle()
        refreshChecklist(snapshot: readinessCoordinator.snapshot)
    }

    @objc private func focusScratchpadMilestoneTapped() {
        if isLiveExpansionReady {
            view.window?.makeFirstResponder(scratchField)
        } else {
            recoverLiveListening()
        }
    }

    @objc private func scratchpadRecoveryTapped() {
        recoverLiveListening()
    }

    private func recoverLiveListening() {
        let snapshot = permissionSnapshotProvider()
        if !engine.isEnabled {
            engine.isEnabled = true
            if !currentTapRunning {
                if snapshot.blocksDefaultEventTap {
                    openPermissionSetupOrRecovery()
                } else {
                    resumeTap()
                }
            }
            NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
            refresh()
            return
        }
        if snapshot.blocksDefaultEventTap {
            openPermissionSetupOrRecovery()
        } else if !currentTapRunning {
            resumeTap()
        }
        refresh()
    }

    @objc private func openSearchPaletteTapped() {
        openSearchPalette()
    }

    @objc private func openAIPreferencesTapped() {
        openAIPreferences()
    }

    @objc private func openVoicePreferencesTapped() {
        openVoicePreferences()
    }

    @objc private func tryAISandboxTapped() {
        let readiness = readinessCoordinator.refresh()
        switch readiness.ai.launchAction {
        case .openPreferences:
            openAIPreferences()
            return
        case .openSandbox:
            break
        }

        let scratchTrimmed = scratchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let initialText = (isLiveExpansionReady && !scratchTrimmed.isEmpty)
            ? scratchField.stringValue
            : loc.s("home.try.aiSample")

        AISandboxSheet.present(
            from: view.window,
            initialText: initialText,
            aiReadiness: readiness.ai,
            readinessCoordinator: readinessCoordinator,
            loc: loc,
            checklistStore: checklistStore,
            launchTransform: launchAISandbox,
            onOpenAIPreferences: openAIPreferences,
            onTransformCompleted: { [weak self] in
                self?.refreshChecklist()
            }
        )
    }

    @objc private func openSecretVaultTapped() {
        openSecretManager()
    }

    @objc private func openSecretVaultMilestoneTapped() {
        openSecretManagerForSetup()
    }

    /// The action does the same either way; only a pause can be named as one.
    private var scratchRecoveryTitle: String {
        loc.s(isExpansionPaused ? "home.action.resume" : "home.try.action.enableListening")
    }

    private func showStarterChipFeedback(
        _ message: String,
        showsRecovery: Bool = false
    ) {
        starterChipFeedback = StarterChipFeedback(message: message, showsRecovery: showsRecovery)
        scratchHintLabel.stringValue = message
        scratchHintLabel.textColor = DevTypeTheme.statusOrange
        scratchRecoveryBtn.title = scratchRecoveryTitle
        scratchRecoveryBtn.isHidden = isLiveExpansionReady && !showsRecovery
        DevTypeAccessibility.announce(message)
    }

    private func clearStarterChipFeedbackIfNeeded() {
        guard starterChipFeedback != nil else { return }
        starterChipFeedback = nil
        refreshStarterTriggerChips(liveListeningActive: isLiveExpansionReady)
    }

    @objc private func starterChipTapped(_ sender: StarterTriggerChipButton) {
        guard isLiveExpansionReady else { return }
        selectedStarterTrigger = sender.snippet.triggerKeyword
        for case let chip as StarterTriggerChipButton in starterChipsStack.arrangedSubviews {
            chip.isChipSelected = (chip.snippet.triggerKeyword == selectedStarterTrigger)
        }
        scratchField.placeholderString = loc.s("home.try.placeholder.single", sender.snippet.triggerKeyword)
        view.window?.makeFirstResponder(scratchField)

        let snippets = store.loadSnippets()
        let resolved = MacroRenderer.expand(
            content: sender.snippet.replacementText,
            lookup: NestedSnippetResolver(snippets: snippets).lookup
        )
        if resolved.failure != nil {
            showStarterChipFeedback(loc.s("home.try.chip.macroFailed"))
            return
        }
        if resolved.needsFillIn {
            showStarterChipFeedback(loc.s("home.try.chip.fillIn"))
            return
        }
        let expected = resolved.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expected.isEmpty else {
            showStarterChipFeedback(loc.s("home.try.chip.empty"))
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
            showStarterChipFeedback(loc.s("home.try.chip.refused"), showsRecovery: true)
            return
        }

        clearStarterChipFeedbackIfNeeded()
        let previousText = scratchField.stringValue
        scratchField.stringValue = ""
        view.window?.makeFirstResponder(scratchField)

        let handleOutcome: (PermissionCoordinator.InjectOutcome) -> Void = { [weak self] outcome in
            guard let self else { return }
            guard outcome.isConfirmedSuccess else {
                if self.scratchField.stringValue.isEmpty, !previousText.isEmpty {
                    self.scratchField.stringValue = previousText
                }
                switch outcome {
                case .refused:
                    self.showStarterChipFeedback(self.loc.s("home.try.chip.refused"), showsRecovery: true)
                case .postedUnverified:
                    self.showStarterChipFeedback(self.loc.s("home.try.chip.unverified"))
                case .failedSilent:
                    self.showStarterChipFeedback(self.loc.s("home.try.chip.missingText"))
                case .succeeded, .degradedAXOnly:
                    break
                }
                return
            }
            let current = self.scratchField.stringValue
            if current.contains(expected) {
                self.clearStarterChipFeedbackIfNeeded()
                self.checklistStore.markLiveExpansionCompleted(inSetup: false)
            } else {
                if current.isEmpty, !previousText.isEmpty {
                    self.scratchField.stringValue = previousText
                }
                self.showStarterChipFeedback(self.loc.s("home.try.chip.missingText"))
            }
        }

        if let starterChipExpansionHandler {
            starterChipExpansionHandler(sender.snippet, resolved, plan, scratchField, handleOutcome)
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.isLiveExpansionReady else { return }
            self.view.window?.makeFirstResponder(self.scratchField)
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

    @objc private func newSnippetTapped() {
        let groups = store.loadGroups()
        SnippetEditorSheet.present(
            from: view.window,
            existing: nil,
            draft: nil,
            groups: groups,
            currentGroupID: groups.first?.id,
            completion: { [weak self] snippet, chosenGroupID in
                guard let self else { return .refused(.failed("Home is unavailable")) }
                return .mutating(
                    store: self.store,
                    mutation: { latest in
                        guard let after = SnippetLibraryEdit.applying(
                            snippet: snippet,
                            existingID: nil,
                            chosenGroupID: chosenGroupID,
                            fallbackGroupID: latest.first?.id,
                            to: latest
                        ) else { return false }
                        latest = after
                        return true
                    },
                    finalize: { [weak self] _, _ in
                        self?.checklistStore.markCustomSnippetCreated()
                        self?.refresh()
                    }
                )
            }
        )
    }

    @objc private func templatesTapped() {
        SnippetTemplatePanel.present(from: view.window, store: store) { [weak self] template in
            guard let self else { return }
            let draft = template.makeDraft(loc: self.loc)
            let groups = self.store.loadGroups()
            SnippetEditorSheet.present(
                from: self.view.window,
                existing: nil,
                draft: draft,
                groups: groups,
                currentGroupID: groups.first?.id,
                completion: { [weak self] snippet, chosenGroupID in
                    guard let self else { return .refused(.failed("Home is unavailable")) }
                    return .mutating(
                        store: self.store,
                        mutation: { latest in
                            guard let after = SnippetLibraryEdit.applying(
                                snippet: snippet,
                                existingID: nil,
                                chosenGroupID: chosenGroupID,
                                fallbackGroupID: latest.first?.id,
                                to: latest
                            ) else { return false }
                            latest = after
                            return true
                        },
                        finalize: { [weak self] _, _ in
                            self?.checklistStore.markCustomSnippetCreated()
                            self?.refresh()
                        }
                    )
                }
            )
        }
    }

    @objc private func openSnippetsTapped() {
        openSnippetManager()
    }

    @objc private func warningBannerTapped() {
        openSnippetFilter(.conflicts)
    }

    @objc private func snippetRowTapped(_ sender: Any?) {
        guard let row = sender as? HomeSnippetRowButton else { return }
        openSnippet(row.snippetID)
    }

    @objc private func importTapped(_ sender: Any?) {
        SnippetImportFlow.presentImportMenu(
            from: sender as? NSView,
            window: view.window,
            store: store
        ) { [weak self] in
            self?.refresh()
        }
    }

    @objc private func resolveConflictsTapped() {
        SnippetConflictResolverSheet.present(from: view.window, store: store) { [weak self] in
            self?.refresh()
        }
    }

    // MARK: - Refresh

    func refresh() {
        refreshCount += 1
        let snapshot = permissionSnapshotProvider()
        let tapRunning = currentTapRunning
        let liveExpansionReady = snapshot.canListenTap && tapRunning && engine.isEnabled
        isExpansionPaused = !engine.isEnabled && !snapshot.blocksDefaultEventTap
        isLiveExpansionReady = liveExpansionReady

        let posture = ProcessIdentity.onboardingPosture(defaults: defaults)
        let showSetupIncompleteBanner = posture == .deferred
        setupIncompleteBanner?.isHidden = !showSetupIncompleteBanner

        let showAccessibilityOnlyBanner = posture == .completedAccessibilityOnly
            && snapshot.canUseAX
            && !snapshot.canListenTap
        accessibilityOnlyBanner?.isHidden = !showAccessibilityOnlyBanner
        // Only while expansion itself works: with a core permission missing, the status card says so.
        insertionLimitedBanner?.isHidden = posture == .deferred
            || !snapshot.isDegradedInject
            || snapshot.blocksDefaultEventTap

        let readiness = readinessCoordinator.refresh()
        refreshChecklist(liveListeningActive: liveExpansionReady, snapshot: readiness)
        refreshStarterTriggerChips(liveListeningActive: liveExpansionReady)
        refreshShortcutPresentation(snapshot: readiness)
        let display = EngineDisplayStatus.resolve(
            snapshot: snapshot,
            isTapRunning: tapRunning,
            isEnabled: engine.isEnabled,
            isSecureInputActive: engine.isSecureInputActive,
            hasAttemptedTapStart: EventTapEngine.shared.hasAttemptedTapStart
        )

        switch display {
        case .needsPermissions:
            statusPill.update(text: loc.s("home.status.needsPermissions"), tint: DevTypeTheme.accent)
            statusActionBtn.title = loc.s("home.action.fixPermissions")
        case .tapFailed:
            statusPill.update(text: loc.s("status.tapFailed"), tint: DevTypeTheme.accent)
            // Every permission it needs is already allowed, so "Fix Permissions" would mislead.
            statusActionBtn.title = loc.s("home.action.openRecovery")
        case .paused:
            statusPill.update(text: loc.s("home.status.paused"), tint: DevTypeTheme.statusOrange)
            statusActionBtn.title = loc.s("home.action.resume")
        case .secure:
            statusPill.update(text: loc.s("home.status.secureInput"), tint: DevTypeTheme.statusOrange)
            statusActionBtn.title = loc.s("home.action.pause")
        case .active:
            if snapshot.isDegradedInject {
                // The menu's own wording. Pause stays, because expansion still runs.
                let text = EngineDisplayPresentation.statusName(
                    for: display,
                    urgentInject: false,
                    isInsertionDegraded: true,
                    onboardingPosture: posture,
                    loc: loc
                )
                statusPill.update(text: text, tint: DevTypeTheme.statusOrange)
            } else {
                statusPill.update(text: loc.s("home.status.active"), tint: DevTypeTheme.statusGreen)
            }
            statusActionBtn.title = loc.s("home.action.pause")
        }

        // Conflicts and health
        let conflicts = TriggerConflictsCache.shared.conflicts(in: store)
        if !conflicts.isEmpty {
            let message = loc.s("stats.insight.conflicts.desc", conflicts.count)
            warningBanner.isHidden = false
            warningBanner.update(message: message)
        } else {
            warningBanner.isHidden = true
        }

        // Snippets lists
        populateSnippetsList(
            topStack,
            snippets: store.topUsedSnippets(limit: 4),
            emptyMessage: loc.s("home.top.empty")
        )
        populateSnippetsList(
            recentStack,
            snippets: store.recentlyUsedSnippets(limit: 4),
            emptyMessage: loc.s("home.recent.empty")
        )
    }

    // MARK: - Internal test hooks

    var setupIncompleteBannerForTesting: NSView? { setupIncompleteBanner }
    var resumeSetupButtonForTesting: NSButton? { resumeSetupBtn }
    var setupBannerRecoveryButtonForTesting: NSButton? { setupBannerRecoveryBtn }
    var accessibilityOnlyBannerForTesting: NSView? { accessibilityOnlyBanner }
    var accessibilityOnlyFixPermissionsButtonForTesting: NSButton? { accessibilityOnlyFixPermissionsBtn }
    var insertionLimitedBannerForTesting: NSView? { insertionLimitedBanner }
    var insertionLimitedFixPermissionsButtonForTesting: NSButton? { insertionLimitedFixPermissionsBtn }
    var statusPillForTesting: PillBadgeView { statusPill }
    var voiceSetupRowForTesting: NSView? { voiceSetupRow }
    var voiceSetupButtonForTesting: CapsuleButton? { voiceSetupButton }
    var voiceSetupDetailLabelForTesting: NSTextField { voiceSetupDetailLabel }
    var scratchHintLabelForTesting: NSTextField { scratchHintLabel }
    var scratchRecoveryButtonForTesting: NSButton { scratchRecoveryBtn }

    private func refreshChecklist(
        liveListeningActive: Bool? = nil,
        snapshot overrideSnapshot: OnboardingReadinessSnapshot? = nil
    ) {
        guard !isRefreshingChecklist else { return }
        isRefreshingChecklist = true
        defer { isRefreshingChecklist = false }

        let readiness = overrideSnapshot ?? readinessCoordinator.refresh()
        let checklist = readiness.checklist

        switch checklist.presentation {
        case .hidden:
            isChecklistExpandedAfterCompletion = false
            gettingStartedCard?.isHidden = true
            onViewHierarchyDidChange?()
            return
        case .inProgress:
            isChecklistExpandedAfterCompletion = false
            gettingStartedCard?.isHidden = false
            checklistCompletionRow?.isHidden = true
            checklistRowsStack.isHidden = false
        case .completedSummary:
            gettingStartedCard?.isHidden = false
            checklistCompletionLabel.stringValue = loc.s("home.checklist.completed.summary")
            toggleChecklistStepsBtn?.title = isChecklistExpandedAfterCompletion
                ? loc.s("home.checklist.action.hideSteps")
                : loc.s("home.checklist.action.showSteps")
            checklistCompletionRow?.isHidden = false
            checklistRowsStack.isHidden = !isChecklistExpandedAfterCompletion
        }

        let isActive = liveListeningActive ?? isLiveExpansionReady

        checklistProgressPill.update(
            text: loc.s("home.checklist.progress", checklist.completedCount, checklist.totalCount),
            tint: checklist.completedCount >= checklist.totalCount ? DevTypeTheme.statusGreen : DevTypeTheme.accent
        )

        refreshVoiceSetupRow()
        let isCollapsed = checklist.presentation == .completedSummary && !isChecklistExpandedAfterCompletion
        renderChecklistRows(isCollapsed ? [] : checklistRowModels(for: readiness, isExpansionActive: isActive))
        onViewHierarchyDidChange?()
    }

    private func checklistRowModels(
        for readiness: OnboardingReadinessSnapshot,
        isExpansionActive: Bool
    ) -> [ChecklistRowModel] {
        let checklist = readiness.checklist
        let expansionDone = checklist.isLiveExpansionCompleted
        let snippetDone = checklist.isCustomSnippetCreated
        let paletteDone = checklist.isSearchPaletteOpened
        // #124's AI and vault milestones use #128's single-control checklist row: the whole row
        // is the action (one Tab stop, no nested buttons), and the badge names what it does.
        let aiDone = checklist.isAITransformCompleted
        let aiLaunchesSandbox = readiness.ai.launchAction == .openSandbox
        let vaultDone = checklist.isSecretVaultConfigured

        return [
            ChecklistRowModel(
                identifier: "home.checklist.action.expand",
                title: loc.s("home.checklist.step.expand"),
                subtitle: (expansionDone && checklist.isLiveExpansionCompletedInSetup)
                    ? loc.s("home.checklist.completedInSetup")
                    : nil,
                completed: expansionDone,
                badge: expansionDone ? nil : ChecklistRowModel.Badge(
                    title: isExpansionActive
                        ? loc.s("home.checklist.action.tryNow")
                        : scratchRecoveryTitle
                ),
                action: #selector(focusScratchpadMilestoneTapped)
            ),
            ChecklistRowModel(
                identifier: "home.checklist.action.createSnippet",
                title: loc.s("home.checklist.step.createSnippet"),
                completed: snippetDone,
                badge: snippetDone
                    ? nil
                    : ChecklistRowModel.Badge(title: loc.s("home.quickActions.newSnippet"), isAccented: true),
                action: #selector(newSnippetTapped)
            ),
            ChecklistRowModel(
                identifier: "home.checklist.action.searchPalette",
                title: loc.s("home.checklist.step.searchPalette"),
                completed: paletteDone,
                badge: paletteDone ? nil : ChecklistRowModel.Badge(
                    title: Self.shortcutBadgeText(HotkeyPreferences.inlineSearchShortcut, loc: loc),
                    isShortcut: true
                ),
                action: #selector(openSearchPaletteTapped)
            ),
            ChecklistRowModel(
                identifier: "home.checklist.action.aiTransform",
                title: loc.s("home.checklist.step.aiTransform"),
                detail: readiness.ai.statusText(loc: loc),
                completed: aiDone,
                badge: aiDone ? nil : ChecklistRowModel.Badge(
                    title: aiLaunchesSandbox
                        ? loc.s("home.checklist.action.tryNow")
                        : loc.s("home.checklist.action.openAIPreferences"),
                    isAccented: !aiLaunchesSandbox
                ),
                action: aiLaunchesSandbox
                    ? #selector(tryAISandboxTapped)
                    : #selector(openAIPreferencesTapped)
            ),
            ChecklistRowModel(
                identifier: "home.checklist.action.secretVault",
                title: loc.s("home.checklist.step.secretVault"),
                detail: readiness.vault.subtitle(loc: loc),
                completed: vaultDone,
                badge: vaultDone
                    ? nil
                    : ChecklistRowModel.Badge(title: loc.s("home.checklist.action.setUp"), isAccented: true),
                action: #selector(openSecretVaultMilestoneTapped)
            )
        ]
    }

    private func renderChecklistRows(_ models: [ChecklistRowModel]) {
        let rendered = RenderedList(rows: models, in: checklistRowsStack)
        guard rendered != renderedChecklist else { return }
        renderedChecklist = rendered

        rebuildKeepingFocus(in: checklistRowsStack) {
            for (index, model) in models.enumerated() {
                if index > 0 {
                    let divider = HairlineView()
                    checklistRowsStack.addArrangedSubview(divider)
                    divider.widthAnchor.constraint(equalTo: checklistRowsStack.widthAnchor).isActive = true
                }
                let row = makeChecklistRow(model)
                checklistRowsStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: checklistRowsStack.widthAnchor).isActive = true
            }
        }
    }

    private func makeChecklistRow(_ model: ChecklistRowModel) -> HomeChecklistRowButton {
        let badge = model.badge
        let row = HomeChecklistRowButton(
            title: model.title,
            subtitle: model.subtitle,
            detailSubtitle: model.detail,
            completed: model.completed,
            actionBadgeTitle: badge?.title,
            actionBadgeTint: badge?.isAccented == true ? DevTypeTheme.accent : DevTypeTheme.textSecondary,
            actionBadgeStyle: badge?.isShortcut == true ? .caption2 : .caption,
            actionBadgeWeight: badge?.isAccented == true ? .semibold : .medium,
            actionBadgeFamily: badge?.isShortcut == true ? .monospaced : .system,
            target: self,
            action: model.action
        )
        row.identifier = NSUserInterfaceItemIdentifier(model.identifier)
        return row
    }

    // MARK: - Dynamic stacks

    /// Everything one checklist row shows, so an unchanged checklist can be recognised.
    private struct ChecklistRowModel: Equatable {
        struct Badge: Equatable {
            var title: String
            var isAccented = false
            var isShortcut = false
        }

        var identifier: String
        var title: String
        var subtitle: String?
        var detail: String?
        var completed: Bool
        var badge: Badge?
        var action: Selector
    }

    private struct SnippetRowModel: Equatable {
        var id: UUID
        var trigger: String
        var displayTitle: String
    }

    /// The rows of a stack together with the display settings and language they were drawn for.
    private struct RenderedList<Row: Equatable>: Equatable {
        var rows: [Row]
        var language: AppLanguage
        var theme: ThemeSnapshot
        var appearance: NSAppearance.Name

        @MainActor
        init(rows: [Row], in stack: NSStackView) {
            self.rows = rows
            language = LocalizationManager.shared.language
            theme = ThemeEngine.shared.snapshot
            appearance = stack.effectiveAppearance.name
        }
    }

    /// Replaces every row of `stack` and hands keyboard focus to the new row for the same thing.
    /// It has to happen here: once the old row has left the window, nothing knows which it was.
    private func rebuildKeepingFocus(in stack: NSStackView, addRows: () -> Void) {
        let focused = stack.window.flatMap { KeyViewLoopCoordinator.resolvedFocusedView(in: $0) }
        let focusedRow = focused?.isDescendant(of: stack) == true ? focused?.identifier : nil
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        addRows()
        guard let focusedRow, let window = stack.window else { return }
        if window.attachedSheet == nil {
            focusRow(focusedRow, in: stack)
        } else {
            refocusAfterSheet = (focusedRow, stack)
            observeSheetEnd(of: window)
        }
    }

    private func focusRow(_ identifier: NSUserInterfaceItemIdentifier, in stack: NSStackView) {
        guard let row = stack.arrangedSubviews.first(where: { $0.identifier == identifier }),
              KeyViewLoopCoordinator.isEligible(row) else { return }
        stack.window?.makeFirstResponder(row)
    }

    /// While a sheet is up the user cannot move this window's focus, so whatever holds it when the
    /// sheet closes is a stand-in for the row that was replaced.
    private func observeSheetEnd(of window: NSWindow) {
        guard sheetEndObserver == nil else { return }
        sheetEndObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if let sheetEndObserver = self.sheetEndObserver {
                NotificationCenter.default.removeObserver(sheetEndObserver)
                self.sheetEndObserver = nil
            }
            guard let pending = self.refocusAfterSheet else { return }
            self.refocusAfterSheet = nil
            self.focusRow(pending.row, in: pending.stack)
        }
    }

    private func refreshStarterTriggerChips(liveListeningActive: Bool) {
        let snapshot = permissionSnapshotProvider()
        let permissionStateChanged = (lastScratchPermissionSnapshot != nil && lastScratchPermissionSnapshot != snapshot)
            || (lastScratchLiveListeningActive != nil && lastScratchLiveListeningActive != liveListeningActive)
        if permissionStateChanged || !liveListeningActive {
            starterChipFeedback = nil
        }
        lastScratchPermissionSnapshot = snapshot
        lastScratchLiveListeningActive = liveListeningActive

        let starters = StarterTriggers.select(from: store.loadSnippets(), limit: 4)

        if let selected = selectedStarterTrigger,
           !starters.contains(where: { $0.triggerKeyword == selected }) {
            selectedStarterTrigger = nil
        }

        // The whole snippet, because a chip expands the copy it was made with.
        let renderedChips = RenderedList(rows: starters, in: starterChipsStack)
        if renderedChips != renderedStarterChips {
            renderedStarterChips = renderedChips
            rebuildKeepingFocus(in: starterChipsStack) {
                for snippet in starters {
                    let chip = StarterTriggerChipButton(
                        snippet: snippet,
                        target: self,
                        action: #selector(starterChipTapped(_:))
                    )
                    chip.identifier = NSUserInterfaceItemIdentifier("home.starterChip.\(snippet.triggerKeyword)")
                    chip.isEnabled = liveListeningActive
                    starterChipsStack.addArrangedSubview(chip)
                }
            }
        }
        for case let chip as StarterTriggerChipButton in starterChipsStack.arrangedSubviews {
            chip.isEnabled = liveListeningActive
            chip.isChipSelected = liveListeningActive && (chip.snippet.triggerKeyword == selectedStarterTrigger)
        }

        starterChipsStack.isHidden = starters.isEmpty
        if scratchField.isEnabled != liveListeningActive {
            scratchField.isEnabled = liveListeningActive
        }
        let scratchTitle = loc.s("home.try.title")
        scratchTitleLabel?.stringValue = scratchTitle
        scratchField.setAccessibilityLabel(scratchTitle)
        scratchRecoveryBtn.title = scratchRecoveryTitle
        scratchRecoveryBtn.isHidden = liveListeningActive && (starterChipFeedback?.showsRecovery != true)

        if !liveListeningActive {
            scratchHintLabel.stringValue = loc.s(isExpansionPaused ? "home.try.hint.paused" : "home.try.hint.inactive")
            scratchHintLabel.textColor = DevTypeTheme.statusOrange
            scratchField.placeholderString = loc.s(
                isExpansionPaused ? "home.try.placeholder.paused" : "home.try.placeholder.inactive"
            )
        } else if let feedback = starterChipFeedback {
            scratchHintLabel.stringValue = feedback.message
            scratchHintLabel.textColor = DevTypeTheme.statusOrange
            if let selected = selectedStarterTrigger {
                scratchField.placeholderString = loc.s("home.try.placeholder.single", selected)
            } else if starters.isEmpty {
                scratchField.placeholderString = loc.s("home.try.placeholder")
            } else {
                let triggerList = starters.map(\.triggerKeyword).joined(separator: ", ")
                scratchField.placeholderString = loc.s("home.try.placeholder.triggers", triggerList)
            }
        } else if starters.isEmpty {
            scratchHintLabel.stringValue = loc.s("home.try.hint")
            scratchHintLabel.textColor = DevTypeTheme.textSecondary
            scratchField.placeholderString = loc.s("home.try.placeholder")
        } else {
            scratchHintLabel.stringValue = loc.s("home.try.hint.dynamic")
            scratchHintLabel.textColor = DevTypeTheme.textSecondary
            if let selected = selectedStarterTrigger {
                scratchField.placeholderString = loc.s("home.try.placeholder.single", selected)
            } else {
                let triggerList = starters.map(\.triggerKeyword).joined(separator: ", ")
                scratchField.placeholderString = loc.s("home.try.placeholder.triggers", triggerList)
            }
        }
        onViewHierarchyDidChange?()
    }

    private static func shortcutBadgeText(
        _ shortcut: DevTypeShortcut?,
        loc: LocalizationManager = .shared
    ) -> String {
        shortcut?.keyCaps.joined(separator: " ") ?? loc.s("shortcut.none")
    }

    private func refreshShortcutPresentation(snapshot overrideSnapshot: OnboardingReadinessSnapshot? = nil) {
        let readiness = overrideSnapshot ?? readinessCoordinator.snapshot
        let disabled = HotkeyPreferences.shortcutsDisabled
        let inlineShortcut = HotkeyPreferences.inlineSearchShortcut
        searchShortcutPill.update(
            text: Self.shortcutBadgeText(inlineShortcut, loc: loc),
            tint: (disabled || inlineShortcut == nil) ? DevTypeTheme.textTertiary : DevTypeTheme.accent
        )
        let aiShortcut = HotkeyPreferences.aiPaletteShortcut
        let aiShortcutText = Self.shortcutBadgeText(aiShortcut, loc: loc)
        aiShortcutPill.update(
            text: aiShortcutText,
            tint: (disabled || readiness.ai.isShortcutMuted || aiShortcut == nil) ? DevTypeTheme.textTertiary : DevTypeTheme.accent
        )
        aiShortcutButton?.setAccessibilityLabel("\(loc.s("home.hotkeys.ai")) (\(aiShortcutText))")
        let voiceShortcut = HotkeyPreferences.voiceShortcut
        voiceShortcutPill.update(
            text: Self.shortcutBadgeText(voiceShortcut, loc: loc),
            tint: (disabled || voiceShortcut == nil) ? DevTypeTheme.textTertiary : DevTypeTheme.accent
        )
    }

    private func populateSnippetsList(
        _ stack: NSStackView,
        snippets: [SnippetModel],
        emptyMessage: String
    ) {
        defer { onViewHierarchyDidChange?() }
        let rendered = RenderedList(
            rows: snippets.map {
                SnippetRowModel(id: $0.id, trigger: $0.triggerKeyword, displayTitle: $0.displayTitle)
            },
            in: stack
        )
        guard rendered != renderedSnippetLists[ObjectIdentifier(stack)] else { return }
        renderedSnippetLists[ObjectIdentifier(stack)] = rendered

        rebuildKeepingFocus(in: stack) {
            guard !snippets.isEmpty else {
                let empty = DevTypeTheme.makeLabel(
                    emptyMessage,
                    style: .caption,
                    color: DevTypeTheme.textTertiary,
                    wrapping: true
                )
                empty.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(empty)
                empty.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                return
            }

            let tooltip = loc.s("home.snippetRow.tooltip")
            for snippet in snippets {
                let row = HomeSnippetRowButton(
                    snippet: snippet,
                    tooltip: tooltip,
                    target: self,
                    action: #selector(snippetRowTapped(_:))
                )
                row.identifier = NSUserInterfaceItemIdentifier("home.snippet.\(snippet.id.uuidString)")
                stack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }
    }
}

/// Reusable conflict warning banner container (`accessibilityRole = .group`) holding
/// two sibling buttons: the primary banner action (opens Conflicts filter) and the Resolve
/// capsule button (opens the conflict resolver sheet directly).
final class HomeConflictBannerView: NSView, ThemeReactive {
    let primaryButton: HomeConflictBannerPrimaryButton
    let resolveButton: CapsuleButton

    private var isPrimaryHovered = false { didSet { updateAppearance() } }
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot

    init(
        tooltip: String,
        resolveTitle: String,
        target: AnyObject?,
        primaryAction: Selector,
        resolveAction: Selector
    ) {
        self.primaryButton = HomeConflictBannerPrimaryButton(
            tooltip: tooltip,
            target: target,
            action: primaryAction
        )
        self.resolveButton = CapsuleButton(
            title: resolveTitle,
            style: .secondary,
            target: target,
            action: resolveAction
        )
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 8

        dtSetAccessibilityElement(true)
        setAccessibilityRole(.group)

        primaryButton.onHoverChanged = { [weak self] hovering in
            self?.isPrimaryHovered = hovering
        }
        resolveButton.controlSize = .small
        resolveButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(primaryButton)
        addSubview(resolveButton)

        NSLayoutConstraint.activate([
            primaryButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            primaryButton.topAnchor.constraint(equalTo: topAnchor),
            primaryButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            primaryButton.trailingAnchor.constraint(equalTo: resolveButton.leadingAnchor, constant: -8),

            resolveButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            resolveButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            resolveButton.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 6),
            resolveButton.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -6)
        ])

        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(message: String) {
        primaryButton.update(message: message)
        setAccessibilityLabel(message)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        updateAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // statusOrange is a dynamic colour; re-resolve the layer colours for Light/Dark.
        updateAppearance()
    }

    private func updateAppearance() {
        let highContrast = lastSnapshot.increaseContrast
        let backgroundAlpha: CGFloat
        let borderAlpha: CGFloat
        if highContrast {
            backgroundAlpha = isPrimaryHovered ? 0.26 : 0.18
            borderAlpha = isPrimaryHovered ? 0.85 : 0.70
        } else {
            backgroundAlpha = isPrimaryHovered ? 0.20 : 0.12
            borderAlpha = isPrimaryHovered ? 0.50 : 0.30
        }
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            layer?.borderWidth = lastSnapshot.borderWidth
            layer?.backgroundColor = DevTypeTheme.statusOrange.withAlphaComponent(backgroundAlpha).cgColor
            layer?.borderColor = DevTypeTheme.statusOrange.withAlphaComponent(borderAlpha).cgColor
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }
}

/// Primary clickable segment inside `HomeConflictBannerView` that routes to Snippet Manager
/// filtered to trigger conflicts.
final class HomeConflictBannerPrimaryButton: NSButton {
    var onHoverChanged: ((Bool) -> Void)?
    private let messageLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption,
        color: DevTypeTheme.statusOrange,
        wrapping: true
    )

    init(tooltip: String, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        self.target = target
        self.action = action
        self.toolTip = tooltip
        layer?.cornerRadius = 8

        let icon = NSImageView(
            image: DevTypeTheme.tintedSymbol("exclamationmark.triangle.fill", size: 14, color: DevTypeTheme.statusOrange) ?? NSImage()
        )
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.dtSetAccessibilityElement(false)

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.dtSetAccessibilityElement(false)

        let chevron = NSImageView(
            image: DevTypeTheme.tintedSymbol("chevron.right", size: 11, weight: .semibold, color: DevTypeTheme.statusOrange) ?? NSImage()
        )
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.dtSetAccessibilityElement(false)

        addSubview(icon)
        addSubview(messageLabel)
        addSubview(chevron)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),

            messageLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            messageLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -8),
            messageLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            messageLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),

            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 10),
            chevron.heightAnchor.constraint(equalToConstant: 12)
        ])

        setAccessibilityRole(.button)
        setAccessibilityHelp(tooltip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(message: String) {
        messageLabel.stringValue = message
        setAccessibilityLabel(message)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { onHoverChanged?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChanged?(false) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dtAttachFocusRing()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            dtFocusRingDidBecomeFirstResponder()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            dtFocusRingDidResignFirstResponder()
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 8)
    }
}

/// Single focusable checklist row control so clicking anywhere on the row or pressing
/// Space/Return activates the step with one Tab stop and zero nested buttons.
final class HomeChecklistRowButton: NSButton, ThemeReactive {
    private var hovering = false { didSet { updateAppearance() } }
    private let checklistTitle: String
    private let isCompleted: Bool
    private let titleLabel: NSTextField

    init(
        title: String,
        subtitle: String?,
        detailSubtitle: String? = nil,
        completed: Bool,
        actionBadgeTitle: String?,
        actionBadgeTint: NSColor,
        actionBadgeStyle: DevTypeTextStyle = .caption,
        actionBadgeWeight: NSFont.Weight = .medium,
        actionBadgeFamily: DevTypeFontFamily = .system,
        target: AnyObject?,
        action: Selector
    ) {
        self.checklistTitle = title
        self.isCompleted = completed
        self.titleLabel = DevTypeTheme.makeLabel(
            completed ? "" : title,
            style: .callout,
            weight: completed ? .regular : .medium,
            color: completed ? DevTypeTheme.textSecondary : DevTypeTheme.textPrimary
        )
        super.init(frame: .zero)
        isBordered = false
        self.title = ""
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        self.target = target
        self.action = action
        layer?.cornerRadius = 6

        let symbolName = completed ? "checkmark.circle.fill" : "circle"
        let symbolColor = completed ? DevTypeTheme.statusGreen : DevTypeTheme.textTertiary
        let icon = NSImageView(
            image: DevTypeTheme.tintedSymbol(symbolName, size: 16, weight: .medium, color: symbolColor) ?? NSImage()
        )
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.dtSetAccessibilityElement(false)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.dtSetAccessibilityElement(false)

        let titleLine = NSStackView(views: [titleLabel])
        titleLine.orientation = .horizontal
        titleLine.alignment = .centerY
        titleLine.spacing = 6
        titleLine.translatesAutoresizingMaskIntoConstraints = false

        if let subtitle, !subtitle.isEmpty {
            let subLabel = DevTypeTheme.makeLabel(
                subtitle,
                style: .caption,
                color: DevTypeTheme.textTertiary
            )
            subLabel.dtSetAccessibilityElement(false)
            titleLine.addArrangedSubview(subLabel)
        }

        // A readiness line (AI availability, vault protection) sits under the title, still
        // inside the one row control so the row keeps a single Tab stop.
        let textContent: NSView
        if let detailSubtitle, !detailSubtitle.isEmpty {
            let detailLabel = DevTypeTheme.makeLabel(
                detailSubtitle,
                style: .caption2,
                color: DevTypeTheme.textSecondary,
                wrapping: true
            )
            detailLabel.translatesAutoresizingMaskIntoConstraints = false
            detailLabel.dtSetAccessibilityElement(false)
            let textStack = NSStackView(views: [titleLine, detailLabel])
            textStack.orientation = .vertical
            textStack.alignment = .leading
            textStack.spacing = 2
            textStack.translatesAutoresizingMaskIntoConstraints = false
            textContent = textStack
        } else {
            textContent = titleLine
        }

        let leftStack = NSStackView(views: [icon, textContent])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 8
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(leftStack)

        var constraints: [NSLayoutConstraint] = [
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            leftStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            leftStack.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            leftStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7)
        ]

        if let actionBadgeTitle, !actionBadgeTitle.isEmpty {
            let badge = PillBadgeView(
                text: actionBadgeTitle,
                tint: actionBadgeTint,
                style: actionBadgeStyle,
                weight: actionBadgeWeight,
                family: actionBadgeFamily
            )
            badge.translatesAutoresizingMaskIntoConstraints = false
            badge.dtSetAccessibilityElement(false)
            addSubview(badge)
            constraints.append(contentsOf: [
                badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                badge.centerYAnchor.constraint(equalTo: centerYAnchor),
                leftStack.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -10)
            ])
        } else {
            constraints.append(
                leftStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4)
            )
        }

        NSLayoutConstraint.activate(constraints)

        setAccessibilityRole(.button)
        var labelParts = [title]
        if let subtitle, !subtitle.isEmpty {
            labelParts.append(subtitle)
        }
        if let detailSubtitle, !detailSubtitle.isEmpty {
            labelParts.append(detailSubtitle)
        }
        if let actionBadgeTitle, !actionBadgeTitle.isEmpty {
            labelParts.append(actionBadgeTitle)
        }
        setAccessibilityLabel(labelParts.joined(separator: ", "))
        setAccessibilityValue(
            LocalizationManager.shared.s(
                completed ? "home.checklist.state.completed" : "home.checklist.state.pending"
            )
        )
        ThemeEngine.shared.register(self)
        updateAppearance()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        if isCompleted {
            titleLabel.attributedStringValue = NSAttributedString(
                string: checklistTitle,
                attributes: [
                    .font: snapshot.font(for: .callout, weight: .regular),
                    .foregroundColor: DevTypeTheme.textSecondary,
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .strikethroughColor: DevTypeTheme.textSecondary
                ]
            )
            titleLabel.invalidateIntrinsicContentSize()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\r" || event.charactersIgnoringModifiers == "\u{03}" {
            performClick(nil)
            return
        }
        super.keyDown(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dtAttachFocusRing()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            dtFocusRingDidBecomeFirstResponder()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            dtFocusRingDidResignFirstResponder()
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 6)
    }

    private func updateAppearance() {
        layer?.backgroundColor = hovering
            ? DevTypeTheme.contrastOverlay(0.06).cgColor
            : NSColor.clear.cgColor
    }
}

/// Clickable Home dashboard row that opens Snippet Manager and selects the corresponding snippet.
final class HomeSnippetRowButton: NSButton {
    let snippetID: UUID
    private var hovering = false { didSet { updateAppearance() } }

    init(
        snippet: SnippetModel,
        tooltip: String,
        target: AnyObject?,
        action: Selector?
    ) {
        self.snippetID = snippet.id
        super.init(frame: .zero)
        isBordered = false
        title = ""
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        self.target = target
        self.action = action
        self.toolTip = tooltip
        layer?.cornerRadius = 6
        updateAppearance()

        let pillText = snippet.triggerKeyword.isEmpty ? snippet.displayTitle : snippet.triggerKeyword
        let pill = PillBadgeView(text: pillText, tint: DevTypeTheme.accent, style: .micro, weight: .bold, family: .monospaced)
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.dtSetAccessibilityElement(false)

        let titleLabel = DevTypeTheme.makeLabel(
            snippet.displayTitle,
            style: .caption, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.dtSetAccessibilityElement(false)

        let chevron = NSImageView(
            image: DevTypeTheme.tintedSymbol("chevron.right", size: 10, weight: .semibold, color: DevTypeTheme.textTertiary) ?? NSImage()
        )
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.dtSetAccessibilityElement(false)

        addSubview(pill)
        addSubview(titleLabel)
        addSubview(chevron)

        NSLayoutConstraint.activate([
            pill.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            pill.centerYAnchor.constraint(equalTo: centerYAnchor),
            pill.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 3),
            pill.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -3),

            titleLabel.leadingAnchor.constraint(equalTo: pill.trailingAnchor, constant: 6),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -6),

            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 8),
            chevron.heightAnchor.constraint(equalToConstant: 10),

            heightAnchor.constraint(greaterThanOrEqualToConstant: 24)
        ])

        setAccessibilityRole(.button)
        let axLabel = snippet.triggerKeyword.isEmpty
            ? snippet.displayTitle
            : "\(snippet.triggerKeyword), \(snippet.displayTitle)"
        setAccessibilityLabel(axLabel)
        setAccessibilityHelp(tooltip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dtAttachFocusRing()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            dtFocusRingDidBecomeFirstResponder()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            dtFocusRingDidResignFirstResponder()
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 6)
    }

    private func updateAppearance() {
        layer?.backgroundColor = hovering
            ? DevTypeTheme.contrastOverlay(0.08).cgColor
            : NSColor.clear.cgColor
    }
}

/// Interactive wrapper around `PillBadgeView` so the AI shortcut badge launches the Home
/// sandbox transform on click while keeping its embedded shortcut label intact.
final class HomeShortcutPillButton: NSButton {
    private final class FocusRingOverlayView: NSView {
        weak var owner: NSView?
        private let focusRing: DevTypeFocusRing

        init(focusRing: DevTypeFocusRing) {
            self.focusRing = focusRing
            super.init(frame: .zero)
            wantsLayer = true
            translatesAutoresizingMaskIntoConstraints = false
            dtSetAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var isOpaque: Bool { false }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard let owner else { return }
            DevTypeTheme.drawFocusRing(for: owner, in: bounds, cornerRadius: nil, policy: focusRing)
        }
    }

    private var hovering = false { didSet { updateAppearance() } }
    private let focusRing: DevTypeFocusRing
    private let focusRingOverlay: FocusRingOverlayView

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }

    override var needsDisplay: Bool {
        didSet {
            if needsDisplay {
                focusRingOverlay.needsDisplay = true
            }
        }
    }

    init(
        pill: PillBadgeView,
        tooltip: String,
        target: AnyObject?,
        action: Selector?
    ) {
        let focusRing = DevTypeFocusRing()
        self.focusRing = focusRing
        self.focusRingOverlay = FocusRingOverlayView(focusRing: focusRing)
        super.init(frame: .zero)
        focusRingOverlay.owner = self
        isBordered = false
        title = ""
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        self.target = target
        self.action = action
        self.toolTip = tooltip
        layer?.cornerRadius = 10
        updateAppearance()

        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.dtSetAccessibilityElement(false)
        addSubview(pill)
        addSubview(focusRingOverlay)

        NSLayoutConstraint.activate([
            pill.topAnchor.constraint(equalTo: topAnchor),
            pill.bottomAnchor.constraint(equalTo: bottomAnchor),
            pill.leadingAnchor.constraint(equalTo: leadingAnchor),
            pill.trailingAnchor.constraint(equalTo: trailingAnchor),

            focusRingOverlay.topAnchor.constraint(equalTo: topAnchor),
            focusRingOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),
            focusRingOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            focusRingOverlay.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])

        setAccessibilityRole(.button)
        setAccessibilityHelp(tooltip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            focusRing.didBecomeFirstResponder(in: self)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            focusRing.didResignFirstResponder(in: self)
        }
        return resigned
    }

    private func updateAppearance() {
        layer?.backgroundColor = hovering
            ? DevTypeTheme.contrastOverlay(0.10).cgColor
            : NSColor.clear.cgColor
    }
}
