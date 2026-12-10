import AppKit
import ExpanderEngine

/// Top-level daily workflow sections hosted in the unified DevType workspace window.
enum MainWorkspaceSection: Int, CaseIterable {
    case home = 0
    case snippets = 1
    case secrets = 2
    case activity = 3
    case stats = 4

    var localizationKey: String {
        switch self {
        case .home: return "workspace.section.home"
        case .snippets: return "workspace.section.snippets"
        case .secrets: return "workspace.section.secrets"
        case .activity: return "workspace.section.activity"
        case .stats: return "workspace.section.stats"
        }
    }

    var title: String {
        LocalizationManager.shared.s(localizationKey)
    }

    var symbol: String {
        switch self {
        case .home: return "house"
        case .snippets: return "chevron.left.forwardslash.chevron.right"
        case .secrets: return "lock"
        case .activity: return "clock.arrow.circlepath"
        case .stats: return "chart.bar"
        }
    }
}

/// Transient workspace UI state preserved across language-driven controller rebuilds.
struct MainWorkspaceLocalizationState: Equatable {
    let selectedSection: MainWorkspaceSection
    let snippetState: SnippetManagerLocalizationState?
    let homeScrollOrigin: NSPoint?
    let statsScrollOrigin: NSPoint?
}

// MARK: - Sidebar navigation row

/// Crimson Glass sidebar rail item with a left accent bar for the active section,
/// subtle hover wash, and ⌘1…⌘5 keyboard navigation.
final class MainWorkspaceSidebarNavRow: NSButton {
    let section: MainWorkspaceSection
    private let symbolName: String
    var isSelectedRow = false { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }

    init(section: MainWorkspaceSection, index: Int, target: AnyObject?, action: Selector?) {
        self.section = section
        self.symbolName = section.symbol
        super.init(frame: .zero)
        self.target = target
        self.action = action
        title = section.title
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        keyEquivalent = String(index + 1)
        keyEquivalentModifierMask = [.command]
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        heightAnchor.constraint(equalToConstant: 32).isActive = true
        setAccessibilityRole(NSAccessibility.Role.button)
        setAccessibilityLabel(section.title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1, dy: 1.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
        if isSelectedRow {
            DevTypeTheme.accent.withAlphaComponent(hovering ? 0.24 : 0.18).setFill()
            path.fill()
            let indicatorRect = NSRect(x: 1, y: 5, width: 2.5, height: max(0, bounds.height - 10))
            let indicator = NSBezierPath(roundedRect: indicatorRect, xRadius: 1.25, yRadius: 1.25)
            DevTypeTheme.accent.setFill()
            indicator.fill()
        } else if hovering {
            DevTypeTheme.contrastOverlay(0.07).setFill()
            path.fill()
        }

        let tint: NSColor = isSelectedRow ? DevTypeTheme.accentBright : DevTypeTheme.textSecondary
        let icon = DevTypeTheme.tintedSymbol(symbolName, size: 13, weight: .semibold, color: tint)
        let iconY = (bounds.height - (icon?.size.height ?? 0)) / 2
        icon?.draw(
            in: NSRect(x: 12, y: iconY, width: icon?.size.width ?? 0, height: icon?.size.height ?? 0),
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: true,
            hints: nil
        )

        let attributes: [NSAttributedString.Key: Any] = [
            .font: DevTypeTheme.font(12.5, isSelectedRow ? .semibold : .medium),
            .foregroundColor: isSelectedRow ? DevTypeTheme.textPrimary : DevTypeTheme.textSecondary
        ]
        let textSize = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(
            at: NSPoint(x: 36, y: (bounds.height - textSize.height) / 2),
            withAttributes: attributes
        )
    }
}

/// Footer shortcut button pinned to the bottom of the workspace sidebar for Preferences (⌘,).
private final class MainWorkspacePreferencesFooterButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }
    private let shortcutHint = "⌘,"

    init(title: String, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        heightAnchor.constraint(equalToConstant: 32).isActive = true
        setAccessibilityRole(NSAccessibility.Role.button)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if hovering {
            let rect = bounds.insetBy(dx: 1, dy: 1.5)
            let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
            DevTypeTheme.contrastOverlay(0.07).setFill()
            path.fill()
        }

        let iconTint = hovering ? DevTypeTheme.textPrimary : DevTypeTheme.textSecondary
        let icon = DevTypeTheme.tintedSymbol("gearshape", size: 13, weight: .medium, color: iconTint)
        let iconY = (bounds.height - (icon?.size.height ?? 0)) / 2
        icon?.draw(
            in: NSRect(x: 12, y: iconY, width: icon?.size.width ?? 0, height: icon?.size.height ?? 0),
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: true,
            hints: nil
        )

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: DevTypeTheme.font(12.5, .medium),
            .foregroundColor: hovering ? DevTypeTheme.textPrimary : DevTypeTheme.textSecondary
        ]
        let titleSize = (title as NSString).size(withAttributes: titleAttrs)
        (title as NSString).draw(
            at: NSPoint(x: 36, y: (bounds.height - titleSize.height) / 2),
            withAttributes: titleAttrs
        )

        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: DevTypeTheme.mono(11, .medium),
            .foregroundColor: DevTypeTheme.textTertiary
        ]
        let hintSize = (shortcutHint as NSString).size(withAttributes: hintAttrs)
        (shortcutHint as NSString).draw(
            at: NSPoint(x: bounds.width - hintSize.width - 10, y: (bounds.height - hintSize.height) / 2),
            withAttributes: hintAttrs
        )
    }
}

