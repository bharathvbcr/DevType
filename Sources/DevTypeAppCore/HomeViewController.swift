import AppKit
import ExpanderEngine

/// §1: First-class Home / Getting Started surface.
///
/// Gives users an immediate landing dashboard after onboarding:
/// engine status & quick controls, new snippet / template affordances,
/// active hotkeys summary, recent & top-used snippets, live test field,
/// and health warnings.
final class HomeViewController: NSViewController {
    private let loc = LocalizationManager.shared
    private let store: SnippetStore
    private let checklistStore: OnboardingChecklistStore
    private let engine: EventTapEngine
    private let resumeTap: () -> Void
    private let openSnippetManager: () -> Void
    private let openSnippetFilter: (SnippetFilterChip) -> Void
    private let openSnippet: (UUID) -> Void
    private let openSecretManager: () -> Void
    private let aiAvailabilityProvider: () -> AIModelAvailability
    private let biometricAvailabilityProvider: () -> BiometricGate.Availability
    private let requireBiometryProvider: (BiometricGate.Availability) -> Bool
    private let launchAISandbox: ((String, @escaping (String) -> Void) -> Void)?
    private let permissionSnapshotProvider: () -> PermissionSnapshot
    private let isTapRunningProvider: (() -> Bool)?
    private let openPermissionRecovery: () -> Void
    private weak var hotkeyManager: HotkeyManager?

    // UI Elements
    private var gettingStartedCard: NSView?
    private let checklistProgressPill = PillBadgeView(text: "", tint: DevTypeTheme.accent)
    private let checklistRowsStack = NSStackView()
    private let statusPill = PillBadgeView(text: "", tint: DevTypeTheme.statusGreen, showsDot: true)
    private let statusActionBtn = CapsuleButton(title: "", style: .secondary)
    private let scratchHintLabel = DevTypeTheme.makeLabel("", font: DevTypeTheme.font(11), color: DevTypeTheme.textSecondary, wrapping: true)
    private let starterChipsStack = NSStackView()
    private let scratchField = NSTextField()
    private let scratchRecoveryBtn = CapsuleButton(title: "", style: .secondary)
    private var selectedStarterTrigger: String?
    private var isLiveExpansionReady = false
    private var currentTapRunning: Bool {
        isTapRunningProvider?() ?? engine.isTapRunning
    }
    private let topStack = NSStackView()
    private let recentStack = NSStackView()
    private let warningBanner = HomeInteractiveBannerButton()
    private let warningLabel = DevTypeTheme.makeLabel("", font: DevTypeTheme.font(11.5), color: DevTypeTheme.statusOrange, wrapping: true)
    private lazy var warningResolveBtn = CapsuleButton(
        title: loc.s("stats.insight.conflicts.action"),
        style: .secondary,
        target: self,
        action: #selector(resolveConflictsTapped)
    )
    private let searchShortcutPill = PillBadgeView(
        text: HotkeyPreferences.inlineSearchShortcut.keyCaps.joined(separator: " "),
        tint: DevTypeTheme.accent
    )
    private let aiShortcutPill = PillBadgeView(
        text: HotkeyPreferences.aiPaletteShortcut.keyCaps.joined(separator: " "),
        tint: DevTypeTheme.accent
    )
    private var aiShortcutButton: HomeShortcutPillButton?
    private let voiceShortcutPill = PillBadgeView(
        text: HotkeyPreferences.voiceShortcut.keyCaps.joined(separator: " "),
        tint: DevTypeTheme.accent
    )

    private var statusObserver: NSObjectProtocol?
    private var checklistObserver: NSObjectProtocol?
    private var isRefreshingChecklist = false

