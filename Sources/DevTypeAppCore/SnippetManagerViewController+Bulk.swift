import AppKit
import Carbon.HIToolbox
import ExpanderEngine

extension SnippetManagerViewController {
    // MARK: - Bulk Operations

    @objc func selectAllSnippets() {
        flushPendingFilter()
        tableView.selectAll(nil)
    }

    @objc func bulkEnableSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedIDs = Set(selectedRows.compactMap { $0 < snippets.count ? snippets[$0].id : nil })
        mutate(loc.s("manager.bulk.enable")) { groups in
            for gi in groups.indices {
                for si in groups[gi].snippets.indices {
                    if selectedIDs.contains(groups[gi].snippets[si].id) {
                        groups[gi].snippets[si].enabled = true
                    }
                }
            }
        }
    }

    @objc func bulkDisableSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedIDs = Set(selectedRows.compactMap { $0 < snippets.count ? snippets[$0].id : nil })
        mutate(loc.s("manager.bulk.disable")) { groups in
            for gi in groups.indices {
                for si in groups[gi].snippets.indices {
                    if selectedIDs.contains(groups[gi].snippets[si].id) {
                        groups[gi].snippets[si].enabled = false
                    }
                }
            }
        }
    }

    @objc func bulkPinSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedIDs = Set(selectedRows.compactMap { $0 < snippets.count ? snippets[$0].id : nil })
        mutate(loc.s("manager.bulk.pin")) { groups in
            for gi in groups.indices {
                for si in groups[gi].snippets.indices {
                    if selectedIDs.contains(groups[gi].snippets[si].id) {
                        groups[gi].snippets[si].isPinned = true
                    }
                }
            }
        }
    }

    @objc func bulkUnpinSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedIDs = Set(selectedRows.compactMap { $0 < snippets.count ? snippets[$0].id : nil })
        mutate(loc.s("manager.bulk.unpin")) { groups in
            for gi in groups.indices {
                for si in groups[gi].snippets.indices {
                    if selectedIDs.contains(groups[gi].snippets[si].id) {
                        groups[gi].snippets[si].isPinned = false
                    }
                }
            }
        }
    }

    @objc func bulkManageTagsSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedSnippets = selectedRows.compactMap { $0 < snippets.count ? snippets[$0] : nil }
        guard !selectedSnippets.isEmpty else { return }
        let selectedIDs = Set(selectedSnippets.map(\.id))
        guard selectedIDs.count == selectedSnippets.count else {
            DevTypeAlert.warn(
                title: loc.s("library.save.title"),
                message: loc.s("manager.action.stale.message"),
                window: view.window
            )
            return
        }

        BulkTagEditSheet.present(
            from: view.window,
            snippets: selectedSnippets,
            loc: loc
        ) { [weak self] options in
            guard let self, let options else { return }
            guard !options.tagsToAdd.isEmpty || !options.tagsToRemove.isEmpty else { return }

            self.mutateValidated(self.loc.s("manager.bulk.manageTags")) { groups in
                let liveByID = Dictionary(grouping: groups.flatMap(\.snippets), by: \.id)
                guard selectedSnippets.allSatisfy({ expected in
                    liveByID[expected.id] == [expected]
                }) else { return false }

                var changed = false
                for gi in groups.indices {
                    for si in groups[gi].snippets.indices {
                        guard selectedIDs.contains(groups[gi].snippets[si].id) else { continue }
                        let updated = BulkTagEditPlan.apply(
                            to: groups[gi].snippets[si].tags,
                            add: options.tagsToAdd,
                            remove: options.tagsToRemove
                        )
                        if updated != groups[gi].snippets[si].tags {
                            groups[gi].snippets[si].tags = updated
                            changed = true
                        }
                    }
                }
                return changed
            }
        }
    }

    @objc private func bulkMoveSelected(_ sender: NSButton) {
        guard !tableView.selectedRowIndexes.isEmpty else { return }
        // The selection is deliberately not captured here: `confirmBulkMove` reads it again
        // when a destination is chosen, and that later read is the one that must win.

        let menu = NSMenu()
        for entry in groupTree.flattenedGroupsWithDepth() {
            let prefix = entry.depth > 1 ? String(repeating: "  ", count: entry.depth - 1) + "↳ " : ""
            let item = NSMenuItem(title: prefix + entry.group.name, action: #selector(confirmBulkMove(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.group.id
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }

    /// Menu items are not views, so anchor the destination chooser to the overflow
    /// control that opened them instead of force-casting the item to `NSButton`.
    @objc func bulkMoveFromOverflow(_ sender: NSMenuItem) {
        guard let bulkOverflowButton else { return }
        bulkMoveSelected(bulkOverflowButton)
    }

    @objc func confirmBulkMove(_ sender: NSMenuItem) {
        guard let destID = sender.representedObject as? UUID else { return }
        let selectedRows = tableView.selectedRowIndexes
        let selectedIDs = Set(selectedRows.compactMap { $0 < snippets.count ? snippets[$0].id : nil })

        mutate(loc.s("manager.bulk.moveToGroup")) { groups in
            guard let destGI = groups.firstIndex(where: { $0.id == destID }) else { return }
            var movedSnippets: [SnippetModel] = []
            for gi in groups.indices {
                if groups[gi].id == destID { continue }
                movedSnippets.append(contentsOf: groups[gi].snippets.filter { selectedIDs.contains($0.id) })
                groups[gi].snippets.removeAll(where: { selectedIDs.contains($0.id) })
            }
            groups[destGI].snippets.append(contentsOf: movedSnippets)
        }
    }

    @objc func bulkDuplicateSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedSnippets = selectedRows.compactMap { $0 < snippets.count ? snippets[$0] : nil }
        guard selectedSnippets.count == selectedRows.count else { return }

        duplicateSnippets(selectedSnippets, actionName: loc.s("manager.bulk.duplicate"))
    }

    @objc func bulkDeleteSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedSnippets = selectedRows.compactMap { $0 < snippets.count ? snippets[$0] : nil }
        let selectedIDs = Set(selectedSnippets.map(\.id))
        guard selectedIDs.count == selectedSnippets.count else {
            DevTypeAlert.warn(
                title: loc.s("library.save.title"),
                message: loc.s("manager.action.stale.message"),
                window: view.window
            )
            return
        }

        DevTypeAlert.confirm(
            title: loc.p("manager.bulk.delete.confirm.title", count: selectedIDs.count, selectedIDs.count),
            message: loc.p("manager.bulk.delete.confirm.message", count: selectedIDs.count, selectedIDs.count),
            confirmTitle: loc.s("common.delete"),
            destructive: true,
            style: .critical,
            window: view.window
        ) { [weak self] in
            guard let self else { return }
            self.mutateValidated(self.loc.s("manager.bulk.delete")) { groups in
                let liveByID = Dictionary(grouping: groups.flatMap(\.snippets), by: \.id)
                guard selectedSnippets.allSatisfy({ expected in
                    liveByID[expected.id] == [expected]
                }) else { return false }
                for gi in groups.indices {
                    groups[gi].snippets.removeAll(where: { selectedIDs.contains($0.id) })
                }
                return true
            }
        }
    }

    @objc func bulkExportSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedIDs = Set(selectedRows.compactMap { $0 < snippets.count ? snippets[$0].id : nil })
        guard !selectedIDs.isEmpty else { return }

        LibraryExporter.present(from: view.window, restrictedTo: selectedIDs)
    }

    @objc func bulkPrefixSuffixSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedSnippets = selectedRows.compactMap { $0 < snippets.count ? snippets[$0] : nil }
        guard !selectedSnippets.isEmpty else { return }
        let selectedIDs = Set(selectedSnippets.map(\.id))
        guard selectedIDs.count == selectedSnippets.count else {
            DevTypeAlert.warn(
                title: loc.s("library.save.title"),
                message: loc.s("manager.action.stale.message"),
                window: view.window
            )
            return
        }

        BulkTriggerEditSheet.present(
            from: view.window,
            snippets: selectedSnippets,
            loc: loc
        ) { [weak self] options in
            guard let self, let options else { return }
            guard !options.prefix.isEmpty || !options.suffix.isEmpty else { return }

            self.mutateValidated(self.loc.s("manager.bulk.prefixSuffix")) { groups in
                let liveByID = Dictionary(grouping: groups.flatMap(\.snippets), by: \.id)
                guard selectedSnippets.allSatisfy({ expected in
                    liveByID[expected.id] == [expected]
                }) else { return false }

                var changed = false
                for gi in groups.indices {
                    for si in groups[gi].snippets.indices {
                        guard selectedIDs.contains(groups[gi].snippets[si].id) else { continue }
                        if let nextTrigger = BulkTriggerEditPlan.updatedTrigger(
                            for: groups[gi].snippets[si].triggerKeyword,
                            prefix: options.prefix,
                            suffix: options.suffix,
                            skipTriggerless: options.skipTriggerless
                        ) {
                            groups[gi].snippets[si].triggerKeyword = nextTrigger
                            changed = true
                        }
                    }
                }
                return changed
            }
        }
    }

    @objc func bulkFindReplaceSelected() {
        presentBulkFindReplaceSheet()
    }

    @objc func bulkFindReplaceFromUtilityMenu() {
        presentBulkFindReplaceSheet()
    }

    func presentBulkFindReplaceSheet() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        let selectedSnippets = selectedRows.compactMap { $0 < snippets.count ? snippets[$0] : nil }
        let currentGroupName: String?
        let currentGroupSnippets: [SnippetModel]
        if let groupID = selectedGroupID {
            currentGroupName = groups.first(where: { $0.id == groupID })?.name
            currentGroupSnippets = groupTree.snippets(inSubtreeOf: groupID)
        } else {
            currentGroupName = nil
            currentGroupSnippets = []
        }
        let allSnippets = groups.flatMap(\.snippets)

        let context = BulkFindReplaceScopeContext(
            selectedSnippets: selectedSnippets,
            currentGroupSnippets: currentGroupSnippets,
            currentGroupName: currentGroupName,
            allSnippets: allSnippets
        )

        BulkFindReplaceSheet.present(
            from: view.window,
            context: context,
            loc: loc
        ) { [weak self] options in
            guard let self, let options else { return }
            guard !options.findText.isEmpty else { return }

            let targetSnippets = context.snippets(for: options.scope)
            let targetIDs = Set(targetSnippets.map(\.id))
            guard targetIDs.count == targetSnippets.count else {
                DevTypeAlert.warn(
                    title: self.loc.s("library.save.title"),
                    message: self.loc.s("manager.action.stale.message"),
                    window: self.view.window
                )
                return
            }

            let now = Date()
            self.mutateValidated(self.loc.s("manager.bulk.findReplace.undo")) { groups in
                let liveByID = Dictionary(grouping: groups.flatMap(\.snippets), by: \.id)
                guard targetSnippets.allSatisfy({ expected in
                    liveByID[expected.id] == [expected]
                }) else { return false }

                let plan = BulkFindReplacePlan.make(
                    snippets: targetSnippets,
                    findText: options.findText,
                    replaceText: options.replaceText,
                    isCaseSensitive: options.isCaseSensitive,
                    isWholeWord: options.isWholeWord,
                    isRegex: options.isRegex
                )
                guard plan.canApply, !plan.replacementsByID.isEmpty else { return false }

                var changed = false
                for gi in groups.indices {
                    for si in groups[gi].snippets.indices {
                        let snippet = groups[gi].snippets[si]
                        guard let updatedText = plan.replacementsByID[snippet.id],
                              BulkFindReplacePlan.skipReason(for: snippet) == nil,
                              updatedText != snippet.replacementText else { continue }
                        groups[gi].snippets[si].replacementText = updatedText
                        groups[gi].snippets[si].updatedAt = now
                        changed = true
                    }
                }
                return changed
            }
        }
    }
}