// MARK: - Main workspace content controller

/// Single workspace container hosting Home, Snippets, Secrets, Activity, and Stats
/// behind a persistent left navigation rail.
final class MainWorkspaceViewController: NSViewController {
    private let loc = LocalizationManager.shared
    private let store: SnippetStore
    private weak var hotkeyManager: HotkeyManager?

    private var navRows: [MainWorkspaceSidebarNavRow] = []
    private var selectedSection: MainWorkspaceSection = .home
    private var panes: [MainWorkspaceSection: NSView] = [:]
    private weak var paneHostView: NSView?
    private var sectionsShownAtLeastOnce: Set<MainWorkspaceSection> = [.home]

    private var homeController: HomeViewController?
    private var snippetController: SnippetManagerViewController?
    private var secretController: SecretManagerViewController?
    private var activityController: ActivityCenterViewController?
    private var statsController: StatsViewController?

    let snippetUndoManager: UndoManager
    let snippetUndoTarget: SnippetManagerUndoTarget
    private var restorationState: MainWorkspaceLocalizationState?

    var currentSection: MainWorkspaceSection { selectedSection }
    var snippetManagerViewController: SnippetManagerViewController? { snippetController }
    var activityViewController: ActivityCenterViewController? { activityController }
    var homeViewControllerForTesting: HomeViewController? { homeController }
    var secretManagerViewControllerForTesting: SecretManagerViewController? { secretController }
    var statsViewControllerForTesting: StatsViewController? { statsController }

    init(
        store: SnippetStore = .shared,
        hotkeyManager: HotkeyManager? = nil,
        restorationState: MainWorkspaceLocalizationState? = nil,
        snippetUndoManager: UndoManager = UndoManager(),
        snippetUndoTarget: SnippetManagerUndoTarget = SnippetManagerUndoTarget()
    ) {
        self.store = store
        self.hotkeyManager = hotkeyManager
        self.restorationState = restorationState
        self.snippetUndoManager = snippetUndoManager
        self.snippetUndoTarget = snippetUndoTarget
        if let restorationState {
            self.selectedSection = restorationState.selectedSection
            self.sectionsShownAtLeastOnce = [restorationState.selectedSection]
        }
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refreshHotkeyManager(_ manager: HotkeyManager?) {
        hotkeyManager = manager
        homeController?.refreshHotkeyManager(manager)
    }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = DevTypeTheme.windowBackground.cgColor

        // MARK: Sidebar rail
        let sidebar = NSView()
        sidebar.wantsLayer = true
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebar.layer?.backgroundColor = DevTypeTheme.cardBackground.cgColor

        let brand = DevTypeTheme.makeBrandHeader(
            title: "DevType",
            subtitle: loc.s("workspace.subtitle"),
            logoSize: 32
        )

        let navStack = NSStackView()
        navStack.orientation = .vertical
        navStack.alignment = .leading
        navStack.spacing = 4
        navStack.translatesAutoresizingMaskIntoConstraints = false
        navStack.setAccessibilityRole(NSAccessibility.Role.tabGroup)
        navStack.setAccessibilityLabel(loc.s("window.workspace"))

        for (index, section) in MainWorkspaceSection.allCases.enumerated() {
            let row = MainWorkspaceSidebarNavRow(
                section: section,
                index: index,
                target: self,
                action: #selector(navRowTapped(_:))
            )
            row.isSelectedRow = section == selectedSection
            row.setAccessibilityValue(section == selectedSection)
            navRows.append(row)
            navStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: navStack.widthAnchor).isActive = true
        }