    init(
        store: SnippetStore = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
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
        openSecretManager: @escaping () -> Void = {
            (NSApp.delegate as? AppDelegate)?.openSecretManager(nil)
        },
        aiAvailabilityProvider: @escaping () -> AIModelAvailability = {
            AITextTransformSupport.availability
        },
        biometricAvailabilityProvider: @escaping () -> BiometricGate.Availability = {
            BiometricGate.shared.availability()
        },
        requireBiometryProvider: @escaping (BiometricGate.Availability) -> Bool = { availability in
            SecretPreferences.requireBiometry(availability: availability)
        },
        launchAISandbox: ((String, @escaping (String) -> Void) -> Void)? = nil,
        permissionSnapshotProvider: @escaping () -> PermissionSnapshot = {
            PermissionProbe().snapshot()
        },
        isTapRunningProvider: (() -> Bool)? = nil,
        openPermissionRecovery: @escaping () -> Void = {
            (NSApp.delegate as? AppDelegate)?.openPermissionRecovery(nil)
        }
    ) {
        self.store = store
        self.checklistStore = checklistStore
        self.hotkeyManager = hotkeyManager
        self.engine = engine
        self.resumeTap = resumeTap
        self.openSnippetManager = openSnippetManager
        self.openSnippetFilter = openSnippetFilter
        self.openSnippet = openSnippet
        self.openSecretManager = openSecretManager
        self.aiAvailabilityProvider = aiAvailabilityProvider
        self.biometricAvailabilityProvider = biometricAvailabilityProvider
        self.requireBiometryProvider = requireBiometryProvider
        self.launchAISandbox = launchAISandbox
        self.permissionSnapshotProvider = permissionSnapshotProvider
        self.isTapRunningProvider = isTapRunningProvider
        self.openPermissionRecovery = openPermissionRecovery
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let statusObserver { NotificationCenter.default.removeObserver(statusObserver) }
        if let checklistObserver { NotificationCenter.default.removeObserver(checklistObserver) }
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
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(mainStack)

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
        statusObserver = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
        checklistObserver = NotificationCenter.default.addObserver(
            forName: OnboardingChecklistStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshChecklist()
        }
    }

    // MARK: - Cards Construction

