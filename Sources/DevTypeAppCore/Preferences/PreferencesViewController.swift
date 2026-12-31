import AppKit
import ExpanderEngine

// MARK: - Preferences content

/// The Preferences tab host: sidebar, pane header, and one lazily built pane per tab.
///
/// Each tab's controls, actions and reloads belong to its own controller under `Preferences/`.
/// This controller only routes selection, reloads, the hotkey manager and the language-rebuild
/// snapshot between them.
final class PreferencesViewController: NSViewController, ThemeReactive {

    private static let baseSidebarWidth: CGFloat = 196
    private static let maxSidebarWidth: CGFloat = 256

    private let loc = LocalizationManager.shared
    private let store = SnippetStore.shared
    private let operationCenter: AsyncOperationCenter
    private var operationObserverToken: UUID?
    private var hadLocalizationBlockingOperation = false
    private let notifyBlockingOperationEnded: (() -> Void)?
    private weak var hotkeyManager: HotkeyManager?

    private(set) var navRows: [SidebarNavRow] = []
    private(set) var selectedTab: PreferencesTab = .home
    let focusManager = WindowFocusManager()
    private var panes: [PreferencesTab: NSView] = [:]
    /// Host every pane is pinned into. Retained so panes can be built on first selection
    /// rather than all at once: General, Snippets, Hotkeys, Voice (a 639-line builder), AI,
    /// Advanced and the whole `HomeViewController` used to be constructed, constrained and
    /// left resident before the window appeared, with six of seven merely `isHidden`. Most
    /// users open one pane.
    private weak var paneHostView: NSView?
    private var paneTitleLabel: NSTextField?
    private var paneSubtitleLabel: NSTextField?
    private var paneIconBadge: IconBadgeView?
    private var tabsShownAtLeastOnce: Set<PreferencesTab> = [.home]
    private var paneScrollGenerations: [PreferencesTab: Int] = [:]
    /// Glanceable engine state pinned to the bottom of the sidebar.
    private var engineStatusButton: SidebarStatusPillButton?
    private var sidebarView: NSView?
    private var sidebarWidthConstraint: NSLayoutConstraint?
    private var navScrollView: NSScrollView?
    private var sidebarHairlineView: NSView?
    private var engineCaptionLabel: NSTextField?
    private var homeViewController: HomeViewController?
    /// Panes `ensurePane` populated since the last `reloadAll()`. The pass that follows skips
    /// them: they were read moments ago, and a second read per open repeated every probe.
    private var reloadedSinceLastPass: Set<PreferencesTab> = []
    /// Counting seams for tests: how many full passes ran, and how often each pane reloaded.
    private(set) var reloadAllCount = 0
    private(set) var paneReloadCounts: [PreferencesTab: Int] = [:]

    // Tab controllers are created with the host, as their controls always were; each one's view
    // is built only when its tab is first selected.
    private let general: GeneralPreferencesViewController
    private let permissions: PermissionsPreferencesViewController
    private let snippets: SnippetsPreferencesViewController
    var snippetsPaneForTesting: SnippetsPreferencesViewController { snippets }
    private let stats = StatsPreferencesViewController()
    private let hotkeys = HotkeysPreferencesViewController()
    private let voice: VoicePreferencesViewController
    private let ai = AIPreferencesViewController()
    private let advanced: AdvancedPreferencesViewController
    private let accessibility = AccessibilityPreferencesViewController()
    private var liveStatusObserver: NSObjectProtocol?
    private var hasPendingLiveStatusRefresh = false
    /// Voice permissions as the Voice pane last showed them. Reloading that pane also re-reads the
    /// keychain and its engine readiness, so a live update does it only when these change.
    private var shownVoicePermissionSignature: String?
    /// Cleared immediately after first view load so an unsaved credential draft is not retained
    /// in a second long-lived String after it has been restored to the secure field.
    private var restorationState: PreferencesLocalizationState?