        let footerHairline = DevTypeTheme.makeHairline()
        let preferencesButton = MainWorkspacePreferencesFooterButton(
            title: loc.s("menu.preferences"),
            target: self,
            action: #selector(openPreferencesTapped)
        )

        sidebar.addSubview(brand)
        sidebar.addSubview(navStack)
        sidebar.addSubview(footerHairline)
        sidebar.addSubview(preferencesButton)

        // Vertical hairline divider
        let separator = NSView()
        separator.wantsLayer = true
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.layer?.backgroundColor = DevTypeTheme.hairline.cgColor
        separator.widthAnchor.constraint(equalToConstant: 1).isActive = true

        // Right-hand section host
        let paneHost = NSView()
        paneHost.translatesAutoresizingMaskIntoConstraints = false
        paneHostView = paneHost

        root.addSubview(sidebar)
        root.addSubview(separator)
        root.addSubview(paneHost)

        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 210),

            brand.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 42),
            brand.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 16),
            brand.trailingAnchor.constraint(lessThanOrEqualTo: sidebar.trailingAnchor, constant: -12),

            navStack.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: 22),
            navStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 10),
            navStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),

            footerHairline.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 14),
            footerHairline.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -14),
            footerHairline.bottomAnchor.constraint(equalTo: preferencesButton.topAnchor, constant: -8),

            preferencesButton.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 10),
            preferencesButton.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),
            preferencesButton.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -12),

            separator.topAnchor.constraint(equalTo: root.topAnchor),
            separator.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),

            paneHost.topAnchor.constraint(equalTo: root.topAnchor),
            paneHost.leadingAnchor.constraint(equalTo: separator.trailingAnchor),
            paneHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            paneHost.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        view = root
        _ = ensurePane(for: selectedSection)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if let state = restorationState {
            restorationState = nil
            restoreLocalizationState(state)
        }
    }

    func select(_ section: MainWorkspaceSection, animated: Bool = false) {
        _ = view
        let isFirstPresentation = sectionsShownAtLeastOnce.insert(section).inserted
        selectedSection = section
        _ = ensurePane(for: section)

        for row in navRows {
            let selected = row.section == section
            row.isSelectedRow = selected
            row.setAccessibilityValue(selected)
        }

        for (candidate, pane) in panes {
            pane.isHidden = candidate != section
        }

        if animated, !DevTypeAccessibility.reduceMotion, let pane = panes[section] {
            pane.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                pane.animator().alphaValue = 1
            }
        } else {
            panes[section]?.alphaValue = 1
        }

        refreshSection(section)
        if isFirstPresentation {
            resetScrollPosition(for: section)
        }
    }

    func openSnippets(filteredBy filterChip: SnippetFilterChip) {
        select(.snippets)
        snippetController?.showAllSnippets(filteredBy: filterChip)
    }

    func openSnippets(selecting snippetID: UUID) {
        select(.snippets)
        snippetController?.selectSnippet(id: snippetID)
    }

    func presentNewSnippetDraft(_ draft: SnippetModel?) {
        select(.snippets)
        snippetController?.presentNewSnippetDraft(draft)
    }

    func refreshActiveSection() {
        guard isViewLoaded else { return }
        refreshSection(selectedSection)
    }

    func localizationState() -> MainWorkspaceLocalizationState {
        let homeOrigin = (panes[.home] as? NSScrollView)?.contentView.bounds.origin
        let statsOrigin = (panes[.stats] as? NSScrollView)?.contentView.bounds.origin
        return MainWorkspaceLocalizationState(
            selectedSection: selectedSection,
            snippetState: snippetController?.localizationState(),
            homeScrollOrigin: homeOrigin,
            statsScrollOrigin: statsOrigin
        )
    }

    private func restoreLocalizationState(_ state: MainWorkspaceLocalizationState) {
        if let snippetState = state.snippetState {
            _ = ensurePane(for: .snippets, snippetRestorationState: snippetState)
        }
        select(state.selectedSection, animated: false)

        let restoreScrolls = { [weak self] in
            guard let self else { return }
            self.view.layoutSubtreeIfNeeded()
            if let origin = state.homeScrollOrigin, let scroll = self.panes[.home] as? NSScrollView {
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            if let origin = state.statsScrollOrigin, let scroll = self.panes[.stats] as? NSScrollView {
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        restoreScrolls()
        DispatchQueue.main.async(execute: restoreScrolls)
    }

    @objc private func navRowTapped(_ sender: MainWorkspaceSidebarNavRow) {
        select(sender.section, animated: true)
    }

    @objc private func openPreferencesTapped() {
        if let delegate = NSApp.delegate as? AppDelegate {
            delegate.openPreferences(nil, tab: nil)
        } else {
            PreferencesWindowController.shared.show(tab: nil, hotkeyManager: hotkeyManager)
        }
    }

    private func refreshSection(_ section: MainWorkspaceSection) {
        switch section {
        case .home:
            homeController?.refresh()
        case .snippets:
            snippetController?.applyFilterAndReloadTable()
        case .secrets:
            break
        case .activity:
            activityController?.attachObserversIfNeeded()
            activityController?.reload()
        case .stats:
            statsController?.refresh()
        }
    }

    private func resetScrollPosition(for section: MainWorkspaceSection) {
        guard let scroll = panes[section] as? NSScrollView else { return }
        let scrollToTop = { [weak scroll] in
            guard let scroll else { return }
            scroll.documentView?.layoutSubtreeIfNeeded()
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        view.layoutSubtreeIfNeeded()
        scrollToTop()
        DispatchQueue.main.async(execute: scrollToTop)
    }

    @discardableResult
    private func ensurePane(
        for section: MainWorkspaceSection,
        snippetRestorationState: SnippetManagerLocalizationState? = nil
    ) -> NSView? {
        if let existing = panes[section] { return existing }
        guard let host = paneHostView else { return nil }

        let paneView: NSView
        let topInset: CGFloat

        switch section {
        case .home:
            let homeVC = HomeViewController(
                store: store,
                hotkeyManager: hotkeyManager,
                onOpenSnippets: { [weak self] in
                    self?.select(.snippets, animated: true)
                },
                onReviewConflicts: { [weak self] in
                    self?.openSnippets(filteredBy: .conflicts)
                },
                onSelectSnippet: { [weak self] snippetID in
                    self?.openSnippets(selecting: snippetID)
                }
            )
            addChild(homeVC)
            homeController = homeVC
            let homeView = homeVC.view
            homeView.translatesAutoresizingMaskIntoConstraints = false
            paneView = homeView
            topInset = 32

        case .snippets:
            let managerVC = SnippetManagerViewController(
                restorationState: snippetRestorationState,
                snippetUndoManager: snippetUndoManager,
                snippetUndoTarget: snippetUndoTarget
            )
            addChild(managerVC)
            snippetController = managerVC
            let managerView = managerVC.view
            managerView.translatesAutoresizingMaskIntoConstraints = false
            paneView = managerView
            topInset = 0

        case .secrets:
            let secretVC = SecretManagerViewController(
                store: store,
                onCopy: { secret in
                    (NSApp.delegate as? AppDelegate)?.copyToClipboard(secret.snippetAdapter)
                },
                onRepair: {
                    if let delegate = NSApp.delegate as? AppDelegate {
                        delegate.openPreferences(nil, tab: .advanced)
                    } else {
                        PreferencesWindowController.shared.show(tab: .advanced, hotkeyManager: nil)
                    }
                }
            )
            addChild(secretVC)
            secretController = secretVC
            let secretView = secretVC.view
            secretView.translatesAutoresizingMaskIntoConstraints = false
            paneView = secretView
            topInset = 32

        case .activity:
            let activityVC = ActivityCenterViewController()
            addChild(activityVC)
            activityController = activityVC
            let activityView = activityVC.view
            activityView.translatesAutoresizingMaskIntoConstraints = false
            paneView = activityView
            topInset = 32

        case .stats:
            let statsVC = StatsViewController(store: store)
            addChild(statsVC)
            statsController = statsVC

            let scroll = NSScrollView()
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder
            scroll.drawsBackground = false

            let document = NSView()
            document.translatesAutoresizingMaskIntoConstraints = false
            let statsView = statsVC.view
            statsView.translatesAutoresizingMaskIntoConstraints = false
            document.addSubview(statsView)

            scroll.documentView = document
            NSLayoutConstraint.activate([
                document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
                statsView.topAnchor.constraint(equalTo: document.topAnchor, constant: 14),
                statsView.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 20),
                statsView.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -20),
                statsView.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -24)
            ])
            paneView = scroll
            topInset = 32
        }

        paneView.isHidden = section != selectedSection
        host.addSubview(paneView)
        panes[section] = paneView

        NSLayoutConstraint.activate([
            paneView.topAnchor.constraint(equalTo: host.topAnchor, constant: topInset),
            paneView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            paneView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            paneView.bottomAnchor.constraint(equalTo: host.bottomAnchor)
        ])

        return paneView
    }
}

