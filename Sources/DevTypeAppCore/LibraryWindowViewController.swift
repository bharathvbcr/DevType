import AppKit
import ExpanderEngine

/// Top-level segments hosted inside the unified Library window (`DevTypeSnippetManagerWindow`).
enum LibraryTab: Int, CaseIterable, Equatable {
    case snippets = 0
    case secrets = 1
    case stats = 2

    var localizationKey: String {
        switch self {
        case .snippets: return "library.tab.snippets"
        case .secrets: return "library.tab.secrets"
        case .stats: return "library.tab.stats"
        }
    }
}

/// Transient Library UI state preserved across a runtime language rebuild across all three tabs.
struct LibraryLocalizationState: Equatable {
    let selectedTab: LibraryTab
    let snippetState: SnippetManagerLocalizationState
    let secretsSearchText: String
    let statsPeriod: StatsTimePeriod
}

/// Unified Library window host: top segmented tabs (Snippets, Secrets, Stats), a compact status
/// strip with live engine state, clickable trigger conflict alert banner, and quick create /
/// template actions.
final class LibraryWindowViewController: NSViewController {
    private let store: SnippetStore
    private let loc: LocalizationManager
    private let onCopySecret: (SecretModel) -> Void
    private let onRepairSecrets: () -> Void
    private let onOpenPreferences: () -> Void

    let snippetManager: SnippetManagerViewController
    private(set) var secretManager: SecretManagerViewController
    private(set) var statsController: StatsViewController

    private(set) var selectedTab: LibraryTab
    private let segmentedControl = NSSegmentedControl()
    private let engineStatusPill = PillBadgeView(text: "", tint: DevTypeTheme.statusGreen, showsDot: true)
    private let conflictBannerButton = NSButton()
    private let contentHost = NSView()
    private var tabViews: [LibraryTab: NSView] = [:]

    private var storeListenerToken: UUID?
    private var preferencesObserver: NSObjectProtocol?

    var snippetUndoManager: UndoManager { snippetManager.snippetUndoManager }
    var snippetUndoTarget: SnippetManagerUndoTarget { snippetManager.snippetUndoTarget }
    override var undoManager: UndoManager? { snippetManager.undoManager }