    init(
        hotkeyManager: HotkeyManager?,
        restorationState: PreferencesLocalizationState? = nil,
        onLocalizationBlockingOperationDidEnd: (() -> Void)? = nil,
        speechSynthesizer: SpeechSynthesizing = VoiceSpeechController.shared.makePreviewSynthesizer(),
        operationCenter: AsyncOperationCenter = .shared,
        vaultCoordinator: SecretVaultOperationCoordinator = .shared,
        permissions: PermissionsPreferencesViewController? = nil
    ) {
        self.operationCenter = operationCenter
        let permissions = permissions ?? PermissionsPreferencesViewController()
        self.permissions = permissions
        self.notifyBlockingOperationEnded = onLocalizationBlockingOperationDidEnd
        self.restorationState = restorationState
        self.general = GeneralPreferencesViewController(operationCenter: operationCenter)
        self.snippets = SnippetsPreferencesViewController(
            operationCenter: operationCenter,
            vaultCoordinator: vaultCoordinator
        )
        self.voice = VoicePreferencesViewController(
            operationCenter: operationCenter,
            onLocalizationBlockingOperationDidEnd: onLocalizationBlockingOperationDidEnd,
            speechSynthesizer: speechSynthesizer
        )
        self.advanced = AdvancedPreferencesViewController(operationCenter: operationCenter)
        super.init(nibName: nil, bundle: nil)
        refreshHotkeyManager(hotkeyManager)
        // Resetting the library replaces what the Snippets and Statistics tabs show.
        advanced.onLibraryReset = { [weak self] in
            self?.snippets.reload()
            self?.stats.reload()
            NotificationCenter.default.post(name: .devTypeLiveStatusChanged, object: nil)
        }
        permissions.onPermissionStateChanged = { [weak self] in self?.refreshLiveStatus() }
        hotkeys.onOpenVoiceTab = { [weak self] in
            self?.applyTabSelection(.voice, animated: true)
        }
        liveStatusObserver = NotificationCenter.default.addObserver(
            forName: .devTypeLiveStatusChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleLiveStatusRefresh()
        }
        hadLocalizationBlockingOperation = operationCenter.hasPreferencesLocalizationBlockingOperation
        operationObserverToken = operationCenter.addObserver(deliverInitial: false) { [weak self] _ in
            guard let self else { return }
            let isBlocking = self.operationCenter.hasPreferencesLocalizationBlockingOperation
            let ended = self.hadLocalizationBlockingOperation && !isBlocking
            self.hadLocalizationBlockingOperation = isBlocking
            if ended {
                self.notifyBlockingOperationEnded?()
            }
        }
    }

    deinit {
        if let operationObserverToken {
            operationCenter.removeObserver(operationObserverToken)
        }
        if let liveStatusObserver {
            NotificationCenter.default.removeObserver(liveStatusObserver)
        }
    }

    /// Re-point at the live manager. Called by `PreferencesWindowController.show`
    /// on every presentation so a window that is already open never keeps acting
    /// on the manager (or absence of one) it was created with.
    func refreshHotkeyManager(_ manager: HotkeyManager?) {
        hotkeyManager = manager
        hotkeys.hotkeyManager = manager
        voice.hotkeyManager = manager
        ai.hotkeyManager = manager
        homeViewController?.refreshHotkeyManager(manager)
    }

    var blocksLocalizationReplacement: Bool {
        voice.blocksLocalizationReplacement
            || operationCenter.hasPreferencesLocalizationBlockingOperation
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        voice.retireLiveOperations()
        permissions.stopLiveRefresh()
    }

    /// The window controller gates replacement until every view-owned operation has retired.
    /// Keep the assertion here so future replacement call sites cannot silently bypass that gate;
    /// normal window teardown still invalidates through `viewWillDisappear`.
    func prepareForLocalizationReplacement() {
        precondition(
            !blocksLocalizationReplacement,
            "Preferences localization replacement cannot detach live async operations"
        )
        voice.stopSpeechPreview()
    }

