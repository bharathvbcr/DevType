import AppKit
import Carbon.HIToolbox
import ExpanderEngine

// MARK: - §5.4 — key-command aware table views
//
// The manager built its context menus with `keyEquivalent: ""` on every item and
// had no `keyDown` / `performKeyEquivalent` override anywhere in the file, so
// Edit, Duplicate, Delete, and Move to Group were **right-click only**. Delete
// did not delete and ⌘D did not duplicate.
//
// A `keyDown` hook on the table itself is the reliable route: the table is first
// responder whenever the list has focus, so it sees plain Delete and Return as
// well as ⌘-modified keys, without depending on key-equivalent traversal order.

final class KeyCommandTableView: NSTableView {
    var onKeyDown: ((NSEvent) -> Bool)?
    /// Applies a pending debounced filter before the list can be acted on.
    ///
    /// Search is coalesced on a short timer, so for a moment after the last keystroke the table
    /// still shows the wider list. Taking focus or pressing a key is the earliest point at which
    /// that difference could matter — Select All followed by Delete must operate on what the
    /// user narrowed the list to, not on what happens to be drawn.
    var onWillHandleInput: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        onWillHandleInput?()
        return super.becomeFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        onWillHandleInput?()
        if onKeyDown?(event) == true { return }
        super.keyDown(with: event)
    }
}

final class KeyCommandOutlineView: NSOutlineView {
    var onKeyDown: ((NSEvent) -> Bool)?

    override func keyDown(with event: NSEvent) {
        if onKeyDown?(event) == true { return }
        super.keyDown(with: event)
    }
}

// MARK: - Snippet Manager (Crimson Glass)