    init(
        store: SnippetStore = .shared,
        loc: LocalizationManager = .shared,
        initialTab: LibraryTab = .snippets,
        restorationState: LibraryLocalizationState? = nil,
        snippetUndoManager: UndoManager = UndoManager(),
        snippetUndoTarget: SnippetManagerUndoTarget = SnippetManagerUndoTarget(),
        onCopySecret: @escaping (SecretModel) -> Void = { _ in },
        onRepairSecrets: @escaping () -> Void = {},
        onOpenPreferences: @escaping () -> Void = {
            if let delegate = NSApp.delegate as? AppDelegate {
                delegate.openPreferences(nil, tab: .general)
            } else {
                PreferencesWindowController.shared.show(tab: .general, hotkeyManager: nil)
            }
        }
    ) {
        self.store = store
        self.loc = loc
        self.onCopySecret = onCopySecret
        self.onRepairSecrets = onRepairSecrets
        self.onOpenPreferences = onOpenPreferences
        self.selectedTab = restorationState?.selectedTab ?? initialTab

        self.snippetManager = SnippetManagerViewController(
            restorationState: restorationState?.snippetState,
            snippetUndoManager: snippetUndoManager,
            snippetUndoTarget: snippetUndoTarget,
            isEmbeddedInLibrary: true
        )
        self.secretManager = SecretManagerViewController(
            store: store,
            loc: loc,
            initialSearchText: restorationState?.secretsSearchText ?? "",
            onCopy: onCopySecret,
            onRepair: onRepairSecrets
        )
        self.statsController = StatsViewController(
            store: store,
            localization: loc,
            initialPeriod: restorationState?.statsPeriod ?? .all
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let storeListenerToken {
            store.removeListener(token: storeListenerToken)
        }
        if let preferencesObserver {
            NotificationCenter.default.removeObserver(preferencesObserver)
        }
    }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = DevTypeTheme.windowBackground.cgColor

        // MARK: Top Header Bar (below the 34pt macOS traffic-light strip)
        let headerBar = NSView()
        headerBar.translatesAutoresizingMaskIntoConstraints = false

        let logo = NSImageView()
        logo.translatesAutoresizingMaskIntoConstraints = false
        logo.image = DevTypeTheme.load3DLogoImage(size: NSSize(width: 24, height: 24))
        logo.imageScaling = .scaleProportionallyUpOrDown
        logo.wantsLayer = true
        logo.layer?.cornerRadius = 6
        logo.layer?.masksToBounds = true
        logo.layer?.borderColor = DevTypeTheme.accent.withAlphaComponent(0.4).cgColor
        logo.layer?.borderWidth = 1

        let brandLabel = DevTypeTheme.makeLabel(
            "DevType",
            font: DevTypeTheme.font(14, .bold),
            color: DevTypeTheme.textPrimary
        )
        brandLabel.translatesAutoresizingMaskIntoConstraints = false

        segmentedControl.identifier = NSUserInterfaceItemIdentifier("library.tabSegmentedControl")
        segmentedControl.segmentCount = LibraryTab.allCases.count
        segmentedControl.trackingMode = .selectOne
        segmentedControl.controlSize = .regular
        for tab in LibraryTab.allCases {
            segmentedControl.setLabel(loc.s(tab.localizationKey), forSegment: tab.rawValue)
        }
        segmentedControl.selectedSegment = selectedTab.rawValue
        segmentedControl.target = self
        segmentedControl.action = #selector(tabSegmentChanged)
        segmentedControl.translatesAutoresizingMaskIntoConstraints = false
        segmentedControl.setAccessibilityLabel(loc.s("library.tabs.accessibility"))

        let settingsButton = GlassIconButton(
            symbol: "gearshape",
            accessibilityLabel: loc.s("manager.settings"),
            target: self,
            action: #selector(openSettingsTapped)
        )
        settingsButton.toolTip = loc.s("manager.settings")

        headerBar.addSubview(logo)
        headerBar.addSubview(brandLabel)
        headerBar.addSubview(segmentedControl)
        headerBar.addSubview(settingsButton)

        let headerHairline = DevTypeTheme.makeHairline()

        // MARK: Compact Frosted Status Strip
        let statusStrip = NSView()
        statusStrip.wantsLayer = true
        statusStrip.layer?.backgroundColor = DevTypeTheme.cardBackground.cgColor
        statusStrip.translatesAutoresizingMaskIntoConstraints = false

        engineStatusPill.identifier = NSUserInterfaceItemIdentifier("library.statusStrip.enginePill")
        engineStatusPill.translatesAutoresizingMaskIntoConstraints = false

        configureConflictBannerButton()

        let quickCreateButton = SplitCapsuleButton(
            title: loc.s("manager.add"),
            symbol: "plus",
            disclosureTooltip: loc.s("manager.add.template.tooltip"),
            target: self,
            primaryAction: #selector(quickNewSnippetTapped),
            disclosureAction: #selector(quickTemplateTapped)
        )
        quickCreateButton.identifier = NSUserInterfaceItemIdentifier("library.statusStrip.quickCreate")

        statusStrip.addSubview(engineStatusPill)
        statusStrip.addSubview(conflictBannerButton)
        statusStrip.addSubview(quickCreateButton)

        let stripHairline = DevTypeTheme.makeHairline()

        // MARK: Tab Content Host
        contentHost.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(headerBar)
        root.addSubview(headerHairline)
        root.addSubview(statusStrip)
        root.addSubview(stripHairline)
        root.addSubview(contentHost)

        installChildTabs()

        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 34),
            headerBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 42),

            logo.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 16),
            logo.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            logo.widthAnchor.constraint(equalToConstant: 24),
            logo.heightAnchor.constraint(equalToConstant: 24),

            brandLabel.leadingAnchor.constraint(equalTo: logo.trailingAnchor, constant: 8),
            brandLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),

            segmentedControl.centerXAnchor.constraint(equalTo: headerBar.centerXAnchor),
            segmentedControl.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            segmentedControl.leadingAnchor.constraint(greaterThanOrEqualTo: brandLabel.trailingAnchor, constant: 12),
            segmentedControl.trailingAnchor.constraint(lessThanOrEqualTo: settingsButton.leadingAnchor, constant: -12),

            settingsButton.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -16),
            settingsButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),

            headerHairline.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            headerHairline.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerHairline.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            statusStrip.topAnchor.constraint(equalTo: headerHairline.bottomAnchor),
            statusStrip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusStrip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusStrip.heightAnchor.constraint(equalToConstant: 38),

            engineStatusPill.leadingAnchor.constraint(equalTo: statusStrip.leadingAnchor, constant: 16),
            engineStatusPill.centerYAnchor.constraint(equalTo: statusStrip.centerYAnchor),

            conflictBannerButton.centerXAnchor.constraint(equalTo: statusStrip.centerXAnchor),
            conflictBannerButton.centerYAnchor.constraint(equalTo: statusStrip.centerYAnchor),
            conflictBannerButton.leadingAnchor.constraint(greaterThanOrEqualTo: engineStatusPill.trailingAnchor, constant: 10),
            conflictBannerButton.trailingAnchor.constraint(lessThanOrEqualTo: quickCreateButton.leadingAnchor, constant: -10),
            conflictBannerButton.heightAnchor.constraint(equalToConstant: 24),

            quickCreateButton.trailingAnchor.constraint(equalTo: statusStrip.trailingAnchor, constant: -16),
            quickCreateButton.centerYAnchor.constraint(equalTo: statusStrip.centerYAnchor),

            stripHairline.topAnchor.constraint(equalTo: statusStrip.bottomAnchor),
            stripHairline.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stripHairline.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            contentHost.topAnchor.constraint(equalTo: stripHairline.bottomAnchor),
            contentHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        applySelectedTab(selectedTab)
        refreshStatusStrip()

        storeListenerToken = store.addGroupListener { [weak self] _ in
            DispatchQueue.main.async { self?.refreshConflictBanner() }
        }
        preferencesObserver = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshStatusStrip()
        }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refreshStatusStrip()
    }

    // MARK: - Child Tab Installation

    private func installChildTabs() {
        // 1. Snippets tab
        addChild(snippetManager)
        let snippetsView = snippetManager.view
        snippetsView.translatesAutoresizingMaskIntoConstraints = false
        pinTabView(snippetsView, for: .snippets)

        // 2. Secrets tab — embeds SecretManagerViewController directly so masking guarantees stay intact.
        addChild(secretManager)
        let secretsView = secretManager.view
        secretsView.translatesAutoresizingMaskIntoConstraints = false
        pinTabView(secretsView, for: .secrets)

        // 3. Stats tab — wrapped in a flipped NSScrollView so content scrolls cleanly at 700×460.
        addChild(statsController)
        let statsScroll = NSScrollView()
        statsScroll.translatesAutoresizingMaskIntoConstraints = false
        statsScroll.hasVerticalScroller = true
        statsScroll.autohidesScrollers = true
        statsScroll.borderType = .noBorder
        statsScroll.drawsBackground = false

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        statsScroll.documentView = document

        let statsView = statsController.view
        statsView.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(statsView)

        NSLayoutConstraint.activate([
            statsView.topAnchor.constraint(equalTo: document.topAnchor, constant: 16),
            statsView.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 20),
            statsView.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -20),
            statsView.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -20),
            document.widthAnchor.constraint(equalTo: statsScroll.contentView.widthAnchor)
        ])

        pinTabView(statsScroll, for: .stats)
    }

    private func pinTabView(_ tabView: NSView, for tab: LibraryTab) {
        tabView.isHidden = tab != selectedTab
        contentHost.addSubview(tabView)
        tabViews[tab] = tabView
        NSLayoutConstraint.activate([
            tabView.topAnchor.constraint(equalTo: contentHost.topAnchor),
            tabView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            tabView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            tabView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor)
        ])
    }

    // MARK: - Conflict Banner

    private func configureConflictBannerButton() {
        conflictBannerButton.identifier = NSUserInterfaceItemIdentifier("library.statusStrip.conflictBanner")
        conflictBannerButton.translatesAutoresizingMaskIntoConstraints = false
        conflictBannerButton.isBordered = false
        conflictBannerButton.bezelStyle = .inline
        conflictBannerButton.wantsLayer = true
        conflictBannerButton.layer?.cornerRadius = 12
        conflictBannerButton.layer?.backgroundColor = DevTypeTheme.statusOrange.withAlphaComponent(0.14).cgColor
        conflictBannerButton.layer?.borderWidth = 1
        conflictBannerButton.layer?.borderColor = DevTypeTheme.statusOrange.withAlphaComponent(0.32).cgColor
        conflictBannerButton.image = DevTypeTheme.tintedSymbol(
            "exclamationmark.triangle.fill",
            size: 11,
            weight: .semibold,
            color: DevTypeTheme.statusOrange
        )
        conflictBannerButton.imagePosition = .imageLeading
        conflictBannerButton.contentTintColor = DevTypeTheme.statusOrange
        conflictBannerButton.font = DevTypeTheme.font(11, .semibold)
        conflictBannerButton.target = self
        conflictBannerButton.action = #selector(conflictBannerTapped)
        conflictBannerButton.isHidden = true
    }

    // MARK: - Navigation & State

    func select(_ tab: LibraryTab) {
        _ = view
        applySelectedTab(tab)
    }

    func showAllSnippets(filteredBy filterChip: SnippetFilterChip) {
        select(.snippets)
        snippetManager.showAllSnippets(filteredBy: filterChip)
    }

    func presentNewSnippetDraft(_ draft: SnippetModel?) {
        select(.snippets)
        snippetManager.presentNewSnippetDraft(draft)
    }

    func localizationState() -> LibraryLocalizationState {
        LibraryLocalizationState(
            selectedTab: selectedTab,
            snippetState: snippetManager.localizationState(),
            secretsSearchText: secretManager.searchText,
            statsPeriod: statsController.currentPeriod
        )
    }

    func refreshStatusStrip() {
        refreshEngineStatus()
        refreshConflictBanner()
    }

    private func applySelectedTab(_ tab: LibraryTab) {
        selectedTab = tab
        segmentedControl.selectedSegment = tab.rawValue
        for (candidate, tabView) in tabViews {
            tabView.isHidden = candidate != tab
        }
        if tab == .stats {
            statsController.refresh()
        }
    }

    private func refreshEngineStatus() {
        let snapshot = PermissionProbe().snapshot()
        let display = EngineDisplayStatus.resolve(
            snapshot: snapshot,
            isTapRunning: EventTapEngine.shared.isTapRunning,
            isEnabled: EventTapEngine.shared.isEnabled,
            isSecureInputActive: EventTapEngine.shared.isSecureInputActive,
            hasAttemptedTapStart: EventTapEngine.shared.hasAttemptedTapStart
        )
        let text: String
        let tint: NSColor
        switch display {
        case .active:
            text = loc.s("status.active")
            tint = DevTypeTheme.statusGreen
        case .secure:
            text = loc.s("status.secure")
            tint = DevTypeTheme.statusBlue
        case .paused:
            text = loc.s("status.paused")
            tint = DevTypeTheme.statusGray
        case .needsPermissions:
            text = loc.s("status.needsPermissions")
            tint = DevTypeTheme.accent
        case .tapFailed:
            text = loc.s("status.tapFailed")
            tint = DevTypeTheme.accent
        }
        engineStatusPill.update(text: text, tint: tint)
    }

    private func refreshConflictBanner() {
        let conflicts = TriggerConflictsCache.shared.conflicts(in: store)
        guard !conflicts.isEmpty else {
            conflictBannerButton.isHidden = true
            return
        }
        let label = loc.p("library.conflicts.banner", count: conflicts.count, conflicts.count)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: DevTypeTheme.font(11, .semibold),
            .foregroundColor: DevTypeTheme.statusOrange
        ]
        conflictBannerButton.attributedTitle = NSAttributedString(string: "  \(label)  ", attributes: attributes)
        conflictBannerButton.setAccessibilityLabel(label)
        conflictBannerButton.isHidden = false
    }

    // MARK: - Actions

    @objc private func tabSegmentChanged() {
        guard let tab = LibraryTab(rawValue: segmentedControl.selectedSegment) else { return }
        applySelectedTab(tab)
    }

    @objc private func openSettingsTapped() {
        onOpenPreferences()
    }

    @objc func conflictBannerTapped() {
        showAllSnippets(filteredBy: .conflicts)
    }

    @objc private func quickNewSnippetTapped() {
        select(.snippets)
        snippetManager.addSnippet()
    }

    @objc private func quickTemplateTapped() {
        select(.snippets)
        snippetManager.addSnippetFromTemplate()
    }
}