    func stopSpeechPreview() {
        voice.stopSpeechPreview()
    }

    // MARK: Layout

    override func loadView() {
        let root = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })

        // MARK: Sidebar — brand, nav rows, engine status.

        let sidebar = ThemedSurfaceView(background: { DevTypeTheme.cardBackground })
        sidebar.translatesAutoresizingMaskIntoConstraints = false

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let brand = DevTypeTheme.makeBrandHeader(
            title: "DevType",
            subtitle: "v\(version)",
            logoSize: 32
        )

        let navStack = NSStackView()
        navStack.orientation = .vertical
        navStack.alignment = .leading
        navStack.spacing = 3
        navStack.translatesAutoresizingMaskIntoConstraints = false
        navStack.setAccessibilityRole(NSAccessibility.Role.tabGroup)
        navStack.setAccessibilityLabel(loc.s("ax.preferences.tabs"))
        for (index, tab) in PreferencesTab.visibleCases.enumerated() {
            let row = SidebarNavRow(tab: tab, index: index, target: self, action: #selector(navRowTapped(_:)))
            row.isSelectedRow = tab == selectedTab
            row.onNavigate = { [weak self, weak row] direction in
                guard let self, let row else { return }
                self.navigateSidebar(from: row, direction: direction)
            }
            navRows.append(row)
            navStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: navStack.widthAnchor).isActive = true
        }

        let navScroll = NSScrollView()
        navScroll.translatesAutoresizingMaskIntoConstraints = false
        navScroll.hasVerticalScroller = true
        navScroll.hasHorizontalScroller = false
        navScroll.autohidesScrollers = true
        navScroll.borderType = .noBorder
        navScroll.drawsBackground = false

        let navDocument = FlippedView()
        navDocument.translatesAutoresizingMaskIntoConstraints = false
        navDocument.addSubview(navStack)
        navScroll.documentView = navDocument
        navScrollView = navScroll

        let sidebarHairline = DevTypeTheme.makeHairline()
        sidebarHairlineView = sidebarHairline
        let engineCaption = DevTypeTheme.makeLabel(
            loc.s("prefs.advanced.engine"),
            style: .tiny, weight: .semibold,
            color: DevTypeTheme.textTertiary
        )
        engineCaption.translatesAutoresizingMaskIntoConstraints = false
        engineCaptionLabel = engineCaption
        let statusPill = PillBadgeView(
            text: loc.s("status.active"),
            tint: DevTypeTheme.statusGreen,
            showsDot: true
        )
        let statusButton = SidebarStatusPillButton(
            pill: statusPill,
            help: loc.s("ax.preferences.engineStatus.hint"),
            target: self,
            action: #selector(engineStatusTapped)
        )
        engineStatusButton = statusButton
        sidebarView = sidebar

        sidebar.addSubview(brand)
        sidebar.addSubview(navScroll)
        sidebar.addSubview(sidebarHairline)
        sidebar.addSubview(engineCaption)
        sidebar.addSubview(statusButton)

        // MARK: Content — section title + swappable pane host.

        let separator = HairlineView(axis: .vertical)

        let content = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false

        let paneIcon = IconBadgeView(
            symbol: selectedTab.symbol,
            tint: DevTypeTheme.accent,
            size: 34,
            pointSize: 15
        )
        paneIconBadge = paneIcon

        let paneTitle = DevTypeTheme.makeLabel(
            selectedTab.title,
            style: .largeTitle, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        paneTitleLabel = paneTitle

        let paneSubtitle = DevTypeTheme.makeLabel(
            selectedTab.subtitle,
            style: .caption,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        paneSubtitleLabel = paneSubtitle

        let paneHeadingText = NSStackView(views: [paneTitle, paneSubtitle])
        paneHeadingText.orientation = .vertical
        paneHeadingText.alignment = .leading
        paneHeadingText.spacing = 2
        paneHeadingText.translatesAutoresizingMaskIntoConstraints = false

        let paneHeader = NSStackView(views: [paneIcon, paneHeadingText])
        paneHeader.orientation = .horizontal
        paneHeader.alignment = .centerY
        paneHeader.spacing = 11
        paneHeader.translatesAutoresizingMaskIntoConstraints = false
        paneHeadingText.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let paneHost = NSView()
        paneHost.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(paneHeader)
        content.addSubview(paneHost)

        paneHostView = paneHost
        // Only the pane about to be shown. The rest are built by `ensurePane(_:)` the first
        // time they are selected.
        _ = ensurePane(selectedTab)

        root.addSubview(sidebar)
        root.addSubview(separator)
        root.addSubview(content)

        let initialSidebarWidth = min(
            Self.maxSidebarWidth,
            ThemeEngine.shared.snapshot.scaled(Self.baseSidebarWidth)
        )
        let widthConstraint = sidebar.widthAnchor.constraint(equalToConstant: initialSidebarWidth)
        sidebarWidthConstraint = widthConstraint

        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            widthConstraint,

            brand.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 44),
            brand.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 16),
            brand.trailingAnchor.constraint(lessThanOrEqualTo: sidebar.trailingAnchor, constant: -12),

            navScroll.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: 20),
            navScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 10),
            navScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),
            navScroll.bottomAnchor.constraint(equalTo: sidebarHairline.topAnchor, constant: -10),

            navDocument.widthAnchor.constraint(equalTo: navScroll.contentView.widthAnchor),
            navStack.topAnchor.constraint(equalTo: navDocument.topAnchor),
            navStack.leadingAnchor.constraint(equalTo: navDocument.leadingAnchor),
            navStack.trailingAnchor.constraint(equalTo: navDocument.trailingAnchor),
            navStack.bottomAnchor.constraint(equalTo: navDocument.bottomAnchor),

            sidebarHairline.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 14),
            sidebarHairline.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -14),
            sidebarHairline.bottomAnchor.constraint(equalTo: engineCaption.topAnchor, constant: -10),

            engineCaption.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 16),
            engineCaption.trailingAnchor.constraint(lessThanOrEqualTo: sidebar.trailingAnchor, constant: -14),
            engineCaption.bottomAnchor.constraint(equalTo: statusButton.topAnchor, constant: -3),

            statusButton.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 10),
            statusButton.trailingAnchor.constraint(lessThanOrEqualTo: sidebar.trailingAnchor, constant: -10),
            statusButton.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -13),

            separator.topAnchor.constraint(equalTo: root.topAnchor),
            separator.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),

            content.topAnchor.constraint(equalTo: root.topAnchor),
            content.leadingAnchor.constraint(equalTo: separator.trailingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            paneHeader.topAnchor.constraint(equalTo: content.topAnchor, constant: 42),
            paneHeader.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            paneHeader.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),

            paneHost.topAnchor.constraint(equalTo: paneHeader.bottomAnchor, constant: 16),
            paneHost.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            paneHost.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            paneHost.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        root.onDidMoveToWindow = { [weak self] window in
            guard let self else { return }
            if let window {
                self.attachFocusManager(to: window)
            } else {
                self.focusManager.detach()
            }
        }
        view = root
        ThemeEngine.shared.register(self, applyImmediately: true)
        rebuildKeyViewLoop()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        sidebarWidthConstraint?.constant = min(
            Self.maxSidebarWidth,
            snapshot.scaled(Self.baseSidebarWidth)
        )
    }

    var sidebarViewForTesting: NSView? { sidebarView }
    var sidebarWidthConstraintForTesting: NSLayoutConstraint? { sidebarWidthConstraint }
    var navScrollViewForTesting: NSScrollView? { navScrollView }
    var sidebarHairlineForTesting: NSView? { sidebarHairlineView }
    var engineCaptionForTesting: NSTextField? { engineCaptionLabel }
    var engineStatusPillForTesting: PillBadgeView? { engineStatusButton?.pill }
    var engineStatusButtonForTesting: SidebarStatusPillButton? { engineStatusButton }
    var permissionsPaneForTesting: PermissionsPreferencesViewController { permissions }
    var voicePaneForTesting: VoicePreferencesViewController { voice }

    override func viewWillAppear() {
        super.viewWillAppear()
        if let window = view.window {
            attachFocusManager(to: window)
        }
        if selectedTab == .permissions { permissions.startLiveRefresh() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if let restorationState {
            self.restorationState = nil
            restoreLocalizationState(restorationState)
        }
    }

    func select(_ tab: PreferencesTab, voiceSection: VoicePreferencesSection? = nil) {
        let resolved = PreferencesTab.visibleCases.contains(tab) ? tab : .general
        let targetVoiceSection = resolved == .voice ? voiceSection : nil
        applyTabSelection(resolved, animated: false, voiceSection: targetVoiceSection)
    }

    @objc private func navRowTapped(_ sender: SidebarNavRow) {
        applyTabSelection(sender.tab, animated: true)
    }

    @objc private func engineStatusTapped() {
        applyTabSelection(.permissions, animated: true)
    }

    private func navigateSidebar(from row: SidebarNavRow, direction: SidebarNavDirection) {
        guard !navRows.isEmpty,
              let currentIndex = navRows.firstIndex(where: { $0 === row }) else { return }
        let targetIndex: Int
        switch direction {
        case .previous:
            targetIndex = (currentIndex - 1 + navRows.count) % navRows.count
        case .next:
            targetIndex = (currentIndex + 1) % navRows.count
        case .first:
            targetIndex = 0
        case .last:
            targetIndex = navRows.count - 1
        }
        let targetRow = navRows[targetIndex]
        applyTabSelection(targetRow.tab, animated: true)
        targetRow.scrollToVisible(targetRow.bounds)
        view.window?.makeFirstResponder(targetRow)
    }

    private func attachFocusManager(to window: NSWindow) {
        focusManager.attach(
            to: window,
            rootView: view,
            preferredInitialFirstResponder: { [weak self] in
                guard let self else { return nil }
                return self.navRows.first(where: { $0.tab == self.selectedTab }) ?? self.navRows.first
            },
            sectionsProvider: { [weak self] in
                self?.focusSections() ?? []
            }
        )
    }

    private func focusSections() -> [[NSView]] {
        let paneViews: [NSView]
        if let controller = paneController(for: selectedTab) {
            paneViews = controller.keyViewChain()
        } else if let homePane = panes[selectedTab] {
            paneViews = PreferencesPaneViewController.collectFocusableViews(in: homePane)
        } else {
            paneViews = []
        }
        let statusViews: [NSView] = engineStatusButton.map { [$0] } ?? []
        return [navRows, statusViews, paneViews]
    }

    func rebuildKeyViewLoop() {
        if let window = view.window {
            attachFocusManager(to: window)
        } else {
            KeyViewLoop.connect(focusSections().flatMap { $0 })
        }
    }

    /// Returns the pane for `tab`, building and installing it on first use.
    @discardableResult
    private func ensurePane(_ tab: PreferencesTab) -> NSView? {
        if let existing = panes[tab] { return existing }
        guard let host = paneHostView else { return nil }
        let pane = makeScrollingPane(for: tab)
        pane.isHidden = tab != selectedTab
        host.addSubview(pane)
        panes[tab] = pane
        NSLayoutConstraint.activate([
            pane.topAnchor.constraint(equalTo: host.topAnchor),
            pane.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            pane.bottomAnchor.constraint(equalTo: host.bottomAnchor)
        ])
        // A pane built after `reloadAll()` has already run would otherwise show whatever its
        // builder happened to set rather than current preferences. Populate it now — the
        // reloads are idempotent, and the Voice and AI `reload()`s already guard on their
        // view being loaded, which it is by this point.
        reload(tab)
        reloadedSinceLastPass.insert(tab)
        return pane
    }

    /// Repopulates one pane's controls from current preferences.
    private func reload(_ tab: PreferencesTab) {
        paneReloadCounts[tab, default: 0] += 1
        if tab == .home {
            homeViewController?.refresh()
        } else {
            paneController(for: tab)?.reload()
        }
    }

    /// The controller that owns `tab`'s pane. Home is the one tab without one: it embeds the
    /// standalone `HomeViewController`.
    private func paneController(for tab: PreferencesTab) -> PreferencesPaneViewController? {
        switch tab {
        case .home: return nil
        case .general: return general
        case .permissions: return permissions
        case .snippets: return snippets
        case .stats: return stats
        case .hotkeys: return hotkeys
        case .voice: return voice
        case .ai: return ai
        case .advanced: return advanced
        case .accessibility: return accessibility
        }
    }

    private func applyTabSelection(
        _ tab: PreferencesTab,
        animated: Bool,
        voiceSection: VoicePreferencesSection? = nil
    ) {
        let previousTab = selectedTab
        if previousTab == .voice, tab != .voice {
            voice.stopSpeechPreview()
        }
        if previousTab == .permissions, tab != .permissions {
            permissions.stopLiveRefresh()
        }
        let isFirstPresentation = tabsShownAtLeastOnce.insert(tab).inserted
        let wasBuilt = panes[tab] != nil
        selectedTab = tab
        // Must precede the reload/refresh calls below, which read the pane's controls.
        // Building the pane also populates it, so only an already-built pane reloads on select.
        ensurePane(tab)
        for row in navRows {
            let selected = row.tab == tab
            row.isSelectedRow = selected
            row.setAccessibilityValue(selected)
        }
        paneTitleLabel?.stringValue = tab.title
        paneSubtitleLabel?.stringValue = tab.subtitle
        paneIconBadge?.setSymbol(tab.symbol, tint: DevTypeTheme.accent)
        for (candidate, pane) in panes {
            pane.isHidden = candidate != tab
        }
        // Gentle cross-fade on the incoming pane; suppressed under Reduce Motion.
        if animated, !DevTypeAccessibility.reduceMotion, let pane = panes[tab] {
            pane.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                pane.animator().alphaValue = 1
            }
        } else {
            panes[tab]?.alphaValue = 1
        }
        // A pane populated since the last pass is only fresh for the selection that built
        // it: leaving and coming back must reload it again.
        if wasBuilt,
           previousTab != tab || !reloadedSinceLastPass.contains(tab),
           tab == .home || paneController(for: tab)?.refreshesOnSelect == true {
            reload(tab)
        }
        paneController(for: tab)?.didSelect()
        rebuildKeyViewLoop()
        // Reloading controls (especially popups) can make AppKit reveal their
        // row. Reset after all pane work so first presentation still starts at
        // the page header rather than at the last selected action, unless the
        // caller asked to jump directly to a Voice card.
        if tab == .voice, let voiceSection {
            scrollVoicePane(to: voiceSection)
        } else if isFirstPresentation {
            resetScrollPosition(for: tab)
        }
    }

    /// Auto Layout sizes hidden scroll documents lazily. Their clip view can
    /// therefore inherit a non-zero origin before first display, which made long
    /// panes open in the middle. Reset once, after revealing and laying out; later
    /// visits preserve the user's own scroll position.
    private func resetScrollPosition(for tab: PreferencesTab) {
        guard let scroll = panes[tab] as? NSScrollView else { return }
        let generation = nextScrollGeneration(for: tab)
        let scrollToTop = { [weak self, weak scroll] in
            guard let self, self.paneScrollGenerations[tab] == generation, let scroll else { return }
            scroll.documentView?.layoutSubtreeIfNeeded()
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        view.layoutSubtreeIfNeeded()
        scrollToTop()
        DispatchQueue.main.async(execute: scrollToTop)
    }

    private func scrollVoicePane(to section: VoicePreferencesSection) {
        let generation = nextScrollGeneration(for: .voice)
        let scrollToSection = { [weak self] in
            guard let self,
                  self.paneScrollGenerations[.voice] == generation,
                  self.selectedTab == .voice else { return }
            self.view.layoutSubtreeIfNeeded()
            self.voice.scrollToSection(section)
        }
        scrollToSection()
        DispatchQueue.main.async(execute: scrollToSection)
    }

    private func nextScrollGeneration(for tab: PreferencesTab) -> Int {
        let next = (paneScrollGenerations[tab] ?? 0) + 1
        paneScrollGenerations[tab] = next
        return next
    }

    /// Sidebar footer: one glance answers "is it on?" without opening the menu.
    private func refreshEngineStatus() {
        let snapshot = PermissionProbe().snapshot()
        let display = EngineDisplayStatus.resolve(
            snapshot: snapshot,
            isTapRunning: EventTapEngine.shared.isTapRunning,
            isEnabled: EventTapEngine.shared.isEnabled,
            isSecureInputActive: EventTapEngine.shared.isSecureInputActive,
            hasAttemptedTapStart: EventTapEngine.shared.hasAttemptedTapStart
        )
        let posture = ProcessIdentity.onboardingPosture()
        // The menu's own wording, so the two never disagree about what is wrong.
        let text = EngineDisplayPresentation.statusName(
            for: display,
            urgentInject: false,
            isInsertionDegraded: snapshot.isDegradedInject,
            onboardingPosture: posture,
            temporaryPauseMode: EventTapEngine.shared.temporaryPauseMode,
            loc: loc
        )
        let tint: NSColor
        switch display {
        case .active:
            tint = snapshot.isDegradedInject || posture == .deferred
                ? DevTypeTheme.statusOrange
                : DevTypeTheme.statusGreen
        case .secure: tint = DevTypeTheme.statusBlue
        case .paused: tint = DevTypeTheme.statusGray
        case .needsPermissions, .tapFailed: tint = DevTypeTheme.accent
        }
        engineStatusButton?.update(text: text, tint: tint)
    }

    /// Several status changes can arrive in one pass; the window reads the result once.
    private func scheduleLiveStatusRefresh() {
        guard isViewLoaded, view.window?.isVisible == true, !hasPendingLiveStatusRefresh else { return }
        hasPendingLiveStatusRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hasPendingLiveStatusRefresh = false
            if self.selectedTab == .permissions { self.permissions.refreshPermissions() }
            self.refreshLiveStatus()
        }
    }

    /// Brings what the window says about permissions up to date without a full reload.
    private func refreshLiveStatus() {
        refreshEngineStatus()
        let signature = VoicePermissionStatus.live().signature
        guard signature != shownVoicePermissionSignature else { return }
        shownVoicePermissionSignature = signature
        if panes[.voice] != nil { voice.reload() }
    }

    /// Re-pulls every value from its source of truth.
    ///
    /// Only built panes are read: an unbuilt pane is populated when it is first selected, and
    /// reading it here ran its probes (conflict scan, Whisper readiness, availability) for a
    /// view nobody can see. Panes populated since the previous pass are skipped, so one open is
    /// one read of each pane.
    func reloadAll() {
        guard isViewLoaded else { return }
        reloadAllCount += 1
        for tab in PreferencesTab.allCases
            where panes[tab] != nil && !reloadedSinceLastPass.contains(tab) {
            reload(tab)
        }
        reloadedSinceLastPass.removeAll()
        shownVoicePermissionSignature = VoicePermissionStatus.live().signature
        refreshEngineStatus()
    }

    /// Snapshot only state that is not already committed to a canonical preference store.
    func localizationState() -> PreferencesLocalizationState {
        var scrollOrigins: [PreferencesTab: NSPoint] = [:]
        for (tab, pane) in panes {
            guard let scroll = pane as? NSScrollView else { continue }
            scrollOrigins[tab] = scroll.contentView.bounds.origin
        }
        return PreferencesLocalizationState(
            selectedTab: selectedTab,
            macroArgument: hotkeys.macroArgumentField.transientValue,
            mutedAppsBundleID: general.mutedAppsField.transientValue,
            aiAllowlistBundleID: ai.aiAllowlistField.transientValue,
            voiceDictionarySpoken: voice.voiceDictSpokenField.transientValue,
            voiceDictionaryReplacement: voice.voiceDictReplacementField.transientValue,
            voiceTriggerPhrase: voice.voiceTriggerPhraseField.transientValue,
            geminiAPIKey: voice.geminiAPIKeyField.transientValue,
            localLLMEndpoint: voice.localLLMEndpointField.transientValue,
            localLLMModel: voice.localLLMModelField.transientValue,
            scrollOrigins: scrollOrigins
        )
    }

    private func restoreLocalizationState(_ state: PreferencesLocalizationState) {
        hotkeys.macroArgumentField.stringValue = state.macroArgument
        general.mutedAppsField.stringValue = state.mutedAppsBundleID
        ai.aiAllowlistField.stringValue = state.aiAllowlistBundleID
        voice.voiceDictSpokenField.stringValue = state.voiceDictionarySpoken
        voice.voiceDictReplacementField.stringValue = state.voiceDictionaryReplacement
        voice.voiceTriggerPhraseField.stringValue = state.voiceTriggerPhrase
        voice.geminiAPIKeyField.stringValue = state.geminiAPIKey
        voice.localLLMEndpointField.stringValue = state.localLLMEndpoint
        voice.localLLMModelField.stringValue = state.localLLMModel
        select(state.selectedTab)

        let scrollOrigins = state.scrollOrigins
        // Rebuild every pane the previous controller had. Panes are built on first selection, so
        // a pane carrying a scroll origin is one the user had opened — recreating it is what
        // makes their position survive the language change rather than silently resetting.
        for tab in scrollOrigins.keys { ensurePane(tab) }
        let restoreScrollPositions = { [weak self] in
            guard let self else { return }
            self.view.layoutSubtreeIfNeeded()
            for (tab, origin) in scrollOrigins {
                guard let scroll = self.panes[tab] as? NSScrollView else { continue }
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        restoreScrollPositions()
        DispatchQueue.main.async(execute: restoreScrollPositions)
    }

    /// Re-read the secrets preference into its switch, whether or not its pane is built.
    func refreshSecretsCard() {
        snippets.refreshSecretsCard()
    }

    func refreshPermissionState() {
        guard isViewLoaded else { return }
        voice.reload()
        shownVoicePermissionSignature = VoicePermissionStatus.live().signature
        homeViewController?.refresh()
        permissions.reload()
        general.refreshLoginItem()
        refreshEngineStatus()
    }

    func refreshMaintenanceState() {
        guard isViewLoaded else { return }
        advanced.reload()
    }

    // MARK: Pane construction

    private func makeScrollingPane(for tab: PreferencesTab) -> NSView {
        guard let controller = paneController(for: tab) else {
            let readinessCoordinator = (NSApp.delegate as? AppDelegate)?.onboardingReadinessCoordinator ?? .shared
            let homeVC = HomeViewController(
                store: store,
                hotkeyManager: hotkeyManager,
                readinessCoordinator: readinessCoordinator
            )
            homeVC.onViewHierarchyDidChange = { [weak self] in
                guard let self, self.selectedTab == .home else { return }
                self.focusManager.scheduleRebuild()
            }
            homeViewController = homeVC
            addChild(homeVC)
            let homeView = homeVC.view
            // The Home controller owns an NSScrollView, but its view is embedded in this
            // constraint-managed host just like every other Preferences pane.
            homeView.translatesAutoresizingMaskIntoConstraints = false
            return homeView
        }
        if let statsController = controller as? StatsPreferencesViewController {
            statsController.onViewHierarchyDidChange = { [weak self] in
                guard let self, self.selectedTab == .stats else { return }
                self.focusManager.scheduleRebuild()
            }
        }
        // Each tab controller's view is its own scrolling document.
        addChild(controller)
        return controller.view
    }
}