    private func makeGettingStartedCard() -> NSView {
        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.08))
        card.translatesAutoresizingMaskIntoConstraints = false
        let content = card.contentView

        let title = DevTypeTheme.makeLabel(
            loc.s("home.checklist.title"),
            font: DevTypeTheme.font(13, .semibold),
            color: DevTypeTheme.textPrimary
        )

        let dismissBtn = NSButton(
            title: loc.s("home.checklist.dismiss"),
            target: self,
            action: #selector(dismissChecklistTapped)
        )
        dismissBtn.isBordered = false
        dismissBtn.font = DevTypeTheme.font(11.5, .medium)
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

        checklistRowsStack.orientation = .vertical
        checklistRowsStack.alignment = .leading
        checklistRowsStack.spacing = 0
        checklistRowsStack.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(headerRow)
        content.addSubview(checklistRowsStack)

        NSLayoutConstraint.activate([
            headerRow.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            headerRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            headerRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),

            checklistRowsStack.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 8),
            checklistRowsStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            checklistRowsStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            checklistRowsStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10)
        ])

        return card
    }

    private func makeStatusCard() -> NSView {
        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.04))
        card.translatesAutoresizingMaskIntoConstraints = false
        let content = card.contentView

        let title = DevTypeTheme.makeLabel(
            loc.s("home.status.title"),
            font: DevTypeTheme.font(13, .semibold),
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
        warningBanner.target = self
        warningBanner.action = #selector(warningBannerTapped)
        warningBanner.toolTip = loc.s("home.conflicts.tooltip")
        warningBanner.setAccessibilityRole(.button)
        warningBanner.setAccessibilityHelp(loc.s("home.conflicts.tooltip"))

        let icon = NSImageView(image: DevTypeTheme.tintedSymbol("exclamationmark.triangle.fill", size: 14, color: DevTypeTheme.statusOrange) ?? NSImage())
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setAccessibilityElement(false)

        warningLabel.translatesAutoresizingMaskIntoConstraints = false
        warningLabel.setAccessibilityElement(false)
        warningResolveBtn.controlSize = .small
        warningResolveBtn.translatesAutoresizingMaskIntoConstraints = false

        let chevron = NSImageView(
            image: DevTypeTheme.tintedSymbol("chevron.right", size: 11, weight: .semibold, color: DevTypeTheme.statusOrange) ?? NSImage()
        )
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.setAccessibilityElement(false)

        // The whole banner opens the Conflicts filter (PR #58); the Resolve button inside it
        // opens the resolver sheet directly (PR #65). HomeInteractiveBannerButton.hitTest
        // forwards clicks on embedded controls so the button keeps working.
        warningBanner.addSubview(icon)
        warningBanner.addSubview(warningLabel)
        warningBanner.addSubview(warningResolveBtn)
        warningBanner.addSubview(chevron)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: warningBanner.leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: warningBanner.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),

            warningLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            warningLabel.trailingAnchor.constraint(lessThanOrEqualTo: warningResolveBtn.leadingAnchor, constant: -10),
            warningLabel.topAnchor.constraint(equalTo: warningBanner.topAnchor, constant: 8),
            warningLabel.bottomAnchor.constraint(equalTo: warningBanner.bottomAnchor, constant: -8),

            warningResolveBtn.trailingAnchor.constraint(equalTo: chevron.leadingAnchor, constant: -10),
            warningResolveBtn.centerYAnchor.constraint(equalTo: warningBanner.centerYAnchor),
            warningResolveBtn.topAnchor.constraint(greaterThanOrEqualTo: warningBanner.topAnchor, constant: 6),
            warningResolveBtn.bottomAnchor.constraint(lessThanOrEqualTo: warningBanner.bottomAnchor, constant: -6),

            chevron.trailingAnchor.constraint(equalTo: warningBanner.trailingAnchor, constant: -12),
            chevron.centerYAnchor.constraint(equalTo: warningBanner.centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 10),
            chevron.heightAnchor.constraint(equalToConstant: 12)
        ])
    }

    private func makeQuickActionsCard() -> NSView {
        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.04))
        card.translatesAutoresizingMaskIntoConstraints = false
        let content = card.contentView

        let title = DevTypeTheme.makeLabel(
            loc.s("home.quickActions.title"),
            font: DevTypeTheme.font(13, .semibold),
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
            action: #selector(importTapped)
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
            font: DevTypeTheme.font(13, .semibold),
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false

        scratchHintLabel.stringValue = loc.s("home.try.hint")
        scratchHintLabel.translatesAutoresizingMaskIntoConstraints = false

        starterChipsStack.orientation = .horizontal
        starterChipsStack.alignment = .centerY
        starterChipsStack.spacing = 6
        starterChipsStack.translatesAutoresizingMaskIntoConstraints = false

        scratchField.placeholderString = loc.s("home.try.placeholder")
        scratchField.font = DevTypeTheme.mono(13)
        scratchField.translatesAutoresizingMaskIntoConstraints = false
        scratchField.focusRingType = .exterior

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
            font: DevTypeTheme.font(13, .semibold),
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false

        let searchLabel = DevTypeTheme.makeLabel(loc.s("home.hotkeys.search"), font: DevTypeTheme.font(12), color: DevTypeTheme.textSecondary)
        let searchStack = NSStackView(views: [searchShortcutPill, searchLabel])
        searchStack.orientation = .horizontal
        searchStack.spacing = 6

        let aiLabel = DevTypeTheme.makeLabel(loc.s("home.hotkeys.ai"), font: DevTypeTheme.font(12), color: DevTypeTheme.textSecondary)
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

        let voiceLabel = DevTypeTheme.makeLabel(loc.s("home.hotkeys.dictation"), font: DevTypeTheme.font(12), color: DevTypeTheme.textSecondary)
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
            font: DevTypeTheme.font(13, .semibold),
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
            font: DevTypeTheme.font(13, .semibold),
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

    @objc private func statusActionTapped() {
        let snapshot = permissionSnapshotProvider()
        let tapRunning = currentTapRunning
        if !engine.isEnabled {
            engine.isEnabled = true
            if !tapRunning {
                if snapshot.blocksDefaultEventTap {
                    openPermissionRecovery()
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
            openPermissionRecovery()
        } else {
            engine.isEnabled = false
            DevTypeAccessibility.announce(loc.s("home.status.paused"))
        }
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        refresh()
    }

    @objc private func clearScratchpad() {
        scratchField.stringValue = ""
        if isLiveExpansionReady {
            view.window?.makeFirstResponder(scratchField)
        }
    }

    @objc private func dismissChecklistTapped() {
        checklistStore.dismiss()
        refreshChecklist()
        DevTypeAccessibility.announce(loc.s("home.checklist.dismiss"))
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
                    openPermissionRecovery()
                } else {
                    resumeTap()
                }
            }
            NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
            refresh()
            return
        }
        if snapshot.blocksDefaultEventTap {
            openPermissionRecovery()
        } else if !currentTapRunning {
            resumeTap()
        }
        refresh()
    }

    @objc private func openSearchPaletteTapped() {
        (NSApp.delegate as? AppDelegate)?.toggleInlineSearch(nil)
    }

    @objc private func tryAISandboxTapped() {
        let trimmed = scratchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let inputText: String
        if trimmed.isEmpty {
            let sample = loc.s("home.try.aiSample")
            scratchField.stringValue = sample
            inputText = sample
        } else {
            inputText = scratchField.stringValue
        }
        view.window?.makeFirstResponder(scratchField)

        let applyResult: (String) -> Void = { [weak self] transformed in
            guard let self else { return }
            self.scratchField.stringValue = transformed
            self.view.window?.makeFirstResponder(self.scratchField)
            self.checklistStore.markAITransformCompleted()
            self.refreshChecklist()
        }

        if let launchAISandbox {
            launchAISandbox(inputText, applyResult)
        } else {
            AITransformFlow.presentFromSandbox(
                input: inputText,
                loc: loc,
                checklistStore: checklistStore,
                onComplete: applyResult
            )
        }
    }

    @objc private func openSecretVaultTapped() {
        openSecretManager()
    }

    @objc private func starterChipTapped(_ sender: StarterTriggerChipButton) {
        guard isLiveExpansionReady else { return }
        selectedStarterTrigger = sender.snippet.triggerKeyword
        for case let chip as StarterTriggerChipButton in starterChipsStack.arrangedSubviews {
            chip.isChipSelected = (chip.snippet.triggerKeyword == selectedStarterTrigger)
        }
        scratchField.placeholderString = loc.s("home.try.placeholder.single", sender.snippet.triggerKeyword)
        view.window?.makeFirstResponder(scratchField)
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
        SnippetTemplatePanel.present(from: view.window) { [weak self] template in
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

    @objc private func importTapped() {
        SnippetImportFlow.present(from: view.window, store: store) { [weak self] in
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
        let snapshot = permissionSnapshotProvider()
        let tapRunning = currentTapRunning
        let liveExpansionReady = snapshot.canListenTap && tapRunning && engine.isEnabled
        isLiveExpansionReady = liveExpansionReady

        refreshChecklist(liveListeningActive: liveExpansionReady)
        refreshStarterTriggerChips(liveListeningActive: liveExpansionReady)
        refreshShortcutPresentation()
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
            statusActionBtn.title = loc.s("home.action.fixPermissions")
        case .paused:
            statusPill.update(text: loc.s("home.status.paused"), tint: DevTypeTheme.statusOrange)
            statusActionBtn.title = loc.s("home.action.resume")
        case .secure:
            statusPill.update(text: loc.s("home.status.secureInput"), tint: DevTypeTheme.statusOrange)
            statusActionBtn.title = loc.s("home.action.pause")
        case .active:
            statusPill.update(text: loc.s("home.status.active"), tint: DevTypeTheme.statusGreen)
            statusActionBtn.title = loc.s("home.action.pause")
        }

        // Conflicts and health
        let conflicts = TriggerConflictsCache.shared.conflicts(in: store)
        if !conflicts.isEmpty {
            let message = loc.s("stats.insight.conflicts.desc", conflicts.count)
            warningBanner.isHidden = false
            warningLabel.stringValue = message
            warningBanner.setAccessibilityLabel(message)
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

    private func refreshChecklist(liveListeningActive: Bool? = nil) {
        guard !isRefreshingChecklist else { return }
        isRefreshingChecklist = true
        defer { isRefreshingChecklist = false }

        if !checklistStore.isSecretVaultConfigured && !store.loadSecrets().isEmpty {
            checklistStore.markSecretVaultConfigured()
        }
        let shouldShow = checklistStore.shouldShowChecklist
        gettingStartedCard?.isHidden = !shouldShow
        guard shouldShow else { return }
        let isActive = liveListeningActive ?? isLiveExpansionReady

        let completed = checklistStore.completedCount
        let total = OnboardingChecklistStore.totalMilestoneCount
        checklistProgressPill.update(
            text: loc.s("home.checklist.progress", completed, total),
            tint: completed >= total ? DevTypeTheme.statusGreen : DevTypeTheme.accent
        )

        checklistRowsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        let expansionDone = checklistStore.isLiveExpansionCompleted
        let expansionSubtitle = (expansionDone && checklistStore.isLiveExpansionCompletedInSetup)
            ? loc.s("home.checklist.completedInSetup")
            : nil
        let expansionRow = makeChecklistRow(
            title: loc.s("home.checklist.step.expand"),
            subtitle: expansionSubtitle,
            completed: expansionDone,
            actionButton: expansionDone
                ? nil
                : CapsuleButton(
                    title: isActive
                        ? loc.s("home.checklist.action.tryNow")
                        : loc.s("home.try.action.enableListening"),
                    style: .secondary,
                    target: self,
                    action: #selector(focusScratchpadMilestoneTapped)
                ),
            rowAction: #selector(focusScratchpadMilestoneTapped)
        )

        let snippetDone = checklistStore.isCustomSnippetCreated
        let snippetRow = makeChecklistRow(
            title: loc.s("home.checklist.step.createSnippet"),
            subtitle: nil,
            completed: snippetDone,
            actionButton: snippetDone
                ? nil
                : CapsuleButton(
                    title: loc.s("home.quickActions.newSnippet"),
                    style: .primary,
                    target: self,
                    action: #selector(newSnippetTapped)
                ),
            rowAction: #selector(newSnippetTapped)
        )

        let paletteDone = checklistStore.isSearchPaletteOpened
        let shortcutText = HotkeyPreferences.inlineSearchShortcut.keyCaps.joined(separator: " ")
        let paletteActionButton: NSButton?
        if paletteDone {
            paletteActionButton = nil
        } else {
            let btn = CapsuleButton(
                title: shortcutText,
                style: .secondary,
                target: self,
                action: #selector(openSearchPaletteTapped)
            )
            btn.font = DevTypeTheme.mono(11, .medium)
            btn.setAccessibilityLabel("\(loc.s("home.checklist.step.searchPalette")) (\(shortcutText))")
            paletteActionButton = btn
        }
        let paletteRow = makeChecklistRow(
            title: loc.s("home.checklist.step.searchPalette"),
            subtitle: nil,
            completed: paletteDone,
            actionButton: paletteActionButton,
            rowAction: #selector(openSearchPaletteTapped)
        )

        let aiDone = checklistStore.isAITransformCompleted
        let aiActionButton: NSButton?
        if aiDone {
            aiActionButton = nil
        } else {
            let btn = CapsuleButton(
                title: loc.s("home.checklist.action.tryNow"),
                style: .secondary,
                target: self,
                action: #selector(tryAISandboxTapped)
            )
            btn.identifier = NSUserInterfaceItemIdentifier("home.checklist.action.aiTransform")
            aiActionButton = btn
        }
        let aiRow = makeChecklistRow(
            title: loc.s("home.checklist.step.aiTransform"),
            subtitle: nil,
            detailSubtitle: aiReadinessSubtitle(),
            completed: aiDone,
            actionButton: aiActionButton,
            rowAction: #selector(tryAISandboxTapped)
        )

        let vaultDone = checklistStore.isSecretVaultConfigured
        let vaultActionButton: NSButton?
        if vaultDone {
            vaultActionButton = nil
        } else {
            let btn = CapsuleButton(
                title: loc.s("home.checklist.action.setUp"),
                style: .secondary,
                target: self,
                action: #selector(openSecretVaultTapped)
            )
            btn.identifier = NSUserInterfaceItemIdentifier("home.checklist.action.secretVault")
            vaultActionButton = btn
        }
        let vaultRow = makeChecklistRow(
            title: loc.s("home.checklist.step.secretVault"),
            subtitle: nil,
            detailSubtitle: vaultReadinessSubtitle(),
            completed: vaultDone,
            actionButton: vaultActionButton,
            rowAction: #selector(openSecretVaultTapped)
        )

        let rows = [expansionRow, snippetRow, paletteRow, aiRow, vaultRow]
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let divider = NSView()
                divider.wantsLayer = true
                divider.layer?.backgroundColor = DevTypeTheme.hairline.cgColor
                divider.translatesAutoresizingMaskIntoConstraints = false
                checklistRowsStack.addArrangedSubview(divider)
                NSLayoutConstraint.activate([
                    divider.widthAnchor.constraint(equalTo: checklistRowsStack.widthAnchor),
                    divider.heightAnchor.constraint(equalToConstant: 1)
                ])
            }
            checklistRowsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: checklistRowsStack.widthAnchor).isActive = true
        }
    }

    private func aiReadinessSubtitle() -> String {
        switch aiAvailabilityProvider() {
        case .available:
            return loc.s("home.checklist.ai.status.ready")
        case .unavailable(.unsupportedOS):
            return loc.s("home.checklist.ai.status.requiresMacOS26")
        case .unavailable(let reason):
            return loc.s(
                "home.checklist.ai.status.localOnly",
                AITransformFlow.localizedAvailability(reason, loc: loc)
            )
        }
    }

    private func vaultReadinessSubtitle() -> String {
        let availability = biometricAvailabilityProvider()
        let required = requireBiometryProvider(availability)
        switch availability {
        case .biometry(let name):
            return required
                ? loc.s("home.checklist.vault.status.biometryEnabled", name)
                : loc.s("home.checklist.vault.status.biometryDisabled", name)
        case .passwordOnly:
            return loc.s(
                required
                    ? "home.checklist.vault.status.passwordEnabled"
                    : "home.checklist.vault.status.passwordDisabled"
            )
        case .unavailable:
            return loc.s("home.checklist.vault.status.unavailable")
        }
    }

    private func makeChecklistRow(
        title: String,
        subtitle: String?,
        detailSubtitle: String? = nil,
        completed: Bool,
        actionButton: NSButton?,
        rowAction: Selector
    ) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let symbolName = completed ? "checkmark.circle.fill" : "circle"
        let symbolColor = completed ? DevTypeTheme.statusGreen : DevTypeTheme.textTertiary
        let icon = NSImageView(
            image: DevTypeTheme.tintedSymbol(symbolName, size: 16, weight: .medium, color: symbolColor) ?? NSImage()
        )
        icon.translatesAutoresizingMaskIntoConstraints = false

        let titleButton = NSButton(title: title, target: self, action: rowAction)
        titleButton.isBordered = false
        titleButton.alignment = .left
        titleButton.translatesAutoresizingMaskIntoConstraints = false
        titleButton.setAccessibilityRole(.button)
        titleButton.setAccessibilityLabel(title)

        var attrs: [NSAttributedString.Key: Any] = [
            .font: DevTypeTheme.font(12.5, completed ? .regular : .medium),
            .foregroundColor: completed ? DevTypeTheme.textSecondary : DevTypeTheme.textPrimary
        ]
        if completed {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            attrs[.strikethroughColor] = DevTypeTheme.textSecondary
        }
        titleButton.attributedTitle = NSAttributedString(string: title, attributes: attrs)

        let titleLine = NSStackView(views: [titleButton])
        titleLine.orientation = .horizontal
        titleLine.alignment = .centerY
        titleLine.spacing = 6
        titleLine.translatesAutoresizingMaskIntoConstraints = false

        if let subtitle, !subtitle.isEmpty {
            let subLabel = DevTypeTheme.makeLabel(
                subtitle,
                font: DevTypeTheme.font(11.5),
                color: DevTypeTheme.textTertiary
            )
            titleLine.addArrangedSubview(subLabel)
        }

        let textContent: NSView
        if let detailSubtitle, !detailSubtitle.isEmpty {
            let detailLabel = DevTypeTheme.makeLabel(
                detailSubtitle,
                font: DevTypeTheme.font(11),
                color: DevTypeTheme.textSecondary,
                wrapping: true
            )
            detailLabel.translatesAutoresizingMaskIntoConstraints = false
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

        row.addSubview(leftStack)

        var constraints: [NSLayoutConstraint] = [
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            leftStack.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            leftStack.topAnchor.constraint(equalTo: row.topAnchor, constant: 7),
            leftStack.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -7)
        ]

        if let actionButton {
            actionButton.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(actionButton)
            constraints.append(contentsOf: [
                actionButton.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                actionButton.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                leftStack.trailingAnchor.constraint(lessThanOrEqualTo: actionButton.leadingAnchor, constant: -10)
            ])
        } else {
            constraints.append(
                leftStack.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor)
            )
        }

        NSLayoutConstraint.activate(constraints)
        return row
    }

    private func refreshStarterTriggerChips(liveListeningActive: Bool) {
        let starters = StarterTriggers.select(from: store.loadSnippets(), limit: 4)
        starterChipsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        if let selected = selectedStarterTrigger,
           !starters.contains(where: { $0.triggerKeyword == selected }) {
            selectedStarterTrigger = nil
        }

        for snippet in starters {
            let chip = StarterTriggerChipButton(
                snippet: snippet,
                target: self,
                action: #selector(starterChipTapped(_:))
            )
            chip.isEnabled = liveListeningActive
            chip.isChipSelected = liveListeningActive && (snippet.triggerKeyword == selectedStarterTrigger)
            starterChipsStack.addArrangedSubview(chip)
        }

        starterChipsStack.isHidden = starters.isEmpty
        scratchField.isEnabled = liveListeningActive
        scratchRecoveryBtn.title = loc.s("home.try.action.enableListening")
        scratchRecoveryBtn.isHidden = liveListeningActive

        if !liveListeningActive {
            scratchHintLabel.stringValue = loc.s("home.try.hint.inactive")
            scratchHintLabel.textColor = DevTypeTheme.statusOrange
            scratchField.placeholderString = loc.s("home.try.placeholder.inactive")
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
    }

    private func refreshShortcutPresentation() {
        let tint = HotkeyPreferences.shortcutsDisabled
            ? DevTypeTheme.textTertiary
            : DevTypeTheme.accent
        searchShortcutPill.update(
            text: HotkeyPreferences.inlineSearchShortcut.keyCaps.joined(separator: " "),
            tint: tint
        )
        let aiShortcutText = HotkeyPreferences.aiPaletteShortcut.keyCaps.joined(separator: " ")
        aiShortcutPill.update(
            text: aiShortcutText,
            tint: tint
        )
        aiShortcutButton?.setAccessibilityLabel("\(loc.s("home.hotkeys.ai")) (\(aiShortcutText))")
        voiceShortcutPill.update(
            text: HotkeyPreferences.voiceShortcut.keyCaps.joined(separator: " "),
            tint: tint
        )
    }

    private func populateSnippetsList(
        _ stack: NSStackView,
        snippets: [SnippetModel],
        emptyMessage: String
    ) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if snippets.isEmpty {
            let empty = DevTypeTheme.makeLabel(
                emptyMessage,
                font: DevTypeTheme.font(11.5),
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
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }
}

/// Interactive warning banner that routes directly to Snippet Manager filtered to conflicts.
final class HomeInteractiveBannerButton: NSButton {
    private var hovering = false { didSet { updateAppearance() } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        wantsLayer = true
        focusRingType = .none
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        // Let embedded controls (the Resolve button) take their own clicks; everything
        // else in the banner routes to the banner's own action.
        if let hit = super.hitTest(point), hit !== self, hit is NSControl, !(hit is NSImageView) {
            return hit
        }
        return self
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // statusOrange is a dynamic colour; re-resolve the layer colours for Light/Dark.
        updateAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    private func updateAppearance() {
        layer?.backgroundColor = DevTypeTheme.statusOrange
            .withAlphaComponent(hovering ? 0.20 : 0.12)
            .cgColor
        layer?.borderColor = DevTypeTheme.statusOrange
            .withAlphaComponent(hovering ? 0.50 : 0.30)
            .cgColor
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
        let pill = PillBadgeView(text: pillText, tint: DevTypeTheme.accent, font: DevTypeTheme.mono(10.5, .bold))
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.setAccessibilityElement(false)

        let titleLabel = DevTypeTheme.makeLabel(
            snippet.displayTitle,
            font: DevTypeTheme.font(11.5, .medium),
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setAccessibilityElement(false)

        let chevron = NSImageView(
            image: DevTypeTheme.tintedSymbol("chevron.right", size: 10, weight: .semibold, color: DevTypeTheme.textTertiary) ?? NSImage()
        )
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.setAccessibilityElement(false)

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

    private func updateAppearance() {
        layer?.backgroundColor = hovering
            ? DevTypeTheme.contrastOverlay(0.08).cgColor
            : NSColor.clear.cgColor
    }
}

/// Interactive wrapper around `PillBadgeView` so the AI shortcut badge launches the Home
/// sandbox transform on click while keeping its embedded shortcut label intact.
final class HomeShortcutPillButton: NSButton {
    private var hovering = false { didSet { updateAppearance() } }

    init(
        pill: PillBadgeView,
        tooltip: String,
        target: AnyObject?,
        action: Selector?
    ) {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        wantsLayer = true
        focusRingType = .exterior
        translatesAutoresizingMaskIntoConstraints = false
        self.target = target
        self.action = action
        self.toolTip = tooltip
        layer?.cornerRadius = 10
        updateAppearance()

        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.setAccessibilityElement(false)
        addSubview(pill)

        NSLayoutConstraint.activate([
            pill.topAnchor.constraint(equalTo: topAnchor),
            pill.bottomAnchor.constraint(equalTo: bottomAnchor),
            pill.leadingAnchor.constraint(equalTo: leadingAnchor),
            pill.trailingAnchor.constraint(equalTo: trailingAnchor)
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

    private func updateAppearance() {
        layer?.backgroundColor = hovering
            ? DevTypeTheme.contrastOverlay(0.10).cgColor
            : NSColor.clear.cgColor
    }
}