// MARK: - Main workspace window controller

/// Owns the single unified DevType workspace window for Home, Snippets, Secrets, Activity, and Stats.
final class MainWorkspaceWindowController: NSWindowController {
    static let shared = MainWorkspaceWindowController()

    private var workspace: MainWorkspaceViewController?
    private weak var hotkeyManager: HotkeyManager?
    private var renderedLanguage: AppLanguage?
    private var localizationRefreshDeferred = false
    private var sheetEndObserver: NSObjectProtocol?

    var workspaceViewController: MainWorkspaceViewController? { workspace }

    init() {
        super.init(window: nil)
        sheetEndObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.retryDeferredLocalizationRefresh()
        }
    }

    deinit {
        if let sheetEndObserver {
            NotificationCenter.default.removeObserver(sheetEndObserver)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(section: MainWorkspaceSection? = nil, hotkeyManager: HotkeyManager? = nil) {
        let manager = hotkeyManager ?? self.hotkeyManager
        self.hotkeyManager = manager
        ensureWindow(hotkeyManager: manager)

        workspace?.refreshHotkeyManager(manager)
        if let section {
            workspace?.select(section)
        } else {
            workspace?.refreshActiveSection()
        }

        guard let window else { return }
        WindowOrdering.makeKeyAndOrderFront(window, context: "Workspace")
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            WindowOrdering.makeKeyAndOrderFront(window, context: "Workspace")
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func showSnippets(filteredBy filterChip: SnippetFilterChip, hotkeyManager: HotkeyManager? = nil) {
        show(section: .snippets, hotkeyManager: hotkeyManager)
        workspace?.openSnippets(filteredBy: filterChip)
    }

    func showSnippets(selecting snippetID: UUID, hotkeyManager: HotkeyManager? = nil) {
        show(section: .snippets, hotkeyManager: hotkeyManager)
        workspace?.openSnippets(selecting: snippetID)
    }

    func presentNewSnippet(draft: SnippetModel?, hotkeyManager: HotkeyManager? = nil) {
        show(section: .snippets, hotkeyManager: hotkeyManager)
        workspace?.presentNewSnippetDraft(draft)
    }

    func refreshActiveSectionIfVisible() {
        guard window?.isVisible == true else { return }
        workspace?.refreshActiveSection()
    }

    func refreshLocalization() {
        DispatchQueue.main.async { [weak self] in
            self?.performLocalizationRefresh()
        }
    }

    private func ensureWindow(hotkeyManager: HotkeyManager?) {
        if window == nil {
            let controller = MainWorkspaceViewController(hotkeyManager: hotkeyManager)
            workspace = controller
            let newWindow = NSWindow(contentViewController: controller)
            newWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            newWindow.setContentSize(NSSize(width: 1080, height: 700))
            newWindow.minSize = NSSize(width: 860, height: 560)
            DevTypeTheme.styleWindow(newWindow, title: LocalizationManager.shared.s("window.workspace"))
            newWindow.dtRestoreFrame(named: "DevTypeMainWorkspaceWindow")
            newWindow.isReleasedWhenClosed = false
            self.window = newWindow
            renderedLanguage = LocalizationManager.shared.language
        } else if renderedLanguage != LocalizationManager.shared.language {
            performLocalizationRefresh()
        }
    }

    private func performLocalizationRefresh() {
        guard let window else { return }
        DevTypeTheme.styleWindow(window, title: LocalizationManager.shared.s("window.workspace"))
        guard renderedLanguage != LocalizationManager.shared.language else { return }
        guard let current = workspace else { return }

        if window.attachedSheet != nil {
            localizationRefreshDeferred = true
            return
        }
        localizationRefreshDeferred = false

        let state = current.localizationState()
        let replacement = MainWorkspaceViewController(
            hotkeyManager: hotkeyManager,
            restorationState: state,
            snippetUndoManager: current.snippetUndoManager,
            snippetUndoTarget: current.snippetUndoTarget
        )
        workspace = replacement
        window.contentViewController = replacement
        renderedLanguage = LocalizationManager.shared.language
    }

    private func retryDeferredLocalizationRefresh() {
        guard localizationRefreshDeferred else { return }
        DispatchQueue.main.async { [weak self] in
            guard self?.localizationRefreshDeferred == true else { return }
            self?.performLocalizationRefresh()
        }
    }
}