final class SnippetManagerViewController:
    NSViewController,
    NSTableViewDataSource,
    NSTableViewDelegate,
    NSOutlineViewDataSource,
    NSOutlineViewDelegate,
    NSMenuDelegate,
    NSWindowDelegate,
    NSPopoverDelegate,
    ThemeReactive {
    /// Tests point the manager at a temporary library. Production leaves this nil.
    static var libraryOverride: SnippetStore?
    var library: SnippetStore { Self.libraryOverride ?? .shared }
    /// The store the group listener was registered on. `defer` in a test can clear
    /// `libraryOverride` before this controller deinits, and removal has to hit the same store.
    private var listenerStore: SnippetStore?
    /// Reloads that actually applied a new library revision. A second call with the same
    /// revision is the listener echoing a save `finishMutation` already drew.
    var appliedReloadCount = 0
    /// Test seam for intercepting image duplication off the main thread without touching
    /// process-global attachment directories. Production leaves this nil.
    var duplicateImageOverride: ((String) throws -> String)?
    /// Pairs with `duplicateImageOverride`: removes a file that override staged when a
    /// duplication is rejected, refused or fails. Without it, compensation would look for the
    /// staged name in the process-global attachment directory the override deliberately avoids.
    var deleteStagedImageOverride: ((String) -> Bool)?
    /// Test seam for injecting deterministic `SnippetEditResourceAccess` into inline inspector
    /// RTFD transactions without touching process-global storage. Production leaves this nil.
    var inlineEditResourcesOverride: SnippetEditResourceAccess?
    /// Test seam for intercepting `Add Subgroup` (`⇧⌘N`) without presenting a modal sheet.
    var presentAddSubgroupOverrideForTesting: ((UUID) -> Void)?
    /// Test seam for intercepting `Move to Group` (`⌃⌘M`) menu pop-up without blocking the run loop.
    var presentMoveToGroupMenuOverrideForTesting: ((NSMenu, NSPoint, NSView) -> Void)?
    /// Test seam for intercepting `Move to Parent` (`⌃⌘M` in sidebar) menu pop-up without blocking the run loop.
    var presentMoveGroupToParentMenuOverrideForTesting: ((NSMenu, NSPoint, NSView) -> Void)?

    var groupOutline = KeyCommandOutlineView()
    var groupScroll = NSScrollView()
    var tableView = KeyCommandTableView()
    var scrollView = NSScrollView()
    var filterField = DevTypeTheme.makeSearchField()
    var searchFieldHandoff: SearchFieldTableHandoffDelegate?
    let listErgonomics = ManagerListErgonomics()
    let focusManager = WindowFocusManager()
    lazy var accessibilityCoordinator = SnippetManagerAccessibilityCoordinator(
        announcementCoordinator: listErgonomics.announcementCoordinator,
        localization: loc
    )
    var announcementCoordinator: VoiceOverAnnouncementCoordinator { listErgonomics.announcementCoordinator }
    var hasCompletedInitialLoad = false
    var pendingMutationSelectionClamp = false
    var keyLoopSecretsButton: NSView?
    var keyLoopInspectorToggleButton: NSView?
    var keyLoopSettingsButton: NSView?
    var keyLoopAddGroupButton: NSView?
    private var addGroupCaptionButtonWidthConstraint: NSLayoutConstraint?
    private var addGroupCaptionButtonHeightConstraint: NSLayoutConstraint?
    var keyLoopNewGroupButton: NSView?
    var keyLoopAddSnippetButton: SplitCapsuleButton?
    var keyLoopEditSnippetButton: CapsuleButton?
    var keyLoopDeleteSnippetButton: CapsuleButton?
    var singleSelectionActionControls: [NSControl] {
        [keyLoopEditSnippetButton, keyLoopDeleteSnippetButton].compactMap { $0 }
    }
    var keyLoopStatsButton: NSView?
    var keyLoopUtilityOverflowButton: NSView?
    var keyLoopBulkSelectAllButton: NSView?
    var keyLoopBulkDeleteButton: NSView?
    /// Trailing-edge coalescing for `filterChanged`. Short enough to feel immediate, long
    /// enough that a burst of keystrokes runs the pipeline once.
    static let filterDebounceInterval: TimeInterval = 0.12
    var filterDebounce: DispatchWorkItem?
    /// Conflict IDs for the `.conflicts` chip, cached against `SnippetStore.libraryRevision`.
    var cachedConflictIDs: Set<UUID>?
    var cachedConflictRevision: UInt64?
    /// Any write other than the load in `reloadGroups` (an optimistic local edit) drops the
    /// revision, because `groups` no longer is the library that revision names.
    var groups: [SnippetGroup] = [] {
        didSet {
            groupsRevision = nil
            groupTree = SnippetGroupTree(groups: groups)
            sidebarTags = SidebarTagEntry.build(from: groups)
        }
    }
    var groupTree = SnippetGroupTree(groups: [])
    var sidebarTags: [SidebarTagEntry] = []
    var sidebarNodes: [SidebarNodeKey: SidebarNode] = [:]
    var hasExpandedInitialSidebar = false
    /// `SnippetStore.libraryRevision` that `groups` was loaded at.
    var groupsRevision: UInt64?
    /// Set while `reloadGroups` re-selects the sidebar row itself. The outline's selection
    /// callback would otherwise re-filter the table without the mutation clamp (and clear the
    /// pending clamp) before `reloadGroups` applies it, dropping the selection after a delete.
    var isSyncingGroupOutline = false
    var sidebarSelection: SnippetManagerSidebarSelection = .allSnippets
    var selectedGroupID: UUID? {
        get {
            if case .group(let id) = sidebarSelection { return id }
            return nil
        }
        set {
            if let id = newValue {
                sidebarSelection = .group(id)
            } else {
                sidebarSelection = .allSnippets
            }
        }
    }
    var snippets: [SnippetModel] = []
    var statsPill = PillBadgeView(text: "", tint: DevTypeTheme.accent)
    let emptyState = EmptyStateView()
    let loc = LocalizationManager.shared

    // Density & Filter Chips
    var activeFilter: SnippetListFilter = .all
    var isCompactDensity: Bool = false
    let densityControl = DevTypeTheme.makeSegmentedControl()
    private let filterChipsStack = NSStackView()
    private let filterOverflow = NSScrollView()
    var filterChipButtons: [SnippetFilterChip: CapsuleButton] = [:]

    // Bulk Operations Bar
    let bulkBar = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.12))
    let selectedCountLabel = DevTypeTheme.makeLabel("", style: .footnote, weight: .bold, color: DevTypeTheme.textPrimary)
    var primaryActionBar: NSStackView?
    var utilityActionBar: NSStackView?
    weak var bulkOverflowButton: NSPopUpButton?

    // Inline Inspector (third column or adaptive popover below 940pt)
    let inspectorCard = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.05))
    let inspectorPopover = NSPopover()
    /// The popover's focus manager is owned by the inspector, so the popover and the inspector's
    /// own hooks rebuild one key-view loop instead of two managers rewiring the same window.
    var inspectorPopoverFocusManager: WindowFocusManager { inspectorController.popoverFocusManager }
    weak var inspectorPopoverReturnResponder: NSResponder?
    lazy var inspectorController = SnippetInspectorPaneController(
        loc: loc,
        accessibilityCoordinator: accessibilityCoordinator
    )
    var userWantsInspectorVisible: Bool
    private(set) var isInspectorCurrentlyVisible = false
    private(set) var isInspectorDocked = false
    private(set) var isInspectorPopoverShown = false
    var isTransitioningInspectorHost = false
    var isConfirmingInspectorDiscard = false
    /// Set when AppKit dismisses the compact-width popover on its own (an outside click on a
    /// semitransient popover). The user's docked preference is left alone, so widening past
    /// 940pt re-docks the inspector; only the compact popover stays down until asked for again.
    var isInspectorPopoverDismissedTransiently = false
    var inspectorToggleButton: GlassIconButton?
    var inspectorDockedConstraints: [NSLayoutConstraint] = []
    var listCardTrailingToMainConstraint: NSLayoutConstraint?
    var listCardTrailingToInspectorConstraint: NSLayoutConstraint?
    var inspectorWidthConstraint: NSLayoutConstraint?
    var inspectorTrailingConstraint: NSLayoutConstraint?
    var isRestoringSelectionForInspectorGuard = false
    var lastCommittedTableSelection = IndexSet()
    var lastCommittedSidebarSelection: SnippetManagerSidebarSelection = .allSnippets

    // §4.6: sorting + undo.
    var sortPopup = DevTypeTheme.makePopUpButton()
    var sortMode: SnippetSortMode = {
        let raw = UserDefaults.standard.integer(forKey: SnippetSortMode.defaultsKey)
        return SnippetSortMode(rawValue: raw) ?? .manual
    }()
    let restorationState: SnippetManagerLocalizationState?
    var pendingRestoredSnippetIDs: Set<UUID> = []
    var hasResolvedInitialGroupSelection: Bool

    /// §4.6: there was no `UndoManager` / `registerUndo` anywhere in `Sources/`.
    /// Delete was a modal confirm and then gone forever, and the Edit menu's ⌘Z
    /// only ever reached `NSTextView`'s field editor.
    ///
    /// Undo here is snapshot-based for model-only mutations whose UUID-to-resource
    /// projection is unchanged. Resource-changing operations still commit safely, but are
    /// deliberately withheld from the undo stack so undo cannot recreate a secret without its
    /// Keychain value or an image snippet after its attachment was deleted.
    let snippetUndoManager: UndoManager
    let snippetUndoTarget: SnippetManagerUndoTarget

    /// §0.3: non-modal banner for an unreadable / unwritable / conflicted library.
    let healthBanner = LibraryHealthBannerView()
    private var healthToken: UUID?

    /// Returning our manager from the responder chain is what makes the standard
    /// Edit ▸ Undo item (and ⌘Z) reach snippet edits when the table has focus,
    /// while a focused text field still gets its own field-editor undo.
    override var undoManager: UndoManager? { snippetUndoManager }

    init(
        restorationState: SnippetManagerLocalizationState? = nil,
        snippetUndoManager: UndoManager = UndoManager(),
        snippetUndoTarget: SnippetManagerUndoTarget = SnippetManagerUndoTarget()
    ) {
        self.restorationState = restorationState
        self.snippetUndoManager = snippetUndoManager
        self.snippetUndoTarget = snippetUndoTarget
        self.hasResolvedInitialGroupSelection = restorationState != nil
        self.userWantsInspectorVisible = restorationState?.isInspectorVisible
            ?? SnippetInspectorLayoutPolicy.loadPersistedVisibility()
        super.init(nibName: nil, bundle: nil)
        snippetUndoTarget.owner = self

        guard let restorationState else { return }
        if let restoredSidebar = restorationState.sidebarSelection {
            sidebarSelection = restoredSidebar
        } else {
            selectedGroupID = restorationState.selectedGroupID
        }
        pendingRestoredSnippetIDs = restorationState.selectedSnippetIDs
        activeFilter = restorationState.filter
        isCompactDensity = restorationState.isCompactDensity
        sortMode = restorationState.sortMode
        filterField.stringValue = restorationState.filterText
    }

    required init?(coder: NSCoder) {
        restorationState = nil
        snippetUndoManager = UndoManager()
        snippetUndoTarget = SnippetManagerUndoTarget()
        hasResolvedInitialGroupSelection = false
        userWantsInspectorVisible = SnippetInspectorLayoutPolicy.loadPersistedVisibility()
        super.init(coder: coder)
        snippetUndoTarget.owner = self
    }

    lazy var groupContextMenu: NSMenu = {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        return menu
    }()

    lazy var snippetContextMenu: NSMenu = {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        return menu
    }()

    override func loadView() {
        let mainView = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })
        mainView.onPerformKeyEquivalent = { [weak self] event in
            guard let self else { return false }
            if KeyboardNavigation.handleSearchShortcut(event, searchField: self.filterField) {
                return true
            }
            if KeyboardNavigation.isNewItemShortcut(event) {
                self.addSnippet()
                return true
            }
            if KeyboardNavigation.isAddSubgroupShortcut(event) {
                return self.performAddSubgroupCommand()
            }
            if KeyboardNavigation.isMoveToGroupShortcut(event) {
                if self.isOutlineViewFocused {
                    return self.presentMoveGroupToParentMenuForSelection()
                }
                return self.presentMoveToGroupMenuForSelection()
            }
            if KeyboardNavigation.isMoveUpShortcut(event) {
                if self.isOutlineViewFocused {
                    return self.moveSelectedGroup(direction: .up)
                }
                if self.isSnippetTableFocused {
                    return self.moveSelectedSnippets(direction: .up)
                }
            }
            if KeyboardNavigation.isMoveDownShortcut(event) {
                if self.isOutlineViewFocused {
                    return self.moveSelectedGroup(direction: .down)
                }
                if self.isSnippetTableFocused {
                    return self.moveSelectedSnippets(direction: .down)
                }
            }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if flags == [.option, .command],
               event.keyCode == UInt16(kVK_ANSI_I) || event.charactersIgnoringModifiers?.lowercased() == "i" {
                self.toggleInspector()
                return true
            }
            if flags == [.command],
               event.keyCode == UInt16(kVK_ANSI_S) || event.charactersIgnoringModifiers?.lowercased() == "s",
               self.isInspectorCurrentlyVisible,
               self.inspectorController.hasUnsavedChanges {
                self.inspectorController.saveTapped()
                return true
            }
            return false
        }

        // MARK: Header (below the 34pt traffic-light strip)
        let logo = ThemedImageView(
            border: { DevTypeTheme.accent.withAlphaComponent(0.4) },
            borderWidth: 1,
            cornerRadius: 7,
            masksToBounds: true
        )
        logo.translatesAutoresizingMaskIntoConstraints = false
        logo.image = DevTypeTheme.load3DLogoImage(size: NSSize(width: 28, height: 28))
        logo.imageScaling = .scaleProportionallyUpOrDown

        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("manager.title"),
            style: .title, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        statsPill.translatesAutoresizingMaskIntoConstraints = false

        filterField.translatesAutoresizingMaskIntoConstraints = false
        filterField.placeholderString = loc.s("manager.filter")
        filterField.toolTip = loc.s("search.syntax.hint")
        filterField.target = self
        filterField.action = #selector(filterChanged)
        filterField.controlSize = .regular
        filterField.setAccessibilityLabel(loc.s("manager.filter"))

        // Density control
        densityControl.segmentCount = 2
        densityControl.setLabel(loc.s("manager.density.comfortable"), forSegment: 0)
        densityControl.setLabel(loc.s("manager.density.compact"), forSegment: 1)
        densityControl.selectedSegment = isCompactDensity ? 1 : 0
        densityControl.target = self
        densityControl.action = #selector(densityChanged)
        densityControl.controlSize = .small
        densityControl.translatesAutoresizingMaskIntoConstraints = false
        densityControl.setAccessibilityLabel(loc.s("ax.manager.density"))

        // §4.6: sort control.
        sortPopup.translatesAutoresizingMaskIntoConstraints = false
        sortPopup.removeAllItems()
        for mode in SnippetSortMode.allCases {
            sortPopup.addItem(withTitle: mode.title)
            sortPopup.lastItem?.tag = mode.rawValue
        }
        sortPopup.selectItem(withTag: sortMode.rawValue)
        sortPopup.target = self
        sortPopup.action = #selector(sortModeChanged)
        sortPopup.controlSize = .small
        sortPopup.toolTip = loc.s("manager.sort.hint")
        sortPopup.setAccessibilityLabel(loc.s("manager.sort"))

        let secretsButton = CapsuleButton(
            title: loc.s("secrets.title"),
            symbol: "key.fill",
            trailingSymbol: "arrow.up.right.square",
            style: .secondary,
            target: self,
            action: #selector(openSecrets)
        )
        secretsButton.identifier = NSUserInterfaceItemIdentifier("manager.secretsButton")
        secretsButton.controlSize = .small
        secretsButton.toolTip = loc.s("manager.secrets.tooltip")
        secretsButton.setAccessibilityHelp(loc.s("manager.secrets.tooltip"))

        let inspectorToggle = GlassIconButton(
            symbol: "sidebar.right",
            accessibilityLabel: loc.s("inspector.toggle"),
            target: self,
            action: #selector(toggleInspector)
        )
        inspectorToggle.identifier = NSUserInterfaceItemIdentifier("manager.inspectorToggleButton")
        inspectorToggle.toolTip = loc.s("inspector.toggle")
        inspectorToggleButton = inspectorToggle

        let settingsButton = GlassIconButton(
            symbol: "gearshape",
            accessibilityLabel: loc.s("manager.settings"),
            target: self,
            action: #selector(openSettings)
        )
        settingsButton.toolTip = loc.s("manager.settings")
        keyLoopSecretsButton = secretsButton
        keyLoopInspectorToggleButton = inspectorToggle
        keyLoopSettingsButton = settingsButton

        mainView.addSubview(logo)
        mainView.addSubview(titleLabel)
        mainView.addSubview(statsPill)
        mainView.addSubview(densityControl)
        mainView.addSubview(sortPopup)
        mainView.addSubview(filterField)
        mainView.addSubview(secretsButton)
        mainView.addSubview(inspectorToggle)
        mainView.addSubview(settingsButton)

        // MARK: Sidebar (groups) — glass card
        let sidebarCard = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.05))
        sidebarCard.translatesAutoresizingMaskIntoConstraints = false
        mainView.addSubview(sidebarCard)
        let sidebarContent = sidebarCard.contentView

        let groupsCaption = DevTypeTheme.makeLabel(
            loc.s("manager.groups.caption"),
            style: .tiny, weight: .bold,
            color: DevTypeTheme.textTertiary
        )
        groupsCaption.translatesAutoresizingMaskIntoConstraints = false
        sidebarContent.addSubview(groupsCaption)

        let addGroupCaptionButton = ThemedButton(
            background: { DevTypeTheme.subtleControlFill },
            cornerRadius: 4
        )
        addGroupCaptionButton.isBordered = false
        addGroupCaptionButton.title = ""
        addGroupCaptionButton.image = DevTypeTheme.tintedSymbol("plus", size: 9, weight: .bold, color: DevTypeTheme.textSecondary)
        addGroupCaptionButton.imageScaling = .scaleProportionallyUpOrDown
        addGroupCaptionButton.imagePosition = .imageOnly
        addGroupCaptionButton.toolTip = loc.s("manager.group.add")
        addGroupCaptionButton.dtSetAccessibilityElement(true)
        addGroupCaptionButton.setAccessibilityRole(.button)
        addGroupCaptionButton.setAccessibilityLabel(loc.s("manager.group.add"))
        addGroupCaptionButton.target = self
        addGroupCaptionButton.action = #selector(addGroup)
        addGroupCaptionButton.translatesAutoresizingMaskIntoConstraints = false
        keyLoopAddGroupButton = addGroupCaptionButton
        sidebarContent.addSubview(addGroupCaptionButton)

        groupScroll.translatesAutoresizingMaskIntoConstraints = false
        groupScroll.hasVerticalScroller = true
        groupScroll.autohidesScrollers = true
        groupScroll.borderType = .noBorder
        groupScroll.drawsBackground = false

        groupOutline.headerView = nil
        groupOutline.dataSource = self
        groupOutline.delegate = self
        groupOutline.rowSizeStyle = .default
        groupOutline.dtBindRowHeight(base: 30)
        groupOutline.intercellSpacing = NSSize(width: 0, height: 2)
        groupOutline.backgroundColor = .clear
        groupOutline.selectionHighlightStyle = .regular
        groupOutline.indentationPerLevel = 14
        groupOutline.autoresizesOutlineColumn = true
        groupOutline.registerForDraggedTypes([SnippetManagerDragType.group, SnippetManagerDragType.snippet])
        groupOutline.menu = groupContextMenu
        groupOutline.setAccessibilityLabel(loc.s("ax.groupsTable"))
        groupOutline.onKeyDown = { [weak self] event in
            self?.handleGroupKeyDown(event) ?? false
        }
        let groupCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("group"))
        groupCol.title = loc.s("manager.groups.caption")
        groupOutline.addTableColumn(groupCol)
        groupOutline.outlineTableColumn = groupCol
        groupScroll.documentView = groupOutline
        sidebarContent.addSubview(groupScroll)

        let newGroupBar = ThemedBarContainer(
            topPadding: 9,
            bottomPadding: 7,
            minimumHeight: 42,
            showsTopHairline: true,
            hairlineInset: 10
        )
        let newGroupButton = CapsuleButton(
            title: loc.s("manager.group.add"),
            symbol: "folder.badge.plus",
            style: .secondary,
            target: self,
            action: #selector(addGroup)
        )
        keyLoopNewGroupButton = newGroupButton
        newGroupBar.contentView.addSubview(newGroupButton)
        sidebarContent.addSubview(newGroupBar)

        let addGroupCaptionWidth = addGroupCaptionButton.widthAnchor.constraint(equalToConstant: 18)
        let addGroupCaptionHeight = addGroupCaptionButton.heightAnchor.constraint(equalToConstant: 18)
        addGroupCaptionButtonWidthConstraint = addGroupCaptionWidth
        addGroupCaptionButtonHeightConstraint = addGroupCaptionHeight

        NSLayoutConstraint.activate([
            groupsCaption.topAnchor.constraint(equalTo: sidebarContent.topAnchor, constant: 12),
            groupsCaption.leadingAnchor.constraint(equalTo: sidebarContent.leadingAnchor, constant: 16),

            addGroupCaptionButton.trailingAnchor.constraint(equalTo: sidebarContent.trailingAnchor, constant: -10),
            addGroupCaptionButton.centerYAnchor.constraint(equalTo: groupsCaption.centerYAnchor),
            addGroupCaptionWidth,
            addGroupCaptionHeight,

            groupScroll.topAnchor.constraint(equalTo: groupsCaption.bottomAnchor, constant: 6),
            groupScroll.leadingAnchor.constraint(equalTo: sidebarContent.leadingAnchor),
            groupScroll.trailingAnchor.constraint(equalTo: sidebarContent.trailingAnchor),
            groupScroll.bottomAnchor.constraint(equalTo: newGroupBar.topAnchor, constant: -4),

            newGroupBar.leadingAnchor.constraint(equalTo: sidebarContent.leadingAnchor),
            newGroupBar.trailingAnchor.constraint(equalTo: sidebarContent.trailingAnchor),
            newGroupBar.bottomAnchor.constraint(equalTo: sidebarContent.bottomAnchor),

            newGroupButton.centerXAnchor.constraint(equalTo: newGroupBar.contentView.centerXAnchor),
            newGroupButton.topAnchor.constraint(equalTo: newGroupBar.contentView.topAnchor),
            newGroupButton.bottomAnchor.constraint(equalTo: newGroupBar.contentView.bottomAnchor)
        ])

        // MARK: Snippet list — glass card
        let listCard = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.05))
        listCard.translatesAutoresizingMaskIntoConstraints = false
        let listContent = listCard.contentView

        // Filter Chips Bar. Localized filter labels can overflow the list column at the
        // window's supported 700pt minimum. Keep the direct, glanceable chips, but put
        // them in an explicit horizontal overflow strip rather than letting Auto Layout
        // push the last controls through the card edge.
        filterChipsStack.orientation = .horizontal
        filterChipsStack.alignment = .centerY
        filterChipsStack.spacing = 6
        filterChipsStack.translatesAutoresizingMaskIntoConstraints = false
        for chip in SnippetFilterChip.allCases {
            let btn = CapsuleButton(
                title: loc.s(chip.localizationKey),
                style: chip == activeFilter.chip ? .primary : .secondary,
                target: self,
                action: #selector(filterChipTapped(_:))
            )
            btn.tag = chip.rawValue
            btn.controlSize = .small
            filterChipButtons[chip] = btn
            filterChipsStack.addArrangedSubview(btn)
        }
        updateFilterChipStates()
        filterOverflow.identifier = NSUserInterfaceItemIdentifier("manager.filterOverflow")
        filterOverflow.translatesAutoresizingMaskIntoConstraints = false
        filterOverflow.hasHorizontalScroller = true
        filterOverflow.hasVerticalScroller = false
        filterOverflow.autohidesScrollers = true
        filterOverflow.scrollerStyle = .overlay
        filterOverflow.borderType = .noBorder
        filterOverflow.drawsBackground = false
        filterOverflow.horizontalScrollElasticity = .allowed
        filterOverflow.verticalScrollElasticity = .none
        filterOverflow.automaticallyAdjustsContentInsets = false
        filterOverflow.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 14, right: 0)
        filterOverflow.setAccessibilityLabel(loc.s("manager.filter"))
        filterOverflow.documentView = filterChipsStack
        listContent.addSubview(filterOverflow)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        tableView.usesAlternatingRowBackgroundColors = false
        tableView.backgroundColor = .clear
        tableView.gridStyleMask = []
        tableView.headerView = nil
        tableView.dtBindRowHeight(base: isCompactDensity ? 38 : 58)
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.selectionHighlightStyle = .regular
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = true
        tableView.doubleAction = #selector(editSelectedSnippet)
        tableView.target = self
        tableView.menu = snippetContextMenu
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row")))
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel(loc.s("ax.snippetsTable"))
        tableView.registerForDraggedTypes([SnippetManagerDragType.snippet])
        tableView.draggingDestinationFeedbackStyle = .gap
        tableView.onWillHandleInput = { [weak self] in self?.flushPendingFilter() }
        tableView.onKeyDown = { [weak self] event in
            self?.handleSnippetKeyDown(event) ?? false
        }
        scrollView.documentView = tableView
        listContent.addSubview(scrollView)

        healthBanner.isHidden = true
        listContent.addSubview(healthBanner)

        emptyState.isHidden = true
        listContent.addSubview(emptyState)
        mainView.addSubview(listCard)

        // MARK: Inline Inspector — collapsible third glass card or adaptive popover
        inspectorCard.identifier = NSUserInterfaceItemIdentifier("manager.inspectorCard")
        inspectorCard.translatesAutoresizingMaskIntoConstraints = false
        inspectorCard.isHidden = true
        inspectorPopover.delegate = self
        inspectorPopover.behavior = .semitransient
        addChild(inspectorController)
        let inspectorView = inspectorController.view
        inspectorView.translatesAutoresizingMaskIntoConstraints = false
        inspectorCard.contentView.addSubview(inspectorView)
        mainView.addSubview(inspectorCard)

        inspectorController.groupsProvider = { [weak self] in self?.groups ?? [] }
        inspectorController.onRequestSave = { [weak self] commit, done in
            self?.commitInlineInspectorEdit(
                original: commit.original,
                updated: commit.updated,
                pendingRTFDDocument: commit.pendingRTFDDocument
            ) { _ in
                done?()
            }
        }
        inspectorController.onRequestAdvancedEditor = { [weak self] snippet in
            self?.openAdvancedEditorFromInspector(for: snippet)
        }
        inspectorController.onRequestToggleInspector = { [weak self] in
            self?.toggleInspector()
        }
        inspectorController.onRequestDismissPopover = { [weak self] in
            guard let self, self.isInspectorPopoverShown else { return }
            self.setInspectorUserPreference(false)
        }
        inspectorController.onDraftStateChanged = { [weak self] in
            guard let self else { return }
            self.updateInspectorToggleAppearance()
            self.refreshInspectorKeyViewLoop()
        }
        inspectorController.onKeyLoopNeedsUpdate = { [weak self] in
            self?.refreshInspectorKeyViewLoop()
        }

        inspectorDockedConstraints = [
            inspectorView.topAnchor.constraint(equalTo: inspectorCard.contentView.topAnchor),
            inspectorView.leadingAnchor.constraint(equalTo: inspectorCard.contentView.leadingAnchor),
            inspectorView.trailingAnchor.constraint(equalTo: inspectorCard.contentView.trailingAnchor),
            inspectorView.bottomAnchor.constraint(equalTo: inspectorCard.contentView.bottomAnchor)
        ]
        NSLayoutConstraint.activate(inspectorDockedConstraints)

        NSLayoutConstraint.activate([
            filterOverflow.topAnchor.constraint(equalTo: listContent.topAnchor, constant: 8),
            filterOverflow.leadingAnchor.constraint(equalTo: listContent.leadingAnchor, constant: 10),
            filterOverflow.trailingAnchor.constraint(equalTo: listContent.trailingAnchor, constant: -10),
            filterOverflow.heightAnchor.constraint(equalTo: filterChipsStack.heightAnchor, constant: 14),

            // Preserve the stack's intrinsic width: that width is the scrollable document.
            // A trailing pin would instead compress every required-width capsule.
            filterChipsStack.leadingAnchor.constraint(equalTo: filterOverflow.contentView.leadingAnchor),
            filterChipsStack.topAnchor.constraint(equalTo: filterOverflow.contentView.topAnchor),
            filterChipsStack.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),

            healthBanner.topAnchor.constraint(equalTo: filterOverflow.bottomAnchor, constant: 4),
            healthBanner.leadingAnchor.constraint(equalTo: listContent.leadingAnchor, constant: 8),
            healthBanner.trailingAnchor.constraint(equalTo: listContent.trailingAnchor, constant: -8),

            scrollView.topAnchor.constraint(equalTo: healthBanner.bottomAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: listContent.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: listContent.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: listContent.bottomAnchor, constant: -6),

            emptyState.centerXAnchor.constraint(equalTo: listContent.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: listContent.centerYAnchor, constant: -8),
            emptyState.leadingAnchor.constraint(greaterThanOrEqualTo: listContent.leadingAnchor, constant: 24),
            emptyState.trailingAnchor.constraint(lessThanOrEqualTo: listContent.trailingAnchor, constant: -24)
        ])

        // MARK: Standard Action Bar
        let addButton = SplitCapsuleButton(
            title: loc.s("manager.add"),
            symbol: "plus",
            disclosureTooltip: loc.s("manager.add.template.tooltip"),
            target: self,
            primaryAction: #selector(addSnippet),
            disclosureAction: #selector(addSnippetFromTemplate)
        )
        let editButton = CapsuleButton(
            title: loc.s("manager.edit"),
            symbol: "pencil",
            style: .secondary,
            target: self,
            action: #selector(editSelectedSnippet)
        )
        let deleteButton = CapsuleButton(
            title: loc.s("manager.delete"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(deleteSnippet)
        )
        let statsButton = CapsuleButton(
            title: loc.s("manager.stats.button"),
            symbol: "chart.bar",
            style: .secondary,
            target: self,
            action: #selector(openStatistics)
        )
        let utilityOverflow = makeActionOverflow(
            identifier: "manager.utilityOverflow",
            title: loc.s("manager.moreActions"),
            symbol: "ellipsis.circle",
            actions: [
                (loc.s("manager.bulk.findReplace"), #selector(bulkFindAndReplaceFromUtility)),
                (loc.s("manager.import"), #selector(importSnippets)),
                (loc.s("import.source.macOSTextReplacements"), #selector(importMacOSTextReplacements)),
                (loc.s("manager.export"), #selector(exportSnippets)),
                (loc.s("manager.reset"), #selector(resetDefaults))
            ]
        )
        keyLoopAddSnippetButton = addButton
        keyLoopEditSnippetButton = editButton
        keyLoopDeleteSnippetButton = deleteButton
        keyLoopStatsButton = statsButton
        keyLoopUtilityOverflowButton = utilityOverflow

        let primaryStack = NSStackView(views: [addButton, editButton, deleteButton])
        primaryStack.orientation = .horizontal
        primaryStack.spacing = 10
        primaryStack.translatesAutoresizingMaskIntoConstraints = false
        primaryStack.setContentHuggingPriority(.required, for: .vertical)
        primaryActionBar = primaryStack

        let utilityStack = NSStackView(views: [statsButton, utilityOverflow])
        utilityStack.orientation = .horizontal
        utilityStack.spacing = 10
        utilityStack.translatesAutoresizingMaskIntoConstraints = false
        utilityStack.setContentHuggingPriority(.required, for: .vertical)
        utilityActionBar = utilityStack

        // MARK: Bulk Actions Bar
        bulkBar.translatesAutoresizingMaskIntoConstraints = false
        bulkBar.isHidden = true
        let bulkContent = bulkBar.contentView

        let bulkDeleteBtn = CapsuleButton(title: loc.s("manager.bulk.delete"), style: .destructive, target: self, action: #selector(bulkDeleteSelected))
        let bulkSelectAllBtn = CapsuleButton(title: loc.s("manager.bulk.selectAll"), style: .secondary, target: self, action: #selector(selectAllSnippets))
        keyLoopBulkDeleteButton = bulkDeleteBtn
        keyLoopBulkSelectAllButton = bulkSelectAllBtn
        let bulkOverflow = makeActionOverflow(
            identifier: "manager.bulkOverflow",
            title: loc.s("manager.bulk.actions"),
            symbol: "ellipsis.circle",
            actions: [
                (loc.s("manager.bulk.enable"), #selector(bulkEnableSelected)),
                (loc.s("manager.bulk.disable"), #selector(bulkDisableSelected)),
                (loc.s("manager.bulk.pin"), #selector(bulkPinSelected)),
                (loc.s("manager.bulk.unpin"), #selector(bulkUnpinSelected)),
                (loc.s("manager.bulk.manageTags"), #selector(bulkManageTagsSelected)),
                (loc.s("manager.bulk.moveToGroup"), #selector(bulkMoveFromOverflow(_:))),
                (loc.s("manager.bulk.duplicate"), #selector(bulkDuplicateSelected)),
                (loc.s("manager.bulk.prefixSuffix"), #selector(bulkPrefixSuffixSelected)),
                (loc.s("manager.bulk.findReplace"), #selector(bulkFindAndReplaceSelected)),
                (loc.s("manager.bulk.export"), #selector(bulkExportSelected))
            ]
        )
        bulkOverflowButton = bulkOverflow

        let bulkLeftStack = NSStackView(views: [selectedCountLabel, bulkOverflow])
        bulkLeftStack.orientation = .horizontal
        bulkLeftStack.spacing = 8
        bulkLeftStack.alignment = .centerY
        bulkLeftStack.translatesAutoresizingMaskIntoConstraints = false
        selectedCountLabel.lineBreakMode = .byTruncatingTail
        selectedCountLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let bulkRightStack = NSStackView(views: [bulkSelectAllBtn, bulkDeleteBtn])
        bulkRightStack.orientation = .horizontal
        bulkRightStack.spacing = 8
        bulkRightStack.alignment = .centerY
        bulkRightStack.translatesAutoresizingMaskIntoConstraints = false

        let bulkBarContainer = ThemedBarContainer(
            verticalPadding: 9,
            horizontalPadding: 12,
            minimumHeight: 44
        )
        bulkBarContainer.contentView.addSubview(bulkLeftStack)
        bulkBarContainer.contentView.addSubview(bulkRightStack)
        bulkContent.addSubview(bulkBarContainer)

        NSLayoutConstraint.activate([
            bulkBarContainer.topAnchor.constraint(equalTo: bulkContent.topAnchor),
            bulkBarContainer.bottomAnchor.constraint(equalTo: bulkContent.bottomAnchor),
            bulkBarContainer.leadingAnchor.constraint(equalTo: bulkContent.leadingAnchor),
            bulkBarContainer.trailingAnchor.constraint(equalTo: bulkContent.trailingAnchor),

            bulkLeftStack.leadingAnchor.constraint(equalTo: bulkBarContainer.contentView.leadingAnchor),
            bulkLeftStack.centerYAnchor.constraint(equalTo: bulkBarContainer.contentView.centerYAnchor),
            bulkLeftStack.topAnchor.constraint(greaterThanOrEqualTo: bulkBarContainer.contentView.topAnchor),
            bulkLeftStack.bottomAnchor.constraint(lessThanOrEqualTo: bulkBarContainer.contentView.bottomAnchor),
            bulkLeftStack.trailingAnchor.constraint(lessThanOrEqualTo: bulkRightStack.leadingAnchor, constant: -8),

            bulkRightStack.trailingAnchor.constraint(equalTo: bulkBarContainer.contentView.trailingAnchor),
            bulkRightStack.centerYAnchor.constraint(equalTo: bulkBarContainer.contentView.centerYAnchor),
            bulkRightStack.topAnchor.constraint(greaterThanOrEqualTo: bulkBarContainer.contentView.topAnchor),
            bulkRightStack.bottomAnchor.constraint(lessThanOrEqualTo: bulkBarContainer.contentView.bottomAnchor)
        ])

        mainView.addSubview(primaryStack)
        mainView.addSubview(utilityStack)
        mainView.addSubview(bulkBar)

        let preferredFilterWidth = filterField.widthAnchor.constraint(equalToConstant: 200)
        // Below the window's stay-put priority so narrowing the window shrinks the filter
        // field toward its 110pt minimum instead of the field holding the window open at
        // its preferred width; otherwise the header alone keeps the manager wider than the
        // 940pt breakpoint and the compact popover inspector can never be reached.
        preferredFilterWidth.priority = NSLayoutConstraint.Priority(
            NSLayoutConstraint.Priority.windowSizeStayPut.rawValue - 1
        )

        let listTrailingMain = listCard.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -16)
        let listTrailingInspector = listCard.trailingAnchor.constraint(equalTo: inspectorCard.leadingAnchor, constant: -12)
        let inspectorWidth = inspectorCard.widthAnchor.constraint(equalToConstant: SnippetInspectorLayoutPolicy.inspectorWidth)
        let inspectorTrailing = inspectorCard.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -16)
        listCardTrailingToMainConstraint = listTrailingMain
        listCardTrailingToInspectorConstraint = listTrailingInspector
        inspectorWidthConstraint = inspectorWidth
        inspectorTrailingConstraint = inspectorTrailing

        NSLayoutConstraint.activate([
            logo.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 20),
            logo.topAnchor.constraint(equalTo: mainView.topAnchor, constant: 40),
            logo.widthAnchor.constraint(equalToConstant: 28),
            logo.heightAnchor.constraint(equalToConstant: 28),

            titleLabel.leadingAnchor.constraint(equalTo: logo.trailingAnchor, constant: 10),
            titleLabel.centerYAnchor.constraint(equalTo: logo.centerYAnchor),

            statsPill.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 10),
            statsPill.centerYAnchor.constraint(equalTo: logo.centerYAnchor),

            settingsButton.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -20),
            settingsButton.centerYAnchor.constraint(equalTo: logo.centerYAnchor),

            inspectorToggle.trailingAnchor.constraint(equalTo: settingsButton.leadingAnchor, constant: -8),
            inspectorToggle.centerYAnchor.constraint(equalTo: logo.centerYAnchor),

            secretsButton.trailingAnchor.constraint(equalTo: inspectorToggle.leadingAnchor, constant: -8),
            secretsButton.centerYAnchor.constraint(equalTo: logo.centerYAnchor),

            filterField.trailingAnchor.constraint(equalTo: secretsButton.leadingAnchor, constant: -8),
            filterField.centerYAnchor.constraint(equalTo: logo.centerYAnchor),
            filterField.widthAnchor.constraint(greaterThanOrEqualToConstant: 110),
            preferredFilterWidth,

            sortPopup.trailingAnchor.constraint(equalTo: filterField.leadingAnchor, constant: -8),
            sortPopup.centerYAnchor.constraint(equalTo: logo.centerYAnchor),

            densityControl.trailingAnchor.constraint(equalTo: sortPopup.leadingAnchor, constant: -8),
            densityControl.centerYAnchor.constraint(equalTo: logo.centerYAnchor),
            densityControl.leadingAnchor.constraint(greaterThanOrEqualTo: statsPill.trailingAnchor, constant: 10),

            sidebarCard.topAnchor.constraint(equalTo: logo.bottomAnchor, constant: 14),
            sidebarCard.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 16),
            sidebarCard.bottomAnchor.constraint(equalTo: primaryStack.topAnchor, constant: -14),
            sidebarCard.widthAnchor.constraint(equalToConstant: 224),

            listCard.topAnchor.constraint(equalTo: sidebarCard.topAnchor),
            listCard.leadingAnchor.constraint(equalTo: sidebarCard.trailingAnchor, constant: 12),
            listTrailingMain,
            listCard.bottomAnchor.constraint(equalTo: sidebarCard.bottomAnchor),

            inspectorCard.topAnchor.constraint(equalTo: sidebarCard.topAnchor),
            inspectorCard.bottomAnchor.constraint(equalTo: sidebarCard.bottomAnchor),

            primaryStack.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 20),
            primaryStack.bottomAnchor.constraint(equalTo: mainView.bottomAnchor, constant: -16),
            primaryStack.trailingAnchor.constraint(lessThanOrEqualTo: utilityStack.leadingAnchor, constant: -10),

            utilityStack.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -20),
            utilityStack.bottomAnchor.constraint(equalTo: mainView.bottomAnchor, constant: -16),

            bulkBar.leadingAnchor.constraint(equalTo: mainView.leadingAnchor, constant: 16),
            bulkBar.trailingAnchor.constraint(equalTo: mainView.trailingAnchor, constant: -16),
            bulkBar.bottomAnchor.constraint(equalTo: mainView.bottomAnchor, constant: -12)
        ])

        let handoff = SearchFieldTableHandoffDelegate(
            searchField: filterField,
            tableView: tableView,
            onFlushPendingFilter: { [weak self] in self?.flushPendingFilter() },
            onClearSearch: { [weak self] in self?.clearFilter() }
        )
        searchFieldHandoff = handoff
        filterField.delegate = handoff
        mainView.onDidMoveToWindow = { [weak self] window in
            guard let self else { return }
            if let window {
                self.attachFocusManager(to: window)
            } else {
                self.focusManager.detach()
            }
        }
        listErgonomics.updateSelectionActionControls(
            singleSelectionActionControls,
            isEnabled: tableView.selectedRowIndexes.count == 1
        )

        self.view = mainView
        rebuildKeyViewLoop()
    }

    /// A compact pull-down preserves every secondary action without forcing translated
    /// button labels to compete for one horizontal row. The first item is a disabled
    /// title; the remaining items retain their direct controller selectors.
    private func makeActionOverflow(
        identifier: String,
        title: String,
        symbol: String,
        actions: [(title: String, action: Selector)]
    ) -> NSPopUpButton {
        let popup = DevTypeTheme.makePopUpButton(pullsDown: true, style: .caption2, weight: .semibold)
        popup.identifier = NSUserInterfaceItemIdentifier(identifier)
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.controlSize = .small
        popup.bezelStyle = .rounded
        popup.addItem(withTitle: title)
        popup.item(at: 0)?.image = DevTypeTheme.tintedSymbol(
            symbol,
            size: 11,
            weight: .semibold,
            color: DevTypeTheme.textSecondary
        )
        popup.item(at: 0)?.isEnabled = false
        for item in actions {
            popup.addItem(withTitle: item.title)
            popup.lastItem?.target = self
            popup.lastItem?.action = item.action
        }
        popup.setAccessibilityLabel(title)
        popup.toolTip = title
        return popup
    }

    private var listenerToken: UUID?
    private var imageMaterializationObserver: NSObjectProtocol?

    override func viewDidLoad() {
        super.viewDidLoad()
        if listenerToken == nil {
            listenerStore = library
            listenerToken = library.addGroupListener { [weak self] _ in
                DispatchQueue.main.async { self?.reloadGroups() }
            }
        }
        if imageMaterializationObserver == nil {
            imageMaterializationObserver = NotificationCenter.default.addObserver(
                forName: ImageAttachmentStore.didMaterializeImageNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let self,
                      let path = notification.userInfo?["path"] as? String,
                      !path.isEmpty else { return }
                SnippetThumbnailCache.shared.invalidate(path: path)
                self.tableView.reloadData()
                self.syncInspectorToSelection(reconcilingExternalReload: true)
            }
        }
        // §0.3: subscribe to library health so the banner reflects a blocked
        // save or an iCloud conflict without a modal.
        if healthToken == nil {
            LibraryHealthMonitor.shared.start()
            healthToken = LibraryHealthMonitor.shared.addObserver { [weak self] condition in
                self?.applyHealth(condition)
            }
        }
        reloadGroups()
        updateInspectorLayoutForCurrentWidth()
        hasCompletedInitialLoad = true
        restoreLocalizationStateWhenLaidOut()
        ThemeEngine.shared.register(self)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let side = max(18, snapshot.scaled(18))
        addGroupCaptionButtonWidthConstraint?.constant = side
        addGroupCaptionButtonHeightConstraint?.constant = side
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        if let window = view.window {
            attachFocusManager(to: window)
        }
        // §4.5: `incrementUsage` no longer fires store listeners, so the `×N`
        // column is refreshed on appearance rather than waiting for a push.
        applyFilterAndReloadTable()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if let window = view.window, window.delegate == nil {
            window.delegate = self
        }
        updateInspectorLayoutForCurrentWidth()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateInspectorLayoutForCurrentWidth()
    }

    func windowDidResize(_ notification: Notification) {
        updateInspectorLayoutForCurrentWidth()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard inspectorController.hasUnsavedChanges else { return true }
        if flushPendingInspectorEditIfValid() {
            return true
        }
        ensureInspectorVisibleForInvalidDraft()
        confirmDiscardInvalidInspectorDraft(
            onProceed: {
                sender.close()
            },
            onCancel: {}
        )
        return false
    }

    func setInspectorVisibleState(_ visible: Bool) {
        isInspectorCurrentlyVisible = visible
    }

    func setInspectorHostingState(docked: Bool, popoverShown: Bool) {
        isInspectorDocked = docked
        isInspectorPopoverShown = popoverShown
        isInspectorCurrentlyVisible = docked || popoverShown
    }

    deinit {
        // The inspector-owned WindowFocusManager detaches itself in its own deinit; reaching it here
        // would build the lazy inspector during teardown.
        inspectorPopover.delegate = nil
        if inspectorPopover.isShown {
            inspectorPopover.close()
        }
        if let window = viewIfLoaded?.window, window.delegate === self {
            window.delegate = nil
        }
        focusManager.detach()
        filterDebounce?.cancel()
        listErgonomics.resetAnnouncements()
        if let token = listenerToken {
            listenerStore?.removeListener(token: token)
        }
        if let imageMaterializationObserver {
            NotificationCenter.default.removeObserver(imageMaterializationObserver)
        }
        if let healthToken {
            LibraryHealthMonitor.shared.removeObserver(healthToken)
        }
        if snippetUndoTarget.owner === self {
            snippetUndoTarget.owner = nil
        }
    }
}
