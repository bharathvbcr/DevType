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
    private let engine: EventTapEngine
    private let resumeTap: () -> Void
    private weak var hotkeyManager: HotkeyManager?
    private let onOpenSnippets: (() -> Void)?
    private let onReviewConflicts: (() -> Void)?
    private let onSelectSnippet: ((UUID) -> Void)?

    // UI Elements
    private let statusPill = PillBadgeView(text: "", tint: DevTypeTheme.statusGreen, showsDot: true)
    private let statusActionBtn = CapsuleButton(title: "", style: .secondary)
    private let scratchField = NSTextField()
    private let topStack = NSStackView()
    private let recentStack = NSStackView()
    private let warningBanner = HomeConflictBannerButton()
    private let warningLabel = DevTypeTheme.makeLabel("", font: DevTypeTheme.font(11.5, .medium), color: DevTypeTheme.statusOrange, wrapping: true)
    private let warningActionLabel = DevTypeTheme.makeLabel("", font: DevTypeTheme.font(11.5, .semibold), color: DevTypeTheme.statusOrange)
    private let searchShortcutPill = PillBadgeView(
        text: HotkeyPreferences.inlineSearchShortcut.keyCaps.joined(separator: " "),
        tint: DevTypeTheme.accent
    )
    private let aiShortcutPill = PillBadgeView(
        text: HotkeyPreferences.aiPaletteShortcut.keyCaps.joined(separator: " "),
        tint: DevTypeTheme.accent
    )
    private let voiceShortcutPill = PillBadgeView(
        text: HotkeyPreferences.voiceShortcut.keyCaps.joined(separator: " "),
        tint: DevTypeTheme.accent
    )

    private var statusObserver: NSObjectProtocol?

    init(
        store: SnippetStore = .shared,
        hotkeyManager: HotkeyManager? = nil,
        engine: EventTapEngine = .shared,
        resumeTap: @escaping () -> Void = {
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
        },
        onOpenSnippets: (() -> Void)? = nil,
        onReviewConflicts: (() -> Void)? = nil,
        onSelectSnippet: ((UUID) -> Void)? = nil
    ) {
        self.store = store
        self.hotkeyManager = hotkeyManager
        self.engine = engine
        self.resumeTap = resumeTap
        self.onOpenSnippets = onOpenSnippets
        self.onReviewConflicts = onReviewConflicts
        self.onSelectSnippet = onSelectSnippet
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let statusObserver { NotificationCenter.default.removeObserver(statusObserver) }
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

            statusCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            warningBanner.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            quickActionsCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            scratchCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            shortcutsCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            snippetsDualCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor)
        ])

        view = scroll

        installObservers()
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
    }

    // MARK: - Cards Construction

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
        warningBanner.translatesAutoresizingMaskIntoConstraints = false
        warningBanner.isHidden = true
        warningBanner.target = self
        warningBanner.action = #selector(conflictBannerTapped)
        warningBanner.setAccessibilityRole(.button)

        let icon = NSImageView(image: DevTypeTheme.tintedSymbol("exclamationmark.triangle.fill", size: 14, color: DevTypeTheme.statusOrange) ?? NSImage())
        icon.translatesAutoresizingMaskIntoConstraints = false

        warningLabel.translatesAutoresizingMaskIntoConstraints = false
        warningLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        warningActionLabel.stringValue = loc.s("home.conflicts.review")
        warningActionLabel.translatesAutoresizingMaskIntoConstraints = false
        warningActionLabel.setContentHuggingPriority(.required, for: .horizontal)
        warningActionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        warningBanner.addSubview(icon)
        warningBanner.addSubview(warningLabel)
        warningBanner.addSubview(warningActionLabel)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: warningBanner.leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: warningBanner.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),

            warningLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            warningLabel.trailingAnchor.constraint(lessThanOrEqualTo: warningActionLabel.leadingAnchor, constant: -12),
            warningLabel.topAnchor.constraint(equalTo: warningBanner.topAnchor, constant: 9),
            warningLabel.bottomAnchor.constraint(equalTo: warningBanner.bottomAnchor, constant: -9),

            warningActionLabel.trailingAnchor.constraint(equalTo: warningBanner.trailingAnchor, constant: -12),
            warningActionLabel.centerYAnchor.constraint(equalTo: warningBanner.centerYAnchor)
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
            symbol: "chevron.left.forwardslash.chevron.right",
            style: .secondary,
            target: self,
            action: #selector(openSnippetsTapped)
        )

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

        let actStack = NSStackView(views: [newBtn, openSnippetsBtn, tplBtn, impBtn])
        actStack.orientation = .horizontal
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

        let hint = DevTypeTheme.makeLabel(
            loc.s("home.try.hint"),
            font: DevTypeTheme.font(11),
            color: DevTypeTheme.textSecondary
        )
        hint.translatesAutoresizingMaskIntoConstraints = false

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

        let fieldRow = NSStackView(views: [scratchField, clearBtn])
        fieldRow.orientation = .horizontal
        fieldRow.spacing = 8
        fieldRow.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(title)
        content.addSubview(hint)
        content.addSubview(fieldRow)

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),

            hint.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            hint.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            hint.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -14),

            fieldRow.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 8),
            fieldRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            fieldRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            fieldRow.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),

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
        let aiStack = NSStackView(views: [aiShortcutPill, aiLabel])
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
        let snapshot = PermissionProbe().snapshot()
        if !engine.isEnabled {
            engine.isEnabled = true
            if !engine.isTapRunning {
                if snapshot.blocksDefaultEventTap {
                    (NSApp.delegate as? AppDelegate)?.openPermissionRecovery(nil)
                } else {
                    resumeTap()
                }
            }
            if engine.isTapRunning {
                DevTypeAccessibility.announce(loc.s("home.status.active"))
            }
        } else if EngineDisplayStatus.resolve(
            snapshot: snapshot,
            isTapRunning: engine.isTapRunning,
            isEnabled: engine.isEnabled,
            isSecureInputActive: engine.isSecureInputActive,
            hasAttemptedTapStart: EventTapEngine.shared.hasAttemptedTapStart
        ).requiresAction {
            (NSApp.delegate as? AppDelegate)?.openPermissionRecovery(nil)
        } else {
            engine.isEnabled = false
            DevTypeAccessibility.announce(loc.s("home.status.paused"))
        }
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        refresh()
    }

    @objc private func clearScratchpad() {
        scratchField.stringValue = ""
    }

    @objc private func openSnippetsTapped() {
        if let onOpenSnippets {
            onOpenSnippets()
        } else if let delegate = NSApp.delegate as? AppDelegate {
            delegate.openSnippetManager(nil)
        } else {
            MainWorkspaceWindowController.shared.show(section: .snippets)
        }
    }

    @objc private func conflictBannerTapped() {
        if let onReviewConflicts {
            onReviewConflicts()
        } else if let delegate = NSApp.delegate as? AppDelegate {
            delegate.openSnippetManager(filteringBy: .conflicts)
        } else {
            MainWorkspaceWindowController.shared.showSnippets(filteredBy: .conflicts)
        }
    }

    private func snippetRowTapped(_ snippetID: UUID) {
        if let onSelectSnippet {
            onSelectSnippet(snippetID)
        } else if let delegate = NSApp.delegate as? AppDelegate {
            delegate.openSnippetManager(selecting: snippetID)
        } else {
            MainWorkspaceWindowController.shared.showSnippets(selecting: snippetID)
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
                    finalize: { [weak self] _, _ in self?.refresh() }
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
                        finalize: { [weak self] _, _ in self?.refresh() }
                    )
                }
            )
        }
    }

    @objc private func importTapped() {
        SnippetImportFlow.present(from: view.window, store: store) { [weak self] in
            self?.refresh()
        }
    }

    // MARK: - Refresh

    func refresh() {
        refreshShortcutPresentation()
        let snapshot = PermissionProbe().snapshot()
        let display = EngineDisplayStatus.resolve(
            snapshot: snapshot,
            isTapRunning: engine.isTapRunning,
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
            warningActionLabel.stringValue = loc.s("home.conflicts.review")
            warningBanner.setAccessibilityLabel("\(message). \(loc.s("home.conflicts.review"))")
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

    private func refreshShortcutPresentation() {
        let tint = HotkeyPreferences.shortcutsDisabled
            ? DevTypeTheme.textTertiary
            : DevTypeTheme.accent
        searchShortcutPill.update(
            text: HotkeyPreferences.inlineSearchShortcut.keyCaps.joined(separator: " "),
            tint: tint
        )
        aiShortcutPill.update(
            text: HotkeyPreferences.aiPaletteShortcut.keyCaps.joined(separator: " "),
            tint: tint
        )
        voiceShortcutPill.update(
            text: HotkeyPreferences.voiceShortcut.keyCaps.joined(separator: " "),
            tint: tint
        )
    }

    private func populateSnippetsList(_ stack: NSStackView, snippets: [SnippetModel], emptyMessage: String) {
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

        for snippet in snippets {
            let row = HomeSnippetRowButton(snippet: snippet) { [weak self] snippetID in
                self?.snippetRowTapped(snippetID)
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }
}

/// Interactive conflict warning banner on Home that routes directly to Snippets ▸ Conflicts.
private final class HomeConflictBannerButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        isBordered = false
        wantsLayer = true
        focusRingType = .none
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
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        DevTypeTheme.statusOrange.withAlphaComponent(hovering ? 0.18 : 0.12).setFill()
        path.fill()
        DevTypeTheme.statusOrange.withAlphaComponent(hovering ? 0.45 : 0.30).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// Clickable Top/Recent snippet row on Home with trigger badge, title, and disclosure chevron.
final class HomeSnippetRowButton: NSButton {
    let snippetID: UUID
    private let onSelect: (UUID) -> Void
    private var hovering = false { didSet { needsDisplay = true } }

    init(snippet: SnippetModel, onSelect: @escaping (UUID) -> Void) {
        self.snippetID = snippet.id
        self.onSelect = onSelect
        super.init(frame: .zero)
        title = ""
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        target = self
        action = #selector(rowClicked)

        let pill = PillBadgeView(
            text: snippet.triggerKeyword,
            tint: DevTypeTheme.accent,
            font: DevTypeTheme.mono(10.5, .bold)
        )
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.setContentHuggingPriority(.required, for: .horizontal)
        pill.setContentCompressionResistancePriority(.required, for: .horizontal)

        let titleLabel = DevTypeTheme.makeLabel(
            snippet.displayTitle,
            font: DevTypeTheme.font(11.5, .medium),
            color: DevTypeTheme.textPrimary
        )
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let chevron = NSImageView(
            image: DevTypeTheme.tintedSymbol(
                "chevron.right",
                size: 10,
                weight: .semibold,
                color: DevTypeTheme.textTertiary
            ) ?? NSImage()
        )
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.setContentHuggingPriority(.required, for: .horizontal)

        addSubview(pill)
        addSubview(titleLabel)
        addSubview(chevron)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: 30),

            pill.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            pill.centerYAnchor.constraint(equalTo: centerYAnchor),

            titleLabel.leadingAnchor.constraint(equalTo: pill.trailingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -8),

            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        setAccessibilityRole(.button)
        setAccessibilityLabel("\(snippet.displayTitle), \(snippet.triggerKeyword)")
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
            let path = NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6)
            DevTypeTheme.contrastOverlay(0.06).setFill()
            path.fill()
        }
    }

    @objc private func rowClicked() {
        onSelect(snippetID)
    }
}
