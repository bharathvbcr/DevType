import AppKit
import Carbon.HIToolbox
import ExpanderEngine

extension SnippetManagerViewController {
    func localizationState() -> SnippetManagerLocalizationState {
        flushPendingFilter()
        let selectedIDs = Set(tableView.selectedRowIndexes.compactMap { row in
            snippets.indices.contains(row) ? snippets[row].id : nil
        })
        return SnippetManagerLocalizationState(
            selectedGroupID: selectedGroupID,
            selectedSnippetIDs: selectedIDs,
            filterText: filterField.stringValue,
            filter: activeFilter,
            isCompactDensity: isCompactDensity,
            sortMode: sortMode,
            groupScrollOrigin: groupScroll.contentView.bounds.origin,
            snippetScrollOrigin: scrollView.contentView.bounds.origin,
            sidebarSelection: sidebarSelection,
            isInspectorVisible: userWantsInspectorVisible
        )
    }

    /// Applies an app-level navigation request without inheriting stale local scope from a prior
    /// manager session. Insight actions describe the whole library, so a selected group or search
    /// query must not silently narrow their result set.
    func showAllSnippets(filteredBy filterChip: SnippetFilterChip) {
        _ = view
        guardInspectorDraftBeforeProceeding(
            onProceed: { [weak self] in
                self?.performShowAllSnippets(filteredBy: filterChip)
            },
            onCancel: {}
        )
    }

    private func performShowAllSnippets(filteredBy filterChip: SnippetFilterChip) {
        let filter = filterChip.listFilter
        sidebarSelection = .allSnippets
        hasResolvedInitialGroupSelection = true
        pendingRestoredSnippetIDs.removeAll()
        filterDebounce?.cancel()
        filterDebounce = nil
        pendingMutationSelectionClamp = false
        filterField.stringValue = ""
        activeFilter = filter
        tableView.deselectAll(nil)
        selectSidebarRow(for: .allSnippets)
        updateFilterChipStates()
        applyFilterAndReloadTable()
        if let button = filterChipButtons[filterChip] {
            button.scrollToVisible(button.bounds)
        }
    }

    /// Clears stale local scope so the target snippet is guaranteed to be visible, then selects
    /// and scrolls to it in the table.
    func selectSnippet(withID snippetID: UUID) {
        _ = view
        guardInspectorDraftBeforeProceeding(
            skipIfInspectingSnippetID: snippetID,
            onProceed: { [weak self] in
                self?.performSelectSnippet(withID: snippetID)
            },
            onCancel: {}
        )
    }

    private func performSelectSnippet(withID snippetID: UUID) {
        sidebarSelection = .allSnippets
        hasResolvedInitialGroupSelection = true
        pendingRestoredSnippetIDs.removeAll()
        filterDebounce?.cancel()
        filterDebounce = nil
        pendingMutationSelectionClamp = false
        filterField.stringValue = ""
        activeFilter = .all
        selectSidebarRow(for: .allSnippets)
        updateFilterChipStates()
        reloadGroups()
        applyFilterAndReloadTable()
        if let row = snippets.firstIndex(where: { $0.id == snippetID }) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
        } else {
            tableView.deselectAll(nil)
        }
        updateBulkBar()
    }

    func restoreLocalizationStateWhenLaidOut() {
        guard let restorationState else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let selectedRows = IndexSet(self.snippets.indices.filter {
                self.pendingRestoredSnippetIDs.contains(self.snippets[$0].id)
            })
            self.tableView.selectRowIndexes(selectedRows, byExtendingSelection: false)
            self.pendingRestoredSnippetIDs.removeAll()

            self.groupScroll.contentView.scroll(to: restorationState.groupScrollOrigin)
            self.groupScroll.reflectScrolledClipView(self.groupScroll.contentView)
            self.scrollView.contentView.scroll(to: restorationState.snippetScrollOrigin)
            self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
        }
    }

    func applyHealth(_ condition: LibraryCondition?) {
        let wasHidden = healthBanner.isHidden
        healthBanner.apply(
            condition,
            onAction: { [weak self] in
                guard let self, let condition = LibraryHealthMonitor.shared.condition else { return }
                LibraryHealthPresenter.present(
                    condition,
                    window: self.view.window,
                    store: self.library,
                    mountCoordinator: self.library.mountCoordinator ?? .shared,
                    onResolved: { [weak self] in
                        self?.reloadGroups()
                    }
                )
            },
            onDismiss: {
                LibraryHealthMonitor.shared.dismiss()
            }
        )
        accessibilityCoordinator.syncAlertBanner(healthBanner)
        if wasHidden != healthBanner.isHidden {
            rebuildKeyViewLoop()
        }
    }

    @objc func densityChanged() {
        isCompactDensity = densityControl.selectedSegment == 1
        tableView.dtBindRowHeight(base: isCompactDensity ? 38 : 58)
        tableView.reloadData()
    }

    func updateFilterChipStates() {
        let activeChip = activeFilter.chip
        for (chip, button) in filterChipButtons {
            let isSelected = (chip == activeChip)
            button.style = isSelected ? .primary : .secondary
            // The chips are mutually exclusive (one filter at a time), so they are not
            // checkboxes: announce selection, the way the group editor's choice chips do.
            button.setAccessibilityRole(.button)
            button.setAccessibilityLabel(loc.s(chip.localizationKey))
            button.setAccessibilitySelected(isSelected)
            button.setAccessibilityValue(loc.s(isSelected ? "ax.selected" : "ax.notSelected"))
        }
    }

    func attachFocusManager(to window: NSWindow) {
        focusManager.attach(
            to: window,
            rootView: view,
            preferredInitialFirstResponder: { [weak self] in
                self?.tableView
            },
            sectionsProvider: { [weak self] in
                self?.focusSections() ?? []
            }
        )
    }

    func focusSections() -> [[NSView]] {
        var chain: [NSView] = [densityControl, sortPopup, filterField]
        if let secrets = keyLoopSecretsButton { chain.append(secrets) }
        if let inspectorToggle = keyLoopInspectorToggleButton { chain.append(inspectorToggle) }
        if let settings = keyLoopSettingsButton { chain.append(settings) }
        if let addGroup = keyLoopAddGroupButton { chain.append(addGroup) }
        chain.append(groupOutline)
        if let newGroup = keyLoopNewGroupButton { chain.append(newGroup) }
        for chip in SnippetFilterChip.allCases {
            if let button = filterChipButtons[chip] {
                chain.append(button)
            }
        }
        chain.append(contentsOf: healthBanner.focusableBannerControls)
        chain.append(tableView)
        if let cta = emptyState.focusableCTAButton {
            chain.append(cta)
        }
        if isInspectorDocked {
            chain.append(contentsOf: inspectorController.keyLoopControls)
        }

        var standardActions: [NSView] = []
        if let add = keyLoopAddSnippetButton {
            standardActions.append(add.primaryButton)
            standardActions.append(add.disclosureButton)
        }
        if let edit = keyLoopEditSnippetButton { standardActions.append(edit) }
        if let delete = keyLoopDeleteSnippetButton { standardActions.append(delete) }
        if let stats = keyLoopStatsButton { standardActions.append(stats) }
        if let utility = keyLoopUtilityOverflowButton { standardActions.append(utility) }

        var bulkActions: [NSView] = []
        if let overflow = bulkOverflowButton { bulkActions.append(overflow) }
        if let selectAll = keyLoopBulkSelectAllButton { bulkActions.append(selectAll) }
        if let delete = keyLoopBulkDeleteButton { bulkActions.append(delete) }

        return [chain, standardActions, bulkActions]
    }

    func rebuildKeyViewLoop() {
        focusManager.configure(
            window: view.window,
            rootView: view,
            preferredInitialFirstResponder: { [weak self] in
                self?.tableView
            },
            sectionsProvider: { [weak self] in
                self?.focusSections() ?? []
            }
        )
    }

    @objc func filterChipTapped(_ sender: NSButton) {
        guard let chip = SnippetFilterChip(rawValue: sender.tag) else { return }
        pendingMutationSelectionClamp = false
        activeFilter = chip.listFilter
        updateFilterChipStates()
        applyFilterAndReloadTable()
    }

    /// Typing in the search field ran the whole pipeline — re-derive the pool, apply the chip
    /// filter, apply the text filter, sort, rebuild the empty state, reload the table — on every
    /// keystroke, with no coalescing. Trailing-edge debounce so a fast typist pays for it once.
    @objc func filterChanged() {
        pendingMutationSelectionClamp = false
        filterDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.filterDebounce = nil
            self?.applyFilterAndReloadTable()
        }
        filterDebounce = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.filterDebounceInterval,
            execute: work
        )
    }

    /// Applies any pending debounced filter immediately. Anything that acts on the current list
    /// — pressing Return, opening the editor, a bulk action — must see what the user typed, not
    /// what the table happens to be showing mid-debounce.
    func flushPendingFilter() {
        guard let pending = filterDebounce else { return }
        pending.cancel()
        filterDebounce = nil
        applyFilterAndReloadTable()
    }

    @objc func clearFilter() {
        pendingMutationSelectionClamp = false
        filterField.stringValue = ""
        filterDebounce?.cancel()
        filterDebounce = nil
        applyFilterAndReloadTable()
    }

    @objc private func resetFilterChip() {
        pendingMutationSelectionClamp = false
        activeFilter = .all
        updateFilterChipStates()
        applyFilterAndReloadTable()
    }

    @objc func sortModeChanged() {
        sortMode = SnippetSortMode(rawValue: sortPopup.selectedTag()) ?? .manual
        UserDefaults.standard.set(sortMode.rawValue, forKey: SnippetSortMode.defaultsKey)
        applyFilterAndReloadTable()
    }

    func reloadGroups(clampSelectionOnRemoval: Bool = false) {
        let snapshot = library.loadGroupsWithRevision()
        // `groups` didSet clears `groupsRevision`, so the equality check has to run first.
        guard snapshot.revision != groupsRevision else { return }
        let shouldClamp = clampSelectionOnRemoval || pendingMutationSelectionClamp
        pendingMutationSelectionClamp = false
        appliedReloadCount += 1
        let primarySnapshot = snapshot.groups.filter { !$0.isMounted }
        let mountedSnapshot = snapshot.groups.filter(\.isMounted)
        groups = SnippetDocument(groups: primarySnapshot).groups + mountedSnapshot
        groupsRevision = snapshot.revision
        if !hasResolvedInitialGroupSelection, let first = groupTree.rootGroups().first {
            sidebarSelection = .group(first.id)
            hasResolvedInitialGroupSelection = true
        }
        // Validate that the active sidebar selection still exists after reload.
        switch sidebarSelection {
        case .allSnippets, .pinned:
            break
        case .group(let id):
            if groupTree.group(for: id) == nil {
                sidebarSelection = .allSnippets
            }
        case .tag(let name):
            if !sidebarTags.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                sidebarSelection = .allSnippets
            }
        }
        isSyncingGroupOutline = true
        groupOutline.reloadData()
        if !hasExpandedInitialSidebar {
            for section in visibleSidebarSections {
                groupOutline.expandItem(sidebarNode(for: .section(section)))
            }
            for group in groups where groupTree.hasChildren(group.id) {
                groupOutline.expandItem(sidebarNode(for: .group(group.id)))
            }
            hasExpandedInitialSidebar = true
        } else {
            // Ensure newly added Tags and Mounted Folders sections expand when they first appear.
            for dynamicSection in [SnippetManagerSidebarSection.mountedFolders, .tags]
                where visibleSidebarSections.contains(dynamicSection) {
                let sectionNode = sidebarNode(for: .section(dynamicSection))
                if !groupOutline.isItemExpanded(sectionNode), groupOutline.row(forItem: sectionNode) >= 0 {
                    groupOutline.expandItem(sectionNode)
                }
            }
        }
        selectSidebarRow(for: sidebarSelection)
        isSyncingGroupOutline = false
        applyFilterAndReloadTable(clampSelectionOnRemoval: shouldClamp)
    }

    func applyFilterAndReloadTable(clampSelectionOnRemoval: Bool = false) {
        let filter = filterField.stringValue
        let trimmedFilter = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        // Flattened once. The stats pill used to build a second copy of the whole library
        // immediately after the pool did.
        let all = groups.flatMap(\.snippets)
        let pool: [SnippetModel]
        switch sidebarSelection {
        case .allSnippets:
            pool = all
        case .pinned:
            pool = all.filter(\.isPinned)
        case .group(let id):
            pool = groupTree.snippets(inSubtreeOf: id)
        case .tag(let name):
            pool = all.filter { snippet in
                snippet.tags.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
            }
        }

        var filtered = pool
        switch activeFilter {
        case .all:
            break
        case .enabled:
            filtered = filtered.filter(\.enabled)
        case .disabled:
            filtered = filtered.filter { !$0.enabled }
        case .images:
            filtered = filtered.filter(\.isImageSnippet)
        case .macros:
            filtered = filtered.filter { $0.replacementText.contains("%") || $0.replacementText.contains("{{") }
        case .conflicts:
            // Cached against the library revision: this is the O(n²)-shaped whole-library
            // analysis in `triggerConflicts()`, and running it inside the filter pass meant
            // running it on every keystroke in the search field.
            let conflicting = conflictSnippetIDs()
            filtered = filtered.filter { conflicting.contains($0.id) }
        case .unused:
            // One dictionary read rather than one locked store call per snippet.
            let counts = library.usageCountsByID()
            filtered = filtered.filter { max($0.usageCount, counts[$0.id] ?? 0) == 0 }
        case .tagged:
            filtered = filtered.filter { !$0.tags.isEmpty }
        }

        if !trimmedFilter.isEmpty {
            let orderedMatchingIDs = SnippetManagerFilter.matchingIDs(
                in: groups,
                query: filter,
                revision: groupsRevision,
                libraryID: SnippetManagerFilter.searchIdentity(for: library)
            )
            var rankByID: [UUID: Int] = [:]
            rankByID.reserveCapacity(orderedMatchingIDs.count)
            for (index, id) in orderedMatchingIDs.enumerated() where rankByID[id] == nil {
                rankByID[id] = index
            }
            filtered = filtered
                .filter { rankByID[$0.id] != nil }
                .sorted { (rankByID[$0.id] ?? Int.max) < (rankByID[$1.id] ?? Int.max) }
        }
        // Selection survives the reload: refining a search after selecting rows for a bulk
        // operation used to silently drop the selection, because `reloadData()` clears it.
        let selectionSnapshot = listErgonomics.captureSelection(in: tableView) { row in
            snippets.indices.contains(row) ? snippets[row].id : nil
        }
        snippets = trimmedFilter.isEmpty ? sorted(filtered) : filtered
        tableView.sortDescriptors = sortMode.sortDescriptor.map { [$0] } ?? []
        let active = all.filter(\.enabled).count
        statsPill.update(text: loc.s("manager.stats", active, all.count), tint: DevTypeTheme.accent)

        emptyState.isHidden = !snippets.isEmpty
        var emptyAnnouncement: String?
        if snippets.isEmpty {
            let title: String
            let subtitle: String
            let cta: String?
            let action: Selector?

            if let issue = SnippetSearch.queryIssue(for: filter) {
                title = loc.s("search.issue.title")
                subtitle = issue.message(loc: loc)
                cta = loc.s("common.clear")
                action = #selector(clearFilter)
            } else if !filter.isEmpty {
                title = loc.s("snippets.empty.noMatch", filterField.stringValue)
                subtitle = ""
                cta = loc.s("common.clear")
                action = #selector(clearFilter)
            } else if activeFilter != .all {
                title = loc.s(activeFilter.localizationKey)
                subtitle = loc.s("snippets.filter.empty")
                cta = loc.s("manager.filter.all")
                action = #selector(resetFilterChip)
            } else {
                title = loc.s("manager.empty.title")
                subtitle = loc.s("manager.empty.subtitle")
                cta = loc.s("manager.add")
                action = #selector(addSnippet)
            }

            emptyState.configure(
                title: title,
                subtitle: subtitle,
                ctaTitle: cta,
                target: self,
                action: action
            )
            emptyAnnouncement = subtitle.isEmpty ? title : "\(title). \(subtitle)"
        }
        // The guard spans `reloadData()` too: any selection change the table posts while it
        // reloads belongs to this programmatic reconcile, not to a user row switch, so it must
        // not flush or discard an inline inspector draft. `syncInspectorToSelection` below
        // reconciles the draft once the selection is restored.
        isRestoringSelectionForInspectorGuard = true
        tableView.reloadData()
        listErgonomics.restoreSelection(
            in: tableView,
            snapshot: selectionSnapshot,
            newIDs: snippets.map(\.id),
            clampWhenRemoved: clampSelectionOnRemoval
        )
        isRestoringSelectionForInspectorGuard = false
        lastCommittedTableSelection = tableView.selectedRowIndexes
        lastCommittedSidebarSelection = sidebarSelection
        syncInspectorToSelection(reconcilingExternalReload: true)
        updateBulkBar()
        rebuildKeyViewLoop()
        if hasCompletedInitialLoad {
            listErgonomics.announceListUpdate(
                count: snippets.count,
                emptyAnnouncement: emptyAnnouncement,
                localization: loc
            )
        }
    }

    /// Snippet IDs in a trigger conflict, cached against the library revision.
    private func conflictSnippetIDs() -> Set<UUID> {
        let revision = library.libraryRevision
        if let cached = cachedConflictIDs, cachedConflictRevision == revision {
            return cached
        }
        let ids = Set(library.triggerConflicts().flatMap(\.snippetIDs))
        cachedConflictIDs = ids
        cachedConflictRevision = revision
        return ids
    }

    func updateBulkBar() {
        let wasHidden = bulkBar.isHidden
        let previousLabel = selectedCountLabel.stringValue
        let count = tableView.selectedRowIndexes.count
        let selectionActionsChanged = listErgonomics.updateSelectionActionControls(
            singleSelectionActionControls,
            isEnabled: count == 1
        )
        if count > 1 {
            bulkBar.isHidden = false
            primaryActionBar?.isHidden = true
            utilityActionBar?.isHidden = true
            selectedCountLabel.stringValue = loc.s("manager.bulk.selected", count)
        } else {
            bulkBar.isHidden = true
            primaryActionBar?.isHidden = false
            utilityActionBar?.isHidden = false
        }
        if wasHidden != bulkBar.isHidden || selectionActionsChanged {
            rebuildKeyViewLoop()
        }
        if hasCompletedInitialLoad {
            if count > 1 {
                if wasHidden {
                    listErgonomics.announceImmediate(
                        loc.s("ax.announce.bulkModeEntered", count)
                    )
                } else if selectedCountLabel.stringValue != previousLabel {
                    listErgonomics.announceImmediate(selectedCountLabel.stringValue)
                }
            } else if !wasHidden {
                listErgonomics.announceImmediate(
                    loc.s("ax.announce.bulkModeExited")
                )
            }
        }
    }

    /// §4.6: applies the active sort. `manual` preserves storage order, which is
    /// also the only mode where drag-to-reorder is meaningful.
    /// Decorate, sort, undecorate.
    ///
    /// Every one of these comparators used to do its expensive work *inside* the comparison:
    /// `.usage` and `.recentlyUsed` called into `SnippetStore` twice per comparison, each call
    /// taking a lock in `UsageStatsStore` (roughly `2 n log n` lock acquisitions for one sort),
    /// and `.title` / `.trigger` ran `localizedStandardCompare` — among the most expensive
    /// comparisons Foundation offers — the same way. Computing each key once per element makes
    /// it `n` reads instead.
    private func sorted(_ input: [SnippetModel]) -> [SnippetModel] {
        switch sortMode {
        case .manual:
            return input
        case .title:
            return sortedByKey(input, key: \.displayTitle) {
                $0.localizedStandardCompare($1) == .orderedAscending
            }
        case .trigger:
            return sortedByKey(input, key: \.triggerKeyword) {
                $0.localizedStandardCompare($1) == .orderedAscending
            }
        case .usage:
            // §4.5: usage lives in the sidecar, not on the model.
            let counts = library.usageCountsByID()
            return sortedByKey(input, key: { max($0.usageCount, counts[$0.id] ?? 0) }, by: >)
        case .recentlyUsed:
            let lastUsed = library.lastUsedByID()
            return sortedByKey(input, key: { lastUsed[$0.id] ?? Date.distantPast }, by: >)
        case .recentlyEdited:
            return sortedByKey(input, key: \.updatedAt, by: >)
        }
    }

    /// Sorts by a key computed once per element. Ties keep their input order, so a re-sort of an
    /// unchanged list does not reshuffle rows under the user.
    private func sortedByKey<Key>(
        _ input: [SnippetModel],
        key: (SnippetModel) -> Key,
        by areInIncreasingOrder: (Key, Key) -> Bool
    ) -> [SnippetModel] {
        input.enumerated()
            .map { (offset: $0.offset, key: key($0.element), value: $0.element) }
            .sorted { lhs, rhs in
                if areInIncreasingOrder(lhs.key, rhs.key) { return true }
                if areInIncreasingOrder(rhs.key, lhs.key) { return false }
                return lhs.offset < rhs.offset
            }
            .map(\.value)
    }

    // MARK: - Inline Inspector State & Layout

    @objc func toggleInspector() {
        setInspectorUserPreference(!isInspectorCurrentlyVisible)
    }

    func setInspectorUserPreference(_ visible: Bool) {
        if !visible {
            guardInspectorDraftBeforeProceeding(
                onProceed: { [weak self] in
                    self?.applyInspectorUserPreference(false)
                },
                onCancel: {}
            )
            return
        }
        applyInspectorUserPreference(true)
    }

    private func applyInspectorUserPreference(_ visible: Bool) {
        let wasVisible = isInspectorCurrentlyVisible
        let wasPopoverShown = isInspectorPopoverShown
        isInspectorPopoverDismissedTransiently = false
        userWantsInspectorVisible = visible
        SnippetInspectorLayoutPolicy.savePersistedVisibility(visible)
        updateInspectorLayoutForCurrentWidth()
        if !visible && wasPopoverShown && !isInspectorPopoverShown {
            restoreFocusAfterInspectorPopoverClose()
        }
        if isInspectorCurrentlyVisible != wasVisible {
            accessibilityCoordinator.announceInspectorVisibilityChanged(
                isVisible: isInspectorCurrentlyVisible
            )
        }
    }

    func currentLayoutWidth() -> CGFloat {
        if view.bounds.width > 0 {
            return view.bounds.width
        }
        if let windowWidth = view.window?.contentLayoutRect.width, windowWidth > 0 {
            return windowWidth
        }
        return SnippetInspectorLayoutPolicy.autoCollapseThreshold
    }

    func updateInspectorLayoutForCurrentWidth() {
        guard !isTransitioningInspectorHost else { return }
        let width = currentLayoutWidth()
        var targetMode = SnippetInspectorLayoutPolicy.presentationMode(
            userWantsVisible: userWantsInspectorVisible,
            windowWidth: width
        )
        if targetMode != .popover {
            isInspectorPopoverDismissedTransiently = false
        } else if isInspectorPopoverDismissedTransiently {
            targetMode = .hidden
        }
        let previousDocked = isInspectorDocked
        let previousPopover = isInspectorPopoverShown
        let wasVisible = isInspectorCurrentlyVisible
        if wasVisible && targetMode == .hidden {
            _ = flushPendingInspectorEditIfValid()
            inspectorController.stopSpeechPlayback()
        }

        switch targetMode {
        case .docked:
            inspectorPopoverReturnResponder = nil
            attachInspectorToCard()
            listCardTrailingToMainConstraint?.isActive = false
            inspectorCard.isHidden = false
            inspectorTrailingConstraint?.isActive = true
            inspectorWidthConstraint?.isActive = true
            listCardTrailingToInspectorConstraint?.isActive = true
            setInspectorHostingState(docked: true, popoverShown: false)

        case .popover:
            listCardTrailingToInspectorConstraint?.isActive = false
            inspectorWidthConstraint?.isActive = false
            inspectorTrailingConstraint?.isActive = false
            inspectorCard.isHidden = true
            listCardTrailingToMainConstraint?.isActive = true
            let shown = presentInspectorInPopover()
            setInspectorHostingState(docked: false, popoverShown: shown)
            if wasVisible && !shown {
                inspectorController.stopSpeechPlayback()
            }

        case .hidden:
            closeInspectorPopoverForTransition()
            attachInspectorToCard()
            listCardTrailingToInspectorConstraint?.isActive = false
            inspectorWidthConstraint?.isActive = false
            inspectorTrailingConstraint?.isActive = false
            inspectorCard.isHidden = true
            listCardTrailingToMainConstraint?.isActive = true
            setInspectorHostingState(docked: false, popoverShown: false)
        }

        updateInspectorToggleAppearance()
        if previousDocked != isInspectorDocked || previousPopover != isInspectorPopoverShown {
            rebuildKeyViewLoop()
        }
    }

    @discardableResult
    func attachInspectorPopoverFocusManager(to popoverWindow: NSWindow) -> [NSView] {
        inspectorController.configurePopoverKeyViewLoop(in: popoverWindow)
    }

    func refreshInspectorKeyViewLoop() {
        if isInspectorPopoverShown {
            if inspectorPopoverFocusManager.isAttached {
                let active = inspectorPopoverFocusManager.rebuildNow()
                if let popoverWindow = inspectorController.view.window {
                    let responder = popoverWindow.firstResponder
                    if responder == nil || responder === popoverWindow || responder === popoverWindow.contentView,
                       let fallback = popoverWindow.initialFirstResponder ?? active.first {
                        _ = popoverWindow.makeFirstResponder(fallback)
                    }
                }
            } else if let popoverWindow = inspectorController.view.window {
                attachInspectorPopoverFocusManager(to: popoverWindow)
            } else {
                inspectorController.configurePopoverKeyViewLoop()
            }
        } else if isInspectorDocked {
            rebuildKeyViewLoop()
        }
    }

    private func currentMainWindowResponderForPopoverReturn() -> NSResponder? {
        guard let mainWindow = view.window,
              let responder = mainWindow.firstResponder else {
            return nil
        }
        let resolved: NSResponder
        if let textView = responder as? NSTextView,
           textView.isFieldEditor,
           let delegateView = textView.delegate as? NSView {
            resolved = delegateView
        } else {
            resolved = responder
        }
        if resolved === mainWindow || resolved === mainWindow.contentView {
            return nil
        }
        if let viewResponder = resolved as? NSView,
           viewResponder.isDescendant(of: inspectorController.view) {
            return nil
        }
        return resolved
    }

    private func restoreFocusAfterInspectorPopoverClose() {
        let savedResponder = inspectorPopoverReturnResponder
        inspectorPopoverReturnResponder = nil
        guard let mainWindow = view.window else { return }

        if let savedView = savedResponder as? NSView,
           savedView.window === mainWindow,
           !savedView.isDescendant(of: inspectorController.view),
           KeyViewLoopCoordinator.isEligible(savedView),
           mainWindow.makeFirstResponder(savedView) {
            return
        }
        if let toggle = inspectorToggleButton,
           toggle.window === mainWindow,
           KeyViewLoopCoordinator.isEligible(toggle) {
            _ = mainWindow.makeFirstResponder(toggle)
        }
    }

    private func closeInspectorPopoverForTransition() {
        let wasTransitioning = isTransitioningInspectorHost
        isTransitioningInspectorHost = true
        defer { isTransitioningInspectorHost = wasTransitioning }
        inspectorController.detachPopoverFocusManager()
        if inspectorPopover.isShown {
            inspectorPopover.close()
        }
        if inspectorPopover.contentViewController === inspectorController {
            inspectorPopover.contentViewController = nil
        }
    }

    private func attachInspectorToCard() {
        closeInspectorPopoverForTransition()
        if inspectorController.parent !== self {
            addChild(inspectorController)
        }
        let inspectorView = inspectorController.view
        if inspectorView.superview !== inspectorCard.contentView {
            inspectorView.removeFromSuperview()
            inspectorView.translatesAutoresizingMaskIntoConstraints = false
            inspectorCard.contentView.addSubview(inspectorView)
            inspectorDockedConstraints = [
                inspectorView.topAnchor.constraint(equalTo: inspectorCard.contentView.topAnchor),
                inspectorView.leadingAnchor.constraint(equalTo: inspectorCard.contentView.leadingAnchor),
                inspectorView.trailingAnchor.constraint(equalTo: inspectorCard.contentView.trailingAnchor),
                inspectorView.bottomAnchor.constraint(equalTo: inspectorCard.contentView.bottomAnchor)
            ]
            NSLayoutConstraint.activate(inspectorDockedConstraints)
        } else if inspectorDockedConstraints.contains(where: { !$0.isActive }) {
            NSLayoutConstraint.activate(inspectorDockedConstraints)
        }
    }

    private func presentInspectorInPopover() -> Bool {
        guard let anchor = inspectorToggleButton,
              anchor.window != nil,
              anchor.bounds.width > 0,
              anchor.bounds.height > 0 else {
            return false
        }

        let popoverHeight = min(max(view.bounds.height - 96, 360), 540)
        let contentSize = NSSize(
            width: SnippetInspectorLayoutPolicy.inspectorWidth,
            height: popoverHeight
        )

        if inspectorPopover.isShown, inspectorPopover.contentViewController === inspectorController {
            inspectorPopover.contentSize = contentSize
            inspectorController.preferredContentSize = contentSize
            if !inspectorPopoverFocusManager.isAttached, let popoverWindow = inspectorController.view.window {
                attachInspectorPopoverFocusManager(to: popoverWindow)
            }
            return true
        }

        let wasTransitioning = isTransitioningInspectorHost
        isTransitioningInspectorHost = true
        defer { isTransitioningInspectorHost = wasTransitioning }

        inspectorPopoverReturnResponder = currentMainWindowResponderForPopoverReturn()

        NSLayoutConstraint.deactivate(inspectorDockedConstraints)
        inspectorDockedConstraints.removeAll()
        if inspectorController.view.superview === inspectorCard.contentView {
            inspectorController.view.removeFromSuperview()
        }
        if inspectorController.parent === self {
            inspectorController.removeFromParent()
        }

        let inspectorView = inspectorController.view
        inspectorView.translatesAutoresizingMaskIntoConstraints = true
        inspectorView.autoresizingMask = [.width, .height]
        inspectorView.frame = NSRect(origin: .zero, size: contentSize)
        inspectorController.preferredContentSize = contentSize

        inspectorPopover.delegate = self
        inspectorPopover.behavior = .semitransient
        inspectorPopover.animates = !DevTypeAccessibility.reduceMotion
        inspectorPopover.contentSize = contentSize
        inspectorPopover.contentViewController = inspectorController
        inspectorPopover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        guard inspectorPopover.isShown else {
            inspectorPopoverReturnResponder = nil
            return false
        }
        if let popoverWindow = inspectorController.view.window {
            let activeControls = attachInspectorPopoverFocusManager(to: popoverWindow)
            if let initialControl = popoverWindow.initialFirstResponder ?? activeControls.first {
                _ = popoverWindow.makeFirstResponder(initialControl)
            }
        } else {
            inspectorController.configurePopoverKeyViewLoop()
        }
        return true
    }

    func updateInspectorToggleAppearance() {
        guard let button = inspectorToggleButton else { return }
        let isCompact = currentLayoutWidth() < SnippetInspectorLayoutPolicy.autoCollapseThreshold
        let isVisible = isInspectorCurrentlyVisible
        let hasDirtyHiddenDraft = inspectorController.hasUnsavedChanges && !isVisible
        let baseTooltip = loc.s(
            isCompact ? "inspector.toggle.popover.tooltip" : "inspector.toggle.docked.tooltip"
        )
        let unsavedStatus = loc.s("inspector.unsaved")
        let tooltip = hasDirtyHiddenDraft ? "\(baseTooltip) — \(unsavedStatus)" : baseTooltip
        let tint: NSColor
        if hasDirtyHiddenDraft {
            tint = DevTypeTheme.statusOrange
        } else if isVisible {
            tint = DevTypeTheme.accent
        } else {
            tint = DevTypeTheme.textPrimary
        }
        button.update(
            symbol: "sidebar.right",
            tint: tint,
            active: isVisible || hasDirtyHiddenDraft,
            statusBadgeTint: hasDirtyHiddenDraft ? DevTypeTheme.statusOrange : nil,
            accessibilityLabel: loc.s("inspector.toggle")
        )
        button.toolTip = tooltip
        button.setAccessibilityHelp(tooltip)
        let baseAccessibilityValue = loc.s(isVisible ? "ax.selected" : "ax.notSelected")
        let accessibilityValue = hasDirtyHiddenDraft
            ? "\(baseAccessibilityValue), \(unsavedStatus)"
            : baseAccessibilityValue
        button.setAccessibilityValue(accessibilityValue)
    }

    // MARK: - NSPopoverDelegate

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        guard popover === inspectorPopover else { return true }
        if isTransitioningInspectorHost {
            return true
        }
        if isConfirmingInspectorDiscard {
            return false
        }
        guard inspectorController.hasUnsavedChanges else {
            return true
        }
        if flushPendingInspectorEditIfValid() {
            return true
        }
        confirmDiscardInvalidInspectorDraft(
            onProceed: { [weak self] in
                self?.applyInspectorUserPreference(false)
            },
            onCancel: {}
        )
        return false
    }

    func popoverDidClose(_ notification: Notification) {
        guard (notification.object as? NSPopover) === inspectorPopover else { return }
        if isTransitioningInspectorHost {
            return
        }
        inspectorController.detachPopoverFocusManager()
        if inspectorPopover.contentViewController === inspectorController {
            inspectorPopover.contentViewController = nil
        }
        attachInspectorToCard()
        inspectorController.stopSpeechPlayback()
        let wasVisible = isInspectorCurrentlyVisible
        setInspectorHostingState(docked: false, popoverShown: false)
        // Explicit dismissals (toggle, Escape) go through applyInspectorUserPreference, which
        // persists the choice and closes the popover as a transition that returns above. Reaching
        // here means AppKit closed the popover on its own, so the saved preference stays as is.
        isInspectorPopoverDismissedTransiently = true
        updateInspectorToggleAppearance()
        rebuildKeyViewLoop()
        restoreFocusAfterInspectorPopoverClose()
        if wasVisible {
            accessibilityCoordinator.announceInspectorVisibilityChanged(isVisible: false)
        }
    }

    func inspectorContext(for snippet: SnippetModel) -> SnippetInspectorPaneController.Context {
        if let group = groups.first(where: { $0.snippets.contains(where: { $0.id == snippet.id }) }) {
            return SnippetInspectorPaneController.Context(
                snippet: snippet,
                groupName: group.name,
                groupID: group.id
            )
        }
        return SnippetInspectorPaneController.Context(
            snippet: snippet,
            groupName: loc.s("manager.group.all"),
            groupID: nil
        )
    }

    func syncInspectorToSelection(reconcilingExternalReload: Bool) {
        defer {
            if isInspectorPopoverShown {
                refreshInspectorKeyViewLoop()
            }
        }
        let selected = tableView.selectedRowIndexes
        if selected.count == 1, let row = selected.first, snippets.indices.contains(row) {
            let context = inspectorContext(for: snippets[row])
            if reconcilingExternalReload {
                inspectorController.reconcileExternalUpdate(context)
            } else {
                inspectorController.display(.single(context))
            }
            return
        }

        // During an external reload (e.g. background sync or search filter refresh), keep an
        // active unsaved inline draft alive as long as its snippet still exists in the library.
        if reconcilingExternalReload,
           inspectorController.hasUnsavedChanges,
           let inspectedID = inspectorController.inspectedSnippetID,
           let fresh = groups.flatMap(\.snippets).first(where: { $0.id == inspectedID }) {
            inspectorController.reconcileExternalUpdate(inspectorContext(for: fresh))
            return
        }

        if selected.count > 1 {
            inspectorController.display(.multiple(selected.count))
        } else {
            inspectorController.display(.empty)
        }
    }

    /// Commits pending inline inspector edits if they pass validation.
    /// Returns `true` when there are no unsaved edits remaining (either clean or committed),
    /// and `false` when unsaved edits exist and are currently invalid.
    @discardableResult
    func flushPendingInspectorEditIfValid() -> Bool {
        guard inspectorController.hasUnsavedChanges else { return true }
        guard let commit = inspectorController.pendingValidCommit() else {
            return false
        }
        commitInlineInspectorEdit(
            original: commit.original,
            updated: commit.updated,
            pendingRTFDDocument: commit.pendingRTFDDocument
        )
        return true
    }

    func ensureInspectorVisibleForInvalidDraft() {
        guard inspectorController.hasUnsavedChanges else { return }
        if !isInspectorCurrentlyVisible {
            userWantsInspectorVisible = true
            updateInspectorLayoutForCurrentWidth()
        }
        updateInspectorToggleAppearance()
    }

    /// Ensures any pending inline inspector draft is clean, validly committed, or explicitly
    /// discarded before `onProceed` runs. Brings a hidden invalid draft into view before prompting.
    func guardInspectorDraftBeforeProceeding(
        skipIfInspectingSnippetID: UUID? = nil,
        onProceed: @escaping () -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        if let skipID = skipIfInspectingSnippetID,
           inspectorController.inspectedSnippetID == skipID {
            onProceed()
            return
        }
        guard inspectorController.hasUnsavedChanges else {
            onProceed()
            return
        }
        if flushPendingInspectorEditIfValid() {
            onProceed()
            return
        }
        ensureInspectorVisibleForInvalidDraft()
        confirmDiscardInvalidInspectorDraft(
            onProceed: onProceed,
            onCancel: onCancel
        )
    }

    func confirmDiscardInvalidInspectorDraft(
        onProceed: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        guard !isConfirmingInspectorDiscard else {
            // A confirmation is already on screen and owns the outcome; this request is
            // declined rather than dropped, so the caller's continuation always runs.
            onCancel()
            return
        }
        isConfirmingInspectorDiscard = true
        DevTypeAlert.confirm(
            title: loc.s("inspector.discard.title"),
            message: loc.s("inspector.discard.message"),
            confirmTitle: loc.s("inspector.discard.confirm"),
            cancelTitle: loc.s("inspector.discard.keepEditing"),
            destructive: true,
            window: view.window,
            onCancel: { [weak self] in
                self?.isConfirmingInspectorDiscard = false
                onCancel()
            },
            onConfirm: { [weak self] in
                self?.isConfirmingInspectorDiscard = false
                self?.inspectorController.discardChanges()
                self?.updateInspectorToggleAppearance()
                onProceed()
            }
        )
    }
}
